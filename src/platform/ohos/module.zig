//
// module.zig
//
// 鸿蒙 NAPI 模块：模块注册、导出表与 ArkTS 侧调用的入口。
//
// 参数与返回值按 docs/ohos-napi-contract.md 定稿：返回值都是 boolean，参数类型
// 不对直接抛 JS 异常；操作本身的失败返回 false 并写 hilog，调用方必须检查。
//

const std = @import("std");
const state = @import("state.zig");
const platform = @import("platform.zig");
const longshot = @import("longshot.zig");
const record = @import("record.zig");
const pins = @import("pins.zig");

// 与 ArkTS 侧 import 的库名一致：libsniplite.so 的模块名是 sniplite。
const module_name: [*:0]const u8 = "sniplite";

// 整个平台的日志都交给 hilog。
pub const std_options: std.Options = .{ .logFn = state.logFn };

// 等待识别的图像以 ArrayBuffer 交给 ArkTS（js_native_api.h）。
extern "c" fn napi_create_arraybuffer(env: state.napi_env, byte_length: usize, data: *?*anyopaque, result: *state.napi_value) state.napi_status;

const ArgList = struct {
    values: [8]state.napi_value = @splat(null),
    count: usize = 0,
};

// 一次导出调用最多读 8 个参数；边界里的入口都不超过 4 个。
fn readArgs(env: state.napi_env, info: state.napi_callback_info) ?ArgList {
    var list: ArgList = .{};
    var argc: usize = list.values.len;
    if (state.napi_get_cb_info(env, info, &argc, &list.values, null, null) != state.napi_ok) return null;
    list.count = @min(argc, list.values.len);
    return list;
}

fn kindOf(env: state.napi_env, value: state.napi_value) ?c_int {
    if (value == null) return null;
    var kind: c_int = 0;
    if (state.napi_typeof(env, value, &kind) != state.napi_ok) return null;
    return kind;
}

// 定长缓冲里的字符串参数：路径、标识符与短枚举。
fn readString(env: state.napi_env, value: state.napi_value, buffer: []u8) ?[]const u8 {
    if (kindOf(env, value) != state.napi_string) return null;
    var len: usize = 0;
    if (state.napi_get_value_string_utf8(env, value, null, 0, &len) != state.napi_ok) return null;
    if (len >= buffer.len) return null;
    var copied: usize = 0;
    if (state.napi_get_value_string_utf8(env, value, buffer.ptr, buffer.len, &copied) != state.napi_ok) return null;
    return buffer[0..copied];
}

// 可能很长的字符串参数：提交的文本与 op 的结果 JSON。
fn readText(env: state.napi_env, value: state.napi_value, allocator: std.mem.Allocator) ?[]u8 {
    if (kindOf(env, value) != state.napi_string) return null;
    var len: usize = 0;
    if (state.napi_get_value_string_utf8(env, value, null, 0, &len) != state.napi_ok) return null;
    if (len > 16 * 1024 * 1024) return null;
    const buffer = allocator.alloc(u8, len + 1) catch return null;
    var copied: usize = 0;
    if (state.napi_get_value_string_utf8(env, value, buffer.ptr, buffer.len, &copied) != state.napi_ok) {
        allocator.free(buffer);
        return null;
    }
    return buffer[0..copied];
}

fn readU32(env: state.napi_env, value: state.napi_value) ?u32 {
    if (kindOf(env, value) != state.napi_number) return null;
    var out: u32 = 0;
    if (state.napi_get_value_uint32(env, value, &out) != state.napi_ok) return null;
    return out;
}

fn readF32(env: state.napi_env, value: state.napi_value) ?f32 {
    if (kindOf(env, value) != state.napi_number) return null;
    var out: f64 = 0.0;
    if (state.napi_get_value_double(env, value, &out) != state.napi_ok) return null;
    return @floatCast(out);
}

// 物理像素坐标：非负整数，且不超过 i32 上限。
fn readCoord(env: state.napi_env, value: state.napi_value) ?i32 {
    const n = readU32(env, value) orelse return null;
    if (n > std.math.maxInt(i32)) return null;
    return @intCast(n);
}

fn readBool(env: state.napi_env, value: state.napi_value) ?bool {
    if (kindOf(env, value) != state.napi_boolean) return null;
    var out: bool = false;
    if (state.napi_get_value_bool(env, value, &out) != state.napi_ok) return null;
    return out;
}

fn propertyString(env: state.napi_env, object: state.napi_value, name: [*:0]const u8, buffer: []u8) ?[]const u8 {
    var property: state.napi_value = null;
    if (state.napi_get_named_property(env, object, name, &property) != state.napi_ok) return null;
    return readString(env, property, buffer);
}

fn undefinedValue(env: state.napi_env) state.napi_value {
    var out: state.napi_value = null;
    if (state.napi_get_undefined(env, &out) != state.napi_ok) return null;
    return out;
}

fn booleanValue(env: state.napi_env, value: bool) state.napi_value {
    var out: state.napi_value = null;
    if (state.napi_get_boolean(env, value, &out) != state.napi_ok) return undefinedValue(env);
    return out;
}

fn stringValue(env: state.napi_env, text: []const u8) state.napi_value {
    var out: state.napi_value = null;
    if (state.napi_create_string_utf8(env, text.ptr, text.len, &out) != state.napi_ok) return undefinedValue(env);
    return out;
}

// 抛 JS Error 并返回 undefined。参数或状态错误走这条路，调用方看到的是异常。
fn throwError(env: state.napi_env, comptime function: []const u8, comptime message: []const u8) state.napi_value {
    // 名字与描述都是编译期字面量，直接组成一条 C 字符串。
    const text = comptime std.fmt.comptimePrint("{s}: {s}", .{ function, message });
    if (state.napi_throw_error(env, null, text) != state.napi_ok) std.log.err("抛出 JS 异常失败: {s}", .{message});
    return undefinedValue(env);
}

// ---- 导出入口 -------------------------------------------------------------

// start(host)：host 是 ArkTS 对象，带 filesDir 字符串属性与 host(op, json, id) 方法。
fn exportStart(env: state.napi_env, info: state.napi_callback_info) callconv(.c) state.napi_value {
    const args = readArgs(env, info) orelse return throwError(env, "start", "读取参数失败");
    if (args.count != 1) return throwError(env, "start", "参数为 (host)");
    const host = args.values[0];
    if (kindOf(env, host) != state.napi_object) return throwError(env, "start", "host 必须是对象");
    var dir_buffer: [state.max_path]u8 = undefined;
    const files_dir = propertyString(env, host, "filesDir", &dir_buffer) orelse
        return throwError(env, "start", "host.filesDir 必须是字符串");
    if (files_dir.len == 0 or files_dir[0] != '/') return throwError(env, "start", "host.filesDir 必须是绝对路径");
    if (state.runtime.started) {
        std.log.warn("start 重复调用，已忽略", .{});
        return booleanValue(env, false);
    }
    if (!state.attachHost(env, host, files_dir)) return throwError(env, "start", "保持 host 对象引用失败");
    if (!platform.start()) {
        state.detachHost();
        std.log.err("核心初始化失败", .{});
        return booleanValue(env, false);
    }
    std.log.info("{s} 已启动，配置目录 {s}", .{ platform.version(), files_dir });
    return booleanValue(env, true);
}

// stop()：未启动时是空操作，可重复调用。
fn exportStop(env: state.napi_env, info: state.napi_callback_info) callconv(.c) state.napi_value {
    _ = info;
    if (state.runtime.started) {
        platform.stop();
        state.detachHost();
        std.log.info("sniplite 已停止", .{});
    }
    return booleanValue(env, true);
}

// attachSurface(surfaceId, windowId, displayId, kind)
fn exportAttachSurface(env: state.napi_env, info: state.napi_callback_info) callconv(.c) state.napi_value {
    const args = readArgs(env, info) orelse return throwError(env, "attachSurface", "读取参数失败");
    if (args.count != 4) return throwError(env, "attachSurface", "参数为 (surfaceId, windowId, displayId, kind)");
    var id_buffer: [64]u8 = undefined;
    const surface_id = readString(env, args.values[0], &id_buffer) orelse
        return throwError(env, "attachSurface", "surfaceId 必须是字符串");
    const window_id = readU32(env, args.values[1]) orelse return throwError(env, "attachSurface", "windowId 必须是非负整数");
    const display_id = readU32(env, args.values[2]) orelse return throwError(env, "attachSurface", "displayId 必须是非负整数");
    var kind_buffer: [32]u8 = undefined;
    const kind = readString(env, args.values[3], &kind_buffer) orelse return throwError(env, "attachSurface", "kind 必须是字符串");
    return booleanValue(env, platform.attachSurface(surface_id, window_id, display_id, kind));
}

// setNode(surfaceId, nodeContent)：ArkTS 把页面的 NodeContent 交给 native，
// 合成器在里面建 XComponent 节点，从 SurfaceHolder 拿 surface 并接收节点事件。
fn exportSetNode(env: state.napi_env, info: state.napi_callback_info) callconv(.c) state.napi_value {
    const args = readArgs(env, info) orelse return throwError(env, "setNode", "读取参数失败");
    if (args.count != 2) return throwError(env, "setNode", "参数为 (surfaceId, nodeContent)");
    var id_buffer: [64]u8 = undefined;
    const surface_id = readString(env, args.values[0], &id_buffer) orelse
        return throwError(env, "setNode", "surfaceId 必须是字符串");
    if (kindOf(env, args.values[1]) != state.napi_object) return throwError(env, "setNode", "nodeContent 必须是对象");
    return booleanValue(env, platform.setNode(surface_id, args.values[1]));
}

// setImeContext(windowId, uiContext)：覆盖窗页面把 UIContext 交给原生输入法客户端。
fn exportSetImeContext(env: state.napi_env, info: state.napi_callback_info) callconv(.c) state.napi_value {
    const args = readArgs(env, info) orelse return throwError(env, "setImeContext", "读取参数失败");
    if (args.count != 2) return throwError(env, "setImeContext", "参数为 (windowId, uiContext)");
    const window_id = readU32(env, args.values[0]) orelse return throwError(env, "setImeContext", "windowId 必须是非负整数");
    if (kindOf(env, args.values[1]) != state.napi_object) return throwError(env, "setImeContext", "uiContext 必须是对象");
    return booleanValue(env, platform.setImeContext(window_id, args.values[1]));
}

// detachSurface(surfaceId)
fn exportDetachSurface(env: state.napi_env, info: state.napi_callback_info) callconv(.c) state.napi_value {
    const args = readArgs(env, info) orelse return throwError(env, "detachSurface", "读取参数失败");
    if (args.count != 1) return throwError(env, "detachSurface", "参数为 (surfaceId)");
    var id_buffer: [64]u8 = undefined;
    const surface_id = readString(env, args.values[0], &id_buffer) orelse
        return throwError(env, "detachSurface", "surfaceId 必须是字符串");
    return booleanValue(env, platform.detachSurface(surface_id));
}

// windowReady(windowId)
fn exportWindowReady(env: state.napi_env, info: state.napi_callback_info) callconv(.c) state.napi_value {
    const args = readArgs(env, info) orelse return throwError(env, "windowReady", "读取参数失败");
    if (args.count != 1) return throwError(env, "windowReady", "参数为 (windowId)");
    const window_id = readU32(env, args.values[0]) orelse return throwError(env, "windowReady", "windowId 必须是非负整数");
    return booleanValue(env, platform.windowReady(window_id));
}

// hotkey(slot)：槽位 0..10，含义见 core/action.zig 的 HotkeySlot。
fn exportHotkey(env: state.napi_env, info: state.napi_callback_info) callconv(.c) state.napi_value {
    const args = readArgs(env, info) orelse return throwError(env, "hotkey", "读取参数失败");
    if (args.count != 1) return throwError(env, "hotkey", "参数为 (slot)");
    const slot = readU32(env, args.values[0]) orelse return throwError(env, "hotkey", "slot 必须是非负整数");
    const dispatched = platform.hotkey(slot);
    if (!dispatched) std.log.warn("hotkey: 槽位 {d} 未派发（未启动或超出 {d} 个槽位）", .{ slot, platform.hotkey_count });
    return booleanValue(env, dispatched);
}

// action(command)：触发核心动作，编号见 core/action.zig 的 Action。
fn exportAction(env: state.napi_env, info: state.napi_callback_info) callconv(.c) state.napi_value {
    const args = readArgs(env, info) orelse return throwError(env, "action", "读取参数失败");
    if (args.count != 1) return throwError(env, "action", "参数为 (command)");
    const command = readU32(env, args.values[0]) orelse return throwError(env, "action", "command 必须是非负整数");
    const dispatched = platform.action(command);
    if (!dispatched) std.log.warn("action: 动作 {d} 未派发（未启动或超出 {d} 个动作）", .{ command, platform.action_count });
    return booleanValue(env, dispatched);
}

// textInput(text, composing)：composing 为真表示输入法的预编辑文本。
fn exportTextInput(env: state.napi_env, info: state.napi_callback_info) callconv(.c) state.napi_value {
    const args = readArgs(env, info) orelse return throwError(env, "textInput", "读取参数失败");
    if (args.count != 2) return throwError(env, "textInput", "参数为 (text, composing)");
    const composing = readBool(env, args.values[1]) orelse return throwError(env, "textInput", "composing 必须是布尔值");
    const allocator = std.heap.c_allocator;
    const text = readText(env, args.values[0], allocator) orelse return throwError(env, "textInput", "text 必须是字符串");
    defer allocator.free(text);
    return booleanValue(env, platform.textInput(text, composing));
}

// translate(text[, language])：把英文标签换成核心 i18n 的译文，返回字符串（不返回 boolean）。
// language 省略或为 0 时用核心当前语言（拾影.ini 的设置）；否则是 config.Language 的编号。
fn exportTranslate(env: state.napi_env, info: state.napi_callback_info) callconv(.c) state.napi_value {
    const args = readArgs(env, info) orelse return throwError(env, "translate", "读取参数失败");
    if (args.count != 1 and args.count != 2) return throwError(env, "translate", "参数为 (text) 或 (text, language)");
    var key_buffer: [256]u8 = undefined;
    const key = readString(env, args.values[0], &key_buffer) orelse return throwError(env, "translate", "text 必须是字符串");
    key_buffer[key.len] = 0;
    var language: u32 = 0;
    if (args.count == 2) {
        language = readU32(env, args.values[1]) orelse return throwError(env, "translate", "language 必须是非负整数");
    }
    const translated = platform.translate(key_buffer[0..key.len :0], language);
    var out: state.napi_value = null;
    if (state.napi_create_string_utf8(env, translated.ptr, translated.len, &out) != state.napi_ok) {
        return throwError(env, "translate", "创建返回字符串失败");
    }
    return out;
}

// setSystem(language, dark)：系统语言（1..8，见 config.Language）与系统深色。
// 核心的 language=system / theme=auto 都按这两个值解析。
fn exportSetSystem(env: state.napi_env, info: state.napi_callback_info) callconv(.c) state.napi_value {
    const args = readArgs(env, info) orelse return throwError(env, "setSystem", "读取参数失败");
    if (args.count != 2) return throwError(env, "setSystem", "参数为 (language, dark)");
    const language = readU32(env, args.values[0]) orelse return throwError(env, "setSystem", "language 必须是非负整数");
    const dark = readBool(env, args.values[1]) orelse return throwError(env, "setSystem", "dark 必须是布尔值");
    return booleanValue(env, platform.setSystem(language, dark));
}

// hostResult(id, ok, json)：异步 op 的答复，id 为 0 或未知编号时返回 false。
fn exportHostResult(env: state.napi_env, info: state.napi_callback_info) callconv(.c) state.napi_value {
    const args = readArgs(env, info) orelse return throwError(env, "hostResult", "读取参数失败");
    if (args.count != 3) return throwError(env, "hostResult", "参数为 (id, ok, json)");
    const id = readU32(env, args.values[0]) orelse return throwError(env, "hostResult", "id 必须是非负整数");
    const ok = readBool(env, args.values[1]) orelse return throwError(env, "hostResult", "ok 必须是布尔值");
    const allocator = std.heap.c_allocator;
    const json = readText(env, args.values[2], allocator) orelse return throwError(env, "hostResult", "json 必须是字符串");
    defer allocator.free(json);
    const resolved = platform.hostResult(id, ok, json);
    if (!resolved) std.log.err("hostResult: 没有等待中的请求 id={d}", .{id});
    return booleanValue(env, resolved);
}

// recordProbe(displayId, left, top, right, bottom, gif)：设备验证入口，录制固定时长后保存。
fn exportRecordProbe(env: state.napi_env, info: state.napi_callback_info) callconv(.c) state.napi_value {
    const args = readArgs(env, info) orelse return throwError(env, "recordProbe", "读取参数失败");
    if (args.count != 6) return throwError(env, "recordProbe", "参数为 (displayId, left, top, right, bottom, gif)");
    const display_id = readU32(env, args.values[0]) orelse return throwError(env, "recordProbe", "displayId 必须是非负整数");
    const left = readCoord(env, args.values[1]) orelse return throwError(env, "recordProbe", "left 必须是非负整数");
    const top = readCoord(env, args.values[2]) orelse return throwError(env, "recordProbe", "top 必须是非负整数");
    const right = readCoord(env, args.values[3]) orelse return throwError(env, "recordProbe", "right 必须是非负整数");
    const bottom = readCoord(env, args.values[4]) orelse return throwError(env, "recordProbe", "bottom 必须是非负整数");
    const gif = readBool(env, args.values[5]) orelse return throwError(env, "recordProbe", "gif 必须是布尔值");
    return booleanValue(env, record.probe(@as(u64, display_id), left, top, right, bottom, gif));
}

// longProbe(displayId, left, top, right, bottom)：设备验证入口，抓帧拼接并注入滚轮。
fn exportLongProbe(env: state.napi_env, info: state.napi_callback_info) callconv(.c) state.napi_value {
    const args = readArgs(env, info) orelse return throwError(env, "longProbe", "读取参数失败");
    if (args.count != 5) return throwError(env, "longProbe", "参数为 (displayId, left, top, right, bottom)");
    const display_id = readU32(env, args.values[0]) orelse return throwError(env, "longProbe", "displayId 必须是非负整数");
    const left = readCoord(env, args.values[1]) orelse return throwError(env, "longProbe", "left 必须是非负整数");
    const top = readCoord(env, args.values[2]) orelse return throwError(env, "longProbe", "top 必须是非负整数");
    const right = readCoord(env, args.values[3]) orelse return throwError(env, "longProbe", "right 必须是非负整数");
    const bottom = readCoord(env, args.values[4]) orelse return throwError(env, "longProbe", "bottom 必须是非负整数");
    return booleanValue(env, longshot.probe(@as(u64, display_id), left, top, right, bottom));
}

// openSettingsPage(page)：打开设置窗并切到指定页签。
fn exportOpenSettingsPage(env: state.napi_env, info: state.napi_callback_info) callconv(.c) state.napi_value {
    const args = readArgs(env, info) orelse return throwError(env, "openSettingsPage", "读取参数失败");
    if (args.count != 1) return throwError(env, "openSettingsPage", "参数为 (page)");
    const page = readU32(env, args.values[0]) orelse return throwError(env, "openSettingsPage", "page 必须是非负整数");
    return booleanValue(env, platform.openSettingsPage(page));
}

// pinsHidden()：贴图是否全部收起。
fn exportPinsHidden(env: state.napi_env, info: state.napi_callback_info) callconv(.c) state.napi_value {
    const args = readArgs(env, info) orelse return throwError(env, "pinsHidden", "读取参数失败");
    if (args.count != 0) return throwError(env, "pinsHidden", "参数为空");
    return booleanValue(env, platform.pinsHidden());
}

// startupCapture()：设置页「启动后立刻截图」开着时派发抓图动作。
fn exportStartupCapture(env: state.napi_env, info: state.napi_callback_info) callconv(.c) state.napi_value {
    const args = readArgs(env, info) orelse return throwError(env, "startupCapture", "读取参数失败");
    if (args.count != 0) return throwError(env, "startupCapture", "参数为空");
    return booleanValue(env, platform.startupCapture());
}

// recordState()：录制状态，0 无会话、-1 忙、1 可暂停、2 可继续、3 仅可停止。
fn exportRecordState(env: state.napi_env, info: state.napi_callback_info) callconv(.c) state.napi_value {
    const args = readArgs(env, info) orelse return throwError(env, "recordState", "读取参数失败");
    if (args.count != 0) return throwError(env, "recordState", "参数为空");
    var out: state.napi_value = null;
    if (state.napi_create_int32(env, platform.recordState(), &out) != state.napi_ok) {
        return throwError(env, "recordState", "创建返回数字失败");
    }
    return out;
}

// recordCommand(stop)：托盘菜单的暂停/继续与停止入口，stop 为真结束录制。
fn exportRecordCommand(env: state.napi_env, info: state.napi_callback_info) callconv(.c) state.napi_value {
    const args = readArgs(env, info) orelse return throwError(env, "recordCommand", "读取参数失败");
    if (args.count != 1) return throwError(env, "recordCommand", "参数为 (stop)");
    const stop = readBool(env, args.values[0]) orelse return throwError(env, "recordCommand", "stop 必须是布尔值");
    return booleanValue(env, platform.recordCommand(stop));
}

// ocrPixels(token)：把等待识别的一张图像交给 ArkTS，返回 RGBA_8888 的 ArrayBuffer。
// token 来自 native 发出的 ocr op；图像由 native 侧分配，这里复制进 ArrayBuffer 后释放。
fn exportOcrPixels(env: state.napi_env, info: state.napi_callback_info) callconv(.c) state.napi_value {
    const args = readArgs(env, info) orelse return throwError(env, "ocrPixels", "读取参数失败");
    if (args.count != 1) return throwError(env, "ocrPixels", "参数为 (token)");
    const token = readU32(env, args.values[0]) orelse return throwError(env, "ocrPixels", "token 必须是非负整数");
    const pixels = pins.takeOcrImage(token) orelse return throwError(env, "ocrPixels", "没有等待识别的图像");
    defer std.heap.c_allocator.free(pixels);
    var data: ?*anyopaque = null;
    var buffer: state.napi_value = null;
    if (napi_create_arraybuffer(env, pixels.len, &data, &buffer) != state.napi_ok) {
        return throwError(env, "ocrPixels", "创建 ArrayBuffer 失败");
    }
    if (pixels.len > 0) {
        const dest: [*]u8 = @ptrCast(data orelse return throwError(env, "ocrPixels", "ArrayBuffer 没有数据区"));
        @memcpy(dest[0..pixels.len], pixels);
    }
    return buffer;
}

// ---- 模块注册 -------------------------------------------------------------

fn method(comptime name: [*:0]const u8, comptime callback: state.napi_callback) state.napi_property_descriptor {
    return .{
        .utf8name = name,
        .name = null,
        .method = callback,
        .getter = null,
        .setter = null,
        .value = null,
        .attributes = state.napi_default,
        .data = null,
    };
}

// 顺序即引擎读到的顺序。
const export_table = [_]state.napi_property_descriptor{
    method("start", exportStart),
    method("stop", exportStop),
    method("attachSurface", exportAttachSurface),
    method("setNode", exportSetNode),
    method("setImeContext", exportSetImeContext),
    method("detachSurface", exportDetachSurface),
    method("windowReady", exportWindowReady),
    method("hotkey", exportHotkey),
    method("action", exportAction),
    method("textInput", exportTextInput),
    method("translate", exportTranslate),
    method("setSystem", exportSetSystem),
    method("openSettingsPage", exportOpenSettingsPage),
    method("pinsHidden", exportPinsHidden),
    method("startupCapture", exportStartupCapture),
    method("recordState", exportRecordState),
    method("recordCommand", exportRecordCommand),
    method("ocrPixels", exportOcrPixels),
    method("hostResult", exportHostResult),
    method("recordProbe", exportRecordProbe),
    method("longProbe", exportLongProbe),
};

// 引擎取这个模块时调用：把导出挂到模块对象上，返回值就是 ArkTS 侧 import 到的对象。
fn initModule(env: state.napi_env, module_exports: state.napi_value) callconv(.c) state.napi_value {
    if (state.napi_define_properties(env, module_exports, export_table.len, &export_table) != state.napi_ok) {
        std.log.err("导出表注册失败", .{});
        return module_exports;
    }
    std.log.info("模块 {s} 已注册，导出 {d} 个入口", .{ module_name, export_table.len });
    return module_exports;
}

var module: state.napi_module = .{
    .version = 1,
    .flags = 0,
    .filename = null,
    .register_func = initModule,
    .modname = module_name,
    .priv_data = null,
    .reserved = @splat(null),
};

// 动态链接器加载这个库时按 .init_array 的顺序调用它，时机与 C++ 的构造函数相同。
fn registerEntry() callconv(.c) void {
    state.napi_module_register(&module);
}

// 放进 .init_array 的是这个函数指针本身。
export const sniplite_module_init: *const fn () callconv(.c) void linksection(".init_array") = &registerEntry;
