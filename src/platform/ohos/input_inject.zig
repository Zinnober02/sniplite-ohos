//
// input_inject.zig
//
// OH_Input 指针、滚轮与触摸滑动注入的公共声明。
//

const std = @import("std");
const state = @import("state.zig");

const InputMouseEvent = opaque {};
const InputTouchEvent = opaque {};
pub const InputInjectAuthorizeCb = *const fn (status: i32) callconv(.c) void;

extern "c" fn OH_Input_CreateMouseEvent() ?*InputMouseEvent;
extern "c" fn OH_Input_DestroyMouseEvent(event: *?*InputMouseEvent) void;
extern "c" fn OH_Input_SetMouseEventAction(event: ?*InputMouseEvent, action: i32) void;
extern "c" fn OH_Input_SetMouseEventDisplayId(event: ?*InputMouseEvent, display_id: i32) void;
extern "c" fn OH_Input_SetMouseEventDisplayX(event: ?*InputMouseEvent, display_x: i32) void;
extern "c" fn OH_Input_SetMouseEventDisplayY(event: ?*InputMouseEvent, display_y: i32) void;
extern "c" fn OH_Input_SetMouseEventGlobalX(event: ?*InputMouseEvent, global_x: i32) void;
extern "c" fn OH_Input_SetMouseEventGlobalY(event: ?*InputMouseEvent, global_y: i32) void;
extern "c" fn OH_Input_SetMouseEventAxisType(event: ?*InputMouseEvent, axis_type: i32) void;
extern "c" fn OH_Input_SetMouseEventAxisValue(event: ?*InputMouseEvent, axis_value: f32) void;
extern "c" fn OH_Input_InjectMouseEvent(event: ?*InputMouseEvent) i32;
extern "c" fn OH_Input_InjectMouseEventGlobal(event: ?*InputMouseEvent) i32;
extern "c" fn OH_Input_RequestInjection(callback: InputInjectAuthorizeCb) i32;
extern "c" fn OH_Input_QueryAuthorizedStatus(status: *i32) i32;
extern "c" fn OH_Input_CreateTouchEvent() ?*InputTouchEvent;
extern "c" fn OH_Input_DestroyTouchEvent(event: *?*InputTouchEvent) void;
extern "c" fn OH_Input_SetTouchEventAction(event: ?*InputTouchEvent, action: i32) void;
extern "c" fn OH_Input_SetTouchEventFingerId(event: ?*InputTouchEvent, id: i32) void;
extern "c" fn OH_Input_SetTouchEventDisplayId(event: ?*InputTouchEvent, display_id: i32) void;
extern "c" fn OH_Input_SetTouchEventDisplayX(event: ?*InputTouchEvent, display_x: i32) void;
extern "c" fn OH_Input_SetTouchEventDisplayY(event: ?*InputTouchEvent, display_y: i32) void;
extern "c" fn OH_Input_SetTouchEventActionTime(event: ?*InputTouchEvent, action_time: i64) void;
extern "c" fn OH_Input_SetTouchEventDownTime(event: ?*InputTouchEvent, down_time: i64) void;
extern "c" fn OH_Input_InjectTouchEvent(event: ?*InputTouchEvent) i32;

const action_move: i32 = 1;
const action_axis_begin: i32 = 4;
const action_axis_update: i32 = 5;
const action_axis_end: i32 = 6;
const axis_scroll_vertical: i32 = 0;
const touch_down: i32 = 1;
const touch_move: i32 = 2;
const touch_up: i32 = 3;
// ACE 的滚动系数默认 2.0；按 step_px / 60 发格数时，每格取 30 对应 60px。
const wheel_axis_value: f32 = 30.0;

pub const injection_unauthorized: i32 = 0;
pub const injection_authorizing: i32 = 1;
pub const injection_authorized: i32 = 2;
pub const input_permission_denied: i32 = 201;
pub const input_injection_authorizing: i32 = 3900005;
pub const input_injection_frequent: i32 = 3900006;
pub const input_injection_authorized: i32 = 3900007;
pub const input_injection_authorized_others: i32 = 3900008;

// 把鼠标指针移动到屏幕坐标 (x, y)；返回 Input_Result。
pub fn movePointer(display_id: i32, x: i32, y: i32) i32 {
    var event: ?*InputMouseEvent = OH_Input_CreateMouseEvent() orelse {
        std.log.err("OH_Input_CreateMouseEvent 返回空", .{});
        return -1;
    };
    defer OH_Input_DestroyMouseEvent(&event);
    OH_Input_SetMouseEventAction(event, action_move);
    OH_Input_SetMouseEventDisplayId(event, display_id);
    OH_Input_SetMouseEventDisplayX(event, x);
    OH_Input_SetMouseEventDisplayY(event, y);
    OH_Input_SetMouseEventGlobalX(event, x);
    OH_Input_SetMouseEventGlobalY(event, y);
    return OH_Input_InjectMouseEventGlobal(event);
}

// 在屏幕坐标 (x, y) 注入若干格竖直滚轮；返回 Input_Result。
pub fn scrollWheel(display_id: i32, x: i32, y: i32, notches: u32) i32 {
    var event: ?*InputMouseEvent = OH_Input_CreateMouseEvent() orelse {
        std.log.err("OH_Input_CreateMouseEvent 返回空", .{});
        return -1;
    };
    defer OH_Input_DestroyMouseEvent(&event);
    OH_Input_SetMouseEventDisplayId(event, display_id);
    OH_Input_SetMouseEventDisplayX(event, x);
    OH_Input_SetMouseEventDisplayY(event, y);
    OH_Input_SetMouseEventGlobalX(event, x);
    OH_Input_SetMouseEventGlobalY(event, y);
    OH_Input_SetMouseEventAxisType(event, axis_scroll_vertical);
    OH_Input_SetMouseEventAction(event, action_axis_begin);
    OH_Input_SetMouseEventAxisValue(event, wheel_axis_value);
    var ret = OH_Input_InjectMouseEventGlobal(event);
    if (ret != 0) return ret;
    var i: u32 = 1;
    while (i < notches) : (i += 1) {
        OH_Input_SetMouseEventAction(event, action_axis_update);
        OH_Input_SetMouseEventAxisValue(event, wheel_axis_value);
        ret = OH_Input_InjectMouseEventGlobal(event);
        if (ret != 0) {
            OH_Input_SetMouseEventAxisValue(event, 0.0);
            OH_Input_SetMouseEventAction(event, action_axis_end);
            _ = OH_Input_InjectMouseEventGlobal(event);
            return ret;
        }
    }
    OH_Input_SetMouseEventAxisValue(event, 0.0);
    OH_Input_SetMouseEventAction(event, action_axis_end);
    return OH_Input_InjectMouseEventGlobal(event);
}

// 在屏幕坐标 x 上做一次竖直滑动；from_y 到 to_y，now_us 是单调时钟微秒。
pub fn swipe(display_id: i32, x: i32, from_y: i32, to_y: i32, now_us: i64) i32 {
    var event: ?*InputTouchEvent = OH_Input_CreateTouchEvent() orelse {
        std.log.err("OH_Input_CreateTouchEvent 返回空", .{});
        return -1;
    };
    defer OH_Input_DestroyTouchEvent(&event);
    OH_Input_SetTouchEventDisplayId(event, display_id);
    OH_Input_SetTouchEventFingerId(event, 0);
    OH_Input_SetTouchEventDownTime(event, now_us);
    OH_Input_SetTouchEventAction(event, touch_down);
    OH_Input_SetTouchEventDisplayX(event, x);
    OH_Input_SetTouchEventDisplayY(event, from_y);
    OH_Input_SetTouchEventActionTime(event, now_us);
    var ret = OH_Input_InjectTouchEvent(event);
    if (ret != 0) return ret;
    const steps: i32 = 8;
    var i: i32 = 1;
    while (i < steps) : (i += 1) {
        const y = from_y + @divTrunc((to_y - from_y) * i, steps);
        OH_Input_SetTouchEventAction(event, touch_move);
        OH_Input_SetTouchEventDisplayY(event, y);
        OH_Input_SetTouchEventActionTime(event, now_us + @as(i64, i) * 50_000);
        ret = OH_Input_InjectTouchEvent(event);
        if (ret != 0) {
            OH_Input_SetTouchEventAction(event, touch_up);
            OH_Input_SetTouchEventActionTime(event, now_us + @as(i64, i) * 50_000);
            _ = OH_Input_InjectTouchEvent(event);
            return ret;
        }
        state.sleepMs(50);
    }
    state.sleepMs(200);
    OH_Input_SetTouchEventAction(event, touch_up);
    OH_Input_SetTouchEventDisplayY(event, to_y);
    OH_Input_SetTouchEventActionTime(event, now_us + 600_000);
    return OH_Input_InjectTouchEvent(event);
}

pub fn requestInjection(callback: InputInjectAuthorizeCb) i32 {
    return OH_Input_RequestInjection(callback);
}

pub fn queryAuthorizedStatus(status: *i32) i32 {
    return OH_Input_QueryAuthorizedStatus(status);
}
