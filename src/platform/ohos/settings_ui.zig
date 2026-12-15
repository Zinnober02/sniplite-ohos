//
// settings_ui.zig
//
// 设置窗：核心 ui/views/preferences.zig 自绘的画布。本文件负责窗口的建立与
// 显隐、逐帧渲染与呈现、指针与键盘分发、路径字段的编辑，以及画布动作
// （选目录、应用字段、重置字段等）的执行。
//

const std = @import("std");
const types = @import("sniplite_types");
const state = @import("state.zig");
const surface = @import("surface.zig");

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
extern "c" fn snip_core_prefs_field() u32;
extern "c" fn snip_core_prefs_field_text() [*:0]const u8;
extern "c" fn snip_core_prefs_field_rect() types.Rect;
extern "c" fn snip_core_set_output_dir(recording: bool, path: [*:0]const u8) bool;
extern "c" fn snip_core_set_block_apps(text: [*:0]const u8) bool;
extern "c" fn snip_core_output_dir(recording: bool) [*:0]const u8;
extern "c" fn snip_core_is_dark_theme() bool;
extern "c" fn snip_core_translate(english: [*:0]const u8) [*:0]const u8;

// 默认屏幕与像素密度。
extern "c" fn OH_NativeDisplayManager_GetDefaultDisplayId(display_id: *u64) c_int;
extern "c" fn OH_NativeDisplayManager_GetDefaultDisplayWidth(width: *i32) c_int;
extern "c" fn OH_NativeDisplayManager_GetDefaultDisplayHeight(height: *i32) c_int;
extern "c" fn OH_NativeDisplayManager_GetDefaultDisplayVirtualPixelRatio(density: *f32) c_int;

// 路径是否存在（access 的 F_OK）。
extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;
const f_ok: c_int = 0;

// ---- 窗口与画布状态 --------------------------------------------------------

const Request = enum(u8) { create = 1, visible = 2, pick_save = 3, pick_record = 4 };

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
var canvas_w: i32 = 0;
var canvas_h: i32 = 0;
var layout_scale: f32 = 1.0;
// 屏幕密度在开窗时取一次，逐帧重画不再重复查询。
var density: f32 = 1.0;
var animating: bool = false;
var field_focused: bool = false;
var draft: [1024]u8 = undefined;
var draft_len: usize = 0;
var draft_field: u32 = 0;
var text_hook_warned: bool = false;

// 核心关闭或重新启动时清空全部状态，释放画布与原生窗口。
pub fn reset() void {
    if (attached) |*s| s.detach();
    attached = null;
    if (pending_surface) |*s| s.detach();
    pending_surface = null;
    pending_surface_window = 0;
    if (canvas.len != 0) allocator.free(canvas);
    canvas = &.{};
    canvas_w = 0;
    canvas_h = 0;
    window_id = 0;
    pending_create = false;
    visible = false;
    frame = .{};
    display_id = 0;
    surface_size = .{};
    layout_scale = 1.0;
    density = 1.0;
    animating = false;
    field_focused = false;
    draft_len = 0;
    draft_field = 0;
    text_hook_warned = false;
}

// ---- 屏幕参数 --------------------------------------------------------------

const Display = struct { id: u64, bounds: types.Rect };

fn defaultDisplay() ?Display {
    var id: u64 = 0;
    if (OH_NativeDisplayManager_GetDefaultDisplayId(&id) != 0) {
        std.log.err("设置窗：取默认屏幕编号失败", .{});
        return null;
    }
    var width: i32 = 0;
    var height: i32 = 0;
    if (OH_NativeDisplayManager_GetDefaultDisplayWidth(&width) != 0 or
        OH_NativeDisplayManager_GetDefaultDisplayHeight(&height) != 0 or
        width <= 0 or height <= 0)
    {
        std.log.err("设置窗：取默认屏幕尺寸失败", .{});
        return null;
    }
    return .{ .id = id, .bounds = .{ .left = 0, .top = 0, .right = width, .bottom = height } };
}

// 屏幕的像素密度（逻辑像素到物理像素的倍数）。
fn screenDensity() f32 {
    var value: f32 = 1.0;
    if (OH_NativeDisplayManager_GetDefaultDisplayVirtualPixelRatio(&value) != 0 or value <= 0.0) {
        std.log.warn("设置窗：取屏幕密度失败，按 1.0 算", .{});
        return 1.0;
    }
    return value;
}

// ---- host op --------------------------------------------------------------

fn tagOf(request: Request) ?*anyopaque {
    return @ptrFromInt(@intFromEnum(request));
}

fn requestOf(ctx: ?*anyopaque) ?Request {
    const raw = @intFromPtr(ctx orelse return null);
    if (raw == 0 or raw > @intFromEnum(Request.pick_record)) return null;
    return @enumFromInt(@as(u8, @intCast(raw)));
}

fn sendCreate() bool {
    var buffer: [256]u8 = undefined;
    const json = std.fmt.bufPrint(&buffer,
        "{{\"role\":\"settings\",\"displayId\":{d},\"rect\":[{d},{d},{d},{d}],\"immersive\":false,\"topmost\":false}}",
        .{ display_id, frame.left, frame.top, frame.right, frame.bottom }) catch {
        std.log.err("设置窗建窗请求超出缓冲", .{});
        return false;
    };
    if (!state.callHost("createWindow", json, hostReply, tagOf(.create))) {
        std.log.err("发出设置窗的 createWindow 失败：{s}", .{json});
        return false;
    }
    pending_create = true;
    return true;
}

fn sendVisible(shown: bool) bool {
    if (window_id == 0) return false;
    var buffer: [128]u8 = undefined;
    const json = std.fmt.bufPrint(&buffer, "{{\"windowId\":{d},\"visible\":{s}}}", .{ window_id, if (shown) "true" else "false" }) catch return false;
    if (!state.callHost("setWindowVisible", json, hostReply, tagOf(.visible))) {
        std.log.err("发出设置窗的 setWindowVisible 失败：{s}", .{json});
        return false;
    }
    return true;
}

// 选目录：经 pickFolder op 让 ArkTS 打开目录选择器，回来后写进核心设置。
fn sendPickFolder(recording: bool) bool {
    const initial = std.mem.span(snip_core_output_dir(recording));
    var buffer: [state.max_path + 64]u8 = undefined;
    const json = std.fmt.bufPrint(&buffer, "{{\"initialPath\":\"{s}\"}}", .{initial}) catch {
        std.log.err("选目录请求超出缓冲", .{});
        return false;
    };
    const request: Request = if (recording) .pick_record else .pick_save;
    if (!state.callHost("pickFolder", json, hostReply, tagOf(request))) {
        std.log.err("发出 pickFolder 失败：{s}", .{json});
        return false;
    }
    return true;
}

// imeCaret：把输入法接收节点挪到字段位置。字段没聚焦时收回。
fn sendImeCaret(visible_now: bool) void {
    const rect = screenFieldRect();
    var buffer: [192]u8 = undefined;
    const json = std.fmt.bufPrint(&buffer, "{{\"displayId\":{d},\"rect\":[{d},{d},{d},{d}],\"visible\":{s}}}", .{
        display_id, rect.left, rect.top, rect.right, rect.bottom, if (visible_now) "true" else "false",
    }) catch return;
    if (!state.callHost("imeCaret", json, null, null)) {
        std.log.err("发出 imeCaret 失败：{s}", .{json});
    }
}

// 失败提示走 notify 通知类 op。
fn notifyFailure(message: [:0]const u8) void {
    var buffer: [512]u8 = undefined;
    const json = std.fmt.bufPrint(&buffer, "{{\"text\":\"{s}\",\"level\":\"error\"}}", .{message}) catch return;
    if (!state.callHost("notify", json, null, null)) std.log.err("发出 notify 失败：{s}", .{message});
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
            const created = findInt(json, "windowId") orelse {
                std.log.err("建窗结果里没有 windowId：{s}", .{json});
                return;
            };
            if (created <= 0) {
                std.log.err("建窗结果的 windowId 不合法：{d}", .{created});
                return;
            }
            window_id = @intCast(created);
            visible = true;
            snip_core_prefs_set_click_support(true);
            std.log.info("设置窗已创建 windowId={d}，窗口矩形 [{d},{d},{d},{d}]", .{ window_id, frame.left, frame.top, frame.right, frame.bottom });
            adoptPendingSurface();
        },
        .visible => {
            if (!ok) std.log.err("设置窗显隐失败：{s}", .{json});
        },
        .pick_save, .pick_record => {
            const recording = request == .pick_record;
            if (!ok) {
                std.log.warn("选目录被取消或失败：{s}", .{json});
                return;
            }
            const path = findString(json, "path") orelse {
                std.log.err("选目录结果里没有 path：{s}", .{json});
                return;
            };
            applyPath(recording, path);
        },
    }
}

// 把选中的目录写进核心设置；写成功就刷新字段草稿。
fn applyPath(recording: bool, path: []const u8) void {
    var buffer: [state.max_path]u8 = undefined;
    if (path.len + 1 > buffer.len) {
        std.log.err("选中的目录路径过长（{d} 字节）", .{path.len});
        notifyFailure("目录路径过长");
        return;
    }
    @memcpy(buffer[0..path.len], path);
    buffer[path.len] = 0;
    const path_z: [*:0]const u8 = @ptrCast(&buffer);
    if (!snip_core_set_output_dir(recording, path_z)) {
        std.log.err("写入输出目录失败：{s}", .{path});
        notifyFailure("保存设置失败");
        return;
    }
    resetFieldDraft();
    std.log.info("输出目录已改为 {s}（{s}）", .{ path, if (recording) "录屏" else "保存" });
    _ = render(false, null);
}

// ---- 窗口生命周期 ----------------------------------------------------------

// 核心的 settings_show 钩子：没有窗口就建，有就显示并重画。
pub fn settingsShowHook(_: ?*anyopaque) callconv(.c) void {
    show();
}

pub fn show() void {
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
    const display = defaultDisplay() orelse return;
    density = screenDensity();
    const want_w: i32 = @intFromFloat(@round(logical_width * density));
    const want_h: i32 = @intFromFloat(@round(logical_height * density));
    const width = @max(1, @min(want_w, display.bounds.width()));
    const height = @max(1, @min(want_h, display.bounds.height()));
    const left = display.bounds.left + @divTrunc(display.bounds.width() - width, 2);
    const top = display.bounds.top + @divTrunc(display.bounds.height() - height, 2);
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

// 设置窗的页面销毁：窗口已经不在，清掉本地状态。
pub fn detachSurface(surface_id: []const u8) bool {
    const id = std.fmt.parseInt(u64, surface_id, 10) catch return false;
    if (attached) |*s| {
        if (s.surface_id != id) return false;
        s.detach();
        attached = null;
        releaseWindow();
        return true;
    }
    if (pending_surface) |*s| {
        if (s.surface_id != id) return false;
        s.detach();
        pending_surface = null;
        pending_surface_window = 0;
        releaseWindow();
        return true;
    }
    return false;
}

fn releaseWindow() void {
    snip_core_prefs_blur();
    if (field_focused) {
        field_focused = false;
        sendImeCaret(false);
    }
    window_id = 0;
    visible = false;
    animating = false;
    surface_size = .{};
    std.log.info("设置窗已关闭", .{});
}

// 设置窗的 surface 尺寸变化：按新尺寸重新排版并重画。
pub fn surfaceResized(surface_id: []const u8, width: u32, height: u32) bool {
    const id = std.fmt.parseInt(u64, surface_id, 10) catch return false;
    const s = attached orelse return false;
    if (s.surface_id != id) return false;
    surface_size = .{ .width = @intCast(width), .height = @intCast(height) };
    return render(false, null);
}

// 页面被 ArkTS 销毁时由 input 一侧调用的处理器。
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
    canvas_w = width;
    canvas_h = height;
    layout_scale = layoutScaleFor(width);
    const now_ms = now orelse state.monotonicMs();
    var dirty: types.Rect = .{};
    const still_animating = snip_core_prefs_render(pixels.ptr, width, height, layout_scale, now_ms, if (pulse_frame) &dirty else null);
    drawFieldText(pixels, width, height);
    animating = still_animating;
    return true;
}

// 画一帧并交给 present_frame：先备好本进程的画布，再提交给 surface。
fn render(pulse_frame: bool, now: ?f64) bool {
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

// 逐帧回调：只有点击涟漪在动的时候才重画。
pub fn tick(now_ms: f64) void {
    if (!visible or !animating) return;
    _ = render(true, now_ms);
}

// 字段文字由平台画：核心的画布只画字段底框。
fn drawFieldText(pixels: []u32, width: i32, height: i32) void {
    const rect = snip_core_prefs_field_rect();
    if (rect.right <= rect.left or rect.bottom <= rect.top) return;
    const clipped = rect.intersect(.{ .right = width, .bottom = height });
    if (clipped.is_empty()) return;
    if (draft_len == 0) return;
    const hooks = state.hooks orelse {
        warnTextHookOnce("平台钩子表没有挂上，字段文字画不出来");
        return;
    };
    const rasterize = hooks.text_rasterize orelse {
        warnTextHookOnce("text_rasterize 还没有实现，字段文字画不出来");
        return;
    };
    const inset: i32 = @max(2, @divTrunc(clipped.height(), 6));
    const mask_w = clipped.width() - inset;
    const mask_h = clipped.height();
    if (mask_w <= 0 or mask_h <= 0) return;
    const mask = allocator.alloc(u8, @as(usize, @intCast(mask_w)) * @as(usize, @intCast(mask_h))) catch {
        std.log.err("设置窗：分配字段文字掩码失败", .{});
        return;
    };
    defer allocator.free(mask);
    @memset(mask, 0);
    const font = types.Font{
        .pixel_size = @max(11.0, @as(f32, @floatFromInt(clipped.height())) * 0.62),
        .bold = false,
        .monospace = false,
        .italic = false,
        .family = null,
    };
    rasterize(hooks.context, &font, draft[0..draft_len].ptr, draft_len, mask.ptr, mask_w, mask_h, mask_w);
    // 文字颜色跟主题走：深色主题浅字，浅色主题深字。
    const color: u32 = if (snip_core_is_dark_theme()) 0xFFEEEFEE else 0xFF202221;
    blendMask(pixels, width, clipped.left + inset, clipped.top, mask, mask_w, mask_h, mask_w, color);
}

fn warnTextHookOnce(message: []const u8) void {
    if (text_hook_warned) return;
    text_hook_warned = true;
    std.log.err("设置窗：{s}", .{message});
}

// 把 8 位 alpha 掩码按颜色叠到 BGRA 画布上。
fn blendMask(dst: []u32, dst_stride: i32, left: i32, top: i32, mask: []const u8, w: i32, h: i32, mask_stride: i32, color: u32) void {
    const stride: usize = @intCast(dst_stride);
    const mstride: usize = @intCast(mask_stride);
    const red: u32 = (color >> 16) & 0xFF;
    const green: u32 = (color >> 8) & 0xFF;
    const blue: u32 = color & 0xFF;
    for (0..@as(usize, @intCast(h))) |y| {
        const row = @as(usize, @intCast(top)) + y;
        if (row >= dst_stride) return;
        const mask_row = y * mstride;
        const dst_row = row * stride + @as(usize, @intCast(left));
        for (0..@as(usize, @intCast(w))) |x| {
            const alpha = mask[mask_row + x];
            if (alpha == 0) continue;
            const at = dst_row + x;
            if (at >= dst.len) return;
            const under = dst[at];
            const mix = struct {
                fn channel(behind: u32, over: u32, a: u32) u32 {
                    return (behind * (255 - a) + over * a + 127) / 255;
                }
            };
            const a: u32 = alpha;
            const b = mix.channel(under & 0xFF, blue, a);
            const g = mix.channel((under >> 8) & 0xFF, green, a);
            const r = mix.channel((under >> 16) & 0xFF, red, a);
            dst[at] = (under & 0xFF000000) | (r << 16) | (g << 8) | b;
        }
    }
}

// ---- 输入 -----------------------------------------------------------------

// 按窗口种类登记的处理器：platform.zig 在 start 时登记到 state.zig 的表里。
pub fn windowHandlers() state.WindowHandlers {
    return .{ .kind = "settings", .pointer = onPointerDispatch, .key = onKeyDispatch, .paint = onPaintDispatch, .closed = onClosed };
}

fn onPointerDispatch(_: []const u8, window: u32, phase: types.PointerKind, x: i32, y: i32, button: types.Button, wheel: f32, _: u32) bool {
    // 设置窗里右键没有动作，直接吃掉。
    if (button == .right) return true;
    if (!ownsWindow(window)) return false;
    if (!visible) return false;
    switch (phase) {
        .move => {
            if (snip_core_prefs_hover(x, y)) _ = render(false, null);
        },
        .down, .double_click => onPress(x, y),
        .up => {
            _ = snip_core_prefs_mouse(.up, x, y, 0.0, state.monotonicMs());
            _ = render(false, null);
        },
        .wheel => {
            _ = snip_core_prefs_mouse(.wheel, 0, 0, wheel, state.monotonicMs());
            _ = render(false, null);
        },
    }
    return true;
}

// 按下：先交给画布，画布给出动作时执行动作，否则处理字段焦点。
fn onPress(x: i32, y: i32) void {
    const action = snip_core_prefs_mouse(.down, x, y, 0.0, state.monotonicMs());
    if (action != 0) {
        handleAction(action);
        _ = render(false, null);
        return;
    }
    const rect = snip_core_prefs_field_rect();
    if (snip_core_prefs_field() != 0 and !rect.is_empty() and rect.contains(x, y)) {
        focusField();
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
    sendImeCaret(true);
}

// 字段失去焦点：收回输入法，草稿保留到下次聚焦或重置。
fn blurField() void {
    if (!field_focused) return;
    field_focused = false;
    sendImeCaret(false);
}

// 草稿与核心里的当前值对齐。
fn resetFieldDraft() void {
    const field = snip_core_prefs_field();
    draft_field = field;
    draft_len = 0;
    if (field == 0) return;
    const text = std.mem.span(snip_core_prefs_field_text());
    const copied = @min(text.len, draft.len - 1);
    @memcpy(draft[0..copied], text[0..copied]);
    draft_len = copied;
}

// 输入法交来的文本：字段聚焦时进草稿，返回 true 表示已经收下。
pub fn onText(text: []const u8) bool {
    if (!field_focused or text.len == 0) return false;
    if (draft_len + text.len >= draft.len) {
        std.log.warn("设置窗：字段输入已达 {d} 字节上限", .{draft.len - 1});
        return true;
    }
    @memcpy(draft[draft_len..][0..text.len], text);
    draft_len += text.len;
    _ = render(false, null);
    return true;
}

// 键盘：字段聚焦时处理 Esc、Enter 与退格，其余交给核心的快捷键录制。
pub fn onKey(window: u32, virtual_key: u32, modifiers: u32, is_down: bool) bool {
    if (window_id == 0 or window != window_id) return false;
    if (!is_down) return false;
    if (field_focused) {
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
                dropLastCodepoint();
                _ = render(false, null);
                return true;
            },
            else => {},
        }
    }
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

// compositor 要重画设置窗时调它：把画布重新画好并拷进它给的缓冲。
fn onPaintDispatch(_: []const u8, window: u32, width: i32, height: i32, pixels: [*]u32) bool {
    if (!ownsWindow(window)) return false;
    if (width <= 0 or height <= 0) return false;
    const needed: usize = @as(usize, @intCast(width)) * @as(usize, @intCast(height));
    return drawFrame(pixels[0..needed], width, height, false, null);
}

// 退格删一个 UTF-8 码点。
fn dropLastCodepoint() void {
    if (draft_len == 0) return;
    var at = draft_len - 1;
    while (at > 0 and (draft[at] & 0xC0) == 0x80) at -= 1;
    draft_len = at;
}

// ---- 画布动作 --------------------------------------------------------------

// 执行画布给出的动作编号。平台没有对应能力的动作显式失败并写 hilog。
fn handleAction(action: u32) void {
    switch (action) {
        act_choose_save_dir => _ = sendPickFolder(false),
        act_choose_rec_dir => _ = sendPickFolder(true),
        act_apply_field => applyField(),
        act_reset_field => {
            resetFieldDraft();
            _ = render(false, null);
        },
        act_open_github, act_manual_update => {
            std.log.err("设置窗：鸿蒙侧还没有打开外部链接的能力（动作 {d}）", .{action});
            notifyFailure("暂不支持打开链接");
        },
        act_open_config_dir, act_open_ini_file => {
            std.log.err("设置窗：鸿蒙侧还没有打开文件管理器的能力（动作 {d}）", .{action});
            notifyFailure("暂不支持打开配置文件位置");
        },
        act_choose_config_dir => {
            std.log.err("设置窗：鸿蒙侧的配置固定放在应用沙箱 files 目录，不支持改配置目录", .{});
            notifyFailure("配置目录固定为应用沙箱目录");
        },
        act_check_update, act_install_update => {
            std.log.err("设置窗：鸿蒙侧还没有接上更新检查（动作 {d}）", .{action});
            notifyFailure("暂不支持检查更新");
        },
        act_install_ocr, act_remove_ocr => {
            std.log.err("设置窗：本轮不做 OCR，动作 {d} 不可用", .{action});
            notifyFailure("本轮不做 OCR");
        },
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
            notifyFailure("保存失败");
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
    applyPath(recording, trimmed);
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

// ---- 结果解析 --------------------------------------------------------------

// 从 op 结果的 json 里取一个整数字段。
fn findInt(json: []const u8, key: []const u8) ?i64 {
    var quoted_buffer: [48]u8 = undefined;
    const quoted = std.fmt.bufPrint(&quoted_buffer, "\"{s}\"", .{key}) catch return null;
    var at = std.mem.indexOf(u8, json, quoted) orelse return null;
    at += quoted.len;
    while (at < json.len and (json[at] == ' ' or json[at] == ':' or json[at] == '\t')) at += 1;
    var end = at;
    if (end < json.len and json[end] == '-') end += 1;
    const digits_start = end;
    while (end < json.len and std.ascii.isDigit(json[end])) end += 1;
    if (end == digits_start) return null;
    return std.fmt.parseInt(i64, json[at..end], 10) catch null;
}

// ---- 测试 ------------------------------------------------------------------

test "从 op 结果里读整数字段" {
    try std.testing.expectEqual(@as(?i64, 42), findInt("{\"windowId\":42}", "windowId"));
    try std.testing.expectEqual(@as(?i64, 7), findInt("{ \"windowId\" : 7 }", "windowId"));
    try std.testing.expectEqual(@as(?i64, -3), findInt("{\"a\": -3, \"b\":1}", "a"));
    try std.testing.expectEqual(@as(?i64, null), findInt("{}", "windowId"));
    try std.testing.expectEqual(@as(?i64, null), findInt("{\"windowId\":\"x\"}", "windowId"));
}

test "从 op 结果里读字符串字段" {
    try std.testing.expectEqualStrings("/data/storage/el2/base/files", findString("{\"path\":\"/data/storage/el2/base/files\"}", "path").?);
    try std.testing.expect(findString("{}", "path") == null);
    try std.testing.expect(findString("{\"path\":\"a\\\\b\"}", "path") == null);
}

// 从 op 结果的 json 里取一个字符串字段的值（不含两边的引号）。
fn findString(json: []const u8, key: []const u8) ?[]const u8 {
    var quoted_buffer: [48]u8 = undefined;
    const quoted = std.fmt.bufPrint(&quoted_buffer, "\"{s}\"", .{key}) catch return null;
    var at = std.mem.indexOf(u8, json, quoted) orelse return null;
    at += quoted.len;
    while (at < json.len and (json[at] == ' ' or json[at] == ':' or json[at] == '\t')) at += 1;
    if (at >= json.len or json[at] != '"') return null;
    at += 1;
    const start = at;
    while (at < json.len and json[at] != '"') : (at += 1) {
        if (json[at] == '\\') return null; // 带转义的路径不在预期内
    }
    if (at >= json.len) return null;
    return json[start..at];
}
