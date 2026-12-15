//
// probe.zig（临时验证用，验证完删除）
//
// 在设备上跑一次：配置读写、窗口识别查询、贴图窗与设置窗的建窗请求。
//

const std = @import("std");
const types = @import("sniplite_types");
const state = @import("state.zig");
const snap = @import("snap.zig");
const pins = @import("pins.zig");
const config = @import("config.zig");
const settings_ui = @import("settings_ui.zig");

extern "c" fn snip_core_block_apps() [*:0]const u8;
extern "c" fn snip_core_set_block_apps(text: [*:0]const u8) bool;
extern "c" fn OH_NativeDisplayManager_GetDefaultDisplayId(display_id: *u64) c_int;
extern "c" fn OH_NativeDisplayManager_GetDefaultDisplayWidth(width: *i32) c_int;
extern "c" fn OH_NativeDisplayManager_GetDefaultDisplayHeight(height: *i32) c_int;
extern "c" fn OH_Input_GetPointerLocation(display_id: *i32, display_x: *f64, display_y: *f64) c_int;

pub fn run() void {
    // 1) 配置路径与读写
    var path_buffer: [state.max_path]u8 = undefined;
    const len = config.configPath(&path_buffer, path_buffer.len);
    path_buffer[len] = 0;
    std.log.info("probe: 配置路径 {s}（{d} 字节）", .{ path_buffer[0..len], len });
    var size: usize = 0;
    if (config.configRead(@ptrCast(&path_buffer), &size)) |bytes| {
        std.log.info("probe: 配置读取 {d} 字节", .{size});
        std.c.free(@ptrCast(bytes));
    } else {
        std.log.err("probe: 配置读取失败", .{});
    }
    const before = std.mem.span(snip_core_block_apps());
    std.log.info("probe: 写入前的屏蔽应用名单 = \"{s}\"", .{before});
    if (std.mem.eql(u8, before, "probe-app")) {
        // 上一次已经写过，说明配置在重启后仍然保留；这次写回空值，把设备上的配置清干净。
        std.log.info("probe: 上次写入的名单重启后仍在，现在写回空值清理", .{});
        const cleared = snip_core_set_block_apps("");
        std.log.info("probe: 清理 → {s}，现在 = \"{s}\"", .{ if (cleared) "成功" else "失败", std.mem.span(snip_core_block_apps()) });
    } else {
        const written = snip_core_set_block_apps("probe-app");
        std.log.info("probe: 写入屏蔽应用名单 → {s}，现在 = \"{s}\"", .{ if (written) "成功" else "失败", std.mem.span(snip_core_block_apps()) });
    }

    // 2) 显示登记 + 吸附查询
    var display_id: u64 = 0;
    var width: i32 = 0;
    var height: i32 = 0;
    if (OH_NativeDisplayManager_GetDefaultDisplayId(&display_id) != 0 or
        OH_NativeDisplayManager_GetDefaultDisplayWidth(&width) != 0 or
        OH_NativeDisplayManager_GetDefaultDisplayHeight(&height) != 0)
    {
        std.log.err("probe: 取默认屏幕失败", .{});
        return;
    }
    state.display_infos[0] = .{ .id = @intCast(display_id), .scale = 1.0, .width = width, .height = height, .overlay_window_id = 0 };
    var pointer_display: i32 = 0;
    var px: f64 = 0;
    var py: f64 = 0;
    const have_pointer = OH_Input_GetPointerLocation(&pointer_display, &px, &py) == 0;
    const point = if (have_pointer)
        types.Point{ .x = @intFromFloat(@round(px)), .y = @intFromFloat(@round(py)) }
    else
        types.Point{ .x = @divTrunc(width, 2), .y = @divTrunc(height, 2) };
    std.log.info("probe: 屏幕 {d}（{d}x{d}），查询点 ({d},{d})，指针 {s}", .{ display_id, width, height, point.x, point.y, if (have_pointer) "可用" else "不可用" });
    snap.snapQueryAsync(0, point, probeSnap, null);

    // 3) 贴图窗：建一个 64x32 的格纹图
    const allocator = std.heap.c_allocator;
    const w: i32 = 64;
    const h: i32 = 32;
    const image = allocator.alloc(u32, @as(usize, @intCast(w)) * @as(usize, @intCast(h))) catch return;
    defer allocator.free(image);
    for (0..@intCast(h)) |y| {
        for (0..@intCast(w)) |x| {
            const checker = ((x / 8) + (y / 8)) % 2 == 0;
            image[y * @as(usize, @intCast(w)) + x] = if (checker) 0xFF3355FF else 0xFFFFCC00;
        }
    }
    const created = pins.pinCreate(null, 0, .{ .left = 200, .top = 150, .right = 264, .bottom = 182 }, image.ptr, w, h, w);
    std.log.info("probe: 贴图窗请求 → {s}", .{if (created) "已发出" else "失败"});

    // 4) 设置窗
    settings_ui.show();
    std.log.info("probe: 设置窗请求已发出", .{});
}

fn probeSnap(display_index: i32, rects: [*]const types.Rect, count: i32, _: ?*anyopaque) callconv(.c) void {
    std.log.info("probe: 吸附候选 {d} 个（显示 {d}）", .{ count, display_index });
    const limit: usize = @intCast(@max(0, count));
    for (rects[0..limit], 0..) |r, i| {
        std.log.info("probe: 候选 {d} = [{d},{d},{d},{d}]", .{ i, r.left, r.top, r.right, r.bottom });
    }
}
