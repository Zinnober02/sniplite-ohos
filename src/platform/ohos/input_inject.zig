//
// input_inject.zig
//
// OH_Input 指针与滚轮注入的公共声明。
//

const std = @import("std");

const InputMouseEvent = opaque {};
pub const InputInjectAuthorizeCb = *const fn (status: i32) callconv(.c) void;

extern "c" fn OH_Input_CreateMouseEvent() ?*InputMouseEvent;
extern "c" fn OH_Input_DestroyMouseEvent(event: *?*InputMouseEvent) void;
extern "c" fn OH_Input_SetMouseEventAction(event: ?*InputMouseEvent, action: i32) void;
extern "c" fn OH_Input_SetMouseEventDisplayId(event: ?*InputMouseEvent, display_id: i32) void;
extern "c" fn OH_Input_SetMouseEventDisplayX(event: ?*InputMouseEvent, display_x: i32) void;
extern "c" fn OH_Input_SetMouseEventDisplayY(event: ?*InputMouseEvent, display_y: i32) void;
extern "c" fn OH_Input_SetMouseEventAxisType(event: ?*InputMouseEvent, axis_type: i32) void;
extern "c" fn OH_Input_SetMouseEventAxisValue(event: ?*InputMouseEvent, axis_value: f32) void;
extern "c" fn OH_Input_InjectMouseEvent(event: ?*InputMouseEvent) i32;
extern "c" fn OH_Input_RequestInjection(callback: InputInjectAuthorizeCb) i32;
extern "c" fn OH_Input_QueryAuthorizedStatus(status: *i32) i32;

const action_move: i32 = 1;
const action_axis_begin: i32 = 4;
const action_axis_update: i32 = 5;
const action_axis_end: i32 = 6;
const axis_scroll_vertical: i32 = 0;
const wheel_notch_degrees: f32 = 15.0;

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
    return OH_Input_InjectMouseEvent(event);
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
    OH_Input_SetMouseEventAxisType(event, axis_scroll_vertical);
    OH_Input_SetMouseEventAction(event, action_axis_begin);
    OH_Input_SetMouseEventAxisValue(event, wheel_notch_degrees);
    var ret = OH_Input_InjectMouseEvent(event);
    if (ret != 0) return ret;
    var i: u32 = 1;
    while (i < notches) : (i += 1) {
        OH_Input_SetMouseEventAction(event, action_axis_update);
        OH_Input_SetMouseEventAxisValue(event, wheel_notch_degrees);
        ret = OH_Input_InjectMouseEvent(event);
        if (ret != 0) {
            OH_Input_SetMouseEventAction(event, action_axis_end);
            _ = OH_Input_InjectMouseEvent(event);
            return ret;
        }
    }
    OH_Input_SetMouseEventAction(event, action_axis_end);
    return OH_Input_InjectMouseEvent(event);
}

pub fn requestInjection(callback: InputInjectAuthorizeCb) i32 {
    return OH_Input_RequestInjection(callback);
}

pub fn queryAuthorizedStatus(status: *i32) i32 {
    return OH_Input_QueryAuthorizedStatus(status);
}
