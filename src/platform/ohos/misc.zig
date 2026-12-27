//
// misc.zig
//
// 杂项钩子：退出请求、保存面板状态记录、指针微调与工具提示定时器。
//

const std = @import("std");
const state = @import("state.zig");
const sys = @import("sys.zig");
const input_inject = @import("input_inject.zig");
const ui_thread = @import("ui_thread.zig");

extern "c" fn snip_core_show_tooltip() callconv(.c) void;
extern "c" fn snip_core_translate(english: [*:0]const u8) [*:0]const u8;

fn tr(english: [*:0]const u8) []const u8 {
    return std.mem.span(snip_core_translate(english));
}

// ---- 退出请求 --------------------------------------------------------------

// 核心要求结束进程：交给 ArkTS 收尾（关窗、停全局快捷键、退出 Ability），
// 平台层不能自己结束进程。
pub fn requestQuit(_: ?*anyopaque) callconv(.c) void {
    if (!state.callHost("quit", "{}", null, null)) {
        std.log.err("发出 quit 通知失败，无法结束进程", .{});
    }
}

// ---- 保存面板状态 ----------------------------------------------------------

// 保存面板打开/关闭时记录当前覆盖窗数量。
pub fn savePanel(_: ?*anyopaque, opening: bool) callconv(.c) void {
    var count: usize = 0;
    for (state.display_infos[0..state.max_session_displays]) |info| {
        if (info.overlay_window_id == 0) continue;
        count += 1;
    }
    if (count == 0) {
        std.log.warn("保存面板：{s}时没有覆盖窗", .{if (opening) "打开" else "关闭"});
        return;
    }
    std.log.info("保存面板：{s}（{d} 个覆盖窗保持显示）", .{ if (opening) "打开选择器" else "关闭选择器", count });
}

// ---- 指针微调 --------------------------------------------------------------


var nudge_denied_warned: bool = false;

fn nudgeAuthCallback(status: i32) callconv(.c) void {
    std.log.info("指针微调：输入注入授权状态 {d}", .{status});
}

// 把系统指针在屏幕上移动 (dx, dy) 个物理像素（方向键微调选区用）。
pub fn nudgeCursor(_: ?*anyopaque, display_index: i32, dx: i32, dy: i32) callconv(.c) void {
    const pointer = sys.pointerLocation() orelse {
        std.log.err("指针微调：取不到当前位置，无法移动（屏幕 {d}，位移 {d},{d}）", .{ display_index, dx, dy });
        return;
    };
    const registered = state.displayInfo(display_index);
    if (registered) |info| {
        if (info.id > @as(u64, @intCast(std.math.maxInt(i32)))) {
            std.log.err("指针微调：屏幕 {d} 的系统编号 {d} 超出注入范围", .{ display_index, info.id });
            return;
        }
    }
    // 目标屏幕的系统编号：抓屏登记过就用登记项，否则用指针自己所在的屏幕。
    const display_id: i32 = if (registered) |info| @intCast(info.id) else pointer.display_id;
    if (pointer.display_id != display_id) {
        std.log.err("指针微调：指针在屏幕 {d}，目标是屏幕 {d}，无法跨屏幕移动", .{ pointer.display_id, display_id });
        return;
    }
    var x: i32 = @as(i32, @intFromFloat(@round(pointer.x))) + dx;
    var y: i32 = @as(i32, @intFromFloat(@round(pointer.y))) + dy;
    if (registered) |info| {
        x = std.math.clamp(x, 0, @max(0, info.width - 1));
        y = std.math.clamp(y, 0, @max(0, info.height - 1));
    }
    const ret = input_inject.movePointer(display_id, x, y);
    if (ret == 0) return;
    if (ret == input_inject.input_permission_denied and !nudge_denied_warned) {
        nudge_denied_warned = true;
        std.log.err("指针微调：系统拒绝了指针注入（返回 201）", .{});
        _ = input_inject.requestInjection(nudgeAuthCallback);
        _ = state.sendNotify("error", tr("Arrow-key nudging requires input injection permission"));
        return;
    }
    std.log.err("指针微调：注入指针移动到 ({d},{d}) 失败，返回 {d}", .{ x, y, ret });
}

// ---- 工具提示定时器 --------------------------------------------------------

// 核心在鼠标悬停一段时间后要显示工具提示：delay_ms 非零时起一个定时器，到期
// 在 UI 线程调 snip_core_show_tooltip；delay_ms 为零时取消（或换算成立即回调）。
// 每次调用都会递增编号，上一轮还在等的线程醒来发现编号变了就退出。
var tooltip_serial: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);

pub fn tooltipTimer(_: ?*anyopaque, delay_ms: u32) callconv(.c) void {
    const serial = tooltip_serial.fetchAdd(1, .monotonic) + 1;
    if (delay_ms == 0) return;
    const thread = std.Thread.spawn(.{}, tooltipWait, .{ serial, delay_ms }) catch |err| {
        std.log.err("工具提示定时器：起线程失败（{t}）", .{err});
        return;
    };
    thread.detach();
}

fn tooltipWait(serial: u32, delay_ms: u32) void {
    state.sleepMs(delay_ms);
    if (tooltip_serial.load(.monotonic) != serial) return;
    if (!ui_thread.post(showTooltipOnUi, null)) {
        std.log.err("工具提示定时器：投递 UI 线程失败", .{});
    }
}

fn showTooltipOnUi(_: ?*anyopaque) callconv(.c) void {
    snip_core_show_tooltip();
}

// 核心关闭时把定时器编号推一下，正在等的线程醒来后直接退出。
pub fn reset() void {
    _ = tooltip_serial.fetchAdd(1, .monotonic);
}
