//
// state.zig
//
// 鸿蒙平台层的进程状态、N-API 声明与向 ArkTS 宿主发起的 op 调用。
//

const std = @import("std");
const types = @import("sniplite_types");

// 沙箱路径缓冲区的大小：filesDir 与拼接后的文件路径都在这个范围内。
pub const max_path = 1024;

// 同时在等 ArkTS 回复的异步 op 上限。
pub const max_pending_requests = 64;

// ---- N-API ---------------------------------------------------------------
//
// 手写声明，布局与 SDK 的 js_native_api_types.h、node_api.h 一致，入口全部由
// libace_napi.z.so 提供。只声明平台层用得到的那些。

pub const napi_env = ?*anyopaque;
pub const napi_value = ?*anyopaque;
pub const napi_ref = ?*anyopaque;
pub const napi_callback_info = ?*anyopaque;
pub const napi_status = c_int;
pub const napi_ok: napi_status = 0;

// napi_valuetype 的取值。
pub const napi_undefined: c_int = 0;
pub const napi_null: c_int = 1;
pub const napi_boolean: c_int = 2;
pub const napi_number: c_int = 3;
pub const napi_string: c_int = 4;
pub const napi_symbol: c_int = 5;
pub const napi_object: c_int = 6;
pub const napi_function: c_int = 7;

// napi_property_attributes 里普通导出用的取值。
pub const napi_default: c_int = 0;

pub const napi_callback = *const fn (napi_env, napi_callback_info) callconv(.c) napi_value;

// napi_module：nm_version、nm_flags、nm_filename、nm_register_func、nm_modname、nm_priv、保留字。
pub const napi_module = extern struct {
    version: c_int,
    flags: u32,
    filename: ?[*:0]const u8,
    register_func: ?*const fn (napi_env, napi_value) callconv(.c) napi_value,
    modname: [*:0]const u8,
    priv_data: ?*anyopaque,
    reserved: [4]?*anyopaque,
};

// napi_property_descriptor：utf8name、name、method、getter、setter、value、attributes、data。
pub const napi_property_descriptor = extern struct {
    utf8name: ?[*:0]const u8,
    name: napi_value,
    method: ?napi_callback,
    getter: ?napi_callback,
    setter: ?napi_callback,
    value: napi_value,
    attributes: c_int,
    data: ?*anyopaque,
};

pub extern "c" fn napi_module_register(module: *const napi_module) void;
pub extern "c" fn napi_get_cb_info(env: napi_env, info: napi_callback_info, argc: *usize, argv: [*]napi_value, this_arg: ?*napi_value, data: ?*?*anyopaque) napi_status;
pub extern "c" fn napi_typeof(env: napi_env, value: napi_value, result: *c_int) napi_status;
pub extern "c" fn napi_get_value_string_utf8(env: napi_env, value: napi_value, buffer: ?[*]u8, size: usize, copied: *usize) napi_status;
pub extern "c" fn napi_get_value_uint32(env: napi_env, value: napi_value, result: *u32) napi_status;
pub extern "c" fn napi_get_value_bool(env: napi_env, value: napi_value, result: *bool) napi_status;
pub extern "c" fn napi_create_string_utf8(env: napi_env, utf8: [*]const u8, length: usize, result: *napi_value) napi_status;
pub extern "c" fn napi_create_uint32(env: napi_env, value: u32, result: *napi_value) napi_status;
pub extern "c" fn napi_define_properties(env: napi_env, object: napi_value, count: usize, descriptors: [*]const napi_property_descriptor) napi_status;
pub extern "c" fn napi_get_undefined(env: napi_env, result: *napi_value) napi_status;
pub extern "c" fn napi_get_boolean(env: napi_env, value: bool, result: *napi_value) napi_status;
pub extern "c" fn napi_create_reference(env: napi_env, value: napi_value, count: u32, result: *napi_ref) napi_status;
pub extern "c" fn napi_get_reference_value(env: napi_env, reference: napi_ref, result: *napi_value) napi_status;
pub extern "c" fn napi_delete_reference(env: napi_env, reference: napi_ref) napi_status;
pub extern "c" fn napi_get_named_property(env: napi_env, object: napi_value, utf8name: [*:0]const u8, result: *napi_value) napi_status;
pub extern "c" fn napi_call_function(env: napi_env, recv: napi_value, function: napi_value, argc: usize, argv: [*]const napi_value, result: ?*napi_value) napi_status;
pub extern "c" fn napi_throw_error(env: napi_env, code: ?[*:0]const u8, message: [*:0]const u8) napi_status;
pub extern "c" fn napi_throw_type_error(env: napi_env, code: ?[*:0]const u8, message: [*:0]const u8) napi_status;

// ---- HiLog ---------------------------------------------------------------

pub extern "c" fn OH_LOG_Print(log_type: c_int, level: c_int, domain: c_uint, tag: [*:0]const u8, format: [*:0]const u8, ...) c_int;

pub const log_app: c_int = 0;
pub const log_debug: c_int = 3;
pub const log_info: c_int = 4;
pub const log_warn: c_int = 5;
pub const log_error: c_int = 6;

// 应用自定义日志域与标签，过滤 hilog 时用 -T Sniplite。
pub const log_domain: c_uint = 0xD001;
pub const log_tag: [*:0]const u8 = "Sniplite";

// std.log 的落点：整条消息先拼进缓冲再以一个 {public} 字符串交给 hilog，
// hilog 的格式化比 Zig 少，消息本身不再参与 hilog 的格式化。
pub fn logFn(comptime level: std.log.Level, comptime scope: @TypeOf(.enum_literal), comptime format: []const u8, args: anytype) void {
    const hilog_level: c_int = switch (level) {
        .err => log_error,
        .warn => log_warn,
        .info => log_info,
        .debug => log_debug,
    };
    var buffer: [1024]u8 = undefined;
    const text = std.fmt.bufPrint(buffer[0 .. buffer.len - 1], format, args) catch blk: {
        break :blk std.fmt.bufPrint(buffer[0 .. buffer.len - 1], "{s}（消息超长，只留下格式串）", .{format}) catch blk2: {
            break :blk2 buffer[0..0];
        };
    };
    buffer[text.len] = 0;
    if (scope == .default) {
        _ = OH_LOG_Print(log_app, hilog_level, log_domain, log_tag, "%{public}s", @as([*:0]const u8, @ptrCast(&buffer)));
    } else {
        var line: [1088]u8 = undefined;
        const body = std.fmt.bufPrint(line[0 .. line.len - 1], "{s}: {s}", .{ @tagName(scope), text }) catch text;
        @memcpy(line[0..body.len], body);
        line[body.len] = 0;
        _ = OH_LOG_Print(log_app, hilog_level, log_domain, log_tag, "%{public}s", @as([*:0]const u8, @ptrCast(&line)));
    }
}

// ---- 进程状态 -------------------------------------------------------------

// 宿主对一个异步 op 的答复回调：ok 为 ArkTS 侧是否成功，json 是结果或错误描述。
pub const HostHandler = *const fn (ok: bool, json: []const u8, ctx: ?*anyopaque) void;

const PendingRequest = struct {
    id: u32,
    handler: HostHandler,
    ctx: ?*anyopaque,
};

// 核心只有一份（main.zig 的 core_state），平台状态也只有一份。
pub const Runtime = struct {
    started: bool = false,
    env: napi_env = null,
    host_ref: napi_ref = null,
    files_dir: [max_path]u8 = @splat(0),
    files_dir_len: usize = 0,
    requests: [max_pending_requests]?PendingRequest = @splat(null),
    next_request_id: u32 = 1,

    // 应用沙箱 files 目录，start 时由 ArkTS 侧给出。
    pub fn filesDir(self: *const Runtime) []const u8 {
        return self.files_dir[0..self.files_dir_len];
    }
};

pub var runtime: Runtime = .{};

// 保持 ArkTS host 对象引用并记录沙箱目录。调用方负责只调用一次。
pub fn attachHost(env: napi_env, host: napi_value, files_dir: []const u8) bool {
    std.debug.assert(!runtime.started);
    if (files_dir.len == 0 or files_dir.len >= max_path) return false;
    var reference: napi_ref = null;
    if (napi_create_reference(env, host, 1, &reference) != napi_ok) return false;
    @memcpy(runtime.files_dir[0..files_dir.len], files_dir);
    runtime.files_dir[files_dir.len] = 0;
    runtime.files_dir_len = files_dir.len;
    runtime.env = env;
    runtime.host_ref = reference;
    runtime.started = true;
    return true;
}

// 释放 host 引用并清空进程状态。
pub fn detachHost() void {
    if (!runtime.started) return;
    if (runtime.host_ref) |reference| {
        if (napi_delete_reference(runtime.env, reference) != napi_ok) std.log.err("释放 host 引用失败", .{});
    }
    runtime = .{};
}

fn nextRequestId(id: u32) u32 {
    return if (id == std.math.maxInt(u32)) 1 else id + 1;
}

fn requestIdPending(id: u32) bool {
    for (runtime.requests) |slot| {
        const entry = slot orelse continue;
        if (entry.id == id) return true;
    }
    return false;
}

fn allocateRequest(handler: HostHandler, ctx: ?*anyopaque) ?u32 {
    for (&runtime.requests) |*slot| {
        if (slot.* != null) continue;
        var id = runtime.next_request_id;
        while (requestIdPending(id)) id = nextRequestId(id);
        runtime.next_request_id = nextRequestId(id);
        slot.* = .{ .id = id, .handler = handler, .ctx = ctx };
        return id;
    }
    return null;
}

fn releaseRequest(id: u32) void {
    for (&runtime.requests) |*slot| {
        const entry = slot.* orelse continue;
        if (entry.id != id) continue;
        slot.* = null;
        return;
    }
}

// 调 ArkTS 宿主的 host(op, json, id)。handler 为空是通知类 op，id 传 0；
// 非空是异步 op，分配请求编号，ArkTS 答复 hostResult 时回到 handler。
pub fn callHost(op: []const u8, json: []const u8, handler: ?HostHandler, ctx: ?*anyopaque) bool {
    const env = runtime.env orelse return false;
    const host_ref = runtime.host_ref orelse return false;
    var host: napi_value = null;
    if (napi_get_reference_value(env, host_ref, &host) != napi_ok) return false;
    var function: napi_value = null;
    if (napi_get_named_property(env, host, "host", &function) != napi_ok) return false;
    var kind: c_int = 0;
    if (napi_typeof(env, function, &kind) != napi_ok or kind != napi_function) return false;
    var arguments: [3]napi_value = undefined;
    if (napi_create_string_utf8(env, op.ptr, op.len, &arguments[0]) != napi_ok) return false;
    if (napi_create_string_utf8(env, json.ptr, json.len, &arguments[1]) != napi_ok) return false;
    var id: u32 = 0;
    if (handler) |callback| {
        id = allocateRequest(callback, ctx) orelse return false;
    }
    if (napi_create_uint32(env, id, &arguments[2]) != napi_ok) {
        if (handler != null) releaseRequest(id);
        return false;
    }
    const status = napi_call_function(env, host, function, arguments.len, &arguments, null);
    if (status != napi_ok) {
        if (handler != null) releaseRequest(id);
        return false;
    }
    return true;
}

// hostResult 的落点：找到等待的请求并回调，未知编号返回 false。
pub fn resolveHostResult(id: u32, ok: bool, json: []const u8) bool {
    if (id == 0) return false;
    for (&runtime.requests) |*slot| {
        const entry = slot.* orelse continue;
        if (entry.id != id) continue;
        slot.* = null;
        entry.handler(ok, json, entry.ctx);
        return true;
    }
    return false;
}

// ---- 窗口种类的输入分派 -----------------------------------------------------
//
// capture 与 input 拿到某个 surface 的事件后按 kind 查表：kind=pin 与 kind=settings
// 由本库的 pins.zig、settings_ui.zig 处理，其余种类（main、overlay）交回给抓屏与
// 合成一方。表放在这里，两边都不必在合并前引用对方的文件。

pub const KindHandlers = struct {
    context: ?*anyopaque = null,
    // 窗口内物理像素坐标的指针事件；返回 true 表示已消费。
    // wheel 是滚轮的竖直增量，与 snip_pointer_event_t 的 wheel_delta_y 同单位。
    pointer: ?*const fn (ctx: ?*anyopaque, window_id: u32, kind: []const u8, phase: types.PointerKind, x: i32, y: i32, button: types.Button, wheel: f32, modifiers: u32) bool = null,
    // 归一化的键盘事件；返回 true 表示已消费。
    key: ?*const fn (ctx: ?*anyopaque, window_id: u32, kind: []const u8, event: *const types.KeyEvent) bool = null,
    // 窗口页面已经被 ArkTS 销毁。
    closed: ?*const fn (ctx: ?*anyopaque, window_id: u32, kind: []const u8) void = null,
};

const kind_slots = 4;
const KindEntry = struct { kind: []const u8 = "", handlers: KindHandlers = .{} };
var kinds: [kind_slots]KindEntry = @splat(.{});

// 登记一种窗口的处理器；同一种类再次登记会覆盖。
pub fn bindKind(kind: []const u8, handlers: KindHandlers) bool {
    for (&kinds) |*entry| {
        if (entry.kind.len != 0 and !std.mem.eql(u8, entry.kind, kind)) continue;
        entry.* = .{ .kind = kind, .handlers = handlers };
        return true;
    }
    std.log.err("窗口种类 {s} 的处理器表已满", .{kind});
    return false;
}

fn kindHandlers(kind: []const u8) ?KindHandlers {
    for (kinds) |entry| {
        if (entry.kind.len == 0) continue;
        if (std.mem.eql(u8, entry.kind, kind)) return entry.handlers;
    }
    return null;
}

// 指针事件：交给该类窗口的处理器，返回 true 表示已经消费，不再送核心。
pub fn dispatchPointer(window_id: u32, kind: []const u8, phase: types.PointerKind, x: i32, y: i32, button: types.Button, wheel: f32, modifiers: u32) bool {
    const handlers = kindHandlers(kind) orelse return false;
    const pointer = handlers.pointer orelse return false;
    return pointer(handlers.context, window_id, kind, phase, x, y, button, wheel, modifiers);
}

// 键盘事件：同上。
pub fn dispatchKey(window_id: u32, kind: []const u8, event: *const types.KeyEvent) bool {
    const handlers = kindHandlers(kind) orelse return false;
    const key = handlers.key orelse return false;
    return key(handlers.context, window_id, kind, event);
}

// 窗口页面销毁：只有登记过处理器的种类才收这条通知。
pub fn dispatchClosed(window_id: u32, kind: []const u8) void {
    const handlers = kindHandlers(kind) orelse return;
    const closed = handlers.closed orelse return;
    closed(handlers.context, window_id, kind);
}

// 周期性回调：设置窗的点击涟漪要逐帧重画，compositor 的呈现与输入路径调它。
pub var tick_handler: ?*const fn (now_ms: f64) void = null;

pub fn feedTick(now_ms: f64) void {
    if (tick_handler) |handler| handler(now_ms);
}

// ---- 单调时钟 --------------------------------------------------------------

const Timespec = extern struct { sec: i64, nsec: i64 };
const clock_monotonic: c_int = 1;
extern "c" fn clock_gettime(clock: c_int, ts: *Timespec) c_int;

// 单调时钟毫秒值：核心的 now_ms 钩子与平台自己的动画计时共用。
pub fn monotonicMs() f64 {
    var ts: Timespec = undefined;
    if (clock_gettime(clock_monotonic, &ts) != 0) @panic("clock_gettime(CLOCK_MONOTONIC) 失败");
    return @as(f64, @floatFromInt(ts.sec)) * 1000.0 + @as(f64, @floatFromInt(ts.nsec)) / 1_000_000.0;
}

// ---- 平台钩子表 -----------------------------------------------------------
//
// platform.zig 在 start 时把装配好的钩子表挂在这里，供 pins.zig 这类模块取用
// 平台能力（贴图命令要写剪贴板、打开保存对话框）。核心关闭后清空。

pub var hooks: ?*const types.Platform = null;

// ---- 会话显示登记表 -------------------------------------------------------
//
// 抓屏侧在 capture_begin 里为每个显示登记系统 displayId、屏幕矩形与覆盖窗编号，
// capture_end 时清空。窗口识别（snap.zig）取 displayId 与屏幕尺寸，
// 贴图编辑（pins.zig 的 pin_move_editor）取覆盖窗编号与矩形。

pub const max_session_displays = 16;

pub const SessionDisplay = struct {
    display_id: u64 = 0,
    // 屏幕在全局坐标系里的矩形（物理像素）。
    bounds: types.Rect = .{},
    // 该屏覆盖窗（kind=overlay）的窗口编号，0 表示还未创建。
    overlay_window_id: u32 = 0,
};

var session_displays: [max_session_displays]SessionDisplay = @splat(.{});
var session_display_count: usize = 0;

// 按显示序号登记一项，抓屏侧每建一屏就调用一次。
pub fn registerSessionDisplay(index: usize, entry: SessionDisplay) void {
    if (index >= max_session_displays) {
        std.log.err("显示序号 {d} 超出登记表上限 {d}", .{ index, max_session_displays });
        return;
    }
    session_displays[index] = entry;
    if (index + 1 > session_display_count) session_display_count = index + 1;
}

// 覆盖窗建好或销毁后更新对应显示的覆盖窗编号。
pub fn setOverlayWindow(index: usize, window_id: u32) bool {
    if (index >= session_display_count) return false;
    session_displays[index].overlay_window_id = window_id;
    return true;
}

// 抓屏结束时清空登记表。
pub fn clearSessionDisplays() void {
    session_displays = @splat(.{});
    session_display_count = 0;
}

// 按显示序号取登记项；没有登记过返回 null。
pub fn sessionDisplay(index: i32) ?SessionDisplay {
    if (index < 0) return null;
    const slot: usize = @intCast(index);
    if (slot >= session_display_count) return null;
    return session_displays[slot];
}

// ---- 整帧呈现 --------------------------------------------------------------
//
// 贴图窗与设置窗的画面去向：compositor.zig 的 Vulkan 路径在 platform.start 里挂上
// 这个函数指针，把 width x height 的 BGRA 整帧显示到 surfaceId 对应的窗口上。
// 为空表示呈现方还没有接上，surface.zig 会显式失败并写 hilog。

pub var present_frame: ?*const fn (surface_id: []const u8, pixels: []const u32, width: i32, height: i32) bool = null;

// ---- 剪贴板读取 -----------------------------------------------------------
//
// 系统剪贴板的读取由 clipboard.zig 实现，platform.zig 的 start 里挂上这两个
// 函数，贴图的 pin_clipboard 从这里取用。函数指针为空表示还没有接线。

// 一张剪贴板图像：紧排 BGRA、行序自上而下、stride 等于 width。
pub const ClipboardImage = struct {
    pixels: []u32,
    width: i32,
    height: i32,
};

// 返回的内存都由 std.heap.c_allocator 分配，调用方用同一个 allocator 释放；
// 没有对应数据或读不到时返回 null。
pub var clipboard_read_image: ?*const fn () ?ClipboardImage = null;
pub var clipboard_read_text: ?*const fn () ?[]u8 = null;

comptime {
    // version、flags、filename、register_func、modname、priv_data 与四个保留字。
    if (@sizeOf(napi_module) != 72) @compileError("napi_module 必须是 72 字节");
}
