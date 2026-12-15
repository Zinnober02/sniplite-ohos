//
// pins.zig
//
// 贴图窗：经 host op createWindow(role=pin) 让 ArkTS 建 TYPE_FLOAT 窗口，
// 图像按窗口尺寸做变换与缩放（核心 capture/pin.zig 的变换与缩放），像素经
// surface.zig 提交到窗口的 XComponent surface；窗口的移动、缩放、显隐与销毁
// 同样走 host op。
//

const std = @import("std");
const types = @import("sniplite_types");
const state = @import("state.zig");
const surface = @import("surface.zig");

const allocator = std.heap.c_allocator;

// 同时在场的贴图上限。
const max_pins = 8;

// 一帧贴图的尺寸上限：整帧一次提交，超出就收紧缩放。
const max_frame_side: i32 = 8192;
const max_frame_pixels: usize = 16 * 1024 * 1024;

// 角上用来缩放贴图的抓取边长（物理像素）。
const grip: i32 = 8;

// 核心导出的贴图与保存入口。
extern "c" fn snip_core_pin_transform(dst: [*]u32, src: [*]const u32, width: i32, height: i32, op: u32) bool;
extern "c" fn snip_core_pin_zoom(current: f32, steps: i32, longest: i32) f32;
extern "c" fn snip_core_pin_frame(view: types.Rect, width: i32, height: i32) types.Rect;
extern "c" fn snip_core_pin_edit(frame: types.Rect) bool;
extern "c" fn snip_core_pin_key(key: u32, modifiers: u32) u32;
extern "c" fn snip_core_pin_default(top: bool) void;
extern "c" fn snip_core_pin_ocr(pixels: [*]const u32, width: i32, height: i32) bool;
extern "c" fn snip_core_pin_label(command: u32, label: *[32]u8) void;
extern "c" fn snip_core_quick_save_display(display_id: i32, area: ?*const types.Rect) bool;
extern "c" fn snip_core_is_capturing() bool;
extern "c" fn snip_core_on_action(action: c_int) void;
extern "c" fn snip_core_settings() NativeSettings;

// snip_settings_t：核心当前的设置快照。字段顺序与 snip_core.h 一致。
const NativeSettings = extern struct {
    show_tray: bool,
    autostart: bool,
    open_capture: bool,
    yield_fullscreen: bool,
    pin_top: bool,
    pin_text: bool,
    rec_border: bool,
    rec_cursor: bool,
    app_prefix: bool,
    app_title: bool,
    ocr_table: bool,
    capture_gdi: bool,
    fps: i32,
    rec_quality: i32,
    rec_kbps: i32,
    rec_countdown: i32,
    rec_format: i32,
    rec_audio: i32,
    detect_mode: i32,
    rec_click_fx: bool,
    hdr_output: bool,
    ocr_enabled: bool,
    save_jpeg: bool,
};

// ---- 平台能力 -------------------------------------------------------------

// 默认屏幕的编号与尺寸。
extern "c" fn OH_NativeDisplayManager_GetDefaultDisplayId(display_id: *u64) c_int;
extern "c" fn OH_NativeDisplayManager_GetDefaultDisplayWidth(width: *i32) c_int;
extern "c" fn OH_NativeDisplayManager_GetDefaultDisplayHeight(height: *i32) c_int;

// 可见窗口布局，快速保存「当前窗口」时取最上层窗口的矩形。
const WindowRect = extern struct { pos_x: i32, pos_y: i32, width: u32, height: u32 };
extern "c" fn OH_WindowManager_GetAllWindowLayoutInfoList(display_id: i64, list: *[*]WindowRect, count: *usize) i32;
extern "c" fn OH_WindowManager_ReleaseAllWindowLayoutInfoList(list: [*]WindowRect) void;

// 指针位置，剪贴板贴图按指针所在的屏幕居中放置。
extern "c" fn OH_Input_GetPointerLocation(display_id: *i32, display_x: *f64, display_y: *f64) c_int;

// ---- host op 的请求编号编码 -------------------------------------------------

// 异步 op 的上下文只带 op 种类与贴图槽位，编码成一个非零整数当指针传。
const Op = enum(u8) {
    create_window = 1,
    destroy_window = 2,
    set_window_rect = 3,
    set_window_visible = 4,
    set_window_topmost = 5,
};

fn tag(op: Op, slot: usize) ?*anyopaque {
    const raw = (@as(usize, @intFromEnum(op)) << 8) | (slot + 1);
    return @ptrFromInt(raw);
}

const Tag = struct { op: Op, slot: usize };

fn untag(ctx: ?*anyopaque) ?Tag {
    const raw = @intFromPtr(ctx orelse return null);
    const slot = raw & 0xFF;
    if (slot == 0 or slot > max_pins) return null;
    const op_raw = raw >> 8;
    if (op_raw == 0 or op_raw > @intFromEnum(Op.set_window_topmost)) return null;
    return .{ .op = @enumFromInt(@as(u8, @intCast(op_raw))), .slot = slot - 1 };
}

// ---- 贴图表 ---------------------------------------------------------------

const Grip = struct { x: i32 = 0, y: i32 = 0 };

const Pin = struct {
    // createWindow 返回的窗口编号；0 表示还在等建窗的答复。
    window_id: u32 = 0,
    display_id: u64 = 0,
    // 所在屏幕的矩形（物理像素），空表示未知，此时不限制拖动范围。
    display_bounds: types.Rect = .{},
    // 原图（后续变换后的图也存回这里），所有权归本表。
    image: []u32 = &.{},
    width: i32 = 0,
    height: i32 = 0,
    zoom: f32 = 1.0,
    // 窗口在屏幕上的矩形。
    frame: types.Rect = .{},
    topmost: bool = false,
    visible: bool = true,
    surf: ?surface.Surface = null,
    // 最近一次 surfaceResized 报的尺寸。
    surface_size: types.Size = .{},
    // 提交给窗口的帧缓冲，尺寸随窗口变化。
    frame_buffer: []u32 = &.{},
    frame_w: i32 = 0,
    frame_h: i32 = 0,
    // 拖动状态。
    drag: enum { none, move, resize } = .none,
    drag_start: types.Point = .{},
    drag_frame: types.Rect = .{},
    drag_zoom: f32 = 1.0,
    drag_grip: Grip = .{},
    // 滚轮累计的小数余量。
    wheel_residual: f32 = 0.0,
    // 还有一个 setWindowRect 在等答复，以及最近一次发出的目标矩形。
    rect_pending: bool = false,
    rect_sent: types.Rect = .{},
};

var pins: [max_pins]?Pin = @splat(null);

// 还没有对应贴图的 surface：ArkTS 可能在建窗答复之前就交出 surface。
const PendingSurface = struct { window_id: u32, surf: surface.Surface };
var pending_surfaces: [max_pins]?PendingSurface = @splat(null);

// 所有贴图当前是否被 Ctrl+Shift+H 收起来。
var hidden: bool = false;

fn freePin(pin: *Pin) void {
    if (pin.frame_buffer.len != 0) allocator.free(pin.frame_buffer);
    if (pin.image.len != 0) allocator.free(pin.image);
    if (pin.surf) |*s| s.detach();
    pin.* = .{};
}

fn dropPin(slot: usize) void {
    if (pins[slot]) |*pin| freePin(pin);
    pins[slot] = null;
}

fn findSlotByWindow(window_id: u32) ?usize {
    for (&pins, 0..) |*entry, slot| {
        const pin = entry.* orelse continue;
        if (pin.window_id == window_id and window_id != 0) return slot;
    }
    return null;
}

fn findSlotBySurface(surface_id: []const u8) ?usize {
    const id = std.fmt.parseInt(u64, surface_id, 10) catch return null;
    for (&pins, 0..) |*entry, slot| {
        const pin = entry.* orelse continue;
        const attached = pin.surf orelse continue;
        if (attached.surface_id == id) return slot;
    }
    return null;
}

// ---- 几何与缩放 -----------------------------------------------------------

// 显示序号对应的系统屏幕：抓屏登记过就用登记项，否则只有默认屏幕可查。
const Display = struct { id: u64, bounds: types.Rect };

fn displayFor(index: i32) ?Display {
    if (index >= 0 and @as(usize, @intCast(index)) < state.max_display_slots) {
        const info = state.display_infos[@intCast(index)];
        // 抓屏登记过（尺寸非零）就用登记项；主屏的 displayId 可以是 0。
        if (info.width > 0 and info.height > 0) {
            return .{ .id = info.id, .bounds = .{ .left = 0, .top = 0, .right = info.width, .bottom = info.height } };
        }
    }
    if (index != 0) {
        std.log.err("显示 {d} 没有登记 displayId，无法放置贴图窗", .{index});
        return null;
    }
    var id: u64 = 0;
    if (OH_NativeDisplayManager_GetDefaultDisplayId(&id) != 0) {
        std.log.err("取默认屏幕编号失败", .{});
        return null;
    }
    var width: i32 = 0;
    var height: i32 = 0;
    if (OH_NativeDisplayManager_GetDefaultDisplayWidth(&width) != 0 or
        OH_NativeDisplayManager_GetDefaultDisplayHeight(&height) != 0 or
        width <= 0 or height <= 0)
    {
        std.log.err("取默认屏幕尺寸失败", .{});
        return null;
    }
    return .{ .id = id, .bounds = .{ .left = 0, .top = 0, .right = width, .bottom = height } };
}

// 把缩放限制在能整帧渲染的范围内：单边与总像素都有上限。
fn clampZoom(pin: *const Pin, requested: f32) f32 {
    var zoom = @min(@max(requested, 0.05), 16.0);
    const longest = @max(pin.width, pin.height);
    if (longest > 0) {
        const side_limit = @as(f32, @floatFromInt(max_frame_side)) / @as(f32, @floatFromInt(longest));
        if (zoom > side_limit) {
            std.log.warn("贴图缩放 {d:.2} 超出单边 {d} 像素上限，收紧到 {d:.2}", .{ zoom, max_frame_side, side_limit });
            zoom = side_limit;
        }
    }
    const pixels = @as(f64, @floatFromInt(@max(1, pin.width))) * @as(f64, @floatFromInt(@max(1, pin.height)));
    if (pixels > 0) {
        const pixel_limit: f32 = @floatCast(@sqrt(@as(f64, @floatFromInt(max_frame_pixels)) / pixels));
        if (zoom > pixel_limit) {
            std.log.warn("贴图缩放 {d:.2} 超出 {d} 像素总量上限，收紧到 {d:.2}", .{ zoom, max_frame_pixels, pixel_limit });
            zoom = pixel_limit;
        }
    }
    return @max(0.05, zoom);
}

// 给定缩放下的窗口矩形：原图乘缩放，最小 8 像素。
fn frameForSize(width: i32, height: i32, zoom: f32, left: i32, top: i32) types.Rect {
    const w = @max(8, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(width)) * zoom))));
    const h = @max(8, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(height)) * zoom))));
    return .{ .left = left, .top = top, .right = left + w, .bottom = top + h };
}

// 把窗口挪回屏幕内，至少露出一个抓取区域的宽度。
fn keepReachable(pin: *const Pin, frame: types.Rect) types.Rect {
    const bounds = pin.display_bounds;
    if (bounds.is_empty()) return frame;
    const keep_x = @min(grip, frame.width());
    const keep_y = @min(grip, frame.height());
    const dx = @max(bounds.left + keep_x - frame.right, @min(0, bounds.right - keep_x - frame.left));
    const dy = @max(bounds.top + keep_y - frame.bottom, @min(0, bounds.bottom - keep_y - frame.top));
    return .{ .left = frame.left + dx, .top = frame.top + dy, .right = frame.right + dx, .bottom = frame.bottom + dy };
}

// ---- 渲染 -----------------------------------------------------------------

// 窗口的帧尺寸：优先用 surface 报的尺寸，没有就用窗口矩形。
fn frameSizeOf(pin: *const Pin) types.Size {
    if (pin.surface_size.width > 0 and pin.surface_size.height > 0) return pin.surface_size;
    return .{ .width = pin.frame.width(), .height = pin.frame.height() };
}

// 准备帧缓冲并把图像缩放到窗口尺寸，然后提交给 surface。
fn render(slot: usize) bool {
    const pin = if (pins[slot]) |*p| p else return false;
    if (!pin.visible) return false;
    const s = if (pin.surf) |*attached| attached else return false;
    const size = frameSizeOf(pin);
    if (size.width <= 0 or size.height <= 0) {
        std.log.debug("贴图 {d} 还没有可用的窗口尺寸", .{slot});
        return false;
    }
    const needed: usize = @as(usize, @intCast(size.width)) * @as(usize, @intCast(size.height));
    if (needed > max_frame_pixels) {
        std.log.err("贴图帧 {d}x{d} 超出 {d} 像素上限", .{ size.width, size.height, max_frame_pixels });
        return false;
    }
    if (pin.frame_buffer.len < needed) {
        const grown = allocator.alloc(u32, needed) catch {
            std.log.err("分配贴图帧缓冲 {d} 像素失败", .{needed});
            return false;
        };
        if (pin.frame_buffer.len != 0) allocator.free(pin.frame_buffer);
        pin.frame_buffer = grown;
    }
    pin.frame_w = size.width;
    pin.frame_h = size.height;
    const dst = pin.frame_buffer[0..needed];
    scaleInto(dst, size.width, size.height, pin.image, pin.width, pin.height);
    const presented = s.present(dst, @intCast(size.width), @intCast(size.height));
    if (!presented) {
        std.log.err("贴图 {d} 提交 {d}x{d} 帧失败", .{ slot, size.width, size.height });
        return false;
    }
    return true;
}

// 把原图缩放到目标尺寸：尺寸相同直接拷贝，其余按双线性抽样。
fn scaleInto(dst: []u32, dst_w: i32, dst_h: i32, src: []const u32, src_w: i32, src_h: i32) void {
    const dw: usize = @intCast(dst_w);
    const dh: usize = @intCast(dst_h);
    const sw: usize = @intCast(src_w);
    const sh: usize = @intCast(src_h);
    if (src.len < sw * sh or dst.len < dw * dh) return;
    if (dw == sw and dh == sh) {
        @memcpy(dst[0 .. dw * dh], src[0 .. dw * dh]);
        return;
    }
    const step_x = @as(f32, @floatFromInt(sw)) / @as(f32, @floatFromInt(dw));
    const step_y = @as(f32, @floatFromInt(sh)) / @as(f32, @floatFromInt(dh));
    for (0..dh) |y| {
        const sy = (@as(f32, @floatFromInt(y)) + 0.5) * step_y - 0.5;
        for (0..dw) |x| {
            const sx = (@as(f32, @floatFromInt(x)) + 0.5) * step_x - 0.5;
            dst[y * dw + x] = sampleBilinear(src, sw, sh, sx, sy);
        }
    }
}

fn sampleBilinear(src: []const u32, sw: usize, sh: usize, sx: f32, sy: f32) u32 {
    const x0f = std.math.floor(sx);
    const y0f = std.math.floor(sy);
    const tx = sx - x0f;
    const ty = sy - y0f;
    const x0 = clampCoord(x0f, sw);
    const y0 = clampCoord(y0f, sh);
    const x1 = @min(x0 + 1, sw - 1);
    const y1 = @min(y0 + 1, sh - 1);
    const p00 = src[y0 * sw + x0];
    const p10 = src[y0 * sw + x1];
    const p01 = src[y1 * sw + x0];
    const p11 = src[y1 * sw + x1];
    var out: u32 = 0;
    inline for (0..4) |channel| {
        const shift: u5 = @intCast(channel * 8);
        const c00: f32 = @floatFromInt((p00 >> shift) & 0xFF);
        const c10: f32 = @floatFromInt((p10 >> shift) & 0xFF);
        const c01: f32 = @floatFromInt((p01 >> shift) & 0xFF);
        const c11: f32 = @floatFromInt((p11 >> shift) & 0xFF);
        const top_mix = c00 + (c10 - c00) * tx;
        const bottom_mix = c01 + (c11 - c01) * tx;
        const mixed = top_mix + (bottom_mix - top_mix) * ty;
        const value: u32 = @intFromFloat(@min(255.0, @max(0.0, @round(mixed))));
        out |= value << shift;
    }
    return out;
}

fn clampCoord(value: f32, limit: usize) usize {
    if (limit <= 1 or value <= 0.0) return 0;
    const last: f32 = @floatFromInt(limit - 1);
    if (value >= last) return limit - 1;
    return @intFromFloat(value);
}

// ---- host op --------------------------------------------------------------

fn sendCreate(slot: usize, pin: *const Pin) bool {
    var buffer: [512]u8 = undefined;
    const json = std.fmt.bufPrint(&buffer,
        "{{\"role\":\"pin\",\"displayId\":{d},\"rect\":[{d},{d},{d},{d}],\"immersive\":false,\"topmost\":{s}}}",
        .{ pin.display_id, pin.frame.left, pin.frame.top, pin.frame.right, pin.frame.bottom, if (pin.topmost) "true" else "false" }) catch {
        std.log.err("建窗请求的 json 超出缓冲", .{});
        return false;
    };
    if (!state.callHost("createWindow", json, hostReply, tag(.create_window, slot))) {
        std.log.err("发出 createWindow 失败：{s}", .{json});
        return false;
    }
    return true;
}

// 发一次窗口矩形更新；已经有一个在等答复时只记下目标，等答复回来再补发。
fn sendRect(slot: usize) bool {
    const pin = if (pins[slot]) |*p| p else return false;
    if (pin.window_id == 0) return true;
    if (pin.rect_pending) return true;
    var buffer: [256]u8 = undefined;
    const json = std.fmt.bufPrint(&buffer, "{{\"windowId\":{d},\"rect\":[{d},{d},{d},{d}]}}", .{
        pin.window_id, pin.frame.left, pin.frame.top, pin.frame.right, pin.frame.bottom,
    }) catch {
        std.log.err("窗口矩形请求的 json 超出缓冲", .{});
        return false;
    };
    if (!state.callHost("setWindowRect", json, hostReply, tag(.set_window_rect, slot))) {
        std.log.err("发出 setWindowRect 失败：{s}", .{json});
        return false;
    }
    pin.rect_pending = true;
    pin.rect_sent = pin.frame;
    return true;
}

fn sendVisible(slot: usize, visible: bool) bool {
    const pin = if (pins[slot]) |*p| p else return false;
    if (pin.window_id == 0) return false;
    var buffer: [128]u8 = undefined;
    const json = std.fmt.bufPrint(&buffer, "{{\"windowId\":{d},\"visible\":{s}}}", .{ pin.window_id, if (visible) "true" else "false" }) catch return false;
    if (!state.callHost("setWindowVisible", json, hostReply, tag(.set_window_visible, slot))) {
        std.log.err("发出 setWindowVisible 失败：{s}", .{json});
        return false;
    }
    return true;
}

fn sendTopmost(slot: usize, topmost: bool) bool {
    const pin = if (pins[slot]) |*p| p else return false;
    if (pin.window_id == 0) return false;
    var buffer: [128]u8 = undefined;
    const json = std.fmt.bufPrint(&buffer, "{{\"windowId\":{d},\"topmost\":{s}}}", .{ pin.window_id, if (topmost) "true" else "false" }) catch return false;
    if (!state.callHost("setWindowTopmost", json, hostReply, tag(.set_window_topmost, slot))) {
        std.log.err("发出 setWindowTopmost 失败：{s}", .{json});
        return false;
    }
    return true;
}

fn sendDestroy(slot: usize, window_id: u32) bool {
    var buffer: [128]u8 = undefined;
    const json = std.fmt.bufPrint(&buffer, "{{\"windowId\":{d}}}", .{window_id}) catch return false;
    if (!state.callHost("destroyWindow", json, hostReply, tag(.destroy_window, slot))) {
        std.log.err("发出 destroyWindow 失败：{s}", .{json});
        return false;
    }
    return true;
}

// 失败提示走 notify 通知类 op，ArkTS 侧不需要答复。
fn notifyFailure(message: [:0]const u8) void {
    var buffer: [512]u8 = undefined;
    const json = std.fmt.bufPrint(&buffer, "{{\"text\":\"{s}\",\"level\":\"error\"}}", .{message}) catch return;
    if (!state.callHost("notify", json, null, null)) std.log.err("发出 notify 失败：{s}", .{message});
}

// 从 op 结果的 json 里取一个整数字段。结果是小对象，按 key 定位后读十进制数字。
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

// 异步 op 的答复：按 op 种类结算请求，失败一律写 hilog。
fn hostReply(ok: bool, json: []const u8, ctx: ?*anyopaque) void {
    const t = untag(ctx) orelse {
        std.log.err("贴图请求的上下文无效", .{});
        return;
    };
    const pin = if (pins[t.slot]) |*p| p else {
        std.log.debug("贴图 {d} 已经关闭，{s} 的答复被忽略", .{ t.slot, @tagName(t.op) });
        return;
    };
    switch (t.op) {
        .create_window => {
            if (!ok) {
                std.log.err("创建贴图窗失败：{s}", .{json});
                dropPin(t.slot);
                return;
            }
            const window_id = findInt(json, "windowId") orelse {
                std.log.err("建窗结果里没有 windowId：{s}", .{json});
                dropPin(t.slot);
                return;
            };
            if (window_id <= 0) {
                std.log.err("建窗结果的 windowId 不合法：{d}", .{window_id});
                dropPin(t.slot);
                return;
            }
            pin.window_id = @intCast(window_id);
            pin.visible = !hidden;
            if (hidden) _ = sendVisible(t.slot, false);
            std.log.info("贴图窗已创建 windowId={d}，窗口矩形 [{d},{d},{d},{d}]，缩放 {d}%", .{
                pin.window_id, pin.frame.left, pin.frame.top, pin.frame.right, pin.frame.bottom, @as(i32, @intFromFloat(@round(pin.zoom * 100.0))),
            });
            adoptPendingSurface(t.slot);
        },
        .destroy_window => {
            if (!ok) std.log.err("销毁贴图窗失败：{s}", .{json});
        },
        .set_window_rect => {
            pin.rect_pending = false;
            if (!ok) std.log.err("移动或缩放贴图窗失败：{s}", .{json});
            if (!pin.frame.equals(pin.rect_sent)) _ = sendRect(t.slot);
        },
        .set_window_visible => {
            if (!ok) std.log.err("设置贴图窗显隐失败：{s}", .{json});
        },
        .set_window_topmost => {
            if (!ok) std.log.err("设置贴图窗置顶失败：{s}", .{json});
        },
    }
}

// ---- 钩子 -----------------------------------------------------------------

// 新建一个贴图窗：拷贝图像，按给定位置与窗口矩形建窗，surface 交来后出第一帧。
pub fn pinCreate(
    _: ?*anyopaque,
    display_index: i32,
    frame: types.Rect,
    pixels_bgra: [*]const u32,
    width: i32,
    height: i32,
    stride_pixels: i32,
) callconv(.c) bool {
    if (width <= 0 or height <= 0 or stride_pixels < width) {
        std.log.err("贴图图像尺寸不合法：{d}x{d}，stride {d}", .{ width, height, stride_pixels });
        return false;
    }
    const slot = for (&pins, 0..) |*entry, i| {
        if (entry.* == null) break i;
    } else {
        std.log.err("贴图数量已达上限 {d}", .{max_pins});
        return false;
    };
    const display = displayFor(display_index) orelse return false;
    const count: usize = @as(usize, @intCast(width)) * @as(usize, @intCast(height));
    const image = allocator.alloc(u32, count) catch {
        std.log.err("分配贴图图像 {d} 像素失败", .{count});
        return false;
    };
    const w: usize = @intCast(width);
    for (0..@intCast(height)) |y| {
        const src = pixels_bgra + y * @as(usize, @intCast(stride_pixels));
        @memcpy(image[y * w ..][0..w], src[0..w]);
    }
    var pin = Pin{
        .display_id = display.id,
        .display_bounds = display.bounds,
        .image = image,
        .width = width,
        .height = height,
        .topmost = snip_core_settings().pin_top,
    };
    // 比选区还高（长截图贴上来的情况）或超出屏幕时先缩小到能放下。
    var zoom: f32 = 1.0;
    if (frame.height() > 0 and height > frame.height()) {
        zoom = @as(f32, @floatFromInt(frame.height())) / @as(f32, @floatFromInt(height));
    }
    if (!display.bounds.is_empty()) {
        const fit_x = 0.9 * @as(f32, @floatFromInt(display.bounds.width())) / @as(f32, @floatFromInt(width));
        const fit_y = 0.9 * @as(f32, @floatFromInt(display.bounds.height())) / @as(f32, @floatFromInt(height));
        zoom = @min(zoom, @min(fit_x, fit_y));
    }
    pin.zoom = clampZoom(&pin, zoom);
    // 核心给的 frame 是屏幕局部坐标，窗口矩形要换成屏幕坐标。
    pin.frame = keepReachable(&pin, frameForSize(width, height, pin.zoom, display.bounds.left + frame.left, display.bounds.top + frame.top));
    pins[slot] = pin;
    const stored = if (pins[slot]) |*stored_pin| stored_pin else return false;
    if (!sendCreate(slot, stored)) {
        dropPin(slot);
        return false;
    }
    std.log.info("贴图 {d} 开始建窗：屏幕 {d}，图像 {d}x{d}，缩放 {d}%", .{ slot, display.id, width, height, @as(i32, @intFromFloat(@round(stored.zoom * 100.0))) });
    return true;
}

// Ctrl+Shift+H：收起或显示全部贴图窗。
pub fn pinToggleAll(_: ?*anyopaque) callconv(.c) void {
    var count: usize = 0;
    for (&pins) |*entry| {
        if (entry.* != null) count += 1;
    }
    if (count == 0) {
        std.log.warn("没有贴图窗可以切换显隐", .{});
        return;
    }
    hidden = !hidden;
    for (&pins, 0..) |*entry, slot| {
        const pin = if (entry.*) |*open| open else continue;
        pin.visible = !hidden;
        _ = sendVisible(slot, pin.visible);
        if (pin.visible) {
            _ = render(slot);
        }
    }
    if (hidden) {
        std.log.info("已隐藏全部贴图窗：{d} 个", .{count});
    } else {
        std.log.info("已显示全部贴图窗：{d} 个", .{count});
    }
}

// 关闭全部贴图窗。
pub fn pinCloseAll(_: ?*anyopaque) callconv(.c) void {
    var closed: usize = 0;
    for (&pins, 0..) |*entry, slot| {
        const pin = entry.* orelse continue;
        if (pin.window_id != 0) _ = sendDestroy(slot, pin.window_id);
        dropPin(slot);
        closed += 1;
    }
    clearPendingSurfaces();
    hidden = false;
    std.log.info("已关闭 {d} 个贴图窗", .{closed});
}

// 贴图编辑器（覆盖窗里编辑贴图）跟着拖动走：移动该屏的覆盖窗。
pub fn pinMoveEditor(_: ?*anyopaque, dx: i32, dy: i32) callconv(.c) bool {
    const display_index = activeDisplayIndex() orelse {
        std.log.err("贴图编辑：没有正在抓取的显示，无法移动覆盖窗", .{});
        return false;
    };
    const slot = state.display_infos[display_index];
    if (slot.overlay_window_id == 0) {
        std.log.err("贴图编辑：显示 {d} 没有覆盖窗编号", .{display_index});
        return false;
    }
    const target = types.Rect{
        .left = dx,
        .top = dy,
        .right = slot.width + dx,
        .bottom = slot.height + dy,
    };
    var buffer: [256]u8 = undefined;
    const json = std.fmt.bufPrint(&buffer, "{{\"windowId\":{d},\"rect\":[{d},{d},{d},{d}]}}", .{
        slot.overlay_window_id, target.left, target.top, target.right, target.bottom,
    }) catch return false;
    if (!state.callHost("setWindowRect", json, overlayReply, null)) {
        std.log.err("发出覆盖窗 setWindowRect 失败：{s}", .{json});
        return false;
    }
    return true;
}

fn overlayReply(ok: bool, json: []const u8, _: ?*anyopaque) void {
    if (!ok) std.log.err("移动覆盖窗失败：{s}", .{json});
}

// 正在抓取的显示序号：核心把显示序号放在贴图编辑的覆盖窗里，这里取活动的那一个。
fn activeDisplayIndex() ?usize {
    var found: ?usize = null;
    for (state.display_infos, 0..) |slot, i| {
        if (slot.width <= 0 or slot.height <= 0) continue;
        if (slot.overlay_window_id == 0) continue;
        if (found != null) return null;
        found = i;
    }
    return found;
}

// 贴剪贴板：图像优先，没有图像时按设置把文字排成卡片（排字能力还没有接）。
pub fn pinClipboard(_: ?*anyopaque, notify_failure: bool) callconv(.c) void {
    const read_image = state.clipboard_read_image orelse {
        std.log.err("贴剪贴板：剪贴板读取还没有接线（clipboard.zig 没有挂上）", .{});
        if (notify_failure) notifyFailure("剪贴板读取不可用");
        return;
    };
    if (read_image()) |clip| {
        defer allocator.free(clip.pixels);
        if (clip.width <= 0 or clip.height <= 0) {
            std.log.err("贴剪贴板：剪贴板图像的尺寸不合法 {d}x{d}", .{ clip.width, clip.height });
            if (notify_failure) notifyFailure("剪贴板图像无效");
            return;
        }
        const target = pointerTarget();
        const zoom: f32 = 1.0;
        const width_px: i32 = @max(8, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(clip.width)) * zoom))));
        const height_px: i32 = @max(8, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(clip.height)) * zoom))));
        const left = target.x - @divTrunc(width_px, 2);
        const top = target.y - @divTrunc(height_px, 2);
        const frame = types.Rect{ .left = left, .top = top, .right = left + width_px, .bottom = top + height_px };
        if (!pinCreate(null, 0, frame, clip.pixels.ptr, clip.width, clip.height, clip.width)) {
            std.log.err("贴剪贴板：创建贴图窗失败", .{});
            if (notify_failure) notifyFailure("贴图创建失败");
        }
        return;
    }
    const read_text = state.clipboard_read_text orelse {
        std.log.err("贴剪贴板：剪贴板文本读取还没有接线（clipboard.zig 没有挂上）", .{});
        if (notify_failure) notifyFailure("剪贴板读取不可用");
        return;
    };
    if (read_text()) |text| {
        defer allocator.free(text);
        // 把文字排成卡片需要核心的文字排版，平台层没有这份能力。
        std.log.err("贴剪贴板：剪贴板里是文字（{d} 字节），文字卡片贴图暂不支持", .{text.len});
        if (notify_failure) notifyFailure("暂不支持把剪贴板文字贴成图片");
        return;
    }
    std.log.warn("贴剪贴板：剪贴板里没有可贴的图像或文字", .{});
    if (notify_failure) notifyFailure("剪贴板里没有可贴的内容");
}

// 剪贴板贴图的落点：指针位置，取不到就用默认屏幕中心。
fn pointerTarget() types.Point {
    var display_id: i32 = 0;
    var x: f64 = 0.0;
    var y: f64 = 0.0;
    if (OH_Input_GetPointerLocation(&display_id, &x, &y) == 0) {
        return .{ .x = @intFromFloat(@round(x)), .y = @intFromFloat(@round(y)) };
    }
    std.log.warn("取不到指针位置，剪贴板贴图放在默认屏幕中心", .{});
    var width: i32 = 0;
    var height: i32 = 0;
    if (OH_NativeDisplayManager_GetDefaultDisplayWidth(&width) != 0 or
        OH_NativeDisplayManager_GetDefaultDisplayHeight(&height) != 0) return .{ .x = 0, .y = 0 };
    return .{ .x = @divTrunc(width, 2), .y = @divTrunc(height, 2) };
}

// 快速保存：整屏或最上层窗口，走核心的快速保存入口。
pub fn quickSave(window_only: bool) callconv(.c) void {
    const display = displayFor(0) orelse {
        std.log.err("快速保存：取不到默认屏幕", .{});
        return;
    };
    var area: ?types.Rect = null;
    if (window_only) {
        area = topmostWindow(display);
        if (area == null) {
            std.log.warn("快速保存窗口：没有取到最上层窗口，改为保存整屏", .{});
        }
    }
    const saved = snip_core_quick_save_display(@intCast(display.id), if (area) |rect| &rect else null);
    if (!saved) {
        std.log.err("快速保存失败（屏幕 {d}，窗口范围 {s}）", .{ display.id, if (area == null) "整屏" else "最上层窗口" });
    }
}

// 最上层的可见窗口矩形（屏幕坐标），取不到返回 null。
fn topmostWindow(display: Display) ?types.Rect {
    var list: [*]WindowRect = undefined;
    var count: usize = 0;
    if (OH_WindowManager_GetAllWindowLayoutInfoList(@intCast(display.id), &list, &count) != 0 or count == 0) return null;
    defer OH_WindowManager_ReleaseAllWindowLayoutInfoList(list);
    const first = list[0];
    if (first.width == 0 or first.height == 0) return null;
    // 核心的快速保存按屏幕局部坐标裁剪，这里减掉屏幕原点。
    return .{
        .left = first.pos_x - display.bounds.left,
        .top = first.pos_y - display.bounds.top,
        .right = first.pos_x - display.bounds.left + @as(i32, @bitCast(first.width)),
        .bottom = first.pos_y - display.bounds.top + @as(i32, @bitCast(first.height)),
    };
}

// ---- surface 生命周期（platform.zig 按 kind 分派） --------------------------

// ArkTS 交出贴图窗的 surface：接上后立刻出第一帧。
pub fn attachSurface(surface_id: []const u8, window_id: u32) bool {
    const attached = surface.Surface.attach(surface_id) orelse return false;
    if (findSlotByWindow(window_id)) |slot| {
        if (pins[slot]) |*pin| {
            if (pin.surf) |*old| old.detach();
            pin.surf = attached;
            std.log.info("贴图 {d} 接到 surface {s}（windowId={d}）", .{ slot, surface_id, window_id });
            _ = render(slot);
            return true;
        }
    }
    // 建窗答复还没到，先存着，等 windowId 到手再接。
    if (storePendingSurface(window_id, attached)) return true;
    var stale = attached;
    stale.detach();
    std.log.err("贴图 surface {s} 找不到对应的贴图窗 windowId={d}", .{ surface_id, window_id });
    return false;
}

fn storePendingSurface(window_id: u32, attached: surface.Surface) bool {
    for (&pending_surfaces) |*entry| {
        if (entry.* != null) continue;
        entry.* = .{ .window_id = window_id, .surf = attached };
        return true;
    }
    return false;
}

fn clearPendingSurfaces() void {
    for (&pending_surfaces) |*entry| {
        if (entry.*) |*pending| pending.surf.detach();
        entry.* = null;
    }
}

// 贴图的 windowId 到手后，把提前交来的 surface 接上。
fn adoptPendingSurface(slot: usize) void {
    const pin = if (pins[slot]) |*p| p else return;
    if (pin.window_id == 0 or pin.surf != null) return;
    for (&pending_surfaces) |*entry| {
        const pending = entry.* orelse continue;
        if (pending.window_id != pin.window_id) continue;
        pin.surf = pending.surf;
        entry.* = null;
        _ = render(slot);
        return;
    }
}

// ArkTS 销毁贴图窗的页面：释放对应的原生窗口。
pub fn detachSurface(surface_id: []const u8) bool {
    if (findSlotBySurface(surface_id)) |slot| {
        const pin = if (pins[slot]) |*open| open else return false;
        if (pin.surf) |*s| s.detach();
        pin.surf = null;
        return true;
    }
    const id = std.fmt.parseInt(u64, surface_id, 10) catch return false;
    for (&pending_surfaces) |*entry| {
        const pending = if (entry.*) |*held| held else continue;
        if (pending.surf.surface_id != id) continue;
        pending.surf.detach();
        entry.* = null;
        return true;
    }
    return false;
}

// 贴图窗的 surface 尺寸变化：按新尺寸重画一帧。
pub fn surfaceResized(surface_id: []const u8, width: u32, height: u32) bool {
    const slot = findSlotBySurface(surface_id) orelse return false;
    const pin = if (pins[slot]) |*p| p else return false;
    pin.surface_size = .{ .width = @intCast(width), .height = @intCast(height) };
    return render(slot);
}

// 贴图窗被 ArkTS 关掉：释放这张贴图占用的像素与句柄。
pub fn windowClosed(window_id: u32) void {
    const slot = findSlotByWindow(window_id) orelse {
        std.log.debug("关闭贴图窗 windowId={d}：没有对应的贴图", .{window_id});
        return;
    };
    dropPin(slot);
}

// ---- 贴图窗的输入（input.zig 按窗口种类转过来） -----------------------------

// 按窗口种类登记的处理器：platform.zig 在 start 时登记到 state.zig 的表里。
pub fn windowHandlers() state.WindowHandlers {
    return .{ .kind = "pin", .pointer = onPointerDispatch, .key = onKeyDispatch, .paint = onPaintDispatch, .closed = onClosed };
}

// 这个窗口编号是否是某个贴图窗。
pub fn ownsWindow(target: u32) bool {
    return findSlotByWindow(target) != null;
}

fn onPointerDispatch(_: []const u8, window: u32, phase: types.PointerKind, x: i32, y: i32, button: types.Button, wheel: f32, modifiers: u32) bool {
    const event = types.PointerEvent{
        .kind = phase,
        .button = button,
        .x = x,
        .y = y,
        .wheel_delta_y = wheel,
        .modifiers = modifiers,
    };
    onPointer(window, &event);
    return true;
}

fn onKeyDispatch(_: []const u8, window: u32, event: *const types.KeyEvent) bool {
    return onKey(window, event.virtual_key, event.modifiers, event.is_down);
}

// compositor 要重画这个窗口时调它：把当前缩放后的整帧写进它给的缓冲。
fn onPaintDispatch(_: []const u8, window: u32, width: i32, height: i32, pixels: [*]u32) bool {
    const slot = findSlotByWindow(window) orelse return false;
    const pin = if (pins[slot]) |*p| p else return false;
    if (width <= 0 or height <= 0) return false;
    const needed: usize = @as(usize, @intCast(width)) * @as(usize, @intCast(height));
    const dst = pixels[0..needed];
    scaleInto(dst, width, height, pin.image, pin.width, pin.height);
    return true;
}

// 贴图窗的页面被 ArkTS 销毁：这张贴图已经不在了。
fn onClosed(_: []const u8, window: u32) void {
    if (findSlotByWindow(window)) |slot| dropPin(slot);
}

// 指针：按下选抓取角或拖动，移动时更新窗口矩形，滚轮改缩放，双击关闭。
pub fn onPointer(window_id: u32, event: *const types.PointerEvent) void {
    const slot = findSlotByWindow(window_id) orelse return;
    const pin = if (pins[slot]) |*p| p else return;
    switch (event.kind) {
        .down => {
            if (event.button == .right) {
                std.log.debug("贴图 {d} 的右键菜单还没有接（需要 ArkTS 菜单或自绘菜单）", .{slot});
                return;
            }
            if (event.button != .left) return;
            const corner = gripAt(pin, event.x, event.y);
            pin.drag_start = .{ .x = pin.frame.left + event.x, .y = pin.frame.top + event.y };
            pin.drag_frame = pin.frame;
            pin.drag_zoom = pin.zoom;
            if (corner.x == 0 or corner.y == 0) {
                pin.drag = .move;
            } else {
                pin.drag = .resize;
                pin.drag_grip = corner;
            }
        },
        .double_click => closePin(slot),
        .move => {
            if (pin.drag == .none) return;
            const at = types.Point{ .x = pin.frame.left + event.x, .y = pin.frame.top + event.y };
            const dx = at.x - pin.drag_start.x;
            const dy = at.y - pin.drag_start.y;
            if (pin.drag == .move) {
                const moved = types.Rect{
                    .left = pin.drag_frame.left + dx,
                    .top = pin.drag_frame.top + dy,
                    .right = pin.drag_frame.right + dx,
                    .bottom = pin.drag_frame.bottom + dy,
                };
                moveTo(slot, moved);
            } else {
                // 角上拖动按对角方向改变缩放，和 Windows、macOS 同一套算法。
                const w = @as(f32, @floatFromInt(pin.width)) * @as(f32, @floatFromInt(pin.drag_grip.x));
                const h = @as(f32, @floatFromInt(pin.height)) * @as(f32, @floatFromInt(pin.drag_grip.y));
                const zoom_delta = (@as(f32, @floatFromInt(dx)) * w + @as(f32, @floatFromInt(dy)) * h) / (w * w + h * h);
                const anchor = types.Point{
                    .x = if (pin.drag_grip.x > 0) pin.drag_frame.left else pin.drag_frame.right,
                    .y = if (pin.drag_grip.y > 0) pin.drag_frame.top else pin.drag_frame.bottom,
                };
                zoomTo(slot, pin.drag_zoom + zoom_delta, anchor);
            }
        },
        .up => {
            if (pin.drag == .none) return;
            pin.drag = .none;
            // 松手时补一次窗口矩形，保证最终位置和缩放都已发出。
            if (!pin.frame.equals(pin.rect_sent)) _ = sendRect(slot);
            std.log.debug("贴图 {d} 停在 [{d},{d},{d},{d}]，缩放 {d}%", .{
                slot, pin.frame.left, pin.frame.top, pin.frame.right, pin.frame.bottom, @as(i32, @intFromFloat(@round(pin.zoom * 100.0))),
            });
        },
        .wheel => {
            const delta = pin.wheel_residual + event.wheel_delta_y;
            const steps: i32 = @intFromFloat(@round(delta));
            pin.wheel_residual = delta - @as(f32, @floatFromInt(steps));
            if (steps == 0) return;
            const zoom = snip_core_pin_zoom(pin.zoom, steps, @max(pin.width, pin.height));
            zoomTo(slot, zoom, .{ .x = pin.frame.left + event.x, .y = pin.frame.top + event.y });
        },
    }
}

// 抓到窗口的哪个角：0 表示不是角（整体拖动）。
fn gripAt(pin: *const Pin, x: i32, y: i32) Grip {
    const w = pin.frame.width();
    const h = pin.frame.height();
    const gx = @min(grip, @divTrunc(w, 3));
    const gy = @min(grip, @divTrunc(h, 3));
    const left_side = x < gx;
    const right_side = x >= w - gx;
    const top_side = y < gy;
    const bottom_side = y >= h - gy;
    if (left_side and top_side) return .{ .x = 1, .y = 1 };
    if (right_side and top_side) return .{ .x = -1, .y = 1 };
    if (left_side and bottom_side) return .{ .x = 1, .y = -1 };
    if (right_side and bottom_side) return .{ .x = -1, .y = -1 };
    return .{};
}

// 把窗口矩形挪到目标位置，并把窗口矩形 op 发出去。
fn moveTo(slot: usize, target: types.Rect) void {
    const pin = if (pins[slot]) |*p| p else return;
    const clamped = keepReachable(pin, target);
    if (clamped.equals(pin.frame)) return;
    pin.frame = clamped;
    // 只挪位置，帧内容随尺寸不变，不必重画。
    _ = sendRect(slot);
}

// 以屏幕上的锚点为中心改缩放：锚点下的图像位置保持不动。
fn zoomTo(slot: usize, requested: f32, anchor: types.Point) void {
    const pin = if (pins[slot]) |*p| p else return;
    const zoom = clampZoom(pin, requested);
    const old = pin.frame;
    const next = frameForSize(pin.width, pin.height, zoom, old.left, old.top);
    if (old.width() > 0 and old.height() > 0) {
        // 锚点在窗口里的相对位置保持不变。
        const ratio_x = @as(f32, @floatFromInt(anchor.x - old.left)) / @as(f32, @floatFromInt(old.width()));
        const ratio_y = @as(f32, @floatFromInt(anchor.y - old.top)) / @as(f32, @floatFromInt(old.height()));
        const left = anchor.x - @as(i32, @intFromFloat(@round(ratio_x * @as(f32, @floatFromInt(next.width())))));
        const top = anchor.y - @as(i32, @intFromFloat(@round(ratio_y * @as(f32, @floatFromInt(next.height())))));
        pin.frame = .{ .left = left, .top = top, .right = left + next.width(), .bottom = top + next.height() };
    } else {
        pin.frame = next;
    }
    pin.zoom = zoom;
    pin.frame = keepReachable(pin, pin.frame);
    // 窗口矩形与帧内容一起更新。
    _ = sendRect(slot);
    _ = render(slot);
}

// 键盘：Esc 关闭，空格进入编辑，其他按键交给核心的贴图快捷键表。
pub fn onKey(window_id: u32, virtual_key: u32, modifiers: u32, is_down: bool) bool {
    const slot = findSlotByWindow(window_id) orelse return false;
    if (!is_down) return false;
    if (pins[slot] == null) return false;
    if (virtual_key == 27) {
        closePin(slot);
        return true;
    }
    if (virtual_key == 32 and (modifiers == 0 or modifiers == types.MOD_SHIFT)) {
        editPin(slot);
        return true;
    }
    const key_command = snip_core_pin_key(virtual_key, modifiers);
    if (key_command == 0) return false;
    return runCommand(slot, key_command);
}

// 贴图命令：1 复制、2 另存为（核心 pin_key 的编号）。
fn runCommand(slot: usize, code: u32) bool {
    const pin = if (pins[slot]) |*p| p else return false;
    const hooks = state.hooks orelse {
        std.log.err("贴图命令 {d}：平台钩子表还没有挂上", .{code});
        return false;
    };
    switch (code) {
        1 => {
            const copy = hooks.clipboard_write_image orelse {
                std.log.err("贴图复制：剪贴板写入还没有实现", .{});
                return false;
            };
            if (!copy(hooks.context, pin.image.ptr, pin.width, pin.height, pin.width)) {
                std.log.err("贴图 {d} 复制到剪贴板失败", .{slot});
                return false;
            }
            return true;
        },
        2 => {
            const save = hooks.image_save_dialog orelse {
                std.log.err("贴图另存为：保存对话框还没有实现", .{});
                return false;
            };
            if (!save(hooks.context, "", pin.image.ptr, pin.width, pin.height, pin.width)) {
                std.log.err("贴图 {d} 另存为失败", .{slot});
                return false;
            }
            return true;
        },
        else => {
            std.log.warn("贴图命令 {d} 没有对应的处理", .{code});
            return false;
        },
    }
}

// 空间键进入编辑：把贴图放进覆盖窗的编辑器，窗口先收起来。
fn editPin(slot: usize) void {
    const pin = if (pins[slot]) |*p| p else return;
    if (snip_core_is_capturing()) {
        std.log.warn("贴图 {d} 编辑：还有抓取会话在跑", .{slot});
        return;
    }
    const bounds = pin.display_bounds;
    if (bounds.is_empty()) {
        std.log.err("贴图 {d} 编辑：不知道所在屏幕的矩形", .{slot});
        return;
    }
    // 核心按屏幕局部坐标计算编辑框，窗口矩形减去屏幕原点。
    const view = types.Rect{
        .left = pin.frame.left - bounds.left,
        .top = pin.frame.top - bounds.top,
        .right = pin.frame.right - bounds.left,
        .bottom = pin.frame.bottom - bounds.top,
    };
    const frame = snip_core_pin_frame(view, bounds.width(), bounds.height());
    if (!snip_core_pin_edit(frame)) {
        std.log.err("贴图 {d} 进入编辑失败", .{slot});
        return;
    }
    pin.visible = false;
    _ = sendVisible(slot, false);
}

// 关闭一个贴图：先让 ArkTS 销毁窗口，再释放本地的像素。
fn closePin(slot: usize) void {
    const pin = pins[slot] orelse return;
    if (pin.window_id != 0) _ = sendDestroy(slot, pin.window_id);
    dropPin(slot);
}

// ---- 贴图菜单命令（ArkTS 的贴图菜单或输入层调用） ---------------------------

// 变换贴图：核心的 snip_core_pin_transform 换掉原图，窗口按新尺寸重画。
pub fn transformPin(window_id: u32, op: u32) bool {
    const slot = findSlotByWindow(window_id) orelse {
        std.log.err("变换贴图：找不到 windowId={d}", .{window_id});
        return false;
    };
    const pin = if (pins[slot]) |*p| p else return false;
    if (op < 1 or op > 4) {
        std.log.err("变换贴图：操作编号 {d} 不合法", .{op});
        return false;
    }
    const count: usize = @as(usize, @intCast(pin.width)) * @as(usize, @intCast(pin.height));
    const turned = allocator.alloc(u32, count) catch {
        std.log.err("变换贴图：分配 {d} 像素失败", .{count});
        return false;
    };
    if (!snip_core_pin_transform(turned.ptr, pin.image.ptr, pin.width, pin.height, op)) {
        allocator.free(turned);
        std.log.err("变换贴图 {d}：核心拒绝了操作 {d}", .{ slot, op });
        return false;
    }
    allocator.free(pin.image);
    pin.image = turned;
    if (op == 1 or op == 2) {
        const old = pin.width;
        pin.width = pin.height;
        pin.height = old;
    }
    // 以原窗口中心为准放回新尺寸，转 90 度后也只是换了宽高。
    const center_x = pin.frame.left + @divTrunc(pin.frame.width(), 2);
    const center_y = pin.frame.top + @divTrunc(pin.frame.height(), 2);
    const sized = frameForSize(pin.width, pin.height, pin.zoom, 0, 0);
    const left = center_x - @divTrunc(sized.width(), 2);
    const top = center_y - @divTrunc(sized.height(), 2);
    pin.frame = keepReachable(pin, .{ .left = left, .top = top, .right = left + sized.width(), .bottom = top + sized.height() });
    _ = sendRect(slot);
    _ = render(slot);
    return true;
}

// 恢复原始尺寸并把窗口放回屏幕内。
pub fn resetZoom(window_id: u32) bool {
    const slot = findSlotByWindow(window_id) orelse return false;
    const pin = if (pins[slot]) |*p| p else return false;
    zoomTo(slot, 1.0, .{ .x = pin.frame.left, .y = pin.frame.top });
    return true;
}

// 在「默认置顶」与当前贴图之间切换置顶。
pub fn toggleTopmost(window_id: u32) bool {
    const slot = findSlotByWindow(window_id) orelse return false;
    const pin = if (pins[slot]) |*p| p else return false;
    pin.topmost = !pin.topmost;
    _ = sendTopmost(slot, pin.topmost);
    return true;
}

// 关闭指定窗口的贴图。
pub fn closeWindow(window_id: u32) void {
    if (findSlotByWindow(window_id)) |slot| closePin(slot);
}

// ---- 进程状态 --------------------------------------------------------------

// 核心关闭时释放全部贴图占用的资源。
pub fn shutdown() void {
    for (&pins, 0..) |*entry, slot| {
        if (entry.* == null) continue;
        dropPin(slot);
    }
    clearPendingSurfaces();
    hidden = false;
}

// 贴图命令的编号：1 复制、2 另存为、3 编辑、4 恢复原始尺寸、5 切换置顶、
// 6 关闭这张贴图、7 关闭全部贴图、20 顺时针旋转、21 逆时针旋转、
// 22 水平翻转、23 垂直翻转。贴图窗的菜单与快捷键都走这里。
pub fn command(window_id: u32, code: u32) bool {
    switch (code) {
        1, 2 => {
            const slot = findSlotByWindow(window_id) orelse return false;
            return runCommand(slot, code);
        },
        3 => {
            const slot = findSlotByWindow(window_id) orelse return false;
            editPin(slot);
            return true;
        },
        4 => return resetZoom(window_id),
        5 => return toggleTopmost(window_id),
        6 => {
            const slot = findSlotByWindow(window_id) orelse return false;
            closePin(slot);
            return true;
        },
        7 => {
            pinCloseAll(null);
            return true;
        },
        20...23 => return transformPin(window_id, code - 19),
        else => {
            std.log.err("贴图命令 {d} 不认识", .{code});
            return false;
        },
    }
}

// 贴图菜单里的标签文字走核心的翻译，菜单由 ArkTS 侧绘制。
pub fn label(code: u32, buffer: *[32]u8) void {
    snip_core_pin_label(code, buffer);
}

// 贴图默认置顶的开关写回配置（菜单里的「默认置顶」）。
pub fn setDefaultTopmost(top: bool) void {
    snip_core_pin_default(top);
}

comptime {
    if (@sizeOf(NativeSettings) != 44) @compileError("NativeSettings 的布局与 snip_settings_t 不一致");
}

// ---- 测试 ------------------------------------------------------------------

test "窗口矩形随缩放变化，最小 8 像素" {
    const rect = frameForSize(100, 50, 2.0, 10, 20);
    try std.testing.expectEqual(@as(i32, 10), rect.left);
    try std.testing.expectEqual(@as(i32, 20), rect.top);
    try std.testing.expectEqual(@as(i32, 210), rect.right);
    try std.testing.expectEqual(@as(i32, 120), rect.bottom);
    const tiny = frameForSize(4, 4, 0.05, 0, 0);
    try std.testing.expectEqual(@as(i32, 8), tiny.width());
    try std.testing.expectEqual(@as(i32, 8), tiny.height());
}

test "缩放上限受单边与总像素约束" {
    var pin = Pin{ .width = 1000, .height = 800 };
    try std.testing.expectApproxEqAbs(@as(f32, 4.5795), clampZoom(&pin, 16.0), 0.01);
    pin.width = 4000;
    pin.height = 4000;
    try std.testing.expectApproxEqAbs(@as(f32, 1.024), clampZoom(&pin, 4.0), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0.05), clampZoom(&pin, 0.001), 0.0001);
}

test "同尺寸渲染按原样拷贝" {
    const src = [_]u32{ 0xFF0000FF, 0xFF00FF00, 0xFFFF0000, 0xFFFFFFFF };
    var dst: [4]u32 = undefined;
    scaleInto(&dst, 2, 2, &src, 2, 2);
    try std.testing.expectEqualSlices(u32, &src, &dst);
}

test "缩放渲染保留纯色图像" {
    const src = [_]u32{ 0xFF203040, 0xFF203040, 0xFF203040, 0xFF203040, 0xFF203040, 0xFF203040 };
    var dst: [24]u32 = undefined;
    scaleInto(&dst, 6, 4, &src, 3, 2);
    for (dst) |pixel| try std.testing.expectEqual(@as(u32, 0xFF203040), pixel);
}

test "抓取角只在窗口四角" {
    const pin = Pin{ .frame = .{ .left = 0, .top = 0, .right = 200, .bottom = 100 } };
    try std.testing.expectEqual(Grip{ .x = 1, .y = 1 }, gripAt(&pin, 2, 2));
    try std.testing.expectEqual(Grip{ .x = -1, .y = 1 }, gripAt(&pin, 197, 3));
    try std.testing.expectEqual(Grip{ .x = 1, .y = -1 }, gripAt(&pin, 3, 97));
    try std.testing.expectEqual(Grip{ .x = -1, .y = -1 }, gripAt(&pin, 197, 97));
    try std.testing.expectEqual(Grip{}, gripAt(&pin, 100, 50));
    try std.testing.expectEqual(Grip{}, gripAt(&pin, 2, 50));
}

test "窗口被挪回屏幕内至少留出抓取边" {
    const pin = Pin{ .display_bounds = .{ .left = 0, .top = 0, .right = 1000, .bottom = 600 } };
    // 屏幕右边之外只留一个抓取边的宽度，和 macOS、Windows 的算法一致。
    const far = keepReachable(&pin, .{ .left = 5000, .top = 4000, .right = 5100, .bottom = 4100 });
    try std.testing.expectEqual(@as(i32, 1000 + (100 - grip)), far.right);
    try std.testing.expectEqual(@as(i32, 600 + (100 - grip)), far.bottom);
    const near = keepReachable(&pin, .{ .left = -300, .top = -50, .right = -200, .bottom = 50 });
    try std.testing.expectEqual(@as(i32, grip), near.right);
    try std.testing.expectEqual(@as(i32, -50), near.top);
}
