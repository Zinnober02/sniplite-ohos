//
// settings_ui.zig
//
// 设置窗：窗口呈现、输入分发、路径字段与画布动作。
//

const std = @import("std");
const types = @import("sniplite_types");
const state = @import("state.zig");
const surface = @import("surface.zig");
const ui_thread = @import("ui_thread.zig");
const clipboard = @import("clipboard.zig");
const ime = @import("ime.zig");
// 选目录走 image.zig（它负责 pickFolder op、权限激活与 snip_core_set_output_dir）。
const image = @import("image.zig");
// 配置目录与配置文件的位置（动作 2、3 显示给用户）。
const config = @import("config.zig");
const input_inject = @import("input_inject.zig");

const allocator = std.heap.c_allocator;

// 设置窗的逻辑尺寸（96 DPI 的 DIP），与 macOS、Windows 的窗口一致。
const logical_width: f32 = 714.0;
const logical_height: f32 = 575.0;

// 版式按宽度折算字号，最窄按这个 DIP 数算，再窄就只缩小画布。
const min_layout_dip: f32 = 672.0;

// 画布动作编号，与 ui/views/preferences.zig 的 HostAction 一致。
const act_open_github: u32 = 1;
const act_open_config_dir: u32 = 2;
const act_open_ini_file: u32 = 3;
const act_check_update: u32 = 8;
const act_choose_save_dir: u32 = 9;
const act_choose_rec_dir: u32 = 10;
const act_choose_config_dir: u32 = 11;
const act_install_update: u32 = 12;
const act_manual_update: u32 = 13;
const act_install_ocr: u32 = 14;
const act_remove_ocr: u32 = 15;
const act_apply_field: u32 = 16;
const act_reset_field: u32 = 17;
const act_permission_screen: u32 = 18;
const act_permission_pasteboard: u32 = 19;
const act_permission_injection: u32 = 20;
const act_permission_recording: u32 = 21;

// 字段编号：核心 snip_core_prefs_field 给出的是画布动作编号。
const field_save_dir: u32 = 9;
const field_rec_dir: u32 = 10;
const field_apps: u32 = 16;

// 核心导出。
extern "c" fn snip_core_prefs_render(out_bgra: ?[*]u32, width: i32, height: i32, scale: f32, now_ms: f64, pulse: ?*types.Rect) bool;
extern "c" fn snip_core_prefs_hover(x: i32, y: i32) bool;
extern "c" fn snip_core_prefs_recording_key() bool;
extern "c" fn snip_core_prefs_set_click_support(supported: bool) void;
extern "c" fn snip_core_prefs_mouse(kind: types.PointerKind, x: i32, y: i32, wheel_y: f32, now_ms: f64) u32;
extern "c" fn snip_core_prefs_key(key: u32, modifiers: u32) bool;
extern "c" fn snip_core_prefs_blur() void;
extern "c" fn snip_core_prefs_cursor(x: i32, y: i32) types.Cursor;
extern "c" fn snip_core_prefs_field() u32;
extern "c" fn snip_core_prefs_field_text() [*:0]const u8;
extern "c" fn snip_core_prefs_field_rect() types.Rect;
extern "c" fn snip_core_prefs_set_permission_status(kind: u32, known: bool, granted: bool) void;
extern "c" fn snip_core_set_output_dir(recording: bool, path: [*:0]const u8) bool;
extern "c" fn snip_core_set_block_apps(text: [*:0]const u8) bool;
extern "c" fn snip_core_output_dir(recording: bool) [*:0]const u8;
extern "c" fn snip_core_is_dark_theme() bool;
extern "c" fn snip_core_translate(english: [*:0]const u8) [*:0]const u8;


// 路径是否存在（access 的 F_OK）。
extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;
const f_ok: c_int = 0;

// ---- 窗口与画布状态 --------------------------------------------------------

const Request = enum(u8) { create = 1, visible = 2 };

var window_id: u32 = 0;
var pending_create: bool = false;
var visible: bool = false;
var frame: types.Rect = .{};
var display_id: u64 = 0;
var attached: ?surface.Surface = null;
var pending_surface: ?surface.Surface = null;
var pending_surface_window: u32 = 0;
var surface_size: types.Size = .{};
var canvas: []u32 = &.{};
var layout_scale: f32 = 1.0;
// 屏幕密度在开窗时取一次，逐帧重画不再重复查询。
var density: f32 = 1.0;
var animating: bool = false;
// 正在把帧交给呈现方：present 内部会回调帧驱动（compositor 的 pokeTicks），
// 重入的 tick 直接返回，避免 render → present → tick → render 递归。
var presenting: bool = false;
var field_focused: bool = false;
var draft: [1024]u8 = undefined;
var draft_len: usize = 0;
var draft_field: u32 = 0;
var draft_cursor: usize = 0;
var draft_anchor: usize = 0;
var scroll_x: f32 = 0.0;
var field_dragging: bool = false;
var text_hook_warned: bool = false;

// 其他模块改了核心设置（例如快捷键注册失败标记）后要求重画画布。
pub fn refresh() void {
    if (visible) _ = render(false, null);
}

// 配置目录切换完成后刷新画布：画布上的目录文字取自核心的配置路径。
fn configDirChanged() void {
    const dir = config.activeDir();
    std.log.info("设置窗：配置目录已切换为 {s}", .{dir});
    _ = render(false, null);
    var message_buf: [640]u8 = undefined;
    if (std.fmt.bufPrint(&message_buf, "{s}: {s}", .{ t(snip_core_translate("Configuration folder changed")), dir })) |message| {
        notify("info", message);
    } else |_| {}
}

// 核心关闭或重新启动时清空全部状态，释放画布与原生窗口。
pub fn reset() void {
    image.on_config_dir_picked = configDirChanged;
    if (attached) |*s| s.detach();
    attached = null;
    if (pending_surface) |*s| s.detach();
    pending_surface = null;
    pending_surface_window = 0;
    if (canvas.len != 0) allocator.free(canvas);
    canvas = &.{};
    window_id = 0;
    pending_create = false;
    visible = false;
    frame = .{};
    display_id = 0;
    surface_size = .{};
    layout_scale = 1.0;
    density = 1.0;
    animating = false;
    presenting = false;
    field_focused = false;
    draft_len = 0;
    draft_field = 0;
    draft_cursor = 0;
    draft_anchor = 0;
    scroll_x = 0.0;
    field_dragging = false;
    text_hook_warned = false;
    ime.selection_handler = handleImeSelection;
}

// ---- 屏幕参数 --------------------------------------------------------------


// ---- host op --------------------------------------------------------------

fn tagOf(request: Request) ?*anyopaque {
    return @ptrFromInt(@intFromEnum(request));
}

fn requestOf(ctx: ?*anyopaque) ?Request {
    const raw = @intFromPtr(ctx orelse return null);
    if (raw == 0 or raw > @intFromEnum(Request.visible)) return null;
    return @enumFromInt(@as(u8, @intCast(raw)));
}

fn sendCreate() bool {
    if (!state.sendCreateWindow("settings", display_id, frame, false, false, true, hostReply, tagOf(.create))) {
        std.log.err("发出设置窗的 createWindow 失败", .{});
        return false;
    }
    pending_create = true;
    return true;
}

fn sendVisible(shown: bool) bool {
    if (window_id == 0) return false;
    if (!state.sendWindowVisible(window_id, shown, hostReply, tagOf(.visible))) {
        std.log.err("发出设置窗的 setWindowVisible 失败", .{});
        return false;
    }
    return true;
}


// 设置窗字段改走原生输入法客户端，字段位置即输入法光标矩形。
fn showFieldIme() void {
    if (window_id == 0) {
        std.log.warn("设置窗：窗口编号还没有就绪，跳过输入法绑定", .{});
        return;
    }
    const rect = screenFieldRect();
    if (rect.is_empty()) return;
    ime.show(window_id, display_id, rect);
    syncImeContext();
}

fn hideFieldIme() void {
    if (window_id == 0) return;
    ime.hide(window_id);
}

// 把字段文字与选区交给输入法，候选窗与组字状态跟得上编辑结果。
fn syncImeContext() void {
    ime.setContext(draft[0..draft_len], draft_cursor, draft_anchor);
}

// 通知走 notify 通知类 op（ArkTS 侧不需要答复）。
fn notify(level: []const u8, message: []const u8) void {
    if (!state.sendNotify(level, message)) std.log.err("发出 notify 失败：{s}", .{message});
}

fn notifyFailure(message: []const u8) void {
    notify("error", message);
}


// openLink：让 ArkTS 用浏览器打开链接（动作 1「项目主页」与动作 13「手动检查更新」）。
fn sendOpenLink(url: []const u8) void {
    var quoted: [256]u8 = undefined;
    const quoted_url = state.jsonQuote(&quoted, url) orelse {
        std.log.err("链接超出 {d} 字节缓冲：{s}", .{ quoted.len, url });
        return;
    };
    var buffer: [384]u8 = undefined;
    const json = std.fmt.bufPrint(&buffer, "{{\"url\":{s}}}", .{quoted_url}) catch return;
    if (!state.callHost("openLink", json, openLinkReply, null)) {
        std.log.err("发出 openLink 失败：{s}", .{json});
        notifyFailure(t(snip_core_translate("Could not open the browser")));
    }
}

fn openLinkReply(ok: bool, json: []const u8, _: ?*anyopaque) void {
    if (!ok) {
        std.log.warn("打开链接失败：{s}", .{json});
        notifyFailure(t(snip_core_translate("Could not open the browser")));
    }
}

// openPath：让系统打开目录或文件（文件管理器等）。
fn sendOpenPath(path: []const u8) void {
    var quoted: [state.max_path + 16]u8 = undefined;
    const quoted_path = state.jsonQuote(&quoted, path) orelse {
        std.log.err("路径超出 {d} 字节缓冲：{s}", .{ quoted.len, path });
        return;
    };
    var buffer: [state.max_path + 32]u8 = undefined;
    const json = std.fmt.bufPrint(&buffer, "{{\"path\":{s}}}", .{quoted_path}) catch return;
    if (!state.callHost("openPath", json, openPathReply, null)) {
        std.log.err("发出 openPath 失败：{s}", .{json});
        notifyFailure(t(snip_core_translate("Could not open the file manager")));
    }
}

fn openPathReply(ok: bool, json: []const u8, _: ?*anyopaque) void {
    if (!ok) {
        std.log.warn("打开路径失败：{s}", .{json});
        notifyFailure(t(snip_core_translate("Could not open the file manager")));
    }
}

// op 结果的答复：按请求种类结算，失败一律写 hilog。
fn hostReply(ok: bool, json: []const u8, ctx: ?*anyopaque) void {
    const request = requestOf(ctx) orelse {
        std.log.err("设置窗的请求上下文无效", .{});
        return;
    };
    switch (request) {
        .create => {
            pending_create = false;
            if (!ok) {
                std.log.err("创建设置窗失败：{s}", .{json});
                return;
            }
            window_id = state.replyWindowId(json) orelse {
                std.log.err("建窗结果里没有合法的 windowId：{s}", .{json});
                return;
            };
            visible = true;
            // 鸿蒙录屏没有点击高亮与鼠标指针叠加，设置页不提供这两个选项。
            snip_core_prefs_set_click_support(false);
            std.log.info("设置窗已创建 windowId={d}，窗口矩形 [{d},{d},{d},{d}]", .{ window_id, frame.left, frame.top, frame.right, frame.bottom });
            adoptPendingSurface();
        },
        .visible => {
            if (!ok) std.log.err("设置窗显隐失败：{s}", .{json});
        },
    }
}

// ---- 窗口生命周期 ----------------------------------------------------------

// 核心的 settings_show 钩子：没有窗口就建，有就显示并重画。
pub fn settingsShowHook(_: ?*anyopaque) callconv(.c) void {
    show();
}

pub fn show() void {
    refreshPermissions();
    if (window_id != 0) {
        visible = true;
        _ = sendVisible(true);
        if (attached == null) {
            std.log.warn("设置窗 windowId={d} 的 surface 还没有交来，先显示窗口", .{window_id});
        }
        _ = render(false, null);
        return;
    }
    if (pending_create) {
        std.log.warn("设置窗还在创建中", .{});
        return;
    }
    const display = state.defaultDisplay();
    if (display.width <= 0 or display.height <= 0) return;
    density = display.scale;
    const want_w: i32 = @intFromFloat(@round(logical_width * density));
    const want_h: i32 = @intFromFloat(@round(logical_height * density));
    const width = @max(1, @min(want_w, display.width));
    const height = @max(1, @min(want_h, display.height));
    const left = @divTrunc(display.width - width, 2);
    const top = @divTrunc(display.height - height, 2);
    frame = .{ .left = left, .top = top, .right = left + width, .bottom = top + height };
    display_id = display.id;
    if (!sendCreate()) return;
    std.log.info("开始创建设置窗：屏幕 {d}，窗口矩形 [{d},{d},{d},{d}]", .{ display_id, frame.left, frame.top, frame.right, frame.bottom });
}

// 这个窗口编号是否属于设置窗。
pub fn ownsWindow(target: u32) bool {
    return window_id != 0 and window_id == target;
}

// ArkTS 交出设置窗的 surface：接上后画出第一帧。
pub fn attachSurface(surface_id: []const u8, window: u32) bool {
    const opened = surface.Surface.attach(surface_id) orelse return false;
    if (window_id != 0 and window == window_id) {
        if (attached) |*old| old.detach();
        attached = opened;
        visible = true;
        std.log.info("设置窗接到 surface {s}（windowId={d}）", .{ surface_id, window });
        refreshPermissions();
        _ = render(false, null);
        return true;
    }
    // 建窗答复还没到，先存着。
    if (pending_surface) |*old| old.detach();
    pending_surface = opened;
    pending_surface_window = window;
    return true;
}

// 建窗的 windowId 到手后，把提前交来的 surface 接上。
fn adoptPendingSurface() void {
    if (attached != null) return;
    const pending = pending_surface orelse return;
    if (pending_surface_window != window_id) return;
    attached = pending;
    pending_surface = null;
    pending_surface_window = 0;
    _ = render(false, null);
}

fn releaseWindow() void {
    snip_core_prefs_blur();
    if (field_focused) {
        field_focused = false;
    }
    hideFieldIme();
    field_dragging = false;
    window_id = 0;
    visible = false;
    animating = false;
    surface_size = .{};
    last_cursor = -1;
    if (canvas.len != 0) allocator.free(canvas);
    canvas = &.{};
    std.log.info("设置窗已关闭", .{});
}

// 页面被 ArkTS 销毁时由输入一侧调用的处理器。
fn onClosed(_: []const u8, window: u32) void {
    if (window_id != 0 and window != window_id) return;
    if (attached) |*s| s.detach();
    attached = null;
    if (pending_surface) |*s| s.detach();
    pending_surface = null;
    pending_surface_window = 0;
    releaseWindow();
}

// ---- 渲染 -----------------------------------------------------------------

// 画布尺寸：优先用 surface 报的尺寸，没有就用窗口矩形。
fn canvasSize() types.Size {
    if (surface_size.width > 0 and surface_size.height > 0) return surface_size;
    return .{ .width = frame.width(), .height = frame.height() };
}

// 把一帧画进给定缓冲：核心画整张画布，本文件补上字段文字。
fn drawFrame(pixels: []u32, width: i32, height: i32, pulse_frame: bool, now: ?f64) bool {
    if (width <= 0 or height <= 0) return false;
    const needed: usize = @as(usize, @intCast(width)) * @as(usize, @intCast(height));
    if (pixels.len < needed) {
        std.log.err("设置窗：缓冲 {d} 像素装不下 {d}x{d}", .{ pixels.len, width, height });
        return false;
    }
    layout_scale = layoutScaleFor(width);
    if (!field_focused) syncDraft();
    const now_ms = now orelse state.monotonicMs();
    var dirty: types.Rect = .{};
    const still_animating = snip_core_prefs_render(pixels.ptr, width, height, layout_scale, now_ms, if (pulse_frame) &dirty else null);
    drawFieldText(pixels, width, height, layout_scale);
    animating = still_animating;
    return true;
}

// 画一帧并交给 present_frame：先备好本进程的画布，再提交给 surface。
fn render(pulse_frame: bool, now: ?f64) bool {
    if (presenting) return false;
    const s = if (attached) |*a| a else return false;
    if (!visible) return false;
    const size = canvasSize();
    if (size.width <= 0 or size.height <= 0) return false;
    const needed: usize = @as(usize, @intCast(size.width)) * @as(usize, @intCast(size.height));
    if (canvas.len < needed) {
        const grown = allocator.alloc(u32, needed) catch {
            std.log.err("设置窗：分配 {d} 像素的画布失败", .{needed});
            return false;
        };
        if (canvas.len != 0) allocator.free(canvas);
        @memset(grown, 0);
        canvas = grown;
    }
    const pixels = canvas[0..needed];
    if (!drawFrame(pixels, size.width, size.height, pulse_frame, now)) return false;
    presenting = true;
    defer presenting = false;
    if (!s.present(pixels, @intCast(size.width), @intCast(size.height))) {
        std.log.err("设置窗：提交 {d}x{d} 帧失败", .{ size.width, size.height });
        return false;
    }
    return true;
}

// 版式的字号倍数：跟屏幕密度走，宽度不够时按 min_layout_dip 折算。
fn layoutScaleFor(width: i32) f32 {
    const fit = @max(1.0, @as(f32, @floatFromInt(width)) / min_layout_dip);
    return @min(@max(density, 1.0), fit);
}

// 逐帧回调：返回动画是否还需要下一帧；present 内部回调进来的重入直接返回。
pub fn tick(now_ms: f64) bool {
    if (presenting or !visible or !animating) return false;
    _ = render(true, now_ms);
    return animating;
}

pub fn animationActive() bool {
    return visible and animating;
}

fn fieldFont(scale: f32) types.Font {
    return .{
        .pixel_size = 14.0 * scale,
        .bold = false,
        .monospace = false,
        .italic = false,
        .family = null,
    };
}

// 字段文字区：底框去掉左右内边距，裁剪到画布范围内。
fn fieldContentRect(width: i32, height: i32) ?types.Rect {
    const rect = snip_core_prefs_field_rect();
    const clipped = rect.intersect(.{ .left = 0, .top = 0, .right = width, .bottom = height });
    if (clipped.is_empty()) return null;
    const inset = @max(2, @divTrunc(clipped.height(), 6));
    const left = clipped.left + inset;
    const right = clipped.right - inset;
    if (right <= left) return null;
    return .{ .left = left, .top = clipped.top, .right = right, .bottom = clipped.bottom };
}

fn measureFieldText(font: *const types.Font, text: []const u8) ?types.Size {
    if (text.len == 0) return .{};
    const hooks = state.hooks orelse return null;
    const measure = hooks.text_measure orelse return null;
    return measure(hooks.context, font, text.ptr, text.len);
}

fn prefixWidth(font: *const types.Font, end: usize) ?i32 {
    const clamped = @min(end, draft_len);
    if (clamped == 0) return 0;
    const measured = measureFieldText(font, draft[0..clamped]) orelse return null;
    return measured.width;
}

// 字段文字由平台画：核心的画布只画字段底框，这里画选区、文字与光标。
fn drawFieldText(pixels: []u32, width: i32, height: i32, scale: f32) void {
    const content = fieldContentRect(width, height) orelse return;
    if (draft_len == 0 and !field_focused) return;
    const hooks = state.hooks orelse {
        warnTextHookOnce("平台钩子表没有挂上，字段文字画不出来");
        return;
    };
    if (hooks.text_measure == null) {
        warnTextHookOnce("text_measure 还没有实现，字段文字画不出来");
        return;
    }
    const rasterize = hooks.text_rasterize orelse {
        warnTextHookOnce("text_rasterize 还没有实现，字段文字画不出来");
        return;
    };
    const font = fieldFont(scale);
    const total = measureFieldText(&font, draft[0..draft_len]) orelse return;
    const content_w: f32 = @floatFromInt(content.width());
    if (field_focused) {
        const cursor_w = prefixWidth(&font, draft_cursor) orelse 0;
        const cursor_x: f32 = @floatFromInt(cursor_w);
        if (cursor_x < scroll_x) scroll_x = cursor_x;
        if (cursor_x > scroll_x + content_w) scroll_x = cursor_x - content_w;
    } else {
        scroll_x = 0.0;
    }
    const total_w: f32 = @floatFromInt(total.width);
    const max_scroll = @max(0.0, total_w - content_w);
    scroll_x = @min(@max(scroll_x, 0.0), max_scroll);
    const text_top = content.top + @divTrunc(content.height() - total.height, 2);
    // 选区先画，文字随后叠在上面。
    const sel = selectionRange();
    if (field_focused and sel.start != sel.end) {
        const start_w = prefixWidth(&font, sel.start) orelse 0;
        const end_w = prefixWidth(&font, sel.end) orelse 0;
        const sel_left = content.left + @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(start_w)) - scroll_x)));
        const sel_right = content.left + @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(end_w)) - scroll_x)));
        if (sel_right > sel_left) {
            const sel_color: u32 = if (snip_core_is_dark_theme()) 0x704A90D9 else 0x603A7FD9;
            fillRectBlend(pixels, width, content, sel_left, content.top + 1, sel_right, content.bottom - 1, sel_color);
        }
    }
    if (draft_len > 0 and total.width > 0 and total.height > 0) {
        const mask_w = total.width;
        const mask_h = @min(@max(total.height, 1), content.height());
        const mask = allocator.alloc(u8, @as(usize, @intCast(mask_w)) * @as(usize, @intCast(mask_h))) catch {
            std.log.err("设置窗：分配字段文字掩码失败", .{});
            return;
        };
        defer allocator.free(mask);
        @memset(mask, 0);
        rasterize(hooks.context, &font, draft[0..draft_len].ptr, draft_len, mask.ptr, mask_w, mask_h, mask_w);
        const color: u32 = if (snip_core_is_dark_theme()) 0xFFEEEFEE else 0xFF202221;
        const draw_left = content.left - @as(i32, @intFromFloat(@round(scroll_x)));
        blendMaskClipped(pixels, width, draw_left, text_top, mask, mask_w, mask_h, mask_w, color, content);
    }
    if (field_focused) {
        const cursor_w = prefixWidth(&font, draft_cursor) orelse 0;
        const caret_x = content.left + @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(cursor_w)) - scroll_x)));
        const caret_inset = @max(1, @divTrunc(content.height(), 6));
        const color: u32 = if (snip_core_is_dark_theme()) 0xFFEEEFEE else 0xFF202221;
        fillRectBlend(pixels, width, content, caret_x, content.top + caret_inset, caret_x + 2, content.bottom - caret_inset, color);
    }
}

fn warnTextHookOnce(message: []const u8) void {
    if (text_hook_warned) return;
    text_hook_warned = true;
    std.log.err("设置窗：{s}", .{message});
}

fn blendChannel(behind: u32, over: u32, alpha: u32) u32 {
    return (behind * (255 - alpha) + over * alpha + 127) / 255;
}

// 把 8 位 alpha 掩码按颜色叠到 BGRA 画布上，只写 clip 内的像素。
fn blendMaskClipped(dst: []u32, dst_stride: i32, left: i32, top: i32, mask: []const u8, w: i32, h: i32, mask_stride: i32, color: u32, clip: types.Rect) void {
    const stride: usize = @intCast(dst_stride);
    const mstride: usize = @intCast(mask_stride);
    const red: u32 = (color >> 16) & 0xFF;
    const green: u32 = (color >> 8) & 0xFF;
    const blue: u32 = color & 0xFF;
    const color_alpha: u32 = (color >> 24) & 0xFF;
    const y0 = @max(0, clip.top - top);
    const y1 = @min(h, clip.bottom - top);
    const x0 = @max(0, clip.left - left);
    const x1 = @min(w, clip.right - left);
    if (x0 >= x1 or y0 >= y1) return;
    const dst_height = dst.len / @as(usize, @intCast(stride));
    for (@as(usize, @intCast(y0))..@as(usize, @intCast(y1))) |y| {
        const row_i = top + @as(i32, @intCast(y));
        if (row_i < 0 or @as(usize, @intCast(row_i)) >= dst_height) continue;
        const mask_row = y * mstride;
        const dst_row = @as(usize, @intCast(row_i)) * stride;
        for (@as(usize, @intCast(x0))..@as(usize, @intCast(x1))) |x| {
            const col_i = left + @as(i32, @intCast(x));
            if (col_i < 0 or col_i >= dst_stride) continue;
            const alpha = mask[mask_row + x];
            if (alpha == 0) continue;
            const at = dst_row + @as(usize, @intCast(col_i));
            if (at >= dst.len) continue;
            const under = dst[at];
            const a: u32 = @as(u32, alpha) * color_alpha / 255;
            const b = blendChannel(under & 0xFF, blue, a);
            const g = blendChannel((under >> 8) & 0xFF, green, a);
            const r = blendChannel((under >> 16) & 0xFF, red, a);
            dst[at] = (under & 0xFF000000) | (r << 16) | (g << 8) | b;
        }
    }
}

// 纯色矩形按 alpha 叠到 BGRA 画布上，选区与光标共用。
fn fillRectBlend(dst: []u32, dst_stride: i32, clip: types.Rect, left: i32, top: i32, right: i32, bottom: i32, color: u32) void {
    const rect = (types.Rect{ .left = left, .top = top, .right = right, .bottom = bottom }).intersect(clip);
    if (rect.is_empty()) return;
    const stride: usize = @intCast(dst_stride);
    const alpha: u32 = (color >> 24) & 0xFF;
    if (alpha == 0) return;
    const red: u32 = (color >> 16) & 0xFF;
    const green: u32 = (color >> 8) & 0xFF;
    const blue: u32 = color & 0xFF;
    for (@as(usize, @intCast(rect.top))..@as(usize, @intCast(rect.bottom))) |row_i| {
        const row = row_i * stride;
        for (@as(usize, @intCast(rect.left))..@as(usize, @intCast(rect.right))) |col_i| {
            const at = row + col_i;
            if (at >= dst.len) continue;
            const under = dst[at];
            const b = blendChannel(under & 0xFF, blue, alpha);
            const g = blendChannel((under >> 8) & 0xFF, green, alpha);
            const r = blendChannel((under >> 16) & 0xFF, red, alpha);
            dst[at] = (under & 0xFF000000) | (r << 16) | (g << 8) | b;
        }
    }
}

// ---- 输入 -----------------------------------------------------------------

// 按窗口种类登记的处理器：platform.zig 在 start 时登记到 state.zig 的表里。
pub fn windowHandlers() state.WindowHandlers {
    return .{ .kind = "settings", .pointer = onPointerDispatch, .key = onKeyDispatch, .closed = onClosed, .resized = onResizeDispatch };
}

// 交换链尺寸变化：画布跟着改，之后每帧都按 surface 的尺寸画。
fn onResizeDispatch(_: []const u8, window: u32, surface_id: []const u8, width: i32, height: i32) void {
    if (!ownsWindow(window)) return;
    if (width <= 0 or height <= 0) return;
    surface_size = .{ .width = width, .height = height };
    _ = surface_id;
    _ = render(false, null);
}

fn onPointerDispatch(_: []const u8, window: u32, phase: types.PointerKind, x: i32, y: i32, button: types.Button, wheel: f32, modifiers: u32) bool {
    // 设置窗里右键没有动作，直接吃掉。
    if (button == .right) return true;
    if (!ownsWindow(window)) return false;
    if (!visible) return false;
    switch (phase) {
        .move => {
            if (field_dragging and field_focused) {
                draft_cursor = cursorAtX(x);
                syncImeContext();
                _ = render(false, null);
                return false;
            }
            if (snip_core_prefs_hover(x, y)) _ = render(false, null);
            updateCursor(x, y);
        },
        .down, .double_click => onPress(x, y, phase, modifiers),
        .up => {
            field_dragging = false;
            _ = snip_core_prefs_mouse(.up, x, y, 0.0, state.monotonicMs());
            refreshPermissions();
            _ = render(false, null);
        },
        .wheel => {
            _ = snip_core_prefs_mouse(.wheel, 0, 0, wheel, state.monotonicMs());
            _ = render(false, null);
        },
    }
    // 上面每一步自己已经出帧（present_frame）；返回 false 让合成器不再多送一帧。
    return false;
}

// 指针样式：核心按位置判定的光标种类，变一次才通知 ArkTS（设置窗自己出帧，光标按窗口 UIContext 设置）。
var last_cursor: i32 = -1;

fn updateCursor(x: i32, y: i32) void {
    const style: i32 = @intFromEnum(snip_core_prefs_cursor(x, y));
    if (style == last_cursor) return;
    last_cursor = style;
    var buffer: [48]u8 = undefined;
    const json = std.fmt.bufPrint(&buffer, "{{\"style\":{d}}}", .{style}) catch return;
    if (!state.callHost("cursor", json, null, null)) std.log.err("发出 cursor 失败：{s}", .{json});
}

// 按下：先交给画布，画布给出动作时执行动作，否则处理字段焦点与光标位置。
fn onPress(x: i32, y: i32, phase: types.PointerKind, modifiers: u32) void {
    const action = snip_core_prefs_mouse(.down, x, y, 0.0, state.monotonicMs());
    if (action != 0) {
        handleAction(action);
        _ = render(false, null);
        return;
    }
    const rect = snip_core_prefs_field_rect();
    if (snip_core_prefs_field() != 0 and !rect.is_empty() and rect.contains(x, y)) {
        if (draft_field != snip_core_prefs_field()) resetFieldDraft();
        focusField();
        if (phase == .double_click) {
            draft_anchor = 0;
            draft_cursor = draft_len;
            field_dragging = false;
        } else {
            const pos = cursorAtX(x);
            draft_cursor = pos;
            if (modifiers & types.MOD_SHIFT == 0) draft_anchor = pos;
            field_dragging = true;
        }
        syncImeContext();
    } else if (field_focused) {
        blurField();
    }
    _ = render(false, null);
}

// 字段获得焦点：同步草稿并在字段位置唤起输入法。
fn focusField() void {
    const field = snip_core_prefs_field();
    if (field == 0) return;
    if (draft_field != field) resetFieldDraft();
    if (field_focused) return;
    field_focused = true;
    std.log.info("设置窗：字段获得焦点 field={d}，{d} 字节", .{ field, draft_len });
    showFieldIme();
}

// 字段失去焦点：收回输入法，草稿保留到下次聚焦或重置。
fn blurField() void {
    if (!field_focused) return;
    field_focused = false;
    field_dragging = false;
    std.log.info("设置窗：字段失去焦点", .{});
    hideFieldIme();
}

// 没有在编辑字段时，草稿跟着核心里的当前值走（例如刚用目录选择器换了路径）。
fn syncDraft() void {
    const field = snip_core_prefs_field();
    if (field == 0) {
        draft_len = 0;
        draft_field = 0;
        draft_cursor = 0;
        draft_anchor = 0;
        scroll_x = 0.0;
        return;
    }
    const text = std.mem.span(snip_core_prefs_field_text());
    if (field == draft_field and text.len == draft_len and std.mem.eql(u8, text, draft[0..draft_len])) return;
    resetFieldDraft();
}

// 草稿与核心里的当前值保持一致。
fn resetFieldDraft() void {
    const field = snip_core_prefs_field();
    draft_field = field;
    draft_len = 0;
    draft_cursor = 0;
    draft_anchor = 0;
    scroll_x = 0.0;
    field_dragging = false;
    if (field == 0) return;
    const text = std.mem.span(snip_core_prefs_field_text());
    const copied = @min(text.len, draft.len - 1);
    @memcpy(draft[0..copied], text[0..copied]);
    draft_len = copied;
    draft_cursor = draft_len;
    draft_anchor = draft_len;
}

// 设置窗失去系统焦点时收起字段编辑，避免输入法文本继续写进草稿。
pub fn onWindowFocus(window: u32, focused: bool) void {
    if (!ownsWindow(window)) return;
    if (focused) {
        refreshPermissions();
        return;
    }
    snip_core_prefs_blur();
    blurField();
    hideFieldIme();
    _ = render(false, null);
}

// 输入法交来的文本：字段聚焦时进草稿，返回 true 表示已经收下。
pub fn onText(text: []const u8) bool {
    if (!field_focused or text.len == 0) return false;
    if (!insertText(text)) {
        std.log.warn("设置窗：字段输入已达 {d} 字节上限", .{draft.len - 1});
        return true;
    }
    _ = render(false, null);
    return true;
}

// 键盘：字段聚焦时处理编辑键，其余交给核心的快捷键录制。
pub fn onKey(window: u32, virtual_key: u32, modifiers: u32, is_down: bool) bool {
    if (window_id == 0 or window != window_id) return false;
    if (!is_down) return false;
    if (field_focused and handleFieldKey(virtual_key, modifiers)) return true;
    if (snip_core_prefs_key(virtual_key, modifiers)) {
        _ = render(false, null);
        return true;
    }
    if (virtual_key == 27) {
        // 没有快捷键在录制时，Esc 收起设置窗。
        if (snip_core_prefs_recording_key()) return true;
        visible = false;
        snip_core_prefs_blur();
        _ = sendVisible(false);
        return true;
    }
    return false;
}

fn onKeyDispatch(_: []const u8, window: u32, event: *const types.KeyEvent) bool {
    return onKey(window, event.virtual_key, event.modifiers, event.is_down);
}

const TextSelection = struct { start: usize, end: usize };

fn selectionRange() TextSelection {
    const start = @min(@min(draft_cursor, draft_anchor), draft_len);
    const end = @min(@max(draft_cursor, draft_anchor), draft_len);
    return .{ .start = start, .end = end };
}

fn prevBoundary(pos: usize) usize {
    if (pos == 0 or draft_len == 0) return 0;
    var at = @min(pos, draft_len) - 1;
    while (at > 0 and (draft[at] & 0xC0) == 0x80) at -= 1;
    return at;
}

fn nextBoundary(pos: usize) usize {
    if (pos >= draft_len) return draft_len;
    var at = pos + 1;
    while (at < draft_len and (draft[at] & 0xC0) == 0x80) at += 1;
    return at;
}

fn clampBoundary(pos: usize) usize {
    const clamped = @min(pos, draft_len);
    if (clamped < draft_len and (draft[clamped] & 0xC0) == 0x80) return prevBoundary(clamped);
    return clamped;
}

fn isSpaceByte(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\r' or byte == '\n';
}

fn setCursor(pos: usize, extend: bool) void {
    const clamped = clampBoundary(pos);
    draft_cursor = clamped;
    if (!extend) draft_anchor = clamped;
    syncImeContext();
}

fn moveByCodepoint(left: bool, extend: bool) void {
    setCursor(if (left) prevBoundary(draft_cursor) else nextBoundary(draft_cursor), extend);
}

fn moveByWord(left: bool, extend: bool) void {
    var pos = draft_cursor;
    if (left) {
        while (pos > 0 and isSpaceByte(draft[prevBoundary(pos)])) pos = prevBoundary(pos);
        while (pos > 0 and !isSpaceByte(draft[prevBoundary(pos)])) pos = prevBoundary(pos);
    } else {
        while (pos < draft_len and !isSpaceByte(draft[pos])) pos = nextBoundary(pos);
        while (pos < draft_len and isSpaceByte(draft[pos])) pos = nextBoundary(pos);
    }
    setCursor(pos, extend);
}

fn deleteSelection() bool {
    const sel = selectionRange();
    if (sel.start == sel.end) return false;
    const tail = draft_len - sel.end;
    if (tail > 0) std.mem.copyForwards(u8, draft[sel.start..][0..tail], draft[sel.end..draft_len]);
    draft_len -= sel.end - sel.start;
    draft_cursor = sel.start;
    draft_anchor = sel.start;
    return true;
}

fn deleteBackward() void {
    if (deleteSelection()) return;
    if (draft_cursor == 0) return;
    const from = prevBoundary(draft_cursor);
    const tail = draft_len - draft_cursor;
    if (tail > 0) std.mem.copyForwards(u8, draft[from..][0..tail], draft[draft_cursor..draft_len]);
    draft_len -= draft_cursor - from;
    draft_cursor = from;
    draft_anchor = from;
}

fn deleteForward() void {
    if (deleteSelection()) return;
    if (draft_cursor >= draft_len) return;
    const to = nextBoundary(draft_cursor);
    const tail = draft_len - to;
    if (tail > 0) std.mem.copyForwards(u8, draft[draft_cursor..][0..tail], draft[to..draft_len]);
    draft_len -= to - draft_cursor;
    draft_anchor = draft_cursor;
}

fn insertText(text: []const u8) bool {
    const sel = selectionRange();
    const removed = sel.end - sel.start;
    if (draft_len - removed + text.len >= draft.len) return false;
    const tail = draft_len - sel.end;
    if (tail > 0) std.mem.copyBackwards(u8, draft[sel.start + text.len ..][0..tail], draft[sel.end..draft_len]);
    @memcpy(draft[sel.start..][0..text.len], text);
    draft_len = draft_len - removed + text.len;
    draft_cursor = sel.start + text.len;
    draft_anchor = draft_cursor;
    syncImeContext();
    return true;
}

fn copySelection() void {
    const sel = selectionRange();
    if (sel.start == sel.end) return;
    if (!clipboard.writeText(draft[sel.start..sel.end])) {
        std.log.err("设置窗：复制字段选区到剪贴板失败", .{});
    }
}

fn cutSelection() void {
    const sel = selectionRange();
    if (sel.start == sel.end) return;
    copySelection();
    _ = deleteSelection();
    syncImeContext();
}

fn pasteClipboard() void {
    const text = clipboard.readText() orelse {
        std.log.info("设置窗：剪贴板没有可粘贴的文本", .{});
        return;
    };
    defer allocator.free(text);
    if (!insertText(text)) {
        std.log.warn("设置窗：粘贴内容超出字段 {d} 字节上限", .{draft.len - 1});
    }
}

fn handleFieldKey(virtual_key: u32, modifiers: u32) bool {
    const shift = modifiers & types.MOD_SHIFT != 0;
    const ctrl = modifiers & types.MOD_CTRL != 0;
    const alt = modifiers & types.MOD_ALT != 0;
    switch (virtual_key) {
        27 => {
            resetFieldDraft();
            blurField();
            _ = render(false, null);
            return true;
        },
        13 => {
            applyField();
            return true;
        },
        8 => {
            deleteBackward();
            syncImeContext();
            _ = render(false, null);
            return true;
        },
        0x2E => {
            deleteForward();
            syncImeContext();
            _ = render(false, null);
            return true;
        },
        0x25 => {
            if (ctrl) moveByWord(true, shift) else moveByCodepoint(true, shift);
            _ = render(false, null);
            return true;
        },
        0x27 => {
            if (ctrl) moveByWord(false, shift) else moveByCodepoint(false, shift);
            _ = render(false, null);
            return true;
        },
        0x24 => {
            setCursor(0, shift);
            _ = render(false, null);
            return true;
        },
        0x23 => {
            setCursor(draft_len, shift);
            _ = render(false, null);
            return true;
        },
        0x41 => {
            if (ctrl and !alt) {
                draft_anchor = 0;
                draft_cursor = draft_len;
                syncImeContext();
                _ = render(false, null);
                return true;
            }
        },
        0x43 => {
            if (ctrl and !alt) {
                copySelection();
                return true;
            }
        },
        0x56 => {
            if (ctrl and !alt) {
                pasteClipboard();
                _ = render(false, null);
                return true;
            }
        },
        0x58 => {
            if (ctrl and !alt) {
                cutSelection();
                _ = render(false, null);
                return true;
            }
        },
        else => return false,
    }
    return false;
}

// 点击位置对应的最近 UTF-8 码点边界。
fn cursorAtX(x: i32) usize {
    const size = canvasSize();
    const content = fieldContentRect(size.width, size.height) orelse return draft_cursor;
    const hooks = state.hooks orelse return draft_cursor;
    if (hooks.text_measure == null) return draft_cursor;
    const font = fieldFont(layout_scale);
    const target: f32 = @as(f32, @floatFromInt(x - content.left)) + scroll_x;
    if (target <= 0) return 0;
    var pos: usize = 0;
    var prev_width: f32 = 0;
    while (pos < draft_len) {
        const next = nextBoundary(pos);
        const measured = measureFieldText(&font, draft[0..next]) orelse return draft_cursor;
        const width: f32 = @floatFromInt(measured.width);
        if (width >= target) {
            if (target - prev_width <= width - target) return pos;
            return next;
        }
        prev_width = width;
        pos = next;
    }
    return draft_len;
}

// 输入法按 UTF-16 下标设置选区，这里换成草稿的 UTF-8 字节偏移。
fn byteAtUtf16Index(units: i32) usize {
    if (units <= 0) return 0;
    var index: usize = 0;
    var count: i32 = 0;
    while (index < draft_len) {
        const length = std.unicode.utf8ByteSequenceLength(draft[index]) catch break;
        if (index + length > draft_len) break;
        const codepoint = std.unicode.utf8Decode(draft[index..][0..length]) catch break;
        const width: i32 = if (codepoint >= 0x10000) 2 else 1;
        if (count + width > units) return index;
        count += width;
        index += length;
    }
    return draft_len;
}

fn handleImeSelection(window: u32, start: i32, end: i32) void {
    if (!ownsWindow(window) or !field_focused) return;
    draft_anchor = byteAtUtf16Index(start);
    draft_cursor = byteAtUtf16Index(end);
    syncImeContext();
    _ = render(false, null);
}

// ---- 画布动作 --------------------------------------------------------------

// 设置页的项目主页与更新页面地址。
const repo_url = "https://github.com/Zinnober02/sniplite-ohos";
const releases_url = "https://github.com/Zinnober02/sniplite-ohos/releases/latest";

// 权限页状态：抓屏、剪贴板与录屏由 ArkTS 查询，输入注入由这一侧直接查询。
fn refreshPermissions() void {
    var status: i32 = 0;
    if (input_inject.queryAuthorizedStatus(&status) == 0) {
        snip_core_prefs_set_permission_status(2, true, status == input_inject.injection_authorized);
    } else {
        snip_core_prefs_set_permission_status(2, true, false);
    }
    if (!state.callHost("permission", "{\"action\":\"status\"}", permissionStatusReply, null)) {
        std.log.warn("设置窗：查询抓屏、剪贴板与录屏权限失败", .{});
    }
}

fn permissionStatusReply(ok: bool, json: []const u8, _: ?*anyopaque) void {
    if (!ok) {
        std.log.warn("设置窗：权限状态查询返回失败：{s}", .{json});
        return;
    }
    const Status = struct { screen: bool = false, pasteboard: bool = false, recording: bool = false };
    const parsed = std.json.parseFromSlice(Status, allocator, json, .{}) catch |err| {
        std.log.warn("设置窗：解析权限状态失败（{s}）：{s}", .{ @errorName(err), json });
        return;
    };
    defer parsed.deinit();
    snip_core_prefs_set_permission_status(0, true, parsed.value.screen);
    snip_core_prefs_set_permission_status(1, true, parsed.value.pasteboard);
    snip_core_prefs_set_permission_status(3, true, parsed.value.recording);
    refresh();
}

fn requestPermission(index: usize, name: []const u8) void {
    var buffer: [96]u8 = undefined;
    const json = std.fmt.bufPrint(&buffer, "{{\"action\":\"request\",\"name\":\"{s}\"}}", .{name}) catch return;
    const ctx: ?*anyopaque = @ptrFromInt(index + 1);
    if (!state.callHost("permission", json, permissionRequestReply, ctx)) {
        std.log.err("设置窗：发出权限申请失败：{s}", .{json});
    }
}

fn permissionRequestReply(ok: bool, json: []const u8, ctx: ?*anyopaque) void {
    if (!ok) {
        std.log.warn("设置窗：权限申请返回失败：{s}", .{json});
        notifyFailure(t(snip_core_translate("Could not open the system permission settings")));
        refresh();
        return;
    }
    const index = @intFromPtr(ctx orelse return) - 1;
    const Result = struct { granted: bool = false };
    const parsed = std.json.parseFromSlice(Result, allocator, json, .{}) catch |err| {
        std.log.warn("设置窗：解析权限申请结果失败（{s}）：{s}", .{ @errorName(err), json });
        return;
    };
    defer parsed.deinit();
    snip_core_prefs_set_permission_status(@intCast(index), true, parsed.value.granted);
    refresh();
}

const InjectionAuthEvent = struct { status: i32 };

fn handleInjectionAuthEvent(data: ?*anyopaque) callconv(.c) void {
    const event: *InjectionAuthEvent = @ptrCast(@alignCast(data orelse return));
    defer allocator.destroy(event);
    snip_core_prefs_set_permission_status(2, true, event.status == input_inject.injection_authorized);
    refresh();
}

fn injectionAuthCallback(status: i32) callconv(.c) void {
    std.log.info("设置窗：输入注入授权状态 {d}", .{status});
    const event = allocator.create(InjectionAuthEvent) catch {
        std.log.err("设置窗：输入注入授权事件分配失败", .{});
        return;
    };
    event.* = .{ .status = status };
    if (!ui_thread.post(handleInjectionAuthEvent, event)) {
        allocator.destroy(event);
        std.log.err("设置窗：输入注入授权事件投递失败", .{});
    }
}

fn requestInjection() void {
    const ret = input_inject.requestInjection(injectionAuthCallback);
    switch (ret) {
        0 => snip_core_prefs_set_permission_status(2, true, false),
        input_inject.injection_authorized => snip_core_prefs_set_permission_status(2, true, true),
        input_inject.input_injection_authorized => snip_core_prefs_set_permission_status(2, true, true),
        input_inject.injection_authorizing, input_inject.input_injection_frequent => snip_core_prefs_set_permission_status(2, true, false),
        input_inject.input_injection_authorized_others => {
            snip_core_prefs_set_permission_status(2, true, false);
            notifyFailure(t(snip_core_translate("Input injection authorization is unavailable")));
        },
        else => {
            std.log.warn("设置窗：输入注入授权申请返回 {d}", .{ret});
            notifyFailure(t(snip_core_translate("Input injection authorization is unavailable")));
        },
    }
    refresh();
}

// 执行画布动作；鸿蒙不支持的更新动作给出提示。
fn handleAction(action: u32) void {
    switch (action) {
        act_permission_screen => requestPermission(0, "screen"),
        act_permission_pasteboard => requestPermission(1, "pasteboard"),
        act_permission_injection => requestInjection(),
        act_permission_recording => requestPermission(3, "recording"),
        act_open_github => sendOpenLink(repo_url),
        act_manual_update => sendOpenLink(releases_url),
        act_open_config_dir => {
            const dir = config.activeDir();
            if (dir.len == 0) {
                std.log.err("设置窗：配置目录还没有确定，无法显示配置目录", .{});
                notifyFailure(t(snip_core_translate("Configuration folder is unknown")));
                return;
            }
            std.log.info("设置窗：配置目录 {s}", .{dir});
            sendOpenPath(dir);
        },
        act_open_ini_file => {
            var buffer: [state.max_path]u8 = undefined;
            const length = config.configPath(&buffer, buffer.len);
            if (length == 0) {
                std.log.err("设置窗：取配置路径失败", .{});
                notifyFailure(t(snip_core_translate("Configuration path is unknown")));
                return;
            }
            std.log.info("设置窗：配置文件 {s}", .{buffer[0..length]});
            sendOpenPath(buffer[0..length]);
        },
        act_choose_save_dir => _ = image.pickFolder(false, window_id),
        act_choose_rec_dir => _ = image.pickFolder(true, window_id),
        act_apply_field => applyField(),
        act_reset_field => {
            resetFieldDraft();
            _ = render(false, null);
        },
        act_choose_config_dir => {
            std.log.info("设置窗：选择配置目录", .{});
            _ = image.pickConfigDir(window_id);
        },
        act_check_update, act_install_update => {
            std.log.warn("设置窗：鸿蒙版由应用市场更新，动作 {d} 不适用", .{action});
            notifyFailure(t(snip_core_translate("Update the HarmonyOS version from AppGallery")));
        },
        // 鸿蒙的文字识别由系统 Core Vision Kit 提供，设置页不提供安装与卸载。
        act_install_ocr, act_remove_ocr => std.log.warn("设置窗：文字识别由系统提供，动作 {d} 不适用", .{action}),
        else => std.log.err("设置窗：不认识的动作编号 {d}", .{action}),
    }
}

// 应用字段：整理输入后写进核心设置，失败时保持草稿并给出提示。
fn applyField() void {
    const field = snip_core_prefs_field();
    if (field == 0) {
        std.log.err("设置窗：当前页没有可应用的字段", .{});
        return;
    }
    if (draft_field != field) resetFieldDraft();
    const trimmed = trimDraft();
    if (field == field_apps) {
        var buffer: [1024]u8 = undefined;
        @memcpy(buffer[0..trimmed.len], trimmed);
        buffer[trimmed.len] = 0;
        if (!snip_core_set_block_apps(@ptrCast(&buffer))) {
            std.log.err("设置窗：写入屏蔽应用名单失败", .{});
            notifyFailure(t(snip_core_translate("Save failed")));
            return;
        }
        resetFieldDraft();
        _ = render(false, null);
        return;
    }
    if (field != field_save_dir and field != field_rec_dir) {
        std.log.err("设置窗：字段编号 {d} 没有对应的处理", .{field});
        return;
    }
    const recording = field == field_rec_dir;
    if (trimmed.len == 0 and recording) {
        std.log.err("设置窗：录屏目录不能为空", .{});
        notifyFailure(t(snip_core_translate("Enter the full path of an existing folder.")));
        return;
    }
    var path_buffer: [1024]u8 = undefined;
    if (trimmed.len == 0 or trimmed.len + 1 > path_buffer.len) {
        std.log.err("设置窗：路径为空或过长（{d} 字节）", .{trimmed.len});
        notifyFailure(t(snip_core_translate("Enter the full path of an existing folder.")));
        return;
    }
    @memcpy(path_buffer[0..trimmed.len], trimmed);
    path_buffer[trimmed.len] = 0;
    const path_z: [*:0]const u8 = @ptrCast(&path_buffer);
    if (path_z[0] == 0 or path_z[0] != '/' or access(path_z, f_ok) != 0) {
        std.log.err("设置窗：{s} 不是可访问的绝对路径", .{trimmed});
        notifyFailure(t(snip_core_translate("Enter the full path of an existing folder.")));
        return;
    }
    if (!snip_core_set_output_dir(recording, path_z)) {
        std.log.err("设置窗：写入输出目录失败：{s}", .{trimmed});
        notifyFailure(t(snip_core_translate("Could not save the settings")));
        return;
    }
    resetFieldDraft();
    std.log.info("输出目录已改为 {s}（{s}）", .{ trimmed, if (recording) "录屏" else "保存" });
    _ = render(false, null);
}

// 去掉首尾空白与成对引号，返回草稿的有效部分。
fn trimDraft() []const u8 {
    var text = draft[0..draft_len];
    while (text.len > 0 and (text[0] == ' ' or text[0] == '\t' or text[0] == '\r' or text[0] == '\n')) text = text[1..];
    while (text.len > 0 and (text[text.len - 1] == ' ' or text[text.len - 1] == '\t' or text[text.len - 1] == '\r' or text[text.len - 1] == '\n')) text = text[0 .. text.len - 1];
    if (text.len >= 2 and ((text[0] == '"' and text[text.len - 1] == '"') or (text[0] == '\'' and text[text.len - 1] == '\'')))
        text = text[1 .. text.len - 1];
    return text;
}

// 字段在屏幕上的矩形：窗口原点加窗口内的字段矩形，用于输入法接收节点的位置。
fn screenFieldRect() types.Rect {
    const rect = snip_core_prefs_field_rect();
    if (rect.is_empty()) return .{};
    return .{
        .left = frame.left + rect.left,
        .top = frame.top + rect.top,
        .right = frame.left + rect.right,
        .bottom = frame.top + rect.bottom,
    };
}

// 取 C 字符串的视图。
fn t(text: [*:0]const u8) [:0]const u8 {
    return std.mem.span(text);
}


// ---- 测试 ------------------------------------------------------------------

test "op 答复里的整数字段" {
    var one = state.parseReply("{\"windowId\":42}") orelse return error.ParseFailed;
    defer one.deinit();
    try std.testing.expectEqual(@as(?i64, 42), one.int("windowId"));
    try std.testing.expectEqual(@as(?i64, null), one.int("missing"));

    var spaced = state.parseReply("{ \"windowId\" : 7 }") orelse return error.ParseFailed;
    defer spaced.deinit();
    try std.testing.expectEqual(@as(?i64, 7), spaced.int("windowId"));

    var negative = state.parseReply("{\"a\": -3, \"b\":1}") orelse return error.ParseFailed;
    defer negative.deinit();
    try std.testing.expectEqual(@as(?i64, -3), negative.int("a"));

    var wrong = state.parseReply("{\"windowId\":\"x\"}") orelse return error.ParseFailed;
    defer wrong.deinit();
    try std.testing.expectEqual(@as(?i64, null), wrong.int("windowId"));
}

test "op 答复里的字符串字段与转义" {
    var one = state.parseReply("{\"path\":\"/data/storage/el2/base/files\"}") orelse return error.ParseFailed;
    defer one.deinit();
    try std.testing.expectEqualStrings("/data/storage/el2/base/files", one.string("path") orelse return error.NoField);
    try std.testing.expect(one.string("missing") == null);

    // 带转义的路径按 JSON 规则解出来。
    var escaped = state.parseReply("{\"path\":\"a\\\\b\"}") orelse return error.ParseFailed;
    defer escaped.deinit();
    try std.testing.expectEqualStrings("a\\b", escaped.string("path") orelse return error.NoField);
}
