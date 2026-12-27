//
// longshot_ui.zig
//
// 长截图界面：工具栏与预览条窗口、导出、另存为与退出确认。
//

const std = @import("std");
const types = @import("sniplite_types");
const state = @import("state.zig");

extern "c" fn snip_core_translate(english: [*:0]const u8) [*:0]const u8;

fn tr(english: [*:0]const u8) []const u8 {
    return std.mem.span(snip_core_translate(english));
}
const ui_thread = @import("ui_thread.zig");
const dialogs = @import("dialogs.zig");
const image = @import("image.zig");
const longshot = @import("longshot.zig");
const guide = @import("guide.zig");

// ---- 核心导出的 C ABI ------------------------------------------------------

// 与 include/snip_core.h 的 snip_long_bar_t 一致。
const LongBar = extern struct {
    scale: f32,
    width: i32,
    height: i32,
    hover: i32,
    down: i32,
    automatic: i32,
    rows: i32,
    position: i32,
    lost: bool,
    full: bool,
    paint_revision: u8,
    partial: bool,
};

extern "c" fn snip_core_stitch_bar(bar: *LongBar, x: i32, y: i32, pixels: ?[*]u32) i32;
extern "c" fn snip_core_stitch_bar_no_border(bar: *LongBar, x: i32, y: i32, pixels: ?[*]u32) i32;
extern "c" fn snip_core_stitch_preview(out_bgra: ?[*]u32, thumb_w: i32, thumb_h: i32) bool;
extern "c" fn snip_core_stitch_finish(output_mode: i32, display_index: i32, frame: types.Rect) bool;
extern "c" fn snip_core_stitch_can_leave(source: types.ExitSource) bool;
extern "c" fn snip_core_stitch_cancel() void;
extern "c" fn snip_core_stitch_detach() void;
extern "c" fn snip_core_stitch_source(width: i32, height: i32, view: *types.Rect, size: *types.Size) ?[*]const u32;

// ---- 常量（与 snip_core.h 的按钮编号一致）-----------------------------------

const command_copy: i32 = 1;
const command_save: i32 = 2;
const command_pin: i32 = 3;
const command_ocr: i32 = 4;
const command_text: i32 = 5;
const command_edit: i32 = 6;
const command_cancel: i32 = 7;
const command_auto: i32 = 8;

// snip_core_stitch_finish 的输出模式：0 复制、1 保存、2 贴图、3 识别文字、4 复制文字、5 编辑器。
const output_copy: i32 = 0;
const output_save: i32 = 1;
const output_edit: i32 = 5;

// 工具栏与预览条的窗口角色：role=long 走 FloatAbility 主窗口（带 WINDOW_TOPMOST）。
const window_role = "long";
// 工具栏按逻辑尺寸排版，缩放因子的上限基准与 Windows、macOS 相同。
const bar_design_width: f32 = 462.0;
// 预览条的宽度（逻辑像素）与它要求的最小窗口与采集区域尺寸（物理像素）。
const preview_width: i32 = 132;
const preview_min_width: i32 = 48;
const preview_min_height: i32 = 48;

// 帧驱动的周期：工具栏随拼接行数、页内位置与状态位变化重画。
const tick_interval_ms: u64 = 60;

const initial_bar = LongBar{
    .scale = 1.0,
    .width = 0,
    .height = 0,
    .hover = 0,
    .down = 0,
    .automatic = 0,
    .rows = 0,
    .position = 0,
    .lost = false,
    .full = false,
    .paint_revision = 0,
    .partial = false,
};

// ---- 界面状态 --------------------------------------------------------------

const Ui = struct {
    active: bool = false,
    // 导出、另存为与退出确认进行中：工具栏不响应按钮。
    busy: bool = false,
    // 另存为对话框已经打开，等 image.zig 的保存回调结算。
    saving: bool = false,
    // 连续滚动没有新增内容后自动滚动停下（核心的状态区显示「手动滚动」）。
    auto_stopped: bool = false,
    // 滚动注入不可用（授权被拒或没有权限）。
    injection_denied: bool = false,
    bar: LongBar = initial_bar,
    // 最近一次重画时的状态，用来判定帧驱动要不要再出帧。
    seen: LongBar = initial_bar,
    scale: f32 = 1.0,
    display_id: u64 = 0,
    display_index: i32 = 0,
    display_width: i32 = 0,
    display_height: i32 = 0,
    // 采集区域，屏幕局部物理像素。
    region: types.Rect = .{},
    toolbar_rect: types.Rect = .{},
    toolbar_window: u32 = 0,
    dragging: bool = false,
    drag_origin_x: i32 = 0,
    drag_origin_y: i32 = 0,
    drag_window_x: i32 = 0,
    drag_window_y: i32 = 0,
    // 空矩形表示这次没有预览条。
    preview_rect: types.Rect = .{},
    preview_window: u32 = 0,
    gen: u32 = 0,
    ticker: ?std.Thread = null,
    warned_refresh: bool = false,
    warned_toolbar_size: bool = false,
};

var ui: Ui = .{};
var ui_generation: std.atomic.Value(u32) = .init(0);

comptime {
    if (@sizeOf(LongBar) != 36) @compileError("LongBar 必须是 36 字节");
}

// ---- 宿主 op ---------------------------------------------------------------

const CreateTarget = enum(u8) { toolbar = 1, preview = 2 };

fn tagOf(target: CreateTarget, generation: u32) ?*anyopaque {
    return @ptrFromInt((@as(usize, generation) << 8) | @intFromEnum(target));
}

const CreateTag = struct { target: CreateTarget, generation: u32 };

fn decodeTag(ctx: ?*anyopaque) ?CreateTag {
    const raw = @intFromPtr(ctx orelse return null);
    const target: CreateTarget = switch (raw & 0xFF) {
        @intFromEnum(CreateTarget.toolbar) => .toolbar,
        @intFromEnum(CreateTarget.preview) => .preview,
        else => return null,
    };
    return .{ .target = target, .generation = @intCast(raw >> 8) };
}

fn notify(level: []const u8, message: []const u8) void {
    if (!state.sendNotify(level, message)) std.log.warn("发出 notify 失败：{s}", .{message});
}

fn destroyWindow(window_id: u32) void {
    if (window_id == 0) return;
    if (!state.sendDestroyWindow(window_id, null, null)) std.log.warn("调用宿主 op destroyWindow 失败 windowId={d}", .{window_id});
}

fn createWindow(target: CreateTarget, rect: types.Rect) bool {
    if (!state.sendCreateWindow(window_role, ui.display_id, rect, false, true, true, onWindowCreated, tagOf(target, ui.gen))) {
        std.log.err("调用宿主 op createWindow 失败（target={d}）", .{@intFromEnum(target)});
        return false;
    }
    return true;
}

fn onWindowCreated(ok: bool, json: []const u8, ctx: ?*anyopaque) void {
    const tag = decodeTag(ctx) orelse {
        std.log.err("长截图建窗的请求上下文无效", .{});
        return;
    };
    if (!ui.active or tag.generation != ui.gen) {
        if (ok) {
            if (state.replyWindowId(json)) |window_id| {
                std.log.warn("长截图旧建窗答复晚到，销毁窗口 {d}", .{window_id});
                destroyWindow(window_id);
            }
        }
        return;
    }
    const target = tag.target;
    if (!ok) {
        std.log.err("创建长截图窗口失败（{s}）：{s}", .{ @tagName(target), json });
        if (target == .toolbar) {
            abortSession(tr(snip_core_translate("Could not create the scrolling capture bar window")));
        } else {
            // 预览条可缺省：没有它仍然能滚动、复制与保存。
            std.log.warn("长截图预览条没有建出来，只保留工具栏", .{});
        }
        return;
    }
    const window_id = state.replyWindowId(json) orelse {
        if (target == .toolbar) abortSession(tr(snip_core_translate("Scrolling capture bar window ID is invalid")));
        return;
    };
    switch (target) {
        .toolbar => {
            ui.toolbar_window = window_id;
            std.log.info("长截图工具栏窗口已创建 windowId={d} rect=[{d},{d},{d},{d}]", .{
                window_id, ui.toolbar_rect.left, ui.toolbar_rect.top, ui.toolbar_rect.right, ui.toolbar_rect.bottom,
            });
            if (!guide.show(ui.display_id, window_id, ui.region, .scrolling, ui.scale)) std.log.warn("长截图区域边框子窗没有建出来", .{});
        },
        .preview => {
            ui.preview_window = window_id;
            if (!state.sendWindowTouchable(window_id, false, null, null)) std.log.warn("长截图预览条设置点击穿透失败", .{});
            std.log.info("长截图预览条窗口已创建 windowId={d} rect=[{d},{d},{d},{d}]", .{
                window_id, ui.preview_rect.left, ui.preview_rect.top, ui.preview_rect.right, ui.preview_rect.bottom,
            });
        },
    }
    refresh();
}

// ---- 帧驱动 ----------------------------------------------------------------

// 让 compositor 重画 kind=long 的全部 surface；compositor.init 在 platform.start 里挂上这个入口。
fn refresh() void {
    if (!ui.active) return;
    const callback = state.long_refresh orelse {
        if (!ui.warned_refresh) {
            ui.warned_refresh = true;
            std.log.err("compositor 还没有登记 long_refresh，长截图工具栏无法送显", .{});
        }
        return;
    };
    callback();
}

const TickEvent = struct { gen: u32 };

fn postTick(gen: u32) void {
    const allocator = std.heap.c_allocator;
    const event = allocator.create(TickEvent) catch return;
    event.* = .{ .gen = gen };
    if (!ui_thread.post(handleTick, event)) allocator.destroy(event);
}

fn tickerThread(gen: u32) void {
    while (ui_generation.load(.acquire) == gen) {
        state.sleepMs(tick_interval_ms);
        if (ui_generation.load(.acquire) != gen) break;
        postTick(gen);
    }
}

fn onTick() void {
    if (!ui.active or ui.busy) return;
    if (!syncBar()) {
        std.log.info("核心已经没有长截图拼接会话，结束界面", .{});
        endSession(false);
        return;
    }
    // 只在看得见的状态变化时再出帧。
    if (samePaint(ui.bar, ui.seen)) return;
    ui.seen = ui.bar;
    refresh();
}

fn handleTick(data: ?*anyopaque) callconv(.c) void {
    const event: *TickEvent = @ptrCast(@alignCast(data orelse return));
    const allocator = std.heap.c_allocator;
    defer allocator.destroy(event);
    if (!ui.active or event.gen != ui.gen) return;
    onTick();
}

fn startTicker() bool {
    const gen = ui_generation.load(.acquire) +% 1;
    ui_generation.store(gen, .release);
    ui.gen = gen;
    const thread = std.Thread.spawn(.{}, tickerThread, .{gen}) catch {
        std.log.err("长截图界面的帧驱动线程创建失败", .{});
        return false;
    };
    ui.ticker = thread;
    return true;
}

fn stopTicker() void {
    const gen = ui_generation.load(.acquire) +% 1;
    ui_generation.store(gen, .release);
    if (ui.ticker) |thread| {
        thread.join();
        ui.ticker = null;
    }
}

// ---- 几何 ------------------------------------------------------------------

fn rounded(value: f32) i32 {
    return @intFromFloat(@round(value));
}

// 工具栏优先放在采集区域下方，放不下改放上方；上下都放不下时挪到采集区域左右两侧，
// 最后夹到屏幕内。预览条放在采集区域右侧，右侧放不下放左侧。
fn placeWindows() void {
    const w = ui.bar.width;
    const h = ui.bar.height;
    const gap: i32 = @max(4, rounded(8.0 * ui.scale));
    var x = std.math.clamp(ui.region.right - w, 0, @max(0, ui.display_width - w));
    var y = ui.region.bottom + gap;
    if (y + h > ui.display_height) y = ui.region.top - gap - h;
    if (y < 0) {
        y = std.math.clamp(ui.region.bottom - h - gap, 0, @max(0, ui.display_height - h));
        if (ui.region.right + gap + w <= ui.display_width) {
            x = ui.region.right + gap;
        } else if (ui.region.left - gap - w >= 0) {
            x = ui.region.left - gap - w;
        }
    }
    x = std.math.clamp(x, 0, @max(0, ui.display_width - w));
    y = std.math.clamp(y, 0, @max(0, ui.display_height - h));
    ui.toolbar_rect = .{ .left = x, .top = y, .right = x + w, .bottom = y + h };

    const room = @max(ui.display_width - ui.region.right, ui.region.left) - 2 * gap;
    const wanted = rounded(@as(f32, @floatFromInt(preview_width)) * ui.scale);
    const thumb = @min(wanted, @max(0, room));
    if (thumb < preview_min_width or ui.region.height() < preview_min_height) return;
    const tx = if (ui.region.right + gap + thumb <= ui.display_width) ui.region.right + gap else ui.region.left - gap - thumb;
    if (tx < 0) return;
    const strip = types.Rect{ .left = tx, .top = ui.region.top, .right = tx + thumb, .bottom = ui.region.bottom };
    if (!strip.intersect(ui.toolbar_rect).is_empty()) return;
    ui.preview_rect = strip;
}

// ---- 工具栏状态 ------------------------------------------------------------

// 核心的 stitcher 是否还在：snip_core_stitch_source 没有可拼接内容时返回空。
fn coreStitcherAlive() bool {
    var view: types.Rect = .{};
    var size: types.Size = .{};
    return snip_core_stitch_source(64, 64, &view, &size) != null;
}

// 状态区的自动滚动状态：0 不可用、1 已停下、2 正在自动滚动、3 没有新增内容。
fn autoState() i32 {
    if (ui.injection_denied) return 0;
    if (!longshot.sessionLive()) return 0;
    if (longshot.autoScroll()) return 2;
    return if (ui.auto_stopped) 3 else 1;
}

// 从核心取最新的行数、位置与状态位，并算出状态区该显示哪一种自动滚动状态。
fn syncBar() bool {
    if (!coreStitcherAlive()) return false;
    _ = snip_core_stitch_bar(&ui.bar, -1, -1, null);
    // 达到尺寸上限后不再自动滚动；瞬态失配交给滚动无新增内容的计数处理。
    if (ui.bar.full and longshot.autoScroll()) {
        longshot.setAutoScroll(false);
        ui.auto_stopped = false;
        std.log.info("长截图停止自动滚动：lost={} full={}", .{ ui.bar.lost, ui.bar.full });
    }
    ui.bar.automatic = autoState();
    return true;
}

// 引擎在注入前读取：达到上限或已经注入过且失配时停止；上一帧仍是混合边缘时跳过本次。
pub fn autoStepBlocked(injected: bool) bool {
    _ = injected;
    return ui.bar.full;
}

pub fn autoStepSkipped() bool {
    return ui.bar.partial;
}

fn samePaint(a: LongBar, b: LongBar) bool {
    return a.rows == b.rows and a.position == b.position and a.paint_revision == b.paint_revision and
        a.lost == b.lost and a.full == b.full and a.partial == b.partial and a.automatic == b.automatic;
}

// ---- 绘制（compositor 的 kind=long paint 回调）------------------------------

fn paintHandler(_: []const u8, window: u32, width: i32, height: i32, pixels: [*]u32) bool {
    if (!ui.active or window == 0) return false;
    if (window == ui.toolbar_window) return paintToolbar(width, height, pixels);
    if (window == ui.preview_window) return snip_core_stitch_preview(pixels, width, height);
    return false;
}

fn paintToolbar(width: i32, height: i32, pixels: [*]u32) bool {
    if (!syncBar()) return false;
    ui.seen = ui.bar;
    if (width < ui.bar.width or height < ui.bar.height) {
        if (!ui.warned_toolbar_size) {
            ui.warned_toolbar_size = true;
            std.log.warn("长截图工具栏的 surface {d}x{d} 小于布局 {d}x{d}，画面会被裁剪", .{ width, height, ui.bar.width, ui.bar.height });
        }
        return false;
    }
    const total: usize = @as(usize, @intCast(width)) * @as(usize, @intCast(height));
    @memset(pixels[0..total], 0xFF000000);
    _ = snip_core_stitch_bar_no_border(&ui.bar, -1, -1, pixels);
    if (height > ui.bar.height) {
        const bg = pixels[0];
        const row_width: usize = @intCast(width);
        var row: usize = @intCast(ui.bar.height);
        while (row < @as(usize, @intCast(height))) : (row += 1) {
            @memset(pixels[row * row_width ..][0..row_width], bg);
        }
    }
    return true;
}

// ---- 输入（compositor 按 kind=long 分派）-----------------------------------

// 指针：工具栏上按钮的悬停与点击；预览条只收事件不做动作。
fn pointerHandler(_: []const u8, window: u32, phase: types.PointerKind, x: i32, y: i32, button: types.Button, _: f32, _: u32) bool {
    if (!ui.active or window == 0 or window != ui.toolbar_window) return false;
    switch (phase) {
        .move => {
            if (ui.busy or !syncBar()) return false;
            if (ui.dragging) {
                const screen_x = ui.toolbar_rect.left + x;
                const screen_y = ui.toolbar_rect.top + y;
                const dx = screen_x - ui.drag_origin_x;
                const dy = screen_y - ui.drag_origin_y;
                const max_x = @max(0, ui.display_width - ui.bar.width);
                const max_y = @max(0, ui.display_height - ui.bar.height);
                const left = std.math.clamp(ui.drag_window_x + dx, 0, max_x);
                const top = std.math.clamp(ui.drag_window_y + dy, 0, max_y);
                const rect = types.Rect{ .left = left, .top = top, .right = left + ui.bar.width, .bottom = top + ui.bar.height };
                if (!rect.equals(ui.toolbar_rect)) {
                    ui.toolbar_rect = rect;
                    _ = state.sendWindowRect(ui.toolbar_window, rect, null, null);
                }
                return true;
            }
            const hit = snip_core_stitch_bar(&ui.bar, x, y, null);
            if (hit == ui.bar.hover) return false;
            ui.bar.hover = hit;
            refresh();
        },
        .down, .double_click => {
            if (ui.busy or button != .left or !syncBar()) return false;
            ui.bar.down = snip_core_stitch_bar(&ui.bar, x, y, null);
            ui.bar.hover = ui.bar.down;
            if (ui.bar.down == 0) {
                ui.dragging = true;
                ui.drag_origin_x = ui.toolbar_rect.left + x;
                ui.drag_origin_y = ui.toolbar_rect.top + y;
                ui.drag_window_x = ui.toolbar_rect.left;
                ui.drag_window_y = ui.toolbar_rect.top;
            }
            refresh();
        },
        .up => {
            if (ui.busy or !syncBar()) return false;
            if (ui.dragging) {
                ui.dragging = false;
                return true;
            }
            const hit = snip_core_stitch_bar(&ui.bar, x, y, null);
            const pressed = ui.bar.down;
            ui.bar.down = 0;
            ui.bar.hover = hit;
            refresh();
            // 触摸取消不带按键，不算点击。
            if (button == .none or hit == 0 or pressed != hit) return false;
            runCommand(hit);
        },
        .wheel => {},
    }
    return false;
}

// 键盘：Esc 退出（走退出确认），Enter 复制；带修饰键的组合键不截留。
fn keyHandler(_: []const u8, window: u32, event: *const types.KeyEvent) bool {
    if (!ui.active or ui.busy) return false;
    const own_window = window == ui.toolbar_window or (window != 0 and window == ui.preview_window);
    if (!own_window) return false;
    if (!event.is_down) return false;
    if (event.modifiers == types.MOD_CTRL and event.key == .s) {
        runCommand(command_save);
        return true;
    }
    if (event.modifiers != 0) return false;
    switch (event.key) {
        .escape => leaveSession(.esc),
        .enter => runCommand(command_copy),
        else => return false,
    }
    return true;
}

// surface 尺寸变化：布局尺寸与交换链尺寸不一致时写一行 hilog，画面按新的尺寸重画。
fn onResizeDispatch(_: []const u8, window: u32, _: []const u8, width: i32, height: i32) void {
    if (!ui.active or width <= 0 or height <= 0) return;
    if (window == ui.toolbar_window) {
        std.log.info("长截图工具栏的 surface 改为 {d}x{d}（布局 {d}x{d}）", .{ width, height, ui.bar.width, ui.bar.height });
    } else if (window == ui.preview_window) {
        std.log.info("长截图预览条的 surface 改为 {d}x{d}", .{ width, height });
    }
}

// 窗口被销毁：工具栏没了就收会话，预览条没了只是不再显示拼接进度。
fn onClosed(_: []const u8, window: u32) void {
    if (!ui.active) return;
    if (window == ui.toolbar_window) {
        ui.toolbar_window = 0;
        std.log.warn("长截图工具栏窗口被销毁，结束会话", .{});
        endSession(true);
        return;
    }
    if (window == ui.preview_window) {
        ui.preview_window = 0;
        std.log.info("长截图预览条窗口已销毁", .{});
    }
}

// ---- 命令 ------------------------------------------------------------------

fn runCommand(id: i32) void {
    if (!ui.active or ui.busy) return;
    switch (id) {
        command_auto => toggleAuto(),
        command_cancel => leaveSession(.close),
        command_copy, command_save, command_pin, command_ocr, command_text, command_edit => exportOutput(id - 1),
        else => std.log.warn("长截图工具栏的按钮编号 {d} 不认识", .{id}),
    }
}

// 状态区切换自动滚动：注入不可用或采集已经不在时状态区不响应。
fn toggleAuto() void {
    if (ui.injection_denied or !longshot.sessionLive()) return;
    const want = !longshot.autoScroll();
    longshot.setAutoScroll(want);
    ui.auto_stopped = false;
    std.log.info("长截图自动滚动{s}", .{if (want) "开启" else "暂停"});
    refresh();
}

fn outputName(output_mode: i32) []const u8 {
    return switch (output_mode) {
        output_copy => "复制",
        output_save => "另存为",
        2 => "贴图",
        3 => "识别文字",
        4 => "复制文字",
        output_edit => "编辑器",
        else => "未知",
    };
}

// 导出：把拼接结果交给核心的 snip_core_stitch_finish；另存为要等宿主侧的保存对话框，
// 第一次调用一定返回 false，结果由 onSaveDone 结算。
fn exportOutput(output_mode: i32) void {
    if (!ui.active or ui.busy) return;
    if (!longshot.sessionActive() or !syncBar()) {
        std.log.err("长截图导出失败：采集会话或核心的拼接会话已经不在", .{});
        return;
    }
    if (ui.bar.partial) {
        // 边缘还在重绘：核心要等下一张完整画面，现在导出会写进半张图。
        std.log.info("长截图页面还在重绘，暂不导出", .{});
        refresh();
        return;
    }
    ui.busy = true;
    if (longshot.autoScroll()) longshot.setAutoScroll(false);
    var frame = ui.region;
    if (output_mode == output_edit) {
        // 长图编辑器按编辑框摆放，编辑框由核心按拼接结果的尺寸算出来。
        var view: types.Rect = .{};
        var size: types.Size = .{};
        if (snip_core_stitch_source(ui.display_width, ui.display_height, &view, &size) == null) {
            std.log.err("长截图进入编辑器失败：核心没有可编辑的拼接结果", .{});
            ui.busy = false;
            refresh();
            return;
        }
        frame = view;
    }
    if (output_mode == output_save) image.setSaveDoneHandler(onSaveDone, null);
    const ok = snip_core_stitch_finish(output_mode, ui.display_index, frame);
    if (ok) {
        image.setSaveDoneHandler(null, null);
        std.log.info("长截图已导出（{s}）", .{outputName(output_mode)});
        endSession(false);
        return;
    }
    if (output_mode == output_save and image.saveDialogPending()) {
        // 另存为对话框已经打开：结果经 onSaveDone 回来，期间工具栏不响应按钮。
        ui.saving = true;
        std.log.info("长截图另存为对话框已打开", .{});
        return;
    }
    image.setSaveDoneHandler(null, null);
    ui.busy = false;
    std.log.err("长截图导出失败（{s}）", .{outputName(output_mode)});
    refresh();
}

// 另存为结束：写出文件后让核心结束导出并释放 stitcher；取消时保留拼接结果继续采集。
fn onSaveDone(ok: bool, _: ?*anyopaque) void {
    image.setSaveDoneHandler(null, null);
    if (!ui.active) return;
    ui.saving = false;
    if (!ok) {
        ui.busy = false;
        std.log.info("长截图另存为没有完成，保留当前拼接结果", .{});
        refresh();
        return;
    }
    // 文件已经写出：停掉采集，允许核心导出最后一张完整图像。
    longshot.stop(false);
    snip_core_stitch_detach();
    if (snip_core_stitch_finish(output_save, ui.display_index, ui.region)) {
        std.log.info("长截图已另存为", .{});
        endSession(false);
        return;
    }
    std.log.err("长截图另存为已经写出文件，但核心没有结束导出，按取消收尾", .{});
    endSession(true);
}

// ---- 退出与收尾 ------------------------------------------------------------

// 退出：需要确认时由 dialogs.zig 弹窗，结果在 onConfirmDone 结算。
fn leaveSession(source: types.ExitSource) void {
    if (!ui.active or ui.busy) return;
    ui.busy = true;
    dialogs.setConfirmDoneHandler(onConfirmDone, null);
    if (snip_core_stitch_can_leave(source)) {
        dialogs.setConfirmDoneHandler(null, null);
        std.log.info("长截图退出：核心允许直接离开", .{});
        endSession(true);
        return;
    }
    std.log.info("长截图退出：等确认窗口的答复", .{});
    refresh();
}

fn onConfirmDone(confirmed: bool, source: types.ExitSource, _: ?*anyopaque) void {
    if (!ui.active) return;
    if (!confirmed) {
        dialogs.setConfirmDoneHandler(null, null);
        ui.busy = false;
        std.log.info("长截图退出被取消，继续采集", .{});
        refresh();
        return;
    }
    // 确认后重放：再调一次 can_leave 消费 dialogs.zig 记下的确认结果。
    const leave = snip_core_stitch_can_leave(source);
    dialogs.setConfirmDoneHandler(null, null);
    if (!leave) {
        std.log.warn("长截图确认退出后核心仍不允许离开，保持会话", .{});
        ui.busy = false;
        refresh();
        return;
    }
    std.log.info("长截图退出已确认", .{});
    endSession(true);
}

fn abortSession(message: []const u8) void {
    std.log.err("长截图界面终止：{s}", .{message});
    notify("error", message);
    endSession(true);
}

// 结束界面：销毁窗口、停采集与帧驱动，按需取消核心的 stitcher。
fn endSession(cancel_core: bool) void {
    if (!ui.active) return;
    ui.active = false;
    ui.busy = false;
    ui.saving = false;
    stopTicker();
    guide.hide();
    const toolbar = ui.toolbar_window;
    const preview = ui.preview_window;
    ui.toolbar_window = 0;
    ui.preview_window = 0;
    destroyWindow(toolbar);
    destroyWindow(preview);
    dialogs.setConfirmDoneHandler(null, null);
    image.setSaveDoneHandler(null, null);
    longshot.stop(false);
    if (cancel_core) snip_core_stitch_cancel();
    const rows = ui.bar.rows;
    ui = .{};
    std.log.info("长截图界面已结束：拼接 {d} 行，核心 stitcher {s}", .{ rows, if (cancel_core) "已取消" else "已交接" });
}

// ---- 采集会话的通知 --------------------------------------------------------

// 第一帧进入核心 stitcher：量出工具栏尺寸、摆好位置并建出窗口。
fn onStitchStarted(_: ?*anyopaque, width: i32, height: i32) void {
    if (!ui.active) return;
    std.log.info("长截图开始拼接 {d}x{d}，准备工具栏", .{ width, height });
    if (!syncBar()) {
        abortSession(tr(snip_core_translate("Could not lay out the scrolling capture bar")));
        return;
    }
    if (ui.bar.width <= 0 or ui.bar.height <= 0) {
        std.log.err("核心给出的工具栏尺寸非法 {d}x{d}", .{ ui.bar.width, ui.bar.height });
        abortSession(tr(snip_core_translate("Could not lay out the scrolling capture bar")));
        return;
    }
    placeWindows();
    ui.seen = ui.bar;
    if (!startTicker()) {
        abortSession(tr(snip_core_translate("Could not redraw the scrolling capture interface")));
        return;
    }
    if (!createWindow(.toolbar, ui.toolbar_rect)) {
        abortSession(tr(snip_core_translate("Could not create the scrolling capture bar window")));
        return;
    }
    if (!ui.preview_rect.is_empty()) {
        if (!createWindow(.preview, ui.preview_rect)) std.log.warn("长截图预览条的建窗请求没有发出去", .{});
    }
}

// 采集被系统结束或出错：核心的 stitcher 保留已拼接的内容，等待导出或取消。
fn onCaptureLost(_: ?*anyopaque) void {
    if (!ui.active) return;
    std.log.warn("长截图采集被系统结束，保留已拼接的内容等待导出或取消", .{});
    refresh();
}

// 核心的 stitcher 已经不在：不再取消核心，直接收尾。
fn onStitchEnded(_: ?*anyopaque) void {
    if (!ui.active) return;
    std.log.info("核心已经结束长截图拼接，收尾", .{});
    endSession(false);
}

// 连续滚动没有新增内容：状态区改显示「手动滚动」。
fn onAutoStopped(_: ?*anyopaque) void {
    if (!ui.active) return;
    ui.auto_stopped = true;
    refresh();
}

// 滚动注入不可用：状态区不再提供自动滚动。
fn onInjectionDenied(_: ?*anyopaque) void {
    if (!ui.active) return;
    ui.injection_denied = true;
    std.log.warn("长截图滚动注入不可用，状态区不再提供自动滚动", .{});
    notify("error", tr(snip_core_translate("Automatic scrolling needs input injection authorization in Settings > Permissions")));
    refresh();
}

// ---- 入口与登记 ------------------------------------------------------------

// 按窗口种类登记的处理器：platform.zig 在 start 时登记到 state.zig 的表里。
pub fn windowHandlers() state.WindowHandlers {
    return .{ .kind = window_role, .pointer = pointerHandler, .key = keyHandler, .paint = paintHandler, .closed = onClosed, .resized = onResizeDispatch };
}

// 核心停止或重新启动时清掉界面状态：窗口与 surface 由 ArkTS 与 compositor 各自收回去。
pub fn reset() void {
    stopTicker();
    guide.hide();
    dialogs.setConfirmDoneHandler(null, null);
    image.setSaveDoneHandler(null, null);
    ui = .{};
}

// snip_platform_t.long_capture_start 钩子由 longshot.start 转到这里：
// 先按显示序号取 OH 物理屏 id 与屏幕尺寸，再启动采集并等第一帧量出工具栏。
pub fn start(display_index: i32, region: types.Rect) bool {
    if (ui.active) {
        std.log.err("已有长截图界面会话在进行", .{});
        return false;
    }
    const info = state.displayInfo(display_index) orelse {
        std.log.err("long_capture_start: display_index {d} 未登记，无法确定 OH 物理屏 id", .{display_index});
        return false;
    };
    if (info.width <= 0 or info.height <= 0) {
        std.log.err("long_capture_start: 显示 {d} 的屏幕尺寸未登记", .{display_index});
        return false;
    }
    if (region.width() < 16 or region.height() < 16) {
        std.log.err("long_capture_start: 采集区域太小 {d}x{d}", .{ region.width(), region.height() });
        return false;
    }
    const scale = @min(@max(info.scale, 1.0), @as(f32, @floatFromInt(info.width)) / bar_design_width);
    ui = .{
        .active = true,
        .bar = initial_bar,
        .seen = initial_bar,
        .scale = scale,
        .display_id = info.id,
        .display_index = display_index,
        .display_width = info.width,
        .display_height = info.height,
        .region = region,
    };
    ui.bar.scale = scale;
    const listener = longshot.Listener{
        .ctx = null,
        .onStitchStarted = onStitchStarted,
        .onStitchEnded = onStitchEnded,
        .onCaptureLost = onCaptureLost,
        .onAutoStopped = onAutoStopped,
        .onInjectionDenied = onInjectionDenied,
    };
    if (!longshot.begin(info.id, region, false, listener)) {
        ui = .{};
        return false;
    }
    std.log.info("长截图界面已建立 displayId={d} region=[{d},{d},{d},{d}] 缩放 {d:.2}", .{
        info.id, region.left, region.top, region.right, region.bottom, scale,
    });
    return true;
}

// 关闭进程时释放界面：platform.stop 的 longshot.shutdown 转到这里。
pub fn shutdown() void {
    if (ui.active) {
        endSession(true);
        return;
    }
    reset();
}
