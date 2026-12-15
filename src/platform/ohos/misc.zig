//
// misc.zig
//
// 方案第 6 节的四个杂项钩子：退出请求、保存面板期间的覆盖窗收放、指针微调与
// 工具提示定时器。它们各自独立，不依赖核心的状态机。
//

const std = @import("std");
const state = @import("state.zig");
const sys = @import("sys.zig");
const ui_thread = @import("ui_thread.zig");

extern "c" fn snip_core_show_tooltip() callconv(.c) void;

// ---- 退出请求 --------------------------------------------------------------

// 核心要求结束进程：交给 ArkTS 收尾（关窗、停全局快捷键、退出 Ability），
// 平台层不能自己结束进程。
pub fn requestQuit(_: ?*anyopaque) callconv(.c) void {
    if (!state.callHost("quit", "{}", null, null)) {
        std.log.err("发出 quit 通知失败，无法结束进程", .{});
    }
}

// ---- 保存面板期间的覆盖窗收放 ----------------------------------------------

// 隐藏或恢复所有覆盖窗：打开保存选择器前收起（拾取器的系统窗口会盖住覆盖窗），
// 取消或失败后恢复。成功保存时核心直接结束抓取会话，覆盖窗随窗口销毁。
pub fn savePanel(_: ?*anyopaque, opening: bool) callconv(.c) void {
    var count: usize = 0;
    for (state.display_infos[0..state.max_session_displays]) |info| {
        if (info.overlay_window_id == 0) continue;
        var buffer: [128]u8 = undefined;
        const json = std.fmt.bufPrint(&buffer, "{{\"windowId\":{d},\"visible\":{s}}}", .{
            info.overlay_window_id, if (opening) "false" else "true",
        }) catch continue;
        if (!state.callHost("setWindowVisible", json, overlayReply, null)) {
            std.log.err("保存面板：覆盖窗 {d} 的显隐请求发不出去：{s}", .{ info.overlay_window_id, json });
        }
        count += 1;
    }
    if (count == 0) {
        std.log.warn("保存面板：{s}时没有覆盖窗可收放", .{if (opening) "打开" else "关闭"});
        return;
    }
    std.log.info("保存面板：已{s} {d} 个覆盖窗", .{ if (opening) "收起" else "恢复", count });
}

fn overlayReply(ok: bool, json: []const u8, _: ?*anyopaque) void {
    if (!ok) std.log.err("保存面板：覆盖窗显隐失败：{s}", .{json});
}

// ---- 指针微调 --------------------------------------------------------------

const InputMouseEvent = opaque {};

extern "c" fn OH_Input_CreateMouseEvent() ?*InputMouseEvent;
extern "c" fn OH_Input_DestroyMouseEvent(event: *?*InputMouseEvent) void;
extern "c" fn OH_Input_SetMouseEventAction(event: ?*InputMouseEvent, action: i32) void;
extern "c" fn OH_Input_SetMouseEventDisplayId(event: ?*InputMouseEvent, display_id: i32) void;
extern "c" fn OH_Input_SetMouseEventDisplayX(event: ?*InputMouseEvent, display_x: i32) void;
extern "c" fn OH_Input_SetMouseEventDisplayY(event: ?*InputMouseEvent, display_y: i32) void;
extern "c" fn OH_Input_InjectMouseEvent(event: ?*InputMouseEvent) i32;

// Input_MouseEventAction 的取值。
const mouse_action_move: i32 = 1;
// Input_Result：没有 CONTROL_DEVICE 权限，或注入被拒。
const input_permission_denied: c_int = 201;

var nudge_denied_warned: bool = false;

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
    var event: ?*InputMouseEvent = OH_Input_CreateMouseEvent() orelse {
        std.log.err("指针微调：OH_Input_CreateMouseEvent 返回空", .{});
        return;
    };
    defer OH_Input_DestroyMouseEvent(&event);
    OH_Input_SetMouseEventAction(event, mouse_action_move);
    OH_Input_SetMouseEventDisplayId(event, display_id);
    OH_Input_SetMouseEventDisplayX(event, x);
    OH_Input_SetMouseEventDisplayY(event, y);
    const ret = OH_Input_InjectMouseEvent(event);
    if (ret == 0) return;
    if (ret == input_permission_denied and !nudge_denied_warned) {
        nudge_denied_warned = true;
        std.log.err("指针微调：没有 CONTROL_DEVICE 权限，系统拒绝了指针注入（返回 201）", .{});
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
