//
// dialogs.zig
//
// 两个同步钩子的两阶段实现：confirm_exit 与 choose_color。
// 第一次调用立即返回 false，并经 host op confirm / chooseColor 让 ArkTS 建 TYPE_FLOAT
// 自绘窗口；窗口内容由这里用 OH_Drawing 画在窗口 surface 上，点击/按键经 compositor
// 送到这里判定；判定后发 destroyWindow 关窗、置位并重放触发这次钩子的核心输入。
// 核心第二次调用钩子时返回确认结果或选中的颜色。
//

const std = @import("std");
const types = @import("sniplite_types");
const state = @import("state.zig");
const text = @import("text.zig");

// ---- 核心导出与显示管理 ----------------------------------------------------

extern "c" fn snip_core_translate(english: [*:0]const u8) [*:0]const u8;
extern "c" fn snip_core_is_dark_theme() bool;
extern "c" fn snip_core_disable_exit_ask(source: types.ExitSource) bool;
extern "c" fn snip_core_on_pointer(event: *const types.PointerEvent) void;
extern "c" fn snip_core_on_key(event: *const types.KeyEvent) void;

extern "c" fn OH_NativeDisplayManager_GetDefaultDisplayId(display_id: *u64) c_int;
extern "c" fn OH_NativeDisplayManager_GetDefaultDisplayWidth(width: *i32) c_int;
extern "c" fn OH_NativeDisplayManager_GetDefaultDisplayHeight(height: *i32) c_int;
extern "c" fn OH_NativeDisplayManager_GetDefaultDisplayDensityPixels(density: *f32) c_int;

// ---- 触发输入记录与重放 ----------------------------------------------------

// 进入核心前记录的最近一次输入事件，用于两阶段重放。
pub const SavedInput = union(enum) {
    none,
    pointer: types.PointerEvent,
    key: types.KeyEvent,
};

var last_input: SavedInput = .none;

pub fn notePointer(event: *const types.PointerEvent) void {
    last_input = .{ .pointer = event.* };
}

pub fn noteKey(event: *const types.KeyEvent) void {
    last_input = .{ .key = event.* };
}

pub fn savedInput() SavedInput {
    return last_input;
}

// 重放触发本次钩子的输入。工具栏关闭按钮是在指针抬起时触发的，而抬起处理要求
// 按下状态还在，所以抬起事件先补一个同坐标的按下再重放抬起。
pub fn replay(input: SavedInput) void {
    switch (input) {
        .none => std.log.warn("没有记录到触发输入，无法重放核心流程", .{}),
        .pointer => |event| {
            var ev = event;
            if (ev.kind == .up) {
                var down = ev;
                down.kind = .down;
                snip_core_on_pointer(&down);
            }
            snip_core_on_pointer(&ev);
        },
        .key => |event| {
            var ev = event;
            snip_core_on_key(&ev);
        },
    }
}

// ---- 主题与几何 ------------------------------------------------------------

const Theme = struct {
    bg: u32,
    border: u32,
    title: u32,
    body: u32,
    button: u32,
    button_hover: u32,
    button_text: u32,
    primary: u32,
    primary_hover: u32,
    primary_text: u32,
};

const dark_theme: Theme = .{
    .bg = 0x2B2B2B,
    .border = 0x4A4A4A,
    .title = 0xF2F2F2,
    .body = 0xC8C8C8,
    .button = 0x3C3C3C,
    .button_hover = 0x4E4E4E,
    .button_text = 0xEDEDED,
    .primary = 0x2F6FEB,
    .primary_hover = 0x3F7FFB,
    .primary_text = 0xFFFFFF,
};

const light_theme: Theme = .{
    .bg = 0xF7F7F7,
    .border = 0xD9D9D9,
    .title = 0x1B1B1B,
    .body = 0x444444,
    .button = 0xE8E8E8,
    .button_hover = 0xD2D2D2,
    .button_text = 0x1B1B1B,
    .primary = 0x0A66D6,
    .primary_hover = 0x1A76E6,
    .primary_text = 0xFFFFFF,
};

fn currentTheme() Theme {
    return if (snip_core_is_dark_theme()) dark_theme else light_theme;
}

const Box = struct { x: f32, y: f32, w: f32, h: f32 };

fn contains(box: Box, x: f32, y: f32) bool {
    return x >= box.x and x < box.x + box.w and y >= box.y and y < box.y + box.h;
}

const confirm_logical_w: f32 = 440.0;
const confirm_logical_h: f32 = 220.0;
const color_logical_w: f32 = 400.0;
const color_logical_h: f32 = 340.0;

// ---- 确认退出对话框 --------------------------------------------------------

const ConfirmHit = enum { none, checkbox, cancel, confirm };

var confirm_active: bool = false;
var confirm_answered: ?bool = null;
var confirm_window: i64 = 0;
var confirm_scale: f32 = 0.0;
var confirm_source: types.ExitSource = .esc;
var confirm_editing: bool = false;
var confirm_suppress: bool = true;
var confirm_hover: ConfirmHit = .none;
var confirm_pressed: ConfirmHit = .none;
var confirm_trigger: SavedInput = .none;

// 外部流程（长截图）的确认结果回调：确认后由它重放自己的触发（再调 snip_core_stitch_can_leave），
// 没有注册时按普通覆盖窗会话重放最后一次核心输入。
pub const ConfirmDoneHandler = *const fn (confirmed: bool, source: types.ExitSource, ctx: ?*anyopaque) void;
var confirm_done_handler: ?ConfirmDoneHandler = null;
var confirm_done_ctx: ?*anyopaque = null;

pub fn setConfirmDoneHandler(handler: ?ConfirmDoneHandler, ctx: ?*anyopaque) void {
    confirm_done_handler = handler;
    confirm_done_ctx = ctx;
}

fn confirmTitle() [:0]const u8 {
    return std.mem.span(snip_core_translate(if (confirm_editing) "Discard changes and leave the editor?" else "Leave this capture?"));
}

fn confirmCancelText() [:0]const u8 {
    return std.mem.span(snip_core_translate(if (confirm_editing) "Keep editing" else "Keep capturing"));
}

fn confirmSuppressText() [:0]const u8 {
    return std.mem.span(snip_core_translate(if (confirm_source == .right) "Confirm exit with a right click" else "Confirm next time I exit with Esc"));
}

// 逻辑布局（scale 为 1 时就是逻辑坐标，乘上窗口缩放得到物理坐标）。
fn confirmCheckbox(scale: f32) Box {
    return .{ .x = 24.0 * scale, .y = 128.0 * scale, .w = 18.0 * scale, .h = 18.0 * scale };
}

fn confirmCancelBox(scale: f32) Box {
    const font = types.Font{ .pixel_size = 14.0 * scale };
    const label = confirmCancelText();
    const size = text.measure(&font, label);
    const w = @max(92.0 * scale, @as(f32, @floatFromInt(size.width)) + 32.0 * scale);
    return .{ .x = confirm_logical_w * scale - 24.0 * scale - 92.0 * scale - 10.0 * scale - w, .y = 164.0 * scale, .w = w, .h = 36.0 * scale };
}

fn confirmConfirmBox(scale: f32) Box {
    const font = types.Font{ .pixel_size = 14.0 * scale };
    const label = std.mem.span(snip_core_translate("Leave"));
    const size = text.measure(&font, label);
    const w = @max(92.0 * scale, @as(f32, @floatFromInt(size.width)) + 32.0 * scale);
    return .{ .x = confirm_logical_w * scale - 24.0 * scale - w, .y = 164.0 * scale, .w = w, .h = 36.0 * scale };
}

fn confirmHitAt(scale: f32, x: f32, y: f32) ConfirmHit {
    if (contains(confirmConfirmBox(scale), x, y)) return .confirm;
    if (contains(confirmCancelBox(scale), x, y)) return .cancel;
    if (confirm_source != .close) {
        const box = confirmCheckbox(scale);
        // 复选框连同右侧文字一起算命中区。
        const label_box = Box{ .x = box.x, .y = box.y - 2.0 * scale, .w = 360.0 * scale, .h = box.h + 4.0 * scale };
        if (contains(label_box, x, y)) return .checkbox;
    }
    return .none;
}

fn drawButton(canvas: *text.Canvas, box: Box, label: []const u8, fill: u32, fill_hover: u32, fg: u32, active: bool, scale: f32) void {
    text.fillRoundRect(canvas, box.x, box.y, box.w, box.h, 8.0 * scale, if (active) fill_hover else fill);
    const font = types.Font{ .pixel_size = 14.0 * scale };
    const size = text.measure(&font, label);
    const lx = box.x + (box.w - @as(f32, @floatFromInt(size.width))) * 0.5;
    const ly = box.y + (box.h - @as(f32, @floatFromInt(size.height))) * 0.5;
    _ = text.drawText(canvas, &font, label, 0xFF000000 | fg, lx, ly, box.w);
}

fn paintConfirm(pixels: [*]u32, width: i32, height: i32) bool {
    if (!confirm_active) return false;
    const scale = confirm_scale;
    if (scale <= 0.0) return false;
    const theme = currentTheme();
    const frame = text.beginFrame(pixels, width, height) orelse return false;
    defer text.endFrame(frame);
    text.clearFrame(frame, theme.bg);
    const wf: f32 = @floatFromInt(width);
    const hf: f32 = @floatFromInt(height);
    text.strokeRoundRect(frame.canvas, 1.0, 1.0, wf - 2.0, hf - 2.0, 10.0 * scale, 1.0 * scale, theme.border);
    const title_font = types.Font{ .pixel_size = 16.0 * scale, .bold = true };
    _ = text.drawText(frame.canvas, &title_font, confirmTitle(), 0xFF000000 | theme.title, 24.0 * scale, 20.0 * scale, (confirm_logical_w - 48.0) * scale);
    if (confirm_source != .close) {
        const box = confirmCheckbox(scale);
        text.fillRoundRect(frame.canvas, box.x, box.y, box.w, box.h, 4.0 * scale, theme.button);
        text.strokeRoundRect(frame.canvas, box.x, box.y, box.w, box.h, 4.0 * scale, 1.5 * scale, theme.border);
        if (confirm_suppress) {
            text.strokeLine(frame.canvas, box.x + 4.0 * scale, box.y + 9.0 * scale, box.x + 8.0 * scale, box.y + 13.0 * scale, 2.0 * scale, theme.title);
            text.strokeLine(frame.canvas, box.x + 8.0 * scale, box.y + 13.0 * scale, box.x + 14.0 * scale, box.y + 5.0 * scale, 2.0 * scale, theme.title);
        }
        const label_font = types.Font{ .pixel_size = 13.0 * scale };
        _ = text.drawText(frame.canvas, &label_font, confirmSuppressText(), 0xFF000000 | theme.body, box.x + box.w + 8.0 * scale, box.y + 1.0 * scale, 370.0 * scale);
    }
    drawButton(frame.canvas, confirmCancelBox(scale), confirmCancelText(), theme.button, theme.button_hover, theme.button_text, confirm_hover == .cancel or confirm_pressed == .cancel, scale);
    drawButton(frame.canvas, confirmConfirmBox(scale), std.mem.span(snip_core_translate("Leave")), theme.primary, theme.primary_hover, theme.primary_text, confirm_hover == .confirm or confirm_pressed == .confirm, scale);
    return true;
}

fn requestRefresh(kind: []const u8) void {
    if (state.dialog_refresh) |refresh| refresh(kind);
}

fn destroyWindowResult(ok: bool, json: []const u8, _: ?*anyopaque) void {
    if (!ok) std.log.warn("destroyWindow op 未成功: {s}", .{json});
}

fn closeWindow(window_id: i64, kind: []const u8) void {
    if (window_id <= 0) {
        requestRefresh(kind);
        return;
    }
    var buf: [96]u8 = undefined;
    const json = std.fmt.bufPrint(&buf, "{{\"windowId\":{d}}}", .{window_id}) catch return;
    if (!state.callHost("destroyWindow", json, destroyWindowResult, null)) {
        std.log.warn("destroyWindow({s}) 发送失败", .{kind});
    }
    requestRefresh(kind);
}

fn windowRect(logical_w: f32, logical_h: f32, out_display: *u64, out_rect: *types.Rect) bool {
    var display_id: u64 = 0;
    if (OH_NativeDisplayManager_GetDefaultDisplayId(&display_id) != 0) {
        std.log.err("获取默认屏幕 id 失败", .{});
        return false;
    }
    var screen_w: i32 = 0;
    var screen_h: i32 = 0;
    if (OH_NativeDisplayManager_GetDefaultDisplayWidth(&screen_w) != 0 or OH_NativeDisplayManager_GetDefaultDisplayHeight(&screen_h) != 0) {
        std.log.err("获取默认屏幕尺寸失败", .{});
        return false;
    }
    var density: f32 = 0.0;
    if (OH_NativeDisplayManager_GetDefaultDisplayDensityPixels(&density) != 0) {
        std.log.err("获取默认屏幕密度失败", .{});
        return false;
    }
    if (screen_w <= 0 or screen_h <= 0 or density < 0.5 or density > 4.0) {
        std.log.err("屏幕尺寸或密度非法: {d}x{d} density={d}", .{ screen_w, screen_h, density });
        return false;
    }
    const pw: i32 = @intFromFloat(@round(logical_w * density));
    const ph: i32 = @intFromFloat(@round(logical_h * density));
    if (pw <= 0 or ph <= 0 or pw > screen_w or ph > screen_h) {
        std.log.err("对话框尺寸 {d}x{d} 超出屏幕 {d}x{d}", .{ pw, ph, screen_w, screen_h });
        return false;
    }
    const left = @divTrunc(screen_w - pw, 2);
    const top = @divTrunc(screen_h - ph, 2);
    out_display.* = display_id;
    out_rect.* = .{ .left = left, .top = top, .right = left + pw, .bottom = top + ph };
    return true;
}

const WindowReply = struct { windowId: i64 = 0, surfaceId: ?[]const u8 = null };

// 解析 ArkTS 回传的窗口信息；surfaceId 只用于日志。
fn parseWindowReply(json: []const u8, arena: *std.heap.ArenaAllocator) ?WindowReply {
    const reply = std.json.parseFromSliceLeaky(WindowReply, arena.allocator(), json, .{ .ignore_unknown_fields = true }) catch |err| {
        std.log.err("对话框窗口结果无法解析（{s}）: {s}", .{ @errorName(err), json });
        return null;
    };
    if (reply.windowId <= 0) {
        std.log.err("对话框窗口结果缺少有效 windowId: {s}", .{json});
        return null;
    }
    return reply;
}

fn confirmWindowResult(ok: bool, json: []const u8, _: ?*anyopaque) void {
    if (!ok) {
        std.log.warn("confirm op 未成功（窗口没建出来）: {s}", .{json});
        if (confirm_active) {
            confirm_active = false;
            confirm_window = 0;
            confirm_trigger = .none;
        }
        return;
    }
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const reply = parseWindowReply(json, &arena) orelse {
        if (confirm_active) {
            confirm_active = false;
            confirm_window = 0;
            confirm_trigger = .none;
        }
        return;
    };
    if (!confirm_active) {
        // 结果回来之前对话框已经取消，窗口建好就直接关掉。
        std.log.warn("确认窗口在取消之后才就绪，直接销毁 windowId={d}", .{reply.windowId});
        closeWindow(reply.windowId, "confirm");
        return;
    }
    confirm_window = reply.windowId;
    std.log.info("确认窗口就绪 windowId={d} surfaceId={s}", .{ reply.windowId, reply.surfaceId orelse "" });
    requestRefresh("confirm");
}

fn openConfirm(source: types.ExitSource, editing: bool) void {
    confirm_trigger = last_input;
    confirm_source = source;
    confirm_editing = editing;
    confirm_suppress = true;
    confirm_hover = .none;
    confirm_pressed = .none;
    confirm_window = 0;
    var display_id: u64 = 0;
    var rect: types.Rect = .{};
    if (!windowRect(confirm_logical_w, confirm_logical_h, &display_id, &rect)) {
        confirm_trigger = .none;
        return;
    }
    confirm_scale = @as(f32, @floatFromInt(rect.width())) / confirm_logical_w;
    const source_name: []const u8 = switch (source) {
        .esc => "esc",
        .right => "right",
        .close => "close",
    };
    var title_buf: [256]u8 = undefined;
    const title_quoted = state.jsonQuote(&title_buf, confirmTitle()) orelse {
        std.log.err("确认对话框标题过长", .{});
        confirm_trigger = .none;
        return;
    };
    var confirm_buf: [128]u8 = undefined;
    const confirm_quoted = state.jsonQuote(&confirm_buf, std.mem.span(snip_core_translate("Leave"))) orelse {
        std.log.err("确认对话框按钮文案过长", .{});
        confirm_trigger = .none;
        return;
    };
    var cancel_buf: [128]u8 = undefined;
    const cancel_quoted = state.jsonQuote(&cancel_buf, confirmCancelText()) orelse {
        std.log.err("取消按钮文案过长", .{});
        confirm_trigger = .none;
        return;
    };
    var json_buf: [1024]u8 = undefined;
    const json = std.fmt.bufPrint(&json_buf, "{{\"title\":{s},\"message\":\"\",\"confirmText\":{s},\"cancelText\":{s},\"source\":\"{s}\",\"displayId\":{d},\"rect\":[{d},{d},{d},{d}]}}", .{ title_quoted, confirm_quoted, cancel_quoted, source_name, display_id, rect.left, rect.top, rect.right, rect.bottom }) catch {
        std.log.err("确认对话框请求 JSON 过长", .{});
        confirm_trigger = .none;
        return;
    };
    confirm_active = true;
    if (!state.callHost("confirm", json, confirmWindowResult, null)) {
        confirm_active = false;
        confirm_trigger = .none;
        std.log.err("confirm op 发送失败", .{});
        return;
    }
    std.log.info("confirm_exit: 请求确认窗口 source={s} editing={} rect=[{d},{d},{d},{d}] displayId={d}", .{ source_name, editing, rect.left, rect.top, rect.right, rect.bottom, display_id });
}

// 用户做出选择后结算：关窗、必要时记下“下次不再确认”，确认时重放触发源。
fn finishConfirm(confirmed: bool) void {
    if (!confirm_active) return;
    confirm_active = false;
    confirm_hover = .none;
    confirm_pressed = .none;
    const window_id = confirm_window;
    confirm_window = 0;
    const source = confirm_source;
    const suppress = confirm_suppress;
    closeWindow(window_id, "confirm");
    if (!confirmed) {
        confirm_trigger = .none;
        std.log.info("confirm_exit: 用户取消（继续当前操作）", .{});
        if (confirm_done_handler) |handler| handler(false, source, confirm_done_ctx);
        return;
    }
    confirm_answered = true;
    const trigger = confirm_trigger;
    confirm_trigger = .none;
    if (confirm_done_handler) |handler| {
        // 长截图等外部流程自己重放触发；回调里会再调 can_leave 进入本钩子消费结果。
        std.log.info("confirm_exit: 用户确认退出，交给注册的回调重放 source={s}", .{@tagName(source)});
        handler(true, source, confirm_done_ctx);
        if (confirm_answered != null) {
            std.log.warn("confirm_exit: 回调后没有再次调用本钩子，丢弃确认结果", .{});
            confirm_answered = null;
        }
    } else {
        std.log.info("confirm_exit: 用户确认退出，重放触发源 source={s}", .{@tagName(source)});
        replay(trigger);
        if (confirm_answered != null) {
            std.log.warn("confirm_exit: 重放后没有再次调用本钩子，丢弃确认结果", .{});
            confirm_answered = null;
        }
    }
    // 重放完成后再改设置：改得太早会让 leave 直接放行而不经过确认钩子。
    if (source != .close and !suppress) {
        if (!snip_core_disable_exit_ask(source)) std.log.err("关闭下次退出确认的设置保存失败", .{});
    }
}

fn confirmPointer(phase: types.PointerKind, x: i32, y: i32) bool {
    if (!confirm_active) return false;
    const scale = confirm_scale;
    if (scale <= 0.0) return false;
    const lx = @as(f32, @floatFromInt(x)) / scale;
    const ly = @as(f32, @floatFromInt(y)) / scale;
    switch (phase) {
        .down, .double_click => {
            const hit = confirmHitAt(1.0, lx, ly);
            confirm_pressed = hit;
            if (hit == .checkbox) {
                confirm_suppress = !confirm_suppress;
                requestRefresh("confirm");
            }
        },
        .up => {
            const pressed = confirm_pressed;
            confirm_pressed = .none;
            const hit = confirmHitAt(1.0, lx, ly);
            if (pressed != .none and pressed == hit) {
                switch (hit) {
                    .confirm => return finishConfirmPointer(true),
                    .cancel => return finishConfirmPointer(false),
                    else => {},
                }
            }
            requestRefresh("confirm");
        },
        .move => {
            const hit = confirmHitAt(1.0, lx, ly);
            if (hit != confirm_hover) {
                confirm_hover = hit;
                requestRefresh("confirm");
            }
        },
        .wheel => {},
    }
    return true;
}

fn finishConfirmPointer(confirmed: bool) bool {
    finishConfirm(confirmed);
    return true;
}

// ---- 取色对话框 ------------------------------------------------------------

const ColorHit = enum { none, sv, hue, apply, cancel };

var color_active: bool = false;
var color_answered: ?u32 = null;
var color_window: i64 = 0;
var color_scale: f32 = 0.0;
var color_initial: u32 = 0;
var color_rgb: u32 = 0;
var color_hue: f32 = 0.0;
var color_sat: f32 = 0.0;
var color_val: f32 = 0.0;
var color_hover: ColorHit = .none;
var color_pressed: ColorHit = .none;
var color_drag: ColorHit = .none;
var color_trigger: SavedInput = .none;

fn colorSvBox(scale: f32) Box {
    return .{ .x = 20.0 * scale, .y = 48.0 * scale, .w = 200.0 * scale, .h = 200.0 * scale };
}

fn colorHueBox(scale: f32) Box {
    return .{ .x = 232.0 * scale, .y = 48.0 * scale, .w = 22.0 * scale, .h = 200.0 * scale };
}

fn colorPreviewBox(scale: f32) Box {
    return .{ .x = 272.0 * scale, .y = 48.0 * scale, .w = 108.0 * scale, .h = 64.0 * scale };
}

fn colorApplyBox(scale: f32) Box {
    const font = types.Font{ .pixel_size = 14.0 * scale };
    const label = std.mem.span(snip_core_translate("Apply"));
    const size = text.measure(&font, label);
    const w = @max(84.0 * scale, @as(f32, @floatFromInt(size.width)) + 32.0 * scale);
    return .{ .x = color_logical_w * scale - 20.0 * scale - w, .y = 286.0 * scale, .w = w, .h = 34.0 * scale };
}

fn colorCancelBox(scale: f32) Box {
    const font = types.Font{ .pixel_size = 14.0 * scale };
    const label = std.mem.span(snip_core_translate("Cancel"));
    const size = text.measure(&font, label);
    const w = @max(84.0 * scale, @as(f32, @floatFromInt(size.width)) + 32.0 * scale);
    const apply = colorApplyBox(scale);
    return .{ .x = apply.x - 10.0 * scale - w, .y = apply.y, .w = w, .h = apply.h };
}

fn colorHitAt(scale: f32, x: f32, y: f32) ColorHit {
    if (contains(colorApplyBox(scale), x, y)) return .apply;
    if (contains(colorCancelBox(scale), x, y)) return .cancel;
    if (contains(colorSvBox(scale), x, y)) return .sv;
    if (contains(colorHueBox(scale), x, y)) return .hue;
    return .none;
}

fn rgbFromHsv(hue: f32, sat: f32, val: f32) u32 {
    const h = @mod(@mod(hue, 360.0) + 360.0, 360.0) / 60.0;
    const c = val * sat;
    const x = c * (1.0 - @abs(@mod(h, 2.0) - 1.0));
    const m = val - c;
    const sector: i32 = @intFromFloat(@floor(h));
    var r: f32 = 0.0;
    var g: f32 = 0.0;
    var b: f32 = 0.0;
    switch (@mod(sector, 6)) {
        0 => { r = c; g = x; b = 0.0; },
        1 => { r = x; g = c; b = 0.0; },
        2 => { r = 0.0; g = c; b = x; },
        3 => { r = 0.0; g = x; b = c; },
        4 => { r = x; g = 0.0; b = c; },
        else => { r = c; g = 0.0; b = x; },
    }
    const ri: u32 = @intFromFloat(@round(std.math.clamp(r + m, 0.0, 1.0) * 255.0));
    const gi: u32 = @intFromFloat(@round(std.math.clamp(g + m, 0.0, 1.0) * 255.0));
    const bi: u32 = @intFromFloat(@round(std.math.clamp(b + m, 0.0, 1.0) * 255.0));
    return (ri << 16) | (gi << 8) | bi;
}

// RGB 转 HSV（h 0..360，s/v 0..1），取色面板的初始位置用。
fn hsvFromRgb(rgb: u32) struct { hue: f32, sat: f32, val: f32 } {
    const r: f32 = @as(f32, @floatFromInt((rgb >> 16) & 0xFF)) / 255.0;
    const g: f32 = @as(f32, @floatFromInt((rgb >> 8) & 0xFF)) / 255.0;
    const b: f32 = @as(f32, @floatFromInt(rgb & 0xFF)) / 255.0;
    const max = @max(r, @max(g, b));
    const min = @min(r, @min(g, b));
    const delta = max - min;
    var hue: f32 = 0.0;
    if (delta > 0.0) {
        if (max == r) {
            hue = 60.0 * @mod((g - b) / delta, 6.0);
        } else if (max == g) {
            hue = 60.0 * ((b - r) / delta + 2.0);
        } else {
            hue = 60.0 * ((r - g) / delta + 4.0);
        }
        hue = @mod(@mod(hue, 360.0) + 360.0, 360.0);
    }
    const sat: f32 = if (max > 0.0) delta / max else 0.0;
    return .{ .hue = hue, .sat = sat, .val = max };
}

// 直接写像素的坐标范围：Box 物理坐标取整并裁到窗口内。
const PixelRange = struct { x0: i32, x1: i32, y0: i32, y1: i32 };

fn pixelRange(box: Box, width: i32, height: i32) ?PixelRange {
    const x0: i32 = @intFromFloat(@round(box.x));
    const y0: i32 = @intFromFloat(@round(box.y));
    const x1: i32 = @intFromFloat(@round(box.x + box.w));
    const y1: i32 = @intFromFloat(@round(box.y + box.h));
    const cx0 = @max(0, x0);
    const cy0 = @max(0, y0);
    const cx1 = @min(width, x1);
    const cy1 = @min(height, y1);
    if (cx1 <= cx0 or cy1 <= cy0) return null;
    return .{ .x0 = cx0, .x1 = cx1, .y0 = cy0, .y1 = cy1 };
}

// 饱和度-明度方块：每像素 = 基础明度 + 当前色相方向的饱和度插值。
fn paintSvGradient(pixels: [*]u32, width: i32, height: i32, box: Box, hue: f32) void {
    const range = pixelRange(box, width, height) orelse return;
    const base = rgbFromHsv(hue, 1.0, 1.0);
    const r1: f32 = @as(f32, @floatFromInt((base >> 16) & 0xFF)) / 255.0;
    const g1: f32 = @as(f32, @floatFromInt((base >> 8) & 0xFF)) / 255.0;
    const b1: f32 = @as(f32, @floatFromInt(base & 0xFF)) / 255.0;
    const stride: usize = @intCast(width);
    const x0_round: i32 = @intFromFloat(@round(box.x));
    const y0_round: i32 = @intFromFloat(@round(box.y));
    var y = range.y0;
    while (y < range.y1) : (y += 1) {
        const v = std.math.clamp(1.0 - (@as(f32, @floatFromInt(y - y0_round)) + 0.5) / box.h, 0.0, 1.0);
        const row = pixels[@as(usize, @intCast(y)) * stride ..];
        var x = range.x0;
        while (x < range.x1) : (x += 1) {
            const s = std.math.clamp((@as(f32, @floatFromInt(x - x0_round)) + 0.5) / box.w, 0.0, 1.0);
            const chroma = v * s;
            const lift = v - chroma;
            const ri: u32 = @intFromFloat(@round(std.math.clamp(lift + r1 * chroma, 0.0, 1.0) * 255.0));
            const gi: u32 = @intFromFloat(@round(std.math.clamp(lift + g1 * chroma, 0.0, 1.0) * 255.0));
            const bi: u32 = @intFromFloat(@round(std.math.clamp(lift + b1 * chroma, 0.0, 1.0) * 255.0));
            row[@intCast(x)] = 0xFF000000 | (ri << 16) | (gi << 8) | bi;
        }
    }
}

fn paintHueGradient(pixels: [*]u32, width: i32, height: i32, box: Box) void {
    const range = pixelRange(box, width, height) orelse return;
    const stride: usize = @intCast(width);
    const y0_round: i32 = @intFromFloat(@round(box.y));
    var y = range.y0;
    while (y < range.y1) : (y += 1) {
        const hue = std.math.clamp((@as(f32, @floatFromInt(y - y0_round)) + 0.5) / box.h, 0.0, 1.0) * 359.999;
        const rgb = rgbFromHsv(hue, 1.0, 1.0);
        const row = pixels[@as(usize, @intCast(y)) * stride ..];
        var x = range.x0;
        while (x < range.x1) : (x += 1) row[@intCast(x)] = 0xFF000000 | rgb;
    }
}

fn paintColor(pixels: [*]u32, width: i32, height: i32) bool {
    if (!color_active) return false;
    const scale = color_scale;
    if (scale <= 0.0) return false;
    const theme = currentTheme();
    const frame = text.beginFrame(pixels, width, height) orelse return false;
    defer text.endFrame(frame);
    text.clearFrame(frame, theme.bg);
    const wf: f32 = @floatFromInt(width);
    const hf: f32 = @floatFromInt(height);
    text.strokeRoundRect(frame.canvas, 1.0, 1.0, wf - 2.0, hf - 2.0, 10.0 * scale, 1.0 * scale, theme.border);
    const title_font = types.Font{ .pixel_size = 16.0 * scale, .bold = true };
    _ = text.drawText(frame.canvas, &title_font, std.mem.span(snip_core_translate("Color Picker")), 0xFF000000 | theme.title, 20.0 * scale, 14.0 * scale, 200.0 * scale);
    const sv = colorSvBox(scale);
    const hue = colorHueBox(scale);
    paintSvGradient(pixels, width, height, sv, color_hue);
    paintHueGradient(pixels, width, height, hue);
    text.strokeRect(frame.canvas, sv.x, sv.y, sv.w, sv.h, 1.0 * scale, theme.border);
    text.strokeRect(frame.canvas, hue.x, hue.y, hue.w, hue.h, 1.0 * scale, theme.border);
    // 方块与色相条上的选中标记：白色描边加黑色外圈，深浅底上都看得见。
    const mark_x = sv.x + color_sat * sv.w;
    const mark_y = sv.y + (1.0 - color_val) * sv.h;
    text.strokeRect(frame.canvas, mark_x - 7.0 * scale, mark_y - 7.0 * scale, 14.0 * scale, 14.0 * scale, 1.0 * scale, 0x000000);
    text.strokeRect(frame.canvas, mark_x - 6.0 * scale, mark_y - 6.0 * scale, 12.0 * scale, 12.0 * scale, 2.0 * scale, 0xFFFFFF);
    const hue_y = hue.y + (color_hue / 360.0) * hue.h;
    text.strokeRect(frame.canvas, hue.x - 3.0 * scale, hue_y - 2.0 * scale, hue.w + 6.0 * scale, 4.0 * scale, 1.5 * scale, 0xFFFFFF);
    text.strokeRect(frame.canvas, hue.x - 4.0 * scale, hue_y - 3.0 * scale, hue.w + 8.0 * scale, 6.0 * scale, 1.0 * scale, 0x000000);
    const preview = colorPreviewBox(scale);
    text.fillRect(frame.canvas, preview.x, preview.y, preview.w, preview.h, color_rgb);
    text.strokeRect(frame.canvas, preview.x, preview.y, preview.w, preview.h, 1.0 * scale, theme.border);
    var hex_buf: [8]u8 = undefined;
    const hex_text = std.fmt.bufPrint(&hex_buf, "#{X:0>6}", .{color_rgb & 0xFFFFFF}) catch "";
    const hex_font = types.Font{ .pixel_size = 13.0 * scale, .monospace = true };
    _ = text.drawText(frame.canvas, &hex_font, hex_text, 0xFF000000 | theme.body, preview.x, preview.y + preview.h + 8.0 * scale, preview.w);
    const apply_box = colorApplyBox(scale);
    drawButton(frame.canvas, colorCancelBox(scale), std.mem.span(snip_core_translate("Cancel")), theme.button, theme.button_hover, theme.button_text, color_hover == .cancel or color_pressed == .cancel, scale);
    drawButton(frame.canvas, apply_box, std.mem.span(snip_core_translate("Apply")), theme.primary, theme.primary_hover, theme.primary_text, color_hover == .apply or color_pressed == .apply, scale);
    return true;
}

fn colorWindowResult(ok: bool, json: []const u8, _: ?*anyopaque) void {
    if (!ok) {
        std.log.warn("chooseColor op 未成功（窗口没建出来）: {s}", .{json});
        if (color_active) {
            color_active = false;
            color_window = 0;
            color_trigger = .none;
        }
        return;
    }
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const reply = parseWindowReply(json, &arena) orelse {
        if (color_active) {
            color_active = false;
            color_window = 0;
            color_trigger = .none;
        }
        return;
    };
    if (!color_active) {
        std.log.warn("取色窗口在取消之后才就绪，直接销毁 windowId={d}", .{reply.windowId});
        closeWindow(reply.windowId, "color");
        return;
    }
    color_window = reply.windowId;
    std.log.info("取色窗口就绪 windowId={d} surfaceId={s}", .{ reply.windowId, reply.surfaceId orelse "" });
    requestRefresh("color");
}

fn openColor(initial: u32) void {
    color_trigger = last_input;
    color_initial = initial & 0xFFFFFF;
    color_rgb = color_initial;
    const hsv = hsvFromRgb(color_initial);
    color_hue = hsv.hue;
    color_sat = hsv.sat;
    color_val = hsv.val;
    color_hover = .none;
    color_pressed = .none;
    color_drag = .none;
    color_window = 0;
    var display_id: u64 = 0;
    var rect: types.Rect = .{};
    if (!windowRect(color_logical_w, color_logical_h, &display_id, &rect)) {
        color_trigger = .none;
        return;
    }
    color_scale = @as(f32, @floatFromInt(rect.width())) / color_logical_w;
    var json_buf: [256]u8 = undefined;
    const json = std.fmt.bufPrint(&json_buf, "{{\"initial\":\"#{X:0>6}\",\"displayId\":{d},\"rect\":[{d},{d},{d},{d}]}}", .{ color_initial, display_id, rect.left, rect.top, rect.right, rect.bottom }) catch {
        std.log.err("取色对话框请求 JSON 过长", .{});
        color_trigger = .none;
        return;
    };
    color_active = true;
    if (!state.callHost("chooseColor", json, colorWindowResult, null)) {
        color_active = false;
        color_trigger = .none;
        std.log.err("chooseColor op 发送失败", .{});
        return;
    }
    std.log.info("choose_color: 请求取色窗口 initial=#{X:0>6} rect=[{d},{d},{d},{d}] displayId={d}", .{ color_initial, rect.left, rect.top, rect.right, rect.bottom, display_id });
}

fn finishColor(chosen: ?u32) void {
    if (!color_active) return;
    color_active = false;
    color_hover = .none;
    color_pressed = .none;
    color_drag = .none;
    const window_id = color_window;
    color_window = 0;
    closeWindow(window_id, "color");
    if (chosen) |rgb| {
        color_answered = rgb & 0xFFFFFF;
        const trigger = color_trigger;
        color_trigger = .none;
        std.log.info("choose_color: 选中 #{X:0>6}，重放触发源", .{color_answered orelse 0});
        replay(trigger);
        if (color_answered != null) {
            std.log.warn("choose_color: 重放后没有再次调用本钩子，丢弃选中的颜色", .{});
            color_answered = null;
        }
    } else {
        color_trigger = .none;
        std.log.info("choose_color: 用户取消", .{});
    }
}

fn updateColorFromPointer(hit: ColorHit, x: f32, y: f32) void {
    const sv = colorSvBox(1.0);
    const hue = colorHueBox(1.0);
    switch (hit) {
        .sv => {
            color_sat = std.math.clamp((x - sv.x) / sv.w, 0.0, 1.0);
            color_val = 1.0 - std.math.clamp((y - sv.y) / sv.h, 0.0, 1.0);
            color_rgb = rgbFromHsv(color_hue, color_sat, color_val);
        },
        .hue => {
            const t = std.math.clamp((y - hue.y) / hue.h, 0.0, 1.0);
            color_hue = t * 359.999;
            color_rgb = rgbFromHsv(color_hue, color_sat, color_val);
        },
        else => {},
    }
}

fn colorPointer(phase: types.PointerKind, x: i32, y: i32) bool {
    if (!color_active) return false;
    const scale = color_scale;
    if (scale <= 0.0) return false;
    const lx = @as(f32, @floatFromInt(x)) / scale;
    const ly = @as(f32, @floatFromInt(y)) / scale;
    switch (phase) {
        .down, .double_click => {
            const hit = colorHitAt(1.0, lx, ly);
            color_pressed = hit;
            color_drag = hit;
            if (hit == .sv or hit == .hue) {
                updateColorFromPointer(hit, lx, ly);
                requestRefresh("color");
            }
        },
        .move => {
            if (color_drag == .sv or color_drag == .hue) {
                updateColorFromPointer(color_drag, lx, ly);
                requestRefresh("color");
            } else {
                const hit = colorHitAt(1.0, lx, ly);
                if (hit != color_hover) {
                    color_hover = hit;
                    requestRefresh("color");
                }
            }
        },
        .up => {
            const pressed = color_pressed;
            color_pressed = .none;
            color_drag = .none;
            const hit = colorHitAt(1.0, lx, ly);
            if (pressed != .none and pressed == hit) {
                if (hit == .apply) {
                    finishColor(color_rgb);
                    return true;
                }
                if (hit == .cancel) {
                    finishColor(null);
                    return true;
                }
            }
            requestRefresh("color");
        },
        .wheel => {},
    }
    return true;
}

// ---- compositor 登记的处理函数 ---------------------------------------------

fn dialogPointer(kind: []const u8, phase: types.PointerKind, x: i32, y: i32) bool {
    if (std.mem.eql(u8, kind, "confirm")) return confirmPointer(phase, x, y);
    if (std.mem.eql(u8, kind, "color")) return colorPointer(phase, x, y);
    return false;
}

fn dialogKey(kind: []const u8, code: types.KeyCode, is_down: bool) bool {
    if (!is_down) return true;
    if (std.mem.eql(u8, kind, "confirm")) {
        if (!confirm_active) return false;
        switch (code) {
            .escape => {
                finishConfirm(false);
                return true;
            },
            .enter => {
                finishConfirm(true);
                return true;
            },
            else => return true,
        }
    }
    if (std.mem.eql(u8, kind, "color")) {
        if (!color_active) return false;
        switch (code) {
            .escape => {
                finishColor(null);
                return true;
            },
            .enter => {
                finishColor(color_rgb);
                return true;
            },
            else => return true,
        }
    }
    return false;
}

fn dialogPaint(kind: []const u8, width: i32, height: i32, pixels: [*]u32) bool {
    if (std.mem.eql(u8, kind, "confirm")) return paintConfirm(pixels, width, height);
    if (std.mem.eql(u8, kind, "color")) return paintColor(pixels, width, height);
    return false;
}

fn dialogClosed(kind: []const u8) void {
    if (std.mem.eql(u8, kind, "confirm")) {
        if (!confirm_active) return;
        std.log.info("确认窗口被关闭，按取消处理", .{});
        confirm_active = false;
        confirm_window = 0;
        confirm_trigger = .none;
        confirm_hover = .none;
        confirm_pressed = .none;
        return;
    }
    if (std.mem.eql(u8, kind, "color")) {
        if (!color_active) return;
        std.log.info("取色窗口被关闭，按取消处理", .{});
        color_active = false;
        color_window = 0;
        color_trigger = .none;
        color_hover = .none;
        color_pressed = .none;
        color_drag = .none;
    }
}

// ---- 核心钩子 -------------------------------------------------------------

pub fn confirmExit(_: ?*anyopaque, source: types.ExitSource, editing: bool) callconv(.c) bool {
    if (confirm_answered) |answer| {
        confirm_answered = null;
        return answer;
    }
    if (confirm_active) {
        std.log.warn("confirm_exit 重入：确认窗口已经打开，按未确认处理", .{});
        return false;
    }
    openConfirm(source, editing);
    return false;
}

pub fn chooseColor(_: ?*anyopaque, rgb: *u32) callconv(.c) bool {
    if (color_answered) |chosen| {
        color_answered = null;
        rgb.* = chosen;
        return true;
    }
    if (color_active) {
        std.log.warn("choose_color 重入：取色窗口已经打开，按取消处理", .{});
        return false;
    }
    openColor(rgb.*);
    return false;
}

// 在 platform.start() 里登记 compositor 要调用的处理表。
pub fn install() void {
    state.dialog_handlers = .{
        .pointer = dialogPointer,
        .key = dialogKey,
        .paint = dialogPaint,
        .closed = dialogClosed,
    };
}

// 核心停止时清掉未结算的对话框与触发记录。
pub fn reset() void {
    state.dialog_handlers = null;
    confirm_active = false;
    confirm_answered = null;
    confirm_window = 0;
    confirm_scale = 0.0;
    confirm_trigger = .none;
    confirm_hover = .none;
    confirm_pressed = .none;
    confirm_done_handler = null;
    confirm_done_ctx = null;
    color_active = false;
    color_answered = null;
    color_window = 0;
    color_scale = 0.0;
    color_trigger = .none;
    color_hover = .none;
    color_pressed = .none;
    color_drag = .none;
    last_input = .none;
}
