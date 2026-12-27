//
// guide.zig
//
// 录屏与长截图的采集区域边框：工具条的子窗，只画外圈，不接收点击与焦点。
//

const std = @import("std");
const types = @import("sniplite_types");
const state = @import("state.zig");

pub const Style = enum { edit, armed, recording, paused, scrolling };

const accent_blue: u32 = 0xFF1A8CFF;
const white: u32 = 0xFFFFFFFF;
const record_red: u32 = 0xFFE5484D;
const paused_orange: u32 = 0xFFF5A623;
const paused_dark: u32 = 0xFF3A3A40;

const Guide = struct {
    active: bool = false,
    display_id: u64 = 0,
    parent_window_id: u32 = 0,
    region: types.Rect = .{},
    scale: f32 = 1.0,
    style: Style = .edit,
    thickness: i32 = 0,
    window_thickness: i32 = 0,
    sent_thickness: i32 = 0,
    window_id: u32 = 0,
    generation: u32 = 0,
    warned_refresh: bool = false,
};

var guide: Guide = .{};

fn thicknessOf(style: Style, scale: f32) i32 {
    const logical: f32 = switch (style) {
        .edit => 6.0,
        .armed, .recording, .paused => 3.0,
        .scrolling => 2.0,
    };
    const minimum: i32 = if (style == .edit) 5 else 2;
    return @max(minimum, @as(i32, @intFromFloat(@round(logical * scale))));
}

fn stripePeriod() i32 {
    return 2 * @max(@as(i32, 6), @as(i32, @intFromFloat(@round(8.0 * guide.scale))));
}

fn cornerSize(width: i32, height: i32) i32 {
    const wanted: i32 = @intFromFloat(@round(16.0 * guide.scale));
    return @min(wanted, @divTrunc(@min(width, height), 4));
}

fn frame() types.Rect {
    const t = guide.window_thickness;
    return .{
        .left = guide.region.left - t,
        .top = guide.region.top - t,
        .right = guide.region.right + t,
        .bottom = guide.region.bottom + t,
    };
}

fn tagOf(generation: u32) ?*anyopaque {
    return @ptrFromInt((@as(usize, generation) << 8) | 1);
}

fn generationOf(ctx: ?*anyopaque) ?u32 {
    const raw = @intFromPtr(ctx orelse return null);
    return @intCast(raw >> 8);
}

fn refresh() void {
    if (!guide.active) return;
    if (state.guide_refresh) |callback| {
        callback();
        return;
    }
    if (!guide.warned_refresh) {
        guide.warned_refresh = true;
        std.log.warn("compositor 还没有登记 guide_refresh，边框窗无法送显", .{});
    }
}

fn onCreated(ok: bool, json: []const u8, ctx: ?*anyopaque) void {
    const generation = generationOf(ctx) orelse return;
    if (!guide.active or generation != guide.generation) {
        if (ok) {
            if (state.replyWindowId(json)) |window_id| {
                std.log.warn("guide 旧建窗答复晚到，销毁窗口 {d}", .{window_id});
                _ = state.sendDestroyWindow(window_id, null, null);
            }
        }
        return;
    }
    if (!ok) {
        std.log.err("createWindow 失败（guide）：{s}", .{json});
        guide.active = false;
        return;
    }
    const window_id = state.replyWindowId(json) orelse return;
    guide.window_id = window_id;
    const rect = frame();
    std.log.info("guide 子窗已创建 windowId={d} rect=[{d},{d},{d},{d}]", .{ window_id, rect.left, rect.top, rect.right, rect.bottom });
    if (guide.thickness != guide.sent_thickness) {
        guide.sent_thickness = guide.thickness;
        if (!state.sendWindowMask(window_id, rect, guide.thickness)) std.log.warn("guide 窗口更新遮罩失败", .{});
    }
    refresh();
}

// 显示引导窗：作为工具条的子窗，覆盖采集区域外圈。
pub fn show(display_id: u64, parent_window_id: u32, region: types.Rect, style: Style, scale: f32) bool {
    if (guide.active) hide();
    const safe_scale = if (scale > 0.0) scale else 1.0;
    const thickness = thicknessOf(style, safe_scale);
    const generation = guide.generation +% 1;
    guide = .{
        .active = true,
        .display_id = display_id,
        .parent_window_id = parent_window_id,
        .region = region,
        .scale = safe_scale,
        .style = style,
        .thickness = thickness,
        .window_thickness = thickness,
        .sent_thickness = thickness,
        .generation = generation,
    };
    const rect = frame();
    if (!state.sendCreateChildWindow("guide", parent_window_id, display_id, rect, thickness, false, true, true, onCreated, tagOf(generation))) {
        std.log.err("调用宿主 op createWindow 失败（guide）", .{});
        guide = .{ .generation = generation };
        return false;
    }
    std.log.info("guide 边框窗请求 displayId={d} parent={d} region=[{d},{d},{d},{d}] rect=[{d},{d},{d},{d}] style={s}", .{
        display_id, parent_window_id, region.left, region.top, region.right, region.bottom, rect.left, rect.top, rect.right, rect.bottom, @tagName(style),
    });
    return true;
}

pub fn setStyle(style: Style) void {
    if (!guide.active or guide.style == style) return;
    const thickness = thicknessOf(style, guide.scale);
    guide.style = style;
    if (thickness != guide.thickness) {
        guide.thickness = thickness;
        guide.window_thickness = thickness;
        if (guide.window_id != 0) {
            const rect = frame();
            if (!state.sendWindowMask(guide.window_id, rect, thickness)) std.log.warn("guide 窗口更新遮罩失败", .{});
        }
    }
    refresh();
}

pub fn hide() void {
    if (!guide.active) return;
    const window_id = guide.window_id;
    guide.active = false;
    guide.window_id = 0;
    guide.generation +%= 1;
    if (window_id != 0 and !state.sendDestroyWindow(window_id, null, null)) std.log.warn("销毁 guide 窗口失败 windowId={d}", .{window_id});
    std.log.info("guide 窗口已关闭", .{});
}

pub fn shutdown() void {
    if (guide.active) {
        hide();
        return;
    }
    guide = .{ .generation = guide.generation };
}

fn stripeOn(x: i32, y: i32, period: i32) bool {
    return @rem(x + y, period) < @divTrunc(period, 2);
}

fn borderColor(x: i32, y: i32, width: i32, height: i32, period: i32, corner: i32) u32 {
    return switch (guide.style) {
        .edit => blk: {
            const in_corner = (x < corner or x >= width - corner) and (y < corner or y >= height - corner);
            if (in_corner) break :blk white;
            break :blk if (stripeOn(x, y, period)) accent_blue else white;
        },
        .armed => accent_blue,
        .recording => record_red,
        .paused => if (stripeOn(x, y, period)) paused_orange else paused_dark,
        .scrolling => accent_blue,
    };
}

fn paintHandler(_: []const u8, _: u32, width: i32, height: i32, pixels: [*]u32) bool {
    if (width <= 0 or height <= 0) return false;
    if (!guide.active) return false;
    const w: usize = @intCast(width);
    const h: usize = @intCast(height);
    @memset(pixels[0 .. w * h], 0);
    const t = @min(guide.thickness, @min(width, height));
    if (t <= 0) return true;
    const period = stripePeriod();
    const corner = cornerSize(width, height);
    var y: i32 = 0;
    while (y < height) : (y += 1) {
        const row: usize = @as(usize, @intCast(y)) * w;
        var x: i32 = 0;
        while (x < width) : (x += 1) {
            if (x >= t and x < width - t and y >= t and y < height - t) continue;
            pixels[row + @as(usize, @intCast(x))] = borderColor(x, y, width, height, period, corner);
        }
    }
    return true;
}

fn closedHandler(_: []const u8, window: u32) void {
    if (!guide.active or window != guide.window_id) return;
    std.log.warn("guide 窗口 {d} 被销毁，边框不再显示", .{window});
    guide.window_id = 0;
}

pub fn windowHandlers() state.WindowHandlers {
    return .{ .kind = "guide", .paint = paintHandler, .closed = closedHandler };
}
