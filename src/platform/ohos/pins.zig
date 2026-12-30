//
// pins.zig
//
// 贴图窗：窗口、图像变换、缩放与菜单命令的平台实现。
//

const std = @import("std");
const types = @import("sniplite_types");
const state = @import("state.zig");
const compositor = @import("compositor.zig");
const sys = @import("sys.zig");
// 文字卡片贴图用 text.zig 的排版与画布绘制能力。
const text = @import("text.zig");
const image_io = @import("image.zig");
const native_menu = @import("native_menu_wrapper");
const ui_thread = @import("ui_thread.zig");

const allocator = std.heap.c_allocator;

// 同时在场的贴图上限。
const max_pins = 8;

// 一帧贴图的尺寸上限：整帧一次提交，超出就收紧缩放。
const max_frame_side: i32 = 8192;
const max_frame_pixels: usize = 16 * 1024 * 1024;

// 角上用来缩放贴图的抓取边长（物理像素）。
const grip: i32 = 8;
// OHOS 轴值每个滚轮刻度约 30，贴图缩放与透明度按刻度累计。
const wheel_notch_degrees: f32 = 30.0;

// 核心导出的贴图与保存入口。
extern "c" fn snip_core_pin_transform(dst: [*]u32, src: [*]const u32, width: i32, height: i32, op: u32) bool;
extern "c" fn snip_core_pin_zoom(current: f32, steps: i32, longest: i32) f32;
extern "c" fn snip_core_pin_frame(view: types.Rect, width: i32, height: i32) types.Rect;
extern "c" fn snip_core_pin_edit(frame: types.Rect) bool;
extern "c" fn snip_core_pin_key(key: u32, modifiers: u32) u32;
extern "c" fn snip_core_pin_label(command: u32, label: *[32]u8) void;
extern "c" fn snip_core_pin_default(top: bool) void;
extern "c" fn snip_core_pin_ocr(pixels: [*]const u32, width: i32, height: i32) bool;
extern "c" fn snip_core_pin_qr(pixels: [*]const u32, width: i32, height: i32) bool;
extern "c" fn snip_core_quick_save_display(display_id: i32, area: ?*const types.Rect) bool;
extern "c" fn snip_core_is_capturing() bool;
extern "c" fn snip_core_on_action(action: c_int) void;
extern "c" fn snip_core_translate(english: [*:0]const u8) [*:0]const u8;

// 设置窗打开动作（SNIP_ACTION_OPEN_SETTINGS，include/snip_types.h）。
const open_settings_action: c_int = 8;

// ---- host op 的请求编号编码 -------------------------------------------------

// 异步 op 的上下文只带 op 种类与贴图槽位，编码成一个非零整数当指针传。
const Op = enum(u8) {
    create_window = 1,
    destroy_window = 2,
    set_window_rect = 3,
    set_window_visible = 4,
    set_window_topmost = 5,
};

fn tag(op: Op, slot: usize, generation: u32) ?*anyopaque {
    const raw = (@as(usize, generation) << 16) | (@as(usize, @intFromEnum(op)) << 8) | (slot + 1);
    return @ptrFromInt(raw);
}

const Tag = struct { op: Op, slot: usize, generation: u32 };

fn untag(ctx: ?*anyopaque) ?Tag {
    const raw = @intFromPtr(ctx orelse return null);
    const slot = raw & 0xFF;
    if (slot == 0 or slot > max_pins) return null;
    const op_raw = (raw >> 8) & 0xFF;
    if (op_raw == 0 or op_raw > @intFromEnum(Op.set_window_topmost)) return null;
    return .{ .op = @enumFromInt(@as(u8, @intCast(op_raw))), .slot = slot - 1, .generation = @intCast(raw >> 16) };
}

// ---- 贴图表 ---------------------------------------------------------------

const Grip = struct { x: i32 = 0, y: i32 = 0 };

const Pin = struct {
    // createWindow 返回的窗口编号；0 表示还在等建窗的答复。
    window_id: u32 = 0,
    display_id: u64 = 0,
    // 所在屏幕的矩形（屏幕局部坐标，物理像素），空表示未知，此时不限制拖动范围。
    display_bounds: types.Rect = .{},
    // 所在屏幕在桌面里的原点，用于把全局指针坐标换算成屏幕局部坐标。
    display_left: i32 = 0,
    display_top: i32 = 0,
    // 所在屏幕的像素密度；菜单锚点与可用区域按它换算成屏幕 vp。
    display_scale: f32 = 0.0,
    // 原图（后续变换后的图也存回这里），所有权归本表。
    image: []u32 = &.{},
    width: i32 = 0,
    height: i32 = 0,
    zoom: f32 = 1.0,
    // 最近一次发给宿主的贴图光标样式编号；-1 表示还没发过。
    cursor_style: i32 = -1,
    menu: ?native_menu.Menu = null,
    // 窗口在屏幕上的矩形。
    frame: types.Rect = .{},
    topmost: bool = false,
    visible: bool = true,
    // 拖动状态。
    drag: enum { none, move, resize } = .none,
    drag_start: types.Point = .{},
    drag_frame: types.Rect = .{},
    drag_zoom: f32 = 1.0,
    drag_grip: Grip = .{},
    // 滚轮累计的小数余量。
    wheel_residual: f32 = 0.0,
    // 图像透明度百分比（10..100），Ctrl/Alt+滚轮调整。
    opacity: u8 = 100,
    opacity_residual: f32 = 0.0,
    // 状态徽标：文字、清除时刻与唯一编号。
    badge: [96]u8 = @splat(0),
    badge_len: usize = 0,
    badge_waiting: bool = false,
    badge_serial: u64 = 0,
    badge_until_ms: f64 = 0.0,
    // 菜单锚点；旋转与翻转子菜单是独立菜单对象，点击下标不会和父菜单混在一起。
    menu_anchor: native_menu.Anchor = .{ .x = 0, .y = 0 },
    submenu: ?native_menu.Menu = null,
    pending_transform_row: ?usize = null,
    // 还有一个 setWindowRect 在等答复，以及最近一次发出的目标矩形。
    rect_pending: bool = false,
    rect_sent: types.Rect = .{},
    // 每次占用槽位递增，用来忽略上次贴图晚到的 host op 答复。
    generation: u32 = 0,
};

var pins: [max_pins]?Pin = @splat(null);
var next_generation: u32 = 0;
var badge_serial_counter: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);

fn nextPinGeneration() u32 {
    next_generation +%= 1;
    if (next_generation == 0) next_generation = 1;
    return next_generation;
}

// 所有贴图当前是否被 Ctrl+Shift+H 收起来。
var hidden: bool = false;
// 正在覆盖窗里编辑的贴图槽位；确认时替换图像，取消时恢复显示。
var editing_pin: ?usize = null;
// 贴图编辑时覆盖窗相对屏幕原点的位移（屏幕局部物理像素）。
var edit_shift: types.Point = .{};

// 托盘菜单显示「显示所有贴图」还是「隐藏所有贴图」。
pub fn isHidden() bool {
    return hidden;
}

fn clearMenus(pin: *Pin) void {
    if (pin.menu) |*menu| {
        menu.deinit();
        pin.menu = null;
    }
    if (pin.submenu) |*menu| {
        menu.deinit();
        pin.submenu = null;
    }
}

fn freePin(pin: *Pin) void {
    clearMenus(pin);
    if (pin.image.len != 0) allocator.free(pin.image);
    pin.* = .{};
}

fn dropPin(slot: usize) void {
    if (editing_pin == slot) editing_pin = null;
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

// ---- 几何与缩放 -----------------------------------------------------------

// 显示序号对应的系统屏幕：抓屏登记过就用登记项，否则只有默认屏幕可查。
const Display = struct { id: u64, left: i32 = 0, top: i32 = 0, bounds: types.Rect };

fn displayFor(index: i32) ?Display {
    // 抓屏登记过（尺寸非零）就用登记项；主屏的 displayId 可以是 0。
    if (state.displayInfo(index)) |info| {
        return .{
            .id = info.id,
            .left = info.left,
            .top = info.top,
            .bounds = .{ .left = 0, .top = 0, .right = info.width, .bottom = info.height },
        };
    }
    if (index != 0) {
        std.log.err("显示 {d} 没有登记 displayId，无法放置贴图窗", .{index});
        return null;
    }
    const main = state.defaultDisplay();
    if (main.width <= 0 or main.height <= 0) return null;
    return .{ .id = main.id, .bounds = .{ .left = 0, .top = 0, .right = main.width, .bottom = main.height } };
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

// 贴图内容或几何变了：让 compositor 按 paint 回调重画并呈现这个窗口。
fn refreshSlot(slot: usize) void {
    const pin = if (pins[slot]) |*p| p else return;
    if (pin.window_id == 0 or !pin.visible) return;
    compositor.refreshWindow(pin.window_id);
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

// 预乘 BGRA：按百分比缩放四个通道，alpha 与颜色一起变小。
fn applyOpacity(pixels: []u32, percent: u8) void {
    if (percent >= 100) return;
    const factor: u32 = percent;
    for (pixels) |*pixel| {
        const value = pixel.*;
        var out: u32 = 0;
        inline for (0..4) |channel| {
            const shift: u5 = @intCast(channel * 8);
            const byte = (value >> shift) & 0xFF;
            const scaled = (byte * factor + 50) / 100;
            out |= (scaled & 0xFF) << shift;
        }
        pixel.* = out;
    }
}

const badge_ms: u64 = 900;
const badge_font_dip: f32 = 12.0;
const badge_padding_dip: f32 = 6.0;
const badge_background: u32 = 0x202020;
const badge_text_argb: u32 = 0xFFFFFFFF;

// 徽标定时器：每个贴图同一时间最多一个等待线程，重复设置只延后截止时刻。
fn badgeWait(key: usize, delay_ms: u64) void {
    state.sleepMs(delay_ms);
    if (!ui_thread.post(badgeExpiredOnUi, @ptrFromInt(key))) {
        std.log.err("贴图徽标定时器投递 UI 线程失败", .{});
    }
}

fn badgeExpiredOnUi(data: ?*anyopaque) callconv(.c) void {
    const raw = @intFromPtr(data orelse return);
    const slot = raw & 0x7;
    if (slot >= max_pins) return;
    const serial: u64 = @intCast(raw >> 3);
    const pin = if (pins[slot]) |*p| p else return;
    if (!pin.badge_waiting or pin.badge_serial != serial) return;
    const remaining = pin.badge_until_ms - state.monotonicMs();
    if (remaining > 0.0) {
        const delay_ms: u64 = @intFromFloat(@ceil(remaining));
        const thread = std.Thread.spawn(.{}, badgeWait, .{ raw, delay_ms }) catch |err| {
            std.log.err("贴图徽标定时器起线程失败（{t}），立即清除", .{err});
            pin.badge_len = 0;
            pin.badge_waiting = false;
            refreshSlot(slot);
            return;
        };
        thread.detach();
        return;
    }
    pin.badge_len = 0;
    pin.badge_waiting = false;
    refreshSlot(slot);
}

fn clearBadge(pin: *Pin) void {
    pin.badge_len = 0;
    pin.badge_waiting = false;
}

fn setBadge(slot: usize, message: []const u8) void {
    const pin = if (pins[slot]) |*p| p else return;
    if (message.len == 0) return;
    var len = message.len;
    if (len >= pin.badge.len) {
        len = pin.badge.len - 1;
        while (len > 0 and (message[len] & 0xC0) == 0x80) len -= 1;
    }
    @memcpy(pin.badge[0..len], message[0..len]);
    pin.badge[len] = 0;
    pin.badge_len = len;
    pin.badge_until_ms = state.monotonicMs() + @as(f64, @floatFromInt(badge_ms));
    if (!pin.badge_waiting) {
        pin.badge_waiting = true;
        const serial = badge_serial_counter.fetchAdd(1, .monotonic) + 1;
        pin.badge_serial = serial;
        const key: usize = @intCast((serial << 3) | @as(u64, @intCast(slot)));
        const thread = std.Thread.spawn(.{}, badgeWait, .{ key, badge_ms }) catch |err| {
            std.log.err("贴图徽标定时器起线程失败（{t}），立即清除", .{err});
            pin.badge_len = 0;
            pin.badge_waiting = false;
            refreshSlot(slot);
            return;
        };
        thread.detach();
    }
    refreshSlot(slot);
}

// 把翻译后的「Opacity %d%%」替换成实际百分比；支持 %% 与 %d 两种占位。
fn formatOpacity(out: *[64]u8, percent: u8) ?[]const u8 {
    const format = tr(snip_core_translate("Opacity %d%%"));
    var digits_buf: [4]u8 = undefined;
    const digits = std.fmt.bufPrint(&digits_buf, "{d}", .{percent}) catch return null;
    var n: usize = 0;
    var i: usize = 0;
    while (i < format.len) : (i += 1) {
        if (format[i] == '%' and i + 1 < format.len) {
            const spec = format[i + 1];
            if (spec == 'd') {
                if (n + digits.len >= out.len) return null;
                @memcpy(out[n .. n + digits.len], digits);
                n += digits.len;
                i += 1;
                continue;
            }
            if (spec == '%') {
                if (n + 1 >= out.len) return null;
                out[n] = '%';
                n += 1;
                i += 1;
                continue;
            }
        }
        if (n + 1 >= out.len) return null;
        out[n] = format[i];
        n += 1;
    }
    return out[0..n];
}

// 在贴图左上角画深底白字徽标，字号与留白跟屏幕密度走。
fn drawBadge(pixels: [*]u32, width: i32, height: i32, message: []const u8, display_scale: f32) void {
    const scale = if (display_scale > 0.0) display_scale else state.uiScale();
    const font = types.Font{
        .pixel_size = @max(1.0, badge_font_dip * scale),
        .bold = false,
        .monospace = false,
        .italic = false,
        .family = null,
    };
    const measured = text.measure(&font, message);
    if (measured.width <= 0 or measured.height <= 0) return;
    const pad: i32 = @intFromFloat(@round(badge_padding_dip * scale));
    const pad_x = @max(1, pad);
    const pad_y = @max(1, @divTrunc(pad, 2));
    const badge_w = @min(width, measured.width + pad_x * 2);
    const badge_h = @min(height, measured.height + pad_y * 2);
    if (badge_w <= 0 or badge_h <= 0) return;
    const frame = text.beginFrame(pixels, width, height) orelse return;
    defer text.endFrame(frame);
    text.fillRect(frame.canvas, 0, 0, @floatFromInt(badge_w), @floatFromInt(badge_h), badge_background);
    const x = @max(0, @divTrunc(badge_w - measured.width, 2));
    const y = @max(0, @divTrunc(badge_h - measured.height, 2));
    _ = text.drawText(frame.canvas, &font, message, badge_text_argb, @floatFromInt(x), @floatFromInt(y), @floatFromInt(measured.width));
}

// ---- host op --------------------------------------------------------------

fn sendCreate(slot: usize, pin: *const Pin) bool {
    if (!state.sendCreateWindow("pin", pin.display_id, pin.frame, false, pin.topmost, !hidden, hostReply, tag(.create_window, slot, pin.generation))) {
        std.log.err("发出贴图 createWindow 失败", .{});
        return false;
    }
    return true;
}

// 发一次窗口矩形更新；已经有一个在等答复时只记下目标，等答复回来再补发。
fn sendRect(slot: usize) bool {
    const pin = if (pins[slot]) |*p| p else return false;
    if (pin.window_id == 0) return true;
    if (pin.rect_pending) return true;
    if (!state.sendWindowRect(pin.window_id, pin.frame, hostReply, tag(.set_window_rect, slot, pin.generation))) {
        std.log.err("发出贴图 setWindowRect 失败", .{});
        return false;
    }
    pin.rect_pending = true;
    pin.rect_sent = pin.frame;
    return true;
}

fn sendVisible(slot: usize, visible: bool) bool {
    const pin = if (pins[slot]) |*p| p else return false;
    if (pin.window_id == 0) return false;
    if (!state.sendWindowVisible(pin.window_id, visible, hostReply, tag(.set_window_visible, slot, pin.generation))) {
        std.log.err("发出贴图 setWindowVisible 失败", .{});
        return false;
    }
    return true;
}

fn sendTopmost(slot: usize, topmost: bool) bool {
    const pin = if (pins[slot]) |*p| p else return false;
    if (pin.window_id == 0) return false;
    if (!state.sendWindowTopmost(pin.window_id, topmost, hostReply, tag(.set_window_topmost, slot, pin.generation))) {
        std.log.err("发出贴图 setWindowTopmost 失败", .{});
        return false;
    }
    return true;
}

fn sendDestroy(slot: usize, window_id: u32, generation: u32) bool {
    if (!state.sendDestroyWindow(window_id, hostReply, tag(.destroy_window, slot, generation))) {
        std.log.err("发出贴图 destroyWindow 失败", .{});
        return false;
    }
    return true;
}

fn notifyFailure(message: []const u8) void {
    if (!state.sendNotify("error", message)) std.log.err("发出 notify 失败：{s}", .{message});
}


// 异步 op 的答复：按 op 种类结算请求，失败一律写 hilog。
fn hostReply(ok: bool, json: []const u8, ctx: ?*anyopaque) void {
    const t = untag(ctx) orelse {
        std.log.err("贴图请求的上下文无效", .{});
        return;
    };
    const maybe_pin = if (t.slot < max_pins) pins[t.slot] else null;
    if (maybe_pin == null or maybe_pin.?.generation != t.generation) {
        if (t.op == .create_window and ok) {
            if (state.replyWindowId(json)) |window_id| {
                std.log.warn("贴图 {d} 的旧建窗答复晚到，销毁窗口 {d}", .{ t.slot, window_id });
                _ = state.sendDestroyWindow(window_id, null, null);
            }
        }
        return;
    }
    const pin = if (pins[t.slot]) |*p| p else return;
    switch (t.op) {
        .create_window => {
            if (!ok) {
                std.log.err("创建贴图窗失败：{s}", .{json});
                dropPin(t.slot);
                return;
            }
            const window_id = state.replyWindowId(json) orelse {
                std.log.err("建窗结果里没有合法的 windowId：{s}", .{json});
                dropPin(t.slot);
                return;
            };
            pin.window_id = window_id;
            pin.visible = !hidden;
            std.log.info("贴图窗已创建 windowId={d}，窗口矩形 [{d},{d},{d},{d}]，缩放 {d}%", .{
                pin.window_id, pin.frame.left, pin.frame.top, pin.frame.right, pin.frame.bottom, @as(i32, @intFromFloat(@round(pin.zoom * 100.0))),
            });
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

fn copyImage(pixels_bgra: [*]const u32, width: i32, height: i32, stride_pixels: i32) ?[]u32 {
    const count: usize = @as(usize, @intCast(width)) * @as(usize, @intCast(height));
    const image = allocator.alloc(u32, count) catch {
        std.log.err("分配贴图图像 {d} 像素失败", .{count});
        return null;
    };
    const w: usize = @intCast(width);
    for (0..@intCast(height)) |y| {
        const src = pixels_bgra + y * @as(usize, @intCast(stride_pixels));
        @memcpy(image[y * w ..][0..w], src[0..w]);
    }
    return image;
}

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
    if (editing_pin) |edit_slot| {
        const pin = if (pins[edit_slot]) |*p| p else return false;
        const display = displayFor(display_index) orelse return false;
        if (display.id != pin.display_id) {
            std.log.err("贴图 {d} 编辑结果来自屏幕 {d}，原图在屏幕 {d}", .{ edit_slot, display.id, pin.display_id });
            return false;
        }
        if (width != pin.width or height != pin.height) {
            std.log.err("贴图 {d} 编辑结果 {d}x{d} 与原图 {d}x{d} 不一致", .{ edit_slot, width, height, pin.width, pin.height });
            return false;
        }
        const image = copyImage(pixels_bgra, width, height, stride_pixels) orelse return false;
        allocator.free(pin.image);
        pin.image = image;
        pin.generation = nextPinGeneration();
        pin.rect_pending = false;
        std.log.info("贴图 {d} 编辑结果已写回原贴图", .{edit_slot});
        return true;
    }
    const slot = for (&pins, 0..) |*entry, i| {
        if (entry.* == null) break i;
    } else {
        std.log.err("贴图数量已达上限 {d}", .{max_pins});
        return false;
    };
    const display = displayFor(display_index) orelse return false;
    const image = copyImage(pixels_bgra, width, height, stride_pixels) orelse return false;
    const generation = nextPinGeneration();
    var pin = Pin{
        .display_id = display.id,
        .display_bounds = display.bounds,
        .display_left = display.left,
        .display_top = display.top,
        .display_scale = displayDensity(display_index),
        .image = image,
        .width = width,
        .height = height,
        .topmost = sys.settings().pin_top,
        .generation = generation,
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
    // 核心给的 frame 是屏幕局部坐标，窗口矩形同样按屏幕局部坐标保存。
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
            refreshSlot(slot);
        } else {
            clearMenus(pin);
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
        if (pin.window_id != 0) _ = sendDestroy(slot, pin.window_id, pin.generation);
        dropPin(slot);
        closed += 1;
    }
    hidden = false;
    editing_pin = null;
    edit_shift = .{};
    std.log.info("已关闭 {d} 个贴图窗", .{closed});
}

// 贴剪贴板：图像优先，没有图像时按设置把文字排成卡片。
pub fn pinClipboard(_: ?*anyopaque, notify_failure: bool) callconv(.c) void {
    const read_image = state.clipboard_read_image orelse {
        std.log.err("贴剪贴板：平台层没有挂上剪贴板读取（state.clipboard_read_image 为空）", .{});
        if (notify_failure) notifyFailure(tr(snip_core_translate("Clipboard access is unavailable")));
        return;
    };
    if (read_image()) |clip| {
        defer allocator.free(clip.pixels);
        if (clip.width <= 0 or clip.height <= 0) {
            std.log.err("贴剪贴板：剪贴板图像的尺寸不合法 {d}x{d}", .{ clip.width, clip.height });
            if (notify_failure) notifyFailure(tr(snip_core_translate("Clipboard image is invalid")));
            return;
        }
        const target = pointerTarget() orelse {
            if (notify_failure) notifyFailure(tr(snip_core_translate("Could not create the pin")));
            return;
        };
        const left = target.x - @divTrunc(clip.width, 2);
        const top = target.y - @divTrunc(clip.height, 2);
        const frame = types.Rect{ .left = left, .top = top, .right = left + clip.width, .bottom = top + clip.height };
        if (!pinCreate(null, target.display_index, frame, clip.pixels.ptr, clip.width, clip.height, clip.width)) {
            std.log.err("贴剪贴板：创建贴图窗失败", .{});
            if (notify_failure) notifyFailure(tr(snip_core_translate("Could not create the pin")));
        }
        return;
    }
    const read_text = state.clipboard_read_text orelse {
        std.log.err("贴剪贴板：平台层没有挂上剪贴板文本读取（state.clipboard_read_text 为空）", .{});
        if (notify_failure) notifyFailure(tr(snip_core_translate("Clipboard access is unavailable")));
        return;
    };
    const content = read_text() orelse {
        std.log.warn("贴剪贴板：剪贴板里没有可贴的图像或文字", .{});
        if (notify_failure) notifyFailure(tr(snip_core_translate("Nothing to pin from the clipboard")));
        return;
    };
    defer allocator.free(content);
    if (!sys.settings().pin_text) {
        std.log.warn("贴剪贴板：剪贴板里只有文字（{d} 字节），设置里关掉了文字卡片贴图", .{content.len});
        if (notify_failure) notifyFailure(tr(snip_core_translate("Clipboard text pinning is disabled in Preferences")));
        return;
    }
    const target = pointerTarget() orelse {
        if (notify_failure) notifyFailure(tr(snip_core_translate("Could not create the pin")));
        return;
    };
    const card = textCard(content, target) orelse {
        std.log.warn("贴剪贴板：文字排不成卡片（{d} 字节）", .{content.len});
        if (notify_failure) notifyFailure(tr(snip_core_translate("Text too long to pin")));
        return;
    };
    defer allocator.free(card.pixels);
    const left = target.x - @divTrunc(card.width, 2);
    const top = target.y - @divTrunc(card.height, 2);
    const frame = types.Rect{ .left = left, .top = top, .right = left + card.width, .bottom = top + card.height };
    if (!pinCreate(null, target.display_index, frame, card.pixels.ptr, card.width, card.height, card.width)) {
        std.log.err("贴剪贴板：创建文字卡片贴图窗失败", .{});
        if (notify_failure) notifyFailure(tr(snip_core_translate("Could not create the pin")));
    }
}

// 剪贴板贴图的落点：指针所在的显示、屏幕坐标系里的位置与那块屏的参数。
const PinTarget = struct {
    // 显示序号（核心的 snip_display_t 下标）。
    display_index: i32,
    // 指针位置（屏幕坐标，物理像素）。
    x: i32,
    y: i32,
    // 指针所在显示的像素密度，文字卡片按它排版。
    scale: f32,
    // 显示的物理像素尺寸，文字卡片的换行宽度按它算。
    display_width: i32,
};

fn pointerTarget() ?PinTarget {
    if (sys.pointerLocation()) |pointer| {
        const pointer_id: u64 = if (pointer.display_id >= 0) @intCast(pointer.display_id) else 0;
        var display_index: i32 = 0;
        for (state.display_infos[0..state.max_session_displays], 0..) |info, i| {
            if (info.width <= 0 or info.height <= 0) continue;
            if (info.id != pointer_id) continue;
            display_index = @intCast(i);
            break;
        } else {
            std.log.err("剪贴板贴图：指针在屏幕 {d}，抓屏登记表里没有对应显示", .{pointer.display_id});
            return null;
        }
        const bounds = if (displayFor(display_index)) |display| display.bounds else types.Rect{};
        return .{
            .display_index = display_index,
            .x = @intFromFloat(@round(pointer.x)),
            .y = @intFromFloat(@round(pointer.y)),
            .scale = displayDensity(display_index),
            .display_width = bounds.width(),
        };
    }
    // 全局热键在应用没有焦点时触发，OH_Input_GetPointerLocation 会失败；没有指针时落到屏幕中心。
    const fallback = state.defaultDisplay();
    if (fallback.width <= 0 or fallback.height <= 0) {
        std.log.err("剪贴板贴图：取不到指针位置，也没有可用的屏幕尺寸", .{});
        return null;
    }
    var display_index: i32 = 0;
    var found = false;
    for (state.display_infos[0..state.max_session_displays], 0..) |info, i| {
        if (info.width <= 0 or info.height <= 0) continue;
        if (!found) {
            display_index = @intCast(i);
            found = true;
        }
        if (info.id == fallback.id) {
            display_index = @intCast(i);
            found = true;
            break;
        }
    }
    if (!found) {
        std.log.err("剪贴板贴图：取不到指针位置，抓屏登记表里没有可用显示", .{});
        return null;
    }
    const bounds = if (displayFor(display_index)) |display| display.bounds else types.Rect{};
    if (bounds.width() <= 0 or bounds.height() <= 0) return null;
    std.log.warn("剪贴板贴图：取不到指针位置，贴图落在屏幕中心", .{});
    return .{
        .display_index = display_index,
        .x = bounds.left + @divTrunc(bounds.width(), 2),
        .y = bounds.top + @divTrunc(bounds.height(), 2),
        .scale = displayDensity(display_index),
        .display_width = bounds.width(),
    };
}

// 某块显示的像素密度：抓屏登记过就用登记的缩放，否则用默认屏幕的密度。
fn displayDensity(index: i32) f32 {
    if (state.displayInfo(index)) |info| {
        if (info.scale > 0.0) return info.scale;
    }
    return state.defaultDisplay().scale;
}

// ---- 文字卡片 --------------------------------------------------------------

const TextCard = struct { pixels: []u32, width: i32, height: i32 };

// 文字卡片的字号（14 DIP）与四周留白（10 DIP），与 macOS 的卡片一致。
const card_font_dip: f32 = 14.0;
const card_padding_dip: f32 = 10.0;
// 文字卡片的限制：文本 2 万字节，单边 16000 像素，总量 3200 万像素。
const card_max_text: usize = 20000;
const card_max_side: i32 = 16000;
const card_max_pixels: i64 = 32 * 1024 * 1024;
// 卡片底色与字色（白底深字，与 macOS 一致）。
const card_background: u32 = 0xFFFFFF;
const card_text_argb: u32 = 0xFF1F1F1F;

// 把剪贴板文字排成贴图卡片：按屏幕宽度的 60%（最小 240 DIP）换行，四周留白。
// 文字全为空白、过长或排版失败时返回 null。
fn textCard(content: []const u8, target: PinTarget) ?TextCard {
    const trimmed = std.mem.trim(u8, content, " \t\r\n");
    if (trimmed.len == 0) return null;
    if (trimmed.len > card_max_text) {
        std.log.warn("文字卡片：文本 {d} 字节超出 {d} 字节上限", .{ trimmed.len, card_max_text });
        return null;
    }
    const scale = if (target.scale > 0.0) target.scale else 1.0;
    const font = types.Font{
        .pixel_size = @max(1.0, card_font_dip * scale),
        .bold = false,
        .monospace = false,
        .italic = false,
        .family = null,
    };
    const padding: i32 = @intFromFloat(@round(card_padding_dip * scale));
    // 换行宽度：屏幕宽度的 60%，最小 240 DIP。
    const wrap_width: i32 = @max(@as(i32, @intFromFloat(@round(240.0 * scale))), @divTrunc(target.display_width * 6, 10));
    if (wrap_width <= 0) {
        std.log.err("文字卡片：换行宽度不合法（{d}）", .{wrap_width});
        return null;
    }
    const used = text.measureWrapped(&font, trimmed, @floatFromInt(wrap_width));
    if (used.width <= 0 or used.height <= 0) {
        std.log.err("文字卡片：排版结果不合法（{d}x{d}）", .{ used.width, used.height });
        return null;
    }
    const width = used.width + padding * 2;
    const height = used.height + padding * 2;
    if (width > card_max_side or height > card_max_side or @as(i64, width) * @as(i64, height) > card_max_pixels) {
        std.log.warn("文字卡片：{d}x{d} 超出尺寸上限", .{ width, height });
        return null;
    }
    const pixels = allocator.alloc(u32, @as(usize, @intCast(width)) * @as(usize, @intCast(height))) catch {
        std.log.err("文字卡片：分配 {d}x{d} 像素失败", .{ width, height });
        return null;
    };
    errdefer allocator.free(pixels);
    const frame = text.beginFrame(pixels.ptr, width, height) orelse return null;
    defer text.endFrame(frame);
    text.clearFrame(frame, card_background);
    const drawn = text.drawText(frame.canvas, &font, trimmed, card_text_argb, @floatFromInt(padding), @floatFromInt(padding), @floatFromInt(wrap_width));
    if (drawn <= 0.0) {
        std.log.err("文字卡片：绘制文字失败（{d}x{d}）", .{ width, height });
        return null;
    }
    return .{ .pixels = pixels, .width = width, .height = height };
}

fn tr(english: [*:0]const u8) [:0]const u8 {
    return std.mem.span(english);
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
    if (display.id > @as(u64, @intCast(std.math.maxInt(i32)))) {
        std.log.err("快速保存：屏幕编号 {d} 超出核心的显示编号范围", .{display.id});
        return;
    }
    const saved = snip_core_quick_save_display(@intCast(display.id), if (area) |rect| &rect else null);
    if (!saved) {
        std.log.err("快速保存失败（屏幕 {d}，窗口范围 {s}）", .{ display.id, if (area == null) "整屏" else "最上层窗口" });
    }
}

// 最上层的可见窗口矩形（屏幕坐标），取不到返回 null。
fn topmostWindow(display: Display) ?types.Rect {
    const list = sys.windowLayouts(display.id) orelse return null;
    defer sys.releaseWindowLayouts(list);
    const first = list[0];
    const width: i32 = @bitCast(first.width);
    const height: i32 = @bitCast(first.height);
    if (width <= 0 or height <= 0) return null;
    // 核心的快速保存按屏幕局部坐标裁剪，这里减掉屏幕原点。
    return .{
        .left = first.pos_x - display.bounds.left,
        .top = first.pos_y - display.bounds.top,
        .right = first.pos_x - display.bounds.left + width,
        .bottom = first.pos_y - display.bounds.top + height,
    };
}

// ---- 贴图窗的输入（input.zig 按窗口种类转过来） -----------------------------

// 按窗口种类登记的处理器：platform.zig 在 start 时登记到 state.zig 的表里。
// 交换链尺寸变化后合成器会按新尺寸重画并呈现，paint 回调里直接取传入的宽高。
pub fn windowHandlers() state.WindowHandlers {
    return .{ .kind = "pin", .pointer = onPointerDispatch, .key = onKeyDispatch, .paint = onPaintDispatch, .closed = onClosed };
}

// 贴图的指针回调收到的是全局桌面坐标（compositor 按 kind 分发），下面先换算成屏幕局部坐标。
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
    return false;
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
    if (pin.opacity < 100) applyOpacity(dst, pin.opacity);
    if (pin.badge_len != 0 and state.monotonicMs() < pin.badge_until_ms) {
        drawBadge(pixels, width, height, pin.badge[0..pin.badge_len], pin.display_scale);
    }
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
    // 全局指针坐标减去屏幕在桌面里的原点；窗口矩形与抓取角判断都按屏幕局部坐标。
    const at = types.Point{ .x = event.x - pin.display_left, .y = event.y - pin.display_top };
    switch (event.kind) {
        .down => {
            if (event.button == .right) {
                const scale = if (pin.display_scale > 0.0) pin.display_scale else state.uiScale();
                if (scale > 0.0) {
                    _ = showMenuForPin(pin, @as(f32, @floatFromInt(at.x - pin.frame.left)) / scale, @as(f32, @floatFromInt(at.y - pin.frame.top)) / scale);
                }
                return;
            }
            if (event.button != .left) return;
            const corner = gripAt(pin, at.x - pin.frame.left, at.y - pin.frame.top);
            pin.drag_start = at;
            pin.drag_frame = pin.frame;
            pin.drag_zoom = pin.zoom;
            if (corner.x == 0 or corner.y == 0) {
                pin.drag = .move;
            } else {
                pin.drag = .resize;
                pin.drag_grip = corner;
            }
            updateCursor(slot, at.x - pin.frame.left, at.y - pin.frame.top);
        },
        .double_click => closePin(slot),
        .move => {
            updateCursor(slot, at.x - pin.frame.left, at.y - pin.frame.top);
            if (pin.drag == .none) return;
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
            updateCursor(slot, at.x - pin.frame.left, at.y - pin.frame.top);
            std.log.debug("贴图 {d} 停在 [{d},{d},{d},{d}]，缩放 {d}%", .{
                slot, pin.frame.left, pin.frame.top, pin.frame.right, pin.frame.bottom, @as(i32, @intFromFloat(@round(pin.zoom * 100.0))),
            });
        },
        .wheel => {
            if ((event.modifiers & (types.MOD_CTRL | types.MOD_ALT)) != 0) {
                const delta = pin.opacity_residual + event.wheel_delta_y / wheel_notch_degrees;
                const steps: i32 = @intFromFloat(@round(delta));
                pin.opacity_residual = delta - @as(f32, @floatFromInt(steps));
                if (steps == 0) return;
                const next = std.math.clamp(@as(i32, @intCast(pin.opacity)) + steps * 10, 10, 100);
                pin.opacity = @intCast(next);
                var label_buf: [64]u8 = undefined;
                if (formatOpacity(&label_buf, pin.opacity)) |label| setBadge(slot, label);
                return;
            }
            const delta = pin.wheel_residual + event.wheel_delta_y / wheel_notch_degrees;
            const steps: i32 = @intFromFloat(@round(delta));
            pin.wheel_residual = delta - @as(f32, @floatFromInt(steps));
            if (steps == 0) return;
            const zoom = snip_core_pin_zoom(pin.zoom, steps, @max(pin.width, pin.height));
            zoomTo(slot, zoom, at);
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

// 抓取角或移动区域对应的光标样式。
fn cursorForGrip(g: Grip) types.Cursor {
    if (g.x == 0 or g.y == 0) return .move;
    return if (g.x == g.y) .resize_nwse else .resize_nesw;
}

// 贴图窗的光标按抓取角与移动区域切换；拖动过程中沿用按下时的方向。
fn updateCursor(slot: usize, x: i32, y: i32) void {
    const pin = if (pins[slot]) |*p| p else return;
    if (pin.window_id == 0) return;
    const cursor: types.Cursor = if (pin.drag == .move)
        .move
    else if (pin.drag == .resize)
        cursorForGrip(pin.drag_grip)
    else
        cursorForGrip(gripAt(pin, x, y));
    const style: i32 = @intFromEnum(cursor);
    if (style == pin.cursor_style) return;
    pin.cursor_style = style;
    if (!state.sendCursor(pin.window_id, style)) std.log.warn("贴图 {d} 发出 cursor 失败", .{slot});
}

// 把窗口矩形挪到目标位置，并把窗口矩形 op 发出去。
fn moveTo(slot: usize, target: types.Rect) void {
    const pin = if (pins[slot]) |*p| p else return;
    const clamped = keepReachable(pin, target);
    if (clamped.equals(pin.frame)) return;
    pin.frame = clamped;
    // 只改窗口位置，帧内容不变，不发重画请求。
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
    _ = sendRect(slot);
    var zoom_buf: [32]u8 = undefined;
    const percent: i32 = @intFromFloat(@round(zoom * 100.0));
    if (std.fmt.bufPrint(&zoom_buf, "{d}%", .{percent})) |label| {
        setBadge(slot, label);
    } else |_| {}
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
                std.log.err("贴图复制：平台钩子表里没有 clipboard_write_image（clipboard.zig 没有挂上）", .{});
                return false;
            };
            if (!copy(hooks.context, pin.image.ptr, pin.width, pin.height, pin.width)) {
                std.log.err("贴图 {d} 复制到剪贴板失败", .{slot});
                setBadge(slot, tr(snip_core_translate("Copy failed")));
                return false;
            }
            setBadge(slot, tr(snip_core_translate("Copied")));
            return true;
        },
        2 => {
            // 保存 picker 要挂在贴图窗上；宿主拿到窗口编号才能避开隐藏的常驻覆盖窗。
            if (pin.window_id == 0) return false;
            if (image_io.saveDialogPending()) {
                std.log.warn("贴图 {d} 另存为：已经有保存对话框在等结果", .{slot});
                return false;
            }
            image_io.setSaveDoneHandler(pinSaveDone, menuContext(pin.window_id));
            if (!image_io.savePinDialog(pin.window_id, pin.image.ptr, pin.width, pin.height, pin.width)) {
                image_io.setSaveDoneHandler(null, null);
                std.log.err("贴图 {d} 另存为没有打开保存对话框", .{slot});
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

var save_dummy_pixel: u32 = 0;

// 贴图另存为完成：清掉保存结果标记并显示徽标；失败沿用 image.zig 的提示。
fn pinSaveDone(ok: bool, ctx: ?*anyopaque) void {
    image_io.setSaveDoneHandler(null, null);
    if (!ok) return;
    // image.zig 在保存完成回调后提前返回，这里把留下的保存结果取走，避免下次另存为直接复用。
    _ = image_io.imageSaveDialog(null, "", @as([*]const u32, @ptrCast(&save_dummy_pixel)), 0, 0, 0);
    const slot = findSlotByWindow(menuWindow(ctx)) orelse return;
    setBadge(slot, tr(snip_core_translate("Saved")));
}

// 空格键进入编辑：把贴图放进覆盖窗的编辑器，窗口先收起来。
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
    edit_shift = .{};
    editing_pin = slot;
    pin.visible = false;
    _ = sendVisible(slot, false);
}

// 覆盖窗内拖动贴图：按屏幕局部坐标移动覆盖窗，编辑框内的像素坐标保持不变。
pub fn pinMoveEditor(_: ?*anyopaque, dx: i32, dy: i32) callconv(.c) bool {
    const slot = editing_pin orelse return false;
    const pin = if (pins[slot]) |*p| p else return false;
    var overlay: u32 = 0;
    var width: i32 = 0;
    var height: i32 = 0;
    for (state.display_infos[0..state.max_session_displays]) |info| {
        if (info.id != pin.display_id or info.width <= 0 or info.height <= 0) continue;
        overlay = info.overlay_window_id;
        width = info.width;
        height = info.height;
        break;
    }
    if (overlay == 0 or width <= 0 or height <= 0) {
        std.log.err("贴图 {d} 编辑：屏幕 {d} 没有可用的覆盖窗", .{ slot, pin.display_id });
        return false;
    }
    const rect = types.Rect{ .left = dx, .top = dy, .right = dx + width, .bottom = dy + height };
    if (!state.sendWindowRect(overlay, rect, null, null)) {
        std.log.err("贴图 {d} 编辑：发出覆盖窗 setWindowRect 失败", .{slot});
        return false;
    }
    edit_shift = .{ .x = dx, .y = dy };
    return true;
}

// 覆盖窗结束时的编辑收尾：取消编辑就恢复原贴图显示，确认时已由 pinCreate 写回。
pub fn pinEditEnd() void {
    const slot = editing_pin orelse {
        edit_shift = .{};
        return;
    };
    editing_pin = null;
    const pin = if (pins[slot]) |*p| p else {
        edit_shift = .{};
        return;
    };
    if (edit_shift.x != 0 or edit_shift.y != 0) {
        const shifted = types.Rect{
            .left = pin.frame.left + edit_shift.x,
            .top = pin.frame.top + edit_shift.y,
            .right = pin.frame.right + edit_shift.x,
            .bottom = pin.frame.bottom + edit_shift.y,
        };
        pin.frame = keepReachable(pin, shifted);
        _ = sendRect(slot);
    }
    edit_shift = .{};
    pin.visible = !hidden;
    if (pin.visible) {
        _ = sendVisible(slot, true);
        refreshSlot(slot);
    }
}

// 关闭一个贴图：先让 ArkTS 销毁窗口，再释放本地的像素。
fn closePin(slot: usize) void {
    const pin = pins[slot] orelse return;
    if (pin.window_id != 0) _ = sendDestroy(slot, pin.window_id, pin.generation);
    dropPin(slot);
}

// ---- 贴图菜单与快捷键命令 -----------------------------------------------------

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
    pin.generation = nextPinGeneration();
    pin.rect_pending = false;
    _ = sendRect(slot);
    clearBadge(pin);
    refreshSlot(slot);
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

// ---- 进程状态 --------------------------------------------------------------

// 核心关闭时释放全部贴图占用的资源。
pub fn shutdown() void {
    for (&pins, 0..) |*entry, slot| {
        if (entry.* == null) continue;
        dropPin(slot);
    }
    for (&ocr_images) |*entry| {
        const image = entry.* orelse continue;
        entry.* = null;
        allocator.free(image.pixels);
    }
    hidden = false;
}

// 贴图命令的编号与 Windows、macOS 的贴图菜单一致：1 复制、2 另存为、3 编辑、
// 4 识别文字、5 恢复原始尺寸、6 切换「默认置顶」、7 切换这张贴图的置顶、8 关闭、
// 9 关闭全部、10 打开设置窗口、20 顺时针旋转、21 逆时针旋转、22 水平翻转、
// 23 垂直翻转。贴图窗菜单与快捷键都走这里。
const MenuDef = struct { id: u32, key: [*:0]const u8 };

const transform_menu_id: u32 = 19;

const menu_defs = [_]MenuDef{
    .{ .id = 1, .key = "Copy" },
    .{ .id = 2, .key = "Save as..." },
    .{ .id = 3, .key = "Edit\tSpace" },
    .{ .id = 4, .key = "Recognize and copy" },
    .{ .id = 24, .key = "Recognize QR code" },
    .{ .id = transform_menu_id, .key = "Rotate and flip" },
    .{ .id = 5, .key = "Original size" },
    .{ .id = 6, .key = "Keep pins on top by default" },
    .{ .id = 7, .key = "Keep this pin on top" },
    .{ .id = 8, .key = "Close\tEsc" },
    .{ .id = 9, .key = "Close All Pins" },
    .{ .id = 10, .key = "Preferences" },
};

const transform_defs = [_]MenuDef{
    .{ .id = 20, .key = "Rotate right 90°" },
    .{ .id = 21, .key = "Rotate left 90°" },
    .{ .id = 22, .key = "Flip horizontally" },
    .{ .id = 23, .key = "Flip vertically" },
};

const menu_padding_vp: f32 = 4.0;
const menu_item_height_vp: f32 = 40.0;
const menu_min_width_vp: f32 = 190.0;
const menu_layout = native_menu.Layout{
    .corner_radius = 20,
    .min_width = menu_min_width_vp,
    .padding = menu_padding_vp,
    .item_height = menu_item_height_vp,
    .item_padding_horizontal = 12,
    .label_font_size = 16,
    .label_info_font_size = 12,
};

const LabelParts = struct { label: []const u8, shortcut: []const u8 };

fn splitLabel(raw: []const u8) LabelParts {
    const tab = std.mem.indexOfScalar(u8, raw, '\t') orelse return .{ .label = raw, .shortcut = "" };
    return .{ .label = raw[0..tab], .shortcut = raw[tab + 1 ..] };
}

fn duplicateZ(value: []const u8) ?[:0]u8 {
    const copy = allocator.allocSentinel(u8, value.len, 0) catch return null;
    @memcpy(copy, value);
    return copy;
}

fn menuContext(window_id: u32) ?*anyopaque {
    return @ptrFromInt(@as(usize, window_id));
}

fn menuWindow(context: ?*anyopaque) u32 {
    const raw = @intFromPtr(context orelse return 0);
    if (raw > std.math.maxInt(u32)) return 0;
    return @intCast(raw);
}

fn onMenuItemClick(context: ?*anyopaque, index: i32) callconv(.c) void {
    const window_id = menuWindow(context);
    if (window_id == 0 or index < 0) return;
    const row: usize = @intCast(index);
    if (row >= menu_defs.len) return;
    const def = menu_defs[row];
    if (def.id == transform_menu_id) {
        if (findSlotByWindow(window_id)) |slot| {
            if (pins[slot]) |*pin| pin.pending_transform_row = row;
        }
        return;
    }
    _ = command(window_id, def.id);
}

fn onTransformItemClick(context: ?*anyopaque, index: i32) callconv(.c) void {
    const window_id = menuWindow(context);
    if (window_id == 0 or index < 0) return;
    const row: usize = @intCast(index);
    if (row >= transform_defs.len) return;
    _ = command(window_id, transform_defs[row].id);
}

// 父菜单消失后清掉句柄；点了「旋转与翻转」就接着在右侧打开子菜单。
fn onMenuDisappear(context: ?*anyopaque) callconv(.c) void {
    const window_id = menuWindow(context);
    if (window_id == 0) return;
    const slot = findSlotByWindow(window_id) orelse return;
    const pin = if (pins[slot]) |*p| p else return;
    const scale = if (pin.display_scale > 0.0) pin.display_scale else state.uiScale();
    var parent_width_vp: f32 = menu_min_width_vp;
    if (pin.menu) |*menu| {
        var width_px: f32 = 0;
        var height_px: f32 = 0;
        menu.queryLayoutSize(&width_px, &height_px) catch {};
        if (scale > 0.0 and width_px > 0.0) parent_width_vp = width_px / scale;
        menu.deinit();
        pin.menu = null;
    }
    const row = pin.pending_transform_row orelse return;
    pin.pending_transform_row = null;
    openTransformMenu(slot, row, parent_width_vp);
}

fn onTransformMenuDisappear(context: ?*anyopaque) callconv(.c) void {
    const window_id = menuWindow(context);
    if (window_id == 0) return;
    const slot = findSlotByWindow(window_id) orelse return;
    const pin = if (pins[slot]) |*p| p else return;
    if (pin.submenu) |*menu| {
        menu.deinit();
        pin.submenu = null;
    }
}

fn openTransformMenu(slot: usize, row: usize, parent_width_vp: f32) void {
    const pin = if (pins[slot]) |*p| p else return;
    if (pin.window_id == 0) return;
    if (pin.submenu) |*menu| {
        menu.deinit();
        pin.submenu = null;
    }
    const anchor = native_menu.Anchor{
        .x = pin.menu_anchor.x + parent_width_vp,
        .y = pin.menu_anchor.y + menu_padding_vp + @as(f32, @floatFromInt(row)) * menu_item_height_vp,
        .available_width = pin.menu_anchor.available_width,
        .available_height = pin.menu_anchor.available_height,
        .subwindow = pin.menu_anchor.subwindow,
    };
    const menu = buildMenu(pin, &transform_defs, onTransformItemClick, onTransformMenuDisappear) orelse return;
    pin.submenu = menu;
    if (pin.submenu) |*sub| {
        sub.show(anchor) catch |err| {
            std.log.err("显示贴图旋转与翻转菜单失败：{s}", .{@errorName(err)});
            sub.deinit();
            pin.submenu = null;
        };
    }
}

fn buildMenu(pin: *const Pin, defs: []const MenuDef, on_click: *const fn (?*anyopaque, i32) callconv(.c) void, on_disappear: *const fn (?*anyopaque) callconv(.c) void) ?native_menu.Menu {
    if (defs.len > menu_defs.len) return null;
    var labels: [menu_defs.len]?[:0]u8 = @splat(null);
    var infos: [menu_defs.len]?[:0]u8 = @splat(null);
    defer {
        for (labels) |label| if (label) |value| allocator.free(value);
        for (infos) |info| if (info) |value| allocator.free(value);
    }
    var items: [menu_defs.len]native_menu.Item = undefined;
    for (defs, 0..) |def, index| {
        const parts = splitLabel(std.mem.span(snip_core_translate(def.key)));
        const label = duplicateZ(parts.label) orelse return null;
        labels[index] = label;
        var binding: [32]u8 = undefined;
        var shortcut = parts.shortcut;
        if (def.id == 1 or def.id == 2) {
            snip_core_pin_label(def.id, &binding);
            shortcut = std.mem.sliceTo(&binding, 0);
        }
        const info = duplicateZ(shortcut) orelse return null;
        infos[index] = info;
        items[index] = .{
            .label = label,
            .label_info = info,
            .enabled = (def.id != 5 or @abs(pin.zoom - 1.0) > 0.001) and (def.id != 4 or sys.settings().ocr_enabled),
            .selected = switch (def.id) {
                6 => sys.settings().pin_top,
                7 => pin.topmost,
                else => false,
            },
        };
    }
    return native_menu.Menu.init(items[0..defs.len], .{ .interactive = true }, menu_layout, .{
        .context = menuContext(pin.window_id),
        .on_item_click = on_click,
        .on_did_disappear = on_disappear,
    }) catch |err| {
        std.log.err("创建贴图菜单失败：{s}", .{@errorName(err)});
        return null;
    };
}

// 锚点是窗口内 vp；菜单作为独立子窗显示，所以下面换算成屏幕 vp，并按整块屏幕限制位置。
fn showMenuForPin(pin: *Pin, anchor_x: f32, anchor_y: f32) bool {
    if (pin.window_id == 0) return false;
    const scale = if (pin.display_scale > 0.0) pin.display_scale else state.uiScale();
    if (scale <= 0.0) return false;
    clearMenus(pin);
    pin.pending_transform_row = null;
    const menu = buildMenu(pin, &menu_defs, onMenuItemClick, onMenuDisappear) orelse return false;
    pin.menu = menu;
    const display_bounds = if (pin.display_bounds.width() > 0 and pin.display_bounds.height() > 0)
        pin.display_bounds
    else blk: {
        const fallback = state.defaultDisplay();
        if (fallback.width <= 0 or fallback.height <= 0) return false;
        std.log.warn("贴图窗 {d} 缺少显示尺寸，菜单改用主屏尺寸", .{pin.window_id});
        break :blk types.Rect{ .left = 0, .top = 0, .right = fallback.width, .bottom = fallback.height };
    };
    const available_width = @as(f32, @floatFromInt(display_bounds.width())) / scale;
    const available_height = @as(f32, @floatFromInt(display_bounds.height())) / scale;
    const anchor = native_menu.Anchor{
        .x = anchor_x + @as(f32, @floatFromInt(pin.frame.left)) / scale,
        .y = anchor_y + @as(f32, @floatFromInt(pin.frame.top)) / scale,
        .available_width = available_width,
        .available_height = available_height,
        .subwindow = true,
    };
    pin.menu_anchor = anchor;
    if (pin.menu) |*open| {
        open.show(anchor) catch |err| {
            std.log.err("显示贴图菜单失败：{s}", .{@errorName(err)});
            open.deinit();
            pin.menu = null;
            return false;
        };
    }
    return true;
}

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
        4 => return recognizePin(window_id),
        24 => return recognizePinQr(window_id),
        5 => return resetZoom(window_id),
        6 => {
            setDefaultTopmost(!sys.settings().pin_top);
            return true;
        },
        7 => return toggleTopmost(window_id),
        8 => {
            const slot = findSlotByWindow(window_id) orelse return false;
            closePin(slot);
            return true;
        },
        9 => {
            pinCloseAll(null);
            return true;
        },
        10 => {
            snip_core_on_action(open_settings_action);
            return true;
        },
        20...23 => return transformPin(window_id, code - 19),
        else => {
            std.log.err("贴图命令 {d} 不认识", .{code});
            return false;
        },
    }
}

// 识别贴图里的文字并复制到剪贴板：核心经 ocr_recognize_async 交给 ArkTS 的 Core Vision Kit。
fn recognizePin(window_id: u32) bool {
    const slot = findSlotByWindow(window_id) orelse return false;
    const pin = if (pins[slot]) |*p| p else return false;
    pin_ocr_slot = slot;
    const accepted = snip_core_pin_ocr(pin.image.ptr, pin.width, pin.height);
    pin_ocr_slot = null;
    if (accepted) return true;
    std.log.err("贴图 {d} 识别文字：识别请求没有发出", .{slot});
    setBadge(slot, tr(snip_core_translate("OCR unavailable")));
    return false;
}

fn recognizePinQr(window_id: u32) bool {
    const slot = findSlotByWindow(window_id) orelse return false;
    const pin = if (pins[slot]) |*p| p else return false;
    pin_qr_slot = slot;
    const accepted = snip_core_pin_qr(pin.image.ptr, pin.width, pin.height);
    pin_qr_slot = null;
    if (accepted) return true;
    std.log.err("贴图 {d} 识别二维码：识别请求没有发出", .{slot});
    setBadge(slot, tr(snip_core_translate("Could not start QR code recognition")));
    return false;
}

// ---- OCR：贴图文字识别 ------------------------------------------------------

// 核心的识别回调：识别结果文本与是否成功。
const OcrCallback = *const fn (text_utf8: [*]const u8, text_len: usize, ok: bool, user_data: ?*anyopaque) callconv(.c) void;

// 等待 ArkTS 取走的识别图像（RGBA_8888），按令牌对应到一次识别请求。
const OcrImage = struct { token: u32, pixels: []u8 };
const max_ocr_images = 8;
var ocr_images: [max_ocr_images]?OcrImage = @splat(null);
var next_ocr_token: u32 = 1;

// 一次识别请求：ArkTS 答复后把文本交回核心，贴图发起的失败要显示徽标。
const RecognitionKind = enum { ocr, qr };

const RecognitionRequest = struct {
    token: u32,
    callback: OcrCallback,
    user_data: ?*anyopaque,
    slot: ?usize,
    generation: u32,
    kind: RecognitionKind,
};

// 贴图菜单发起的识别正在等结果时记录槽位，供失败时显示徽标。
var pin_ocr_slot: ?usize = null;
var pin_qr_slot: ?usize = null;

fn dropOcrImage(token: u32) void {
    for (&ocr_images) |*entry| {
        const image = entry.* orelse continue;
        if (image.token != token) continue;
        entry.* = null;
        allocator.free(image.pixels);
        return;
    }
}

// 取出并移除一次识别请求的图像，调用方负责释放。
pub fn takeOcrImage(token: u32) ?[]u8 {
    for (&ocr_images) |*entry| {
        const image = entry.* orelse continue;
        if (image.token != token) continue;
        entry.* = null;
        return image.pixels;
    }
    return null;
}

fn qrFailureReason(json: []const u8) []const u8 {
    if (std.mem.indexOf(u8, json, "上一张图片还在识别") != null) return types.QR_FAILURE_BUSY;
    if (std.mem.indexOf(u8, json, "没有识别到二维码") != null) return types.QR_FAILURE_NOT_FOUND;
    return types.QR_FAILURE_FAILED;
}

fn qrFailureLabel(reason: []const u8) []const u8 {
    if (std.mem.eql(u8, reason, types.QR_FAILURE_NOT_FOUND)) return tr(snip_core_translate("No QR code found"));
    if (std.mem.eql(u8, reason, types.QR_FAILURE_BUSY)) return tr(snip_core_translate("Previous image is still being recognized. Try again."));
    return tr(snip_core_translate("QR code recognition failed"));
}

fn recognitionReply(ok: bool, json: []const u8, ctx: ?*anyopaque) void {
    const request: *RecognitionRequest = @ptrCast(@alignCast(ctx orelse return));
    defer allocator.destroy(request);
    dropOcrImage(request.token);
    const pin_current = if (request.slot) |slot| blk: {
        const pin = pins[slot] orelse break :blk false;
        break :blk pin.generation == request.generation;
    } else true;
    if (request.kind == .qr and !pin_current) {
        std.log.info("贴图二维码结果属于已关闭或已换图的贴图，忽略", .{});
        return;
    }
    if (ok and json.len > 0) {
        request.callback(json.ptr, json.len, true, request.user_data);
        return;
    }
    if (request.kind == .qr) {
        const reason = qrFailureReason(if (ok) "" else json);
        if (request.slot) |slot| {
            if (pin_current) setBadge(slot, qrFailureLabel(reason));
            return;
        }
        request.callback(reason.ptr, reason.len, false, request.user_data);
        return;
    }
    std.log.err("贴图文字识别失败：{s}", .{if (json.len > 0) json else "识别没有返回文本"});
    if (request.slot) |slot| {
        if (pins[slot]) |*pin| {
            if (pin.generation == request.generation) setBadge(slot, tr(snip_core_translate("OCR unavailable")));
        }
    }
    request.callback("", 0, false, request.user_data);
}

// 平台钩子：把 BGRA 预乘图像转成 RGBA_8888，交给 ArkTS 的 Core Vision Kit 识别。
fn submitImage(kind: RecognitionKind, pixels_bgra: [*]const u32, width: i32, height: i32, stride_pixels: i32, callback: OcrCallback, user_data: ?*anyopaque) bool {
    if (width <= 0 or height <= 0 or stride_pixels < width) return false;
    const w: usize = @intCast(width);
    const h: usize = @intCast(height);
    const stride: usize = @intCast(stride_pixels);
    const buffer = allocator.alloc(u8, w * h * 4) catch |err| {
        std.log.err("贴图文字识别：分配 {d} 字节图像缓冲失败（{t}）", .{ w * h * 4, err });
        return false;
    };
    for (0..h) |y| {
        const row = pixels_bgra + y * stride;
        const out = buffer[y * w * 4 ..][0 .. w * 4];
        for (0..w) |x| {
            const value = row[x];
            out[x * 4 + 0] = @truncate(value >> 16);
            out[x * 4 + 1] = @truncate(value >> 8);
            out[x * 4 + 2] = @truncate(value);
            out[x * 4 + 3] = @truncate(value >> 24);
        }
    }
    const token = next_ocr_token;
    next_ocr_token +%= 1;
    if (next_ocr_token == 0) next_ocr_token = 1;
    var stored = false;
    for (&ocr_images) |*entry| {
        if (entry.* != null) continue;
        entry.* = .{ .token = token, .pixels = buffer };
        stored = true;
        break;
    }
    if (!stored) {
        allocator.free(buffer);
        std.log.err("贴图文字识别：等待识别的图像超过 {d} 张", .{max_ocr_images});
        return false;
    }
    const slot = if (user_data == null) switch (kind) {
        .ocr => pin_ocr_slot,
        .qr => pin_qr_slot,
    } else null;
    var generation: u32 = 0;
    if (slot) |s| {
        if (pins[s]) |*pin| generation = pin.generation;
    }
    const request = allocator.create(RecognitionRequest) catch {
        dropOcrImage(token);
        return false;
    };
    request.* = .{ .token = token, .callback = callback, .user_data = user_data, .slot = slot, .generation = generation, .kind = kind };
    var json_buffer: [128]u8 = undefined;
    const json = std.fmt.bufPrint(&json_buffer, "{{\"token\":{d},\"width\":{d},\"height\":{d}}}", .{ token, width, height }) catch {
        allocator.destroy(request);
        dropOcrImage(token);
        return false;
    };
    const op: []const u8 = switch (kind) {
        .ocr => "ocr",
        .qr => "qr",
    };
    if (!state.callHost(op, json, recognitionReply, request)) {
        allocator.destroy(request);
        dropOcrImage(token);
        return false;
    }
    return true;
}

pub fn ocrRecognizeAsync(_: ?*anyopaque, pixels_bgra: [*]const u32, width: i32, height: i32, stride_pixels: i32, callback: OcrCallback, user_data: ?*anyopaque) callconv(.c) bool {
    return submitImage(.ocr, pixels_bgra, width, height, stride_pixels, callback, user_data);
}

pub fn qrRecognizeAsync(_: ?*anyopaque, pixels_bgra: [*]const u32, width: i32, height: i32, stride_pixels: i32, callback: OcrCallback, user_data: ?*anyopaque) callconv(.c) bool {
    return submitImage(.qr, pixels_bgra, width, height, stride_pixels, callback, user_data);
}

// 贴图默认置顶的开关写回配置（菜单里的「默认置顶」），之后新建的贴图沿用这个设置。
pub fn setDefaultTopmost(top: bool) void {
    snip_core_pin_default(top);
    std.log.info("贴图的默认置顶已改为 {}", .{top});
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
