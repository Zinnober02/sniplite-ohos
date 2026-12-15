//
// ui_thread.zig
//
// 把后台线程的事件投到 ArkTS UI 线程。OH_AVScreenCapture、视频编码器与录制状态机的
// 回调都在别的线程上；核心（snip_core_*）与宿主 op 只能在 UI 线程调用，所以采集线程
// 先把事件投到这里，由 N-API 的 threadsafe function 回到 UI 线程执行回调。
//

const std = @import("std");
const state = @import("state.zig");

const napi_threadsafe_function = ?*anyopaque;
const napi_threadsafe_function_call_js = *const fn (
    env: state.napi_env,
    js_callback: state.napi_value,
    context: ?*anyopaque,
    data: ?*anyopaque,
) callconv(.c) void;
const napi_finalize = *const fn (env: state.napi_env, data: ?*anyopaque, hint: ?*anyopaque) callconv(.c) void;

extern "c" fn napi_create_threadsafe_function(
    env: state.napi_env,
    func: state.napi_value,
    async_resource: state.napi_value,
    async_resource_name: state.napi_value,
    max_queue_size: usize,
    initial_thread_count: usize,
    thread_finalize_data: ?*anyopaque,
    thread_finalize_cb: ?napi_finalize,
    context: ?*anyopaque,
    call_js_cb: napi_threadsafe_function_call_js,
    result: *napi_threadsafe_function,
) c_int;
extern "c" fn napi_call_threadsafe_function(func: napi_threadsafe_function, data: ?*anyopaque, is_blocking: c_int) c_int;
extern "c" fn napi_acquire_threadsafe_function(func: napi_threadsafe_function) c_int;
extern "c" fn napi_release_threadsafe_function(func: napi_threadsafe_function, mode: c_int) c_int;

// 回调在 UI 线程执行；data 由投递方拥有，回调负责释放。
pub const Callback = *const fn (data: ?*anyopaque) callconv(.c) void;

const Node = struct {
    callback: Callback,
    data: ?*anyopaque,
};

// node_api_types.h 的取值：napi_tsfn_release = 0，napi_tsfn_nonblocking = 0。
const release_mode: c_int = 0;
const nonblocking: c_int = 0;

var function: napi_threadsafe_function = null;

fn callOnUi(env: state.napi_env, js_callback: state.napi_value, context: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
    _ = env;
    _ = js_callback;
    _ = context;
    const node: *Node = @ptrCast(@alignCast(data orelse return));
    defer std.heap.c_allocator.destroy(node);
    node.callback(node.data);
}

// 第一次投递时创建 threadsafe function 并多持一份后台线程共用的引用；之后复用。
fn ensure() bool {
    if (function != null) return true;
    const env = state.runtime.env orelse return false;
    var name: state.napi_value = null;
    if (state.napi_create_string_utf8(env, "snipliteUiThread", 17, &name) != state.napi_ok) return false;
    var created: napi_threadsafe_function = null;
    if (napi_create_threadsafe_function(env, null, null, name, 0, 1, null, null, null, callOnUi, &created) != state.napi_ok or created == null) return false;
    if (napi_acquire_threadsafe_function(created) != state.napi_ok) {
        _ = napi_release_threadsafe_function(created, release_mode);
        return false;
    }
    function = created;
    return true;
}

// 从任意线程投递一次 UI 线程回调。失败返回 false，此时调用方负责释放 data。
pub fn post(callback: Callback, data: ?*anyopaque) bool {
    if (!ensure()) return false;
    const node = std.heap.c_allocator.create(Node) catch return false;
    node.* = .{ .callback = callback, .data = data };
    if (napi_call_threadsafe_function(function, node, nonblocking) != state.napi_ok) {
        std.heap.c_allocator.destroy(node);
        return false;
    }
    return true;
}

// 释放 threadsafe function。调用前所有投递线程必须已经退出，且没有待处理的投递。
pub fn shutdown() void {
    const f = function orelse return;
    function = null;
    _ = napi_release_threadsafe_function(f, release_mode);
    _ = napi_release_threadsafe_function(f, release_mode);
}
