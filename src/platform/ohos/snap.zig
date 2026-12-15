//
// snap.zig
//
// 窗口识别：取当前屏幕上可见窗口的矩形，按由小到大的嵌套顺序交给核心的吸附回调。
// 鸿蒙侧用 OH_WindowManager_GetAllWindowLayoutInfoList（libnative_window_manager.so，
// API 17+，不要求权限），它按窗口层级返回指定屏幕上的可见窗口矩形；接口同步完成，
// 与 Windows 后端一样在 snap_query_async 里直接回调核心的 trampoline。
// window.getAllMainWindowInfo 只能给出窗口编号与前后台状态，没有矩形字段。
//

const std = @import("std");
const types = @import("sniplite_types");
const state = @import("state.zig");

// WindowManager_Rect：窗口在屏幕上的位置与尺寸（物理像素）。
const WindowRect = extern struct {
    pos_x: i32,
    pos_y: i32,
    width: u32,
    height: u32,
};

// 窗口管理服务的返回值。
const ok: i32 = 0;

extern "c" fn OH_WindowManager_GetAllWindowLayoutInfoList(display_id: i64, list: *[*]WindowRect, count: *usize) i32;
extern "c" fn OH_WindowManager_ReleaseAllWindowLayoutInfoList(list: [*]WindowRect) void;

// 抓屏侧登记的显示：系统 displayId 与物理像素尺寸。
fn displayInfo(display_index: i32) ?state.DisplayInfo {
    if (display_index < 0) return null;
    const slot: usize = @intCast(display_index);
    if (slot >= state.max_display_slots) return null;
    const info = state.display_infos[slot];
    // 主屏的 displayId 就是 0，不能用它判空；capture_end 会把尺寸清零。
    if (info.width <= 0 or info.height <= 0) return null;
    return info;
}

// 吸附查询：把包含指针位置的可见窗口矩形交给核心。最内层在最前，整屏在最后，
// 核心的滚轮按这个顺序向外扩大选区。
pub fn snapQueryAsync(
    display_index: i32,
    point: types.Point,
    callback: types.SnapCallback,
    user_data: ?*anyopaque,
) void {
    const slot = displayInfo(display_index) orelse {
        std.log.err("snap: 显示 {d} 没有登记 displayId，无法查询窗口矩形", .{display_index});
        return;
    };
    var list: [*]WindowRect = undefined;
    var count: usize = 0;
    const rc = OH_WindowManager_GetAllWindowLayoutInfoList(@intCast(slot.id), &list, &count);
    if (rc != ok) {
        std.log.err("snap: 取屏幕 {d} 的窗口布局失败，返回码 {d}", .{ slot.id, rc });
        return;
    }
    defer OH_WindowManager_ReleaseAllWindowLayoutInfoList(list);

    var rects: [types.MAX_SNAP_RECTS]types.Rect = undefined;
    var rect_count: usize = 0;
    // 接口按窗口层级从高到低给出矩形，只保留指针所在的那几个。
    for (list[0..count]) |window| {
        const rect = types.Rect{
            .left = window.pos_x,
            .top = window.pos_y,
            .right = window.pos_x + @as(i32, @bitCast(window.width)),
            .bottom = window.pos_y + @as(i32, @bitCast(window.height)),
        };
        if (!rect.contains(point.x, point.y)) continue;
        addCandidate(&rects, &rect_count, rect);
    }
    // 整屏是最后一个候选：滚轮继续向外扩大时回到屏幕范围。
    const full = types.Rect{ .left = 0, .top = 0, .right = slot.width, .bottom = slot.height };
    if (!full.is_empty()) addCandidate(&rects, &rect_count, full);

    std.log.debug("snap: 屏幕 {d} 在 ({d},{d}) 有 {d} 个候选矩形", .{ display_index, point.x, point.y, rect_count });
    callback(display_index, &rects, @intCast(rect_count), user_data);
}

// 按面积从小到大插入候选矩形并去重：核心要求后一项包含前一项。
fn addCandidate(rects: *[types.MAX_SNAP_RECTS]types.Rect, count: *usize, rect: types.Rect) void {
    const area = areaOf(rect);
    var at: usize = 0;
    while (at < count.*) : (at += 1) {
        if (rects[at].equals(rect)) return;
        if (areaOf(rects[at]) > area) break;
    }
    if (count.* == types.MAX_SNAP_RECTS) {
        if (at == types.MAX_SNAP_RECTS) return;
        // 满了就顶掉最后一项。
        count.* -= 1;
    }
    var i: usize = count.*;
    while (i > at) : (i -= 1) rects[i] = rects[i - 1];
    rects[at] = rect;
    count.* += 1;
}

fn areaOf(rect: types.Rect) i64 {
    return @as(i64, rect.width()) * @as(i64, rect.height());
}

// ---- 测试 ------------------------------------------------------------------

test "候选矩形按面积从小到大插入并去重" {
    var rects: [types.MAX_SNAP_RECTS]types.Rect = undefined;
    var count: usize = 0;
    addCandidate(&rects, &count, .{ .left = 0, .top = 0, .right = 100, .bottom = 100 });
    addCandidate(&rects, &count, .{ .left = 10, .top = 10, .right = 40, .bottom = 40 });
    addCandidate(&rects, &count, .{ .left = 10, .top = 10, .right = 40, .bottom = 40 });
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqual(@as(i32, 10), rects[0].left);
    try std.testing.expectEqual(@as(i32, 0), rects[1].left);
    // 后一个候选必须包含前一个，核心的嵌套判定才收。
    try std.testing.expect(rects[1].intersect(rects[0]).equals(rects[0]));
}

test "候选表满了以后仍然保持从小到大" {
    var rects: [types.MAX_SNAP_RECTS]types.Rect = undefined;
    var count: usize = 0;
    for (0..types.MAX_SNAP_RECTS) |i| {
        const side: i32 = @intCast((types.MAX_SNAP_RECTS - i) * 4);
        addCandidate(&rects, &count, .{ .left = 0, .top = 0, .right = side, .bottom = side });
    }
    try std.testing.expectEqual(@as(usize, types.MAX_SNAP_RECTS), count);
    for (1..count) |i| {
        try std.testing.expect(rects[i].width() >= rects[i - 1].width());
    }
}

// 平台钩子。
pub fn snapQueryHook(
    _: ?*anyopaque,
    display_index: i32,
    point: types.Point,
    callback: types.SnapCallback,
    user_data: ?*anyopaque,
) callconv(.c) void {
    snapQueryAsync(display_index, point, callback, user_data);
}
