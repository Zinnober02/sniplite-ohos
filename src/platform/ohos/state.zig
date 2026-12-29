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

// napi_valuetype 的取值（3 与 5 平台层用不到，不声明）。
pub const napi_boolean: c_int = 2;
pub const napi_number: c_int = 3;
pub const napi_string: c_int = 4;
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
pub extern "c" fn napi_get_value_double(env: napi_env, value: napi_value, result: *f64) napi_status;
pub extern "c" fn napi_get_value_bool(env: napi_env, value: napi_value, result: *bool) napi_status;
pub extern "c" fn napi_create_string_utf8(env: napi_env, utf8: [*]const u8, length: usize, result: *napi_value) napi_status;
pub extern "c" fn napi_create_uint32(env: napi_env, value: u32, result: *napi_value) napi_status;
pub extern "c" fn napi_create_int32(env: napi_env, value: i32, result: *napi_value) napi_status;
pub extern "c" fn napi_define_properties(env: napi_env, object: napi_value, count: usize, descriptors: [*]const napi_property_descriptor) napi_status;
pub extern "c" fn napi_get_undefined(env: napi_env, result: *napi_value) napi_status;
pub extern "c" fn napi_get_boolean(env: napi_env, value: bool, result: *napi_value) napi_status;
pub extern "c" fn napi_create_reference(env: napi_env, value: napi_value, count: u32, result: *napi_ref) napi_status;
pub extern "c" fn napi_get_reference_value(env: napi_env, reference: napi_ref, result: *napi_value) napi_status;
pub extern "c" fn napi_delete_reference(env: napi_env, reference: napi_ref) napi_status;
pub extern "c" fn napi_get_named_property(env: napi_env, object: napi_value, utf8name: [*:0]const u8, result: *napi_value) napi_status;
pub extern "c" fn napi_call_function(env: napi_env, recv: napi_value, function: napi_value, argc: usize, argv: [*]const napi_value, result: ?*napi_value) napi_status;
pub extern "c" fn napi_throw_error(env: napi_env, code: ?[*:0]const u8, message: [*:0]const u8) napi_status;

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

    // 应用沙箱 files 目录，start 时由 ArkTS 侧给出。
    pub fn filesDir(self: *const Runtime) []const u8 {
        return self.files_dir[0..self.files_dir_len];
    }
};

pub var runtime: Runtime = .{};

// 最近一次收到指针或键盘输入的窗口编号；核心同步触发的保存对话框用它作为选择器宿主。
pub var last_input_window_id: u32 = 0;

// 请求编号跨多次 start 递增，避免重启后新请求沿用上一轮未答复的编号。
var next_request_id: u32 = 1;

// ---- 剪贴板读取（平台实现由 clipboard.zig 挂上，T6 的 pins.zig 调用） ----

// 紧排 BGRA（行距等于 width、自上而下、alpha 预乘）的剪贴板图像。
pub const ClipboardImage = struct { pixels: []u32, width: i32, height: i32 };

// 返回的内存由 std.heap.c_allocator 分配，调用方用同一个 allocator 释放；没有对应数据返回 null。
pub var clipboard_read_image: ?*const fn () ?ClipboardImage = null;
pub var clipboard_read_text: ?*const fn () ?[]u8 = null;

// 对话框内容变化后请求重画某个 kind 的全部 surface；由 compositor 在初始化时设置。
pub var dialog_refresh: ?*const fn (kind: []const u8) void = null;

// ---- JSON 文本 ------------------------------------------------------------

// 把 text 按 JSON 字符串规则（含两端引号）写进 out，返回写入的切片；缓冲不足返回 null。
pub fn jsonQuote(out: []u8, text: []const u8) ?[]u8 {
    if (out.len < 2) return null;
    var n: usize = 0;
    out[n] = '"';
    n += 1;
    const hex = "0123456789abcdef";
    for (text) |c| {
        if (n + 8 > out.len) return null;
        switch (c) {
            '"' => {
                out[n] = '\\';
                out[n + 1] = '"';
                n += 2;
            },
            '\\' => {
                out[n] = '\\';
                out[n + 1] = '\\';
                n += 2;
            },
            '\n' => {
                out[n] = '\\';
                out[n + 1] = 'n';
                n += 2;
            },
            '\r' => {
                out[n] = '\\';
                out[n + 1] = 'r';
                n += 2;
            },
            '\t' => {
                out[n] = '\\';
                out[n + 1] = 't';
                n += 2;
            },
            0...8, 11, 12, 14...31 => {
                // 控制字符走 \u00XX，保证结果是合法 JSON。
                out[n] = '\\';
                out[n + 1] = 'u';
                out[n + 2] = '0';
                out[n + 3] = '0';
                out[n + 4] = hex[c >> 4];
                out[n + 5] = hex[c & 15];
                n += 6;
            },
            else => {
                out[n] = c;
                n += 1;
            },
        }
    }
    if (n + 1 > out.len) return null;
    out[n] = '"';
    n += 1;
    return out[0..n];
}

// ---- host op 答复的解析 ----------------------------------------------------
//
// op 的答复是 JSON 文本。解析用 std.json，字符串字段指向解析树的内存，
// 用完调 Reply.deinit()。

pub const Reply = struct {
    parsed: std.json.Parsed(std.json.Value),

    pub fn deinit(self: *Reply) void {
        self.parsed.deinit();
    }

    // 整数字段；没有这个字段或它不是 JSON 整数时返回 null。
    pub fn int(self: Reply, key: []const u8) ?i64 {
        const object = switch (self.parsed.value) {
            .object => |o| o,
            else => return null,
        };
        const value = object.get(key) orelse return null;
        return switch (value) {
            .integer => |n| n,
            else => null,
        };
    }

    // 布尔字段；没有这个字段或它不是 JSON 布尔时返回 null。
    pub fn boolean(self: Reply, key: []const u8) ?bool {
        const object = switch (self.parsed.value) {
            .object => |o| o,
            else => return null,
        };
        const value = object.get(key) orelse return null;
        return switch (value) {
            .bool => |b| b,
            else => null,
        };
    }

    // 字符串字段；没有这个字段或它不是字符串时返回 null。
    pub fn string(self: Reply, key: []const u8) ?[]const u8 {
        const object = switch (self.parsed.value) {
            .object => |o| o,
            else => return null,
        };
        const value = object.get(key) orelse return null;
        return switch (value) {
            .string => |s| s,
            else => null,
        };
    }

    // 数组字段；没有这个字段或它不是数组时返回 null。
    pub fn array(self: Reply, key: []const u8) ?[]std.json.Value {
        const object = switch (self.parsed.value) {
            .object => |o| o,
            else => return null,
        };
        const value = object.get(key) orelse return null;
        return switch (value) {
            .array => |items| items.items,
            else => null,
        };
    }
};

// 解析 op 的答复文本；不是合法 JSON 时写 hilog 并返回 null。
pub fn parseReply(json: []const u8) ?Reply {
    const parsed = std.json.parseFromSlice(std.json.Value, std.heap.c_allocator, json, .{}) catch |err| {
        std.log.err("op 答复不是合法 JSON（{s}）：{s}", .{ @errorName(err), json });
        return null;
    };
    return .{ .parsed = parsed };
}

// 宿主答复里的 windowId：正整数且不超过 u32 上限；解析失败或字段不合法时返回 null。
pub fn replyWindowId(json: []const u8) ?u32 {
    var reply = parseReply(json) orelse return null;
    defer reply.deinit();
    const id = reply.int("windowId") orelse return null;
    if (id <= 0 or id > std.math.maxInt(u32)) return null;
    return @intCast(id);
}

// 从 JSON 对象值里取字符串字段。
pub fn objectString(value: std.json.Value, key: []const u8) ?[]const u8 {
    const object = switch (value) {
        .object => |o| o,
        else => return null,
    };
    const field = object.get(key) orelse return null;
    return switch (field) {
        .string => |s| s,
        else => null,
    };
}

// 从 JSON 对象值里取整数字段。
pub fn objectInt(value: std.json.Value, key: []const u8) ?i64 {
    const object = switch (value) {
        .object => |o| o,
        else => return null,
    };
    const field = object.get(key) orelse return null;
    return switch (field) {
        .integer => |n| n,
        else => null,
    };
}

// 从 JSON 对象值里取字符串数组字段。
pub fn objectStrings(value: std.json.Value, key: []const u8) ?[]std.json.Value {
    const object = switch (value) {
        .object => |o| o,
        else => return null,
    };
    const field = object.get(key) orelse return null;
    return switch (field) {
        .array => |items| items.items,
        else => null,
    };
}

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
        var id = next_request_id;
        while (requestIdPending(id)) id = nextRequestId(id);
        next_request_id = nextRequestId(id);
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

// ---- 窗口与通知 op 的统一发送：请求 JSON 的字段名与形状只在这里拼 -------------

// createWindow：rect 为空时不带 rect 字段（overlay 铺满屏幕）。
pub fn sendCreateWindow(role: []const u8, display_id: u64, rect: ?types.Rect, immersive: bool, topmost: bool, visible: bool, handler: ?HostHandler, ctx: ?*anyopaque) bool {
    var buffer: [256]u8 = undefined;
    const json = if (rect) |r|
        std.fmt.bufPrint(&buffer, "{{\"role\":\"{s}\",\"displayId\":{d},\"rect\":[{d},{d},{d},{d}],\"immersive\":{s},\"topmost\":{s},\"visible\":{s}}}", .{
            role, display_id, r.left, r.top, r.right, r.bottom, if (immersive) "true" else "false", if (topmost) "true" else "false", if (visible) "true" else "false",
        }) catch {
            std.log.err("createWindow 请求超出 {d} 字节缓冲（role={s}）", .{ buffer.len, role });
            return false;
        }
    else
        std.fmt.bufPrint(&buffer, "{{\"role\":\"{s}\",\"displayId\":{d},\"immersive\":{s},\"topmost\":{s},\"visible\":{s}}}", .{
            role, display_id, if (immersive) "true" else "false", if (topmost) "true" else "false", if (visible) "true" else "false",
        }) catch {
            std.log.err("createWindow 请求超出 {d} 字节缓冲（role={s}）", .{ buffer.len, role });
            return false;
        };
    return callHost("createWindow", json, handler, ctx);
}

// createWindow 的子窗版本：parentWindowId 指向已经创建的主窗口。
pub fn sendCreateChildWindow(role: []const u8, parent_window_id: u32, display_id: u64, rect: types.Rect, mask_thickness: i32, immersive: bool, topmost: bool, visible: bool, handler: ?HostHandler, ctx: ?*anyopaque) bool {
    var buffer: [320]u8 = undefined;
    const json = std.fmt.bufPrint(&buffer, "{{\"role\":\"{s}\",\"parentWindowId\":{d},\"displayId\":{d},\"rect\":[{d},{d},{d},{d}],\"maskThickness\":{d},\"immersive\":{s},\"topmost\":{s},\"visible\":{s}}}", .{
        role, parent_window_id, display_id, rect.left, rect.top, rect.right, rect.bottom, mask_thickness, if (immersive) "true" else "false", if (topmost) "true" else "false", if (visible) "true" else "false",
    }) catch {
        std.log.err("createWindow 请求超出 {d} 字节缓冲（role={s}）", .{ buffer.len, role });
        return false;
    };
    return callHost("createWindow", json, handler, ctx);
}

pub fn sendDestroyWindow(window_id: u32, handler: ?HostHandler, ctx: ?*anyopaque) bool {
    var buffer: [64]u8 = undefined;
    const json = std.fmt.bufPrint(&buffer, "{{\"windowId\":{d}}}", .{window_id}) catch return false;
    return callHost("destroyWindow", json, handler, ctx);
}

pub fn sendWindowRect(window_id: u32, rect: types.Rect, handler: ?HostHandler, ctx: ?*anyopaque) bool {
    var buffer: [128]u8 = undefined;
    const json = std.fmt.bufPrint(&buffer, "{{\"windowId\":{d},\"rect\":[{d},{d},{d},{d}]}}", .{ window_id, rect.left, rect.top, rect.right, rect.bottom }) catch return false;
    return callHost("setWindowRect", json, handler, ctx);
}

// 引导窗阶段切换：按新的边框厚度重建窗口遮罩。
pub fn sendWindowMask(window_id: u32, rect: types.Rect, mask_thickness: i32) bool {
    var buffer: [160]u8 = undefined;
    const json = std.fmt.bufPrint(&buffer, "{{\"windowId\":{d},\"rect\":[{d},{d},{d},{d}],\"maskThickness\":{d}}}", .{ window_id, rect.left, rect.top, rect.right, rect.bottom, mask_thickness }) catch return false;
    return callHost("setWindowMask", json, null, null);
}

pub fn sendWindowVisible(window_id: u32, visible: bool, handler: ?HostHandler, ctx: ?*anyopaque) bool {
    var buffer: [128]u8 = undefined;
    const json = std.fmt.bufPrint(&buffer, "{{\"windowId\":{d},\"visible\":{s}}}", .{ window_id, if (visible) "true" else "false" }) catch return false;
    return callHost("setWindowVisible", json, handler, ctx);
}

pub fn sendWindowTopmost(window_id: u32, topmost: bool, handler: ?HostHandler, ctx: ?*anyopaque) bool {
    var buffer: [128]u8 = undefined;
    const json = std.fmt.bufPrint(&buffer, "{{\"windowId\":{d},\"topmost\":{s}}}", .{ window_id, if (topmost) "true" else "false" }) catch return false;
    return callHost("setWindowTopmost", json, handler, ctx);
}

pub fn sendWindowTouchable(window_id: u32, touchable: bool, handler: ?HostHandler, ctx: ?*anyopaque) bool {
    var buffer: [128]u8 = undefined;
    const json = std.fmt.bufPrint(&buffer, "{{\"windowId\":{d},\"touchable\":{s}}}", .{ window_id, if (touchable) "true" else "false" }) catch return false;
    return callHost("setWindowTouchable", json, handler, ctx);
}

// 通知类 op：文本超出引号缓冲或 host 不可用时只写 hilog，调用方不关心结果。
// cursor：通知类 op，windowId 缺省时按设置窗或主窗口处理（设置页的旧调用不带窗口编号）。
pub fn sendCursor(window_id: u32, style: i32) bool {
    var buffer: [128]u8 = undefined;
    const json = if (window_id != 0)
        std.fmt.bufPrint(&buffer, "{{\"style\":{d},\"windowId\":{d}}}", .{ style, window_id }) catch return false
    else
        std.fmt.bufPrint(&buffer, "{{\"style\":{d}}}", .{style}) catch return false;
    return callHost("cursor", json, null, null);
}

// refreshTray：通知类 op，请 ArkTS 按当前录制状态重建托盘菜单。
pub fn sendRefreshTray() bool {
    return callHost("refreshTray", "{}", null, null);
}

pub fn sendNotify(level: []const u8, text: []const u8) bool {
    return sendNotifyWindow(0, level, text);
}

// 当前覆盖窗编号，用于把提示显示在截图窗口上。
pub fn activeOverlayWindow() u32 {
    for (display_infos) |info| {
        if (info.overlay_window_id != 0) return info.overlay_window_id;
    }
    return 0;
}

pub fn sendNotifyWindow(window_id: u32, level: []const u8, text: []const u8) bool {
    var quoted_buffer: [512]u8 = undefined;
    const quoted = jsonQuote(&quoted_buffer, text) orelse {
        std.log.err("通知文本超出 {d} 字节引号缓冲：{s}", .{ quoted_buffer.len, text });
        return false;
    };
    var buffer: [768]u8 = undefined;
    const json = if (window_id != 0)
        std.fmt.bufPrint(&buffer, "{{\"text\":{s},\"level\":\"{s}\",\"windowId\":{d}}}", .{ quoted, level, window_id }) catch return false
    else
        std.fmt.bufPrint(&buffer, "{{\"text\":{s},\"level\":\"{s}\"}}", .{ quoted, level }) catch return false;
    return callHost("notify", json, null, null);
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

// ---- 窗口输入与帧驱动（compositor 按 kind 查表） ----------------------------
//
// compositor 的输入分发按 surface 的 kind 查这张表：kind=pin 与 kind=settings 由本库
// 的 pins.zig、settings_ui.zig 在 platform.start 里登记，其余种类（main、overlay）
// 没有登记，事件照旧送核心。签名与 T2 在 state.zig 里的声明保持一致。

pub const WindowHandlers = struct {
    kind: []const u8,
    // 窗口内容区物理像素坐标的指针事件；返回 true 表示已消费，不再送核心。
    // wheel 是滚轮的竖直增量，与 snip_pointer_event_t 的 wheel_delta_y 同单位。
    pointer: ?*const fn (kind: []const u8, window_id: u32, phase: types.PointerKind, x: i32, y: i32, button: types.Button, wheel: f32, modifiers: u32) bool = null,
    // 归一化的键盘事件（带 virtual_key 与 modifiers）；返回 true 表示已消费。
    key: ?*const fn (kind: []const u8, window_id: u32, event: *const types.KeyEvent) bool = null,
    // 把该窗口当前的整帧写进 pixels（BGRA，行距 width）；写完返回 true。
    paint: ?*const fn (kind: []const u8, window_id: u32, width: i32, height: i32, pixels: [*]u32) bool = null,
    // 窗口页面已经被 ArkTS 销毁。
    closed: ?*const fn (kind: []const u8, window_id: u32) void = null,
    // surface 尺寸变了（交换链按新尺寸重建）：自己出帧的窗口按新尺寸重画。
    resized: ?*const fn (kind: []const u8, window_id: u32, surface_id: []const u8, width: i32, height: i32) void = null,
};

pub var window_handlers: [8]?WindowHandlers = @splat(null);

// 登记一种窗口的处理器；同 kind 再次登记会覆盖。
pub fn registerWindowHandlers(handlers: WindowHandlers) bool {
    for (&window_handlers) |*entry| {
        const existing = entry.* orelse {
            entry.* = handlers;
            return true;
        };
        if (!std.mem.eql(u8, existing.kind, handlers.kind)) continue;
        entry.* = handlers;
        return true;
    }
    std.log.err("窗口种类 {s} 的处理器表已满", .{handlers.kind});
    return false;
}

// 帧驱动回调：返回是否还需要下一帧；有逐帧动画的窗口才让它保持运行。
pub var frame_tick: ?*const fn (now_ms: f64) bool = null;
// 当前是否有窗口在等下一帧，没有动画时 ticker 不启动。
pub var animation_active: ?*const fn () bool = null;

// ---- 主屏查询与缩放 --------------------------------------------------------

const display_manager_ok: c_int = 0;

extern "c" fn OH_NativeDisplayManager_GetDefaultDisplayId(display_id: *u64) c_int;
extern "c" fn OH_NativeDisplayManager_GetDefaultDisplayWidth(width: *i32) c_int;
extern "c" fn OH_NativeDisplayManager_GetDefaultDisplayHeight(height: *i32) c_int;
extern "c" fn OH_NativeDisplayManager_GetDefaultDisplayDensityPixels(density: *f32) c_int;

// 主屏的编号、物理像素尺寸与缩放因子。
pub const DefaultDisplay = struct {
    id: u64 = 0,
    width: i32 = 0,
    height: i32 = 0,
    scale: f32 = 1.0,
};

// 屏幕缩放因子（逻辑尺寸到物理像素的倍数）：统一用 DensityPixels 这一个来源。
// 取不到或值不合理时写 hilog 并返回 1.0。
pub fn uiScale() f32 {
    var density: f32 = 0.0;
    if (OH_NativeDisplayManager_GetDefaultDisplayDensityPixels(&density) != display_manager_ok or density <= 0.0) {
        std.log.warn("OH_NativeDisplayManager_GetDefaultDisplayDensityPixels 取不到有效值，按 1.0 处理", .{});
        return 1.0;
    }
    return density;
}

// 主屏信息：编号、物理像素尺寸与缩放。取不到的字段按 0 或 1.0 记，并在 hilog 写明。
pub fn defaultDisplay() DefaultDisplay {
    var display = DefaultDisplay{ .scale = uiScale() };
    if (OH_NativeDisplayManager_GetDefaultDisplayId(&display.id) != display_manager_ok) {
        std.log.warn("取不到主屏编号", .{});
        display.id = 0;
    }
    if (OH_NativeDisplayManager_GetDefaultDisplayWidth(&display.width) != display_manager_ok or
        OH_NativeDisplayManager_GetDefaultDisplayHeight(&display.height) != display_manager_ok)
    {
        std.log.warn("取不到主屏尺寸", .{});
        display.width = 0;
        display.height = 0;
    }
    return display;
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

// 后台线程用的毫秒睡眠（录屏与长截图的采集线程、轮询用）。
extern "c" fn nanosleep(req: *const Timespec, rem: ?*Timespec) c_int;

// 线程休眠若干毫秒（采集线程的轮询间隔与定时器共用）。
pub fn sleepMs(ms: u64) void {
    const req = Timespec{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * 1_000_000) };
    _ = nanosleep(&req, null);
}

// ---- 平台钩子表 -----------------------------------------------------------
//
// platform.zig 在 start 时把装配好的钩子表挂在这里，供 pins.zig 这类模块取用
// 平台能力（贴图命令要写剪贴板、打开保存对话框）。核心关闭后清空。

pub var hooks: ?*const types.Platform = null;

// 配置文件成功写入后的通知：配置重写意味着设置变了，平台层用它把新的全局快捷键表
// 重新发给 ArkTS（hotkeys op）。核心关闭后清空。
pub var config_changed: ?*const fn () void = null;


// ---- 整帧呈现 --------------------------------------------------------------
//
// 贴图窗与设置窗的画面去向：compositor.zig 的 Vulkan 路径在 platform.start 里挂上
// 这个函数指针，把 width x height 的 BGRA 整帧显示到 surfaceId 对应的窗口上。
// 为空表示呈现方还没有接上，surface.zig 会显式失败并写 hilog。

pub var present_frame: ?*const fn (surface_id: []const u8, pixels: []const u32, width: i32, height: i32) bool = null;

// ---- 显示查询（抓屏、长截图、录屏、窗口识别共用）--------------------------
//
// capture.zig 在 capture_begin 枚举显示、填完 snip_display_list_t 之后，按
// snip_display_t 的下标逐项登记（setDisplayInfo 或直接写 display_infos）。
// longshot.zig 与 record.zig 用钩子收到的 display_index 查 OH 物理屏 id，
// record_ui.zig 用缩放与屏幕尺寸摆放控制条，snap.zig 与 pins.zig 用 displayId、
// 物理像素尺寸与覆盖窗编号。capture_end 只清覆盖窗编号，其余字段留着，
// 让 capture_end 之后才跑的 long_capture_start 等入口仍能查到最近一次的显示信息。

// 与核心的 snip_display_list_t 同一上限：display_infos 的下标对得上 snip_display_t。
pub const max_session_displays = types.MAX_DISPLAYS;

pub const DisplayInfo = struct {
    // OH 物理屏 id，供 OH_AVScreenCapture 的 displayId、SetCaptureArea 与
    // OH_WindowManager_GetAllWindowLayoutInfoList 使用。主屏的编号就是 0。
    id: u64 = 0,
    // 屏幕缩放因子，控制条与设置窗按它从逻辑尺寸换算物理像素。
    scale: f32 = 1.0,
    // 屏幕物理像素尺寸，控制条与贴图定位时用来夹取位置。
    width: i32 = 0,
    height: i32 = 0,
    // 屏幕在桌面里的原点，贴图把全局指针坐标换算成屏幕局部坐标。
    left: i32 = 0,
    top: i32 = 0,
    // 该屏覆盖窗（kind=overlay）的窗口编号，0 表示还没有建好。
    overlay_window_id: u32 = 0,
};

pub var display_infos: [max_session_displays]DisplayInfo = @splat(.{});

// 抓屏侧枚举显示后调用：按显示序号登记（下标与 snip_display_t 一致）。
pub fn setDisplayInfo(index: usize, info: DisplayInfo) void {
    if (index >= max_session_displays) {
        std.log.err("显示序号 {d} 超出登记表上限 {d}", .{ index, max_session_displays });
        return;
    }
    const overlay = display_infos[index].overlay_window_id;
    display_infos[index] = info;
    // 覆盖窗编号可能先于显示项到达，重建显示项时保留它。
    if (info.overlay_window_id == 0 and overlay != 0) display_infos[index].overlay_window_id = overlay;
}


// 按显示序号取登记项；尺寸为零表示该槽位没有登记。
pub fn displayInfo(index: i32) ?DisplayInfo {
    if (index < 0) return null;
    const slot: usize = @intCast(index);
    if (slot >= max_session_displays) return null;
    const info = display_infos[slot];
    if (info.width <= 0 or info.height <= 0) return null;
    return info;
}

// ---- 窗口处理登记 ----------------------------------------------------------

// 要求马上重画并送显录屏条窗口；compositor.init 填上。
pub var record_refresh: ?*const fn () callconv(.c) void = null;

// 要求马上重画并送显长截图工具栏 / 预览条（kind = long）；compositor.init 填上。
pub var long_refresh: ?*const fn () callconv(.c) void = null;

// 要求马上重画并送显采集区域边框窗（kind = guide）；compositor.init 填上。
pub var guide_refresh: ?*const fn () callconv(.c) void = null;



comptime {
    // version、flags、filename、register_func、modname、priv_data 与四个保留字。
    if (@sizeOf(napi_module) != 72) @compileError("napi_module 必须是 72 字节");
}
