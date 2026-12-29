//
// platform.zig
//
// 鸿蒙平台后端：装配 snip_platform_t 并封装核心导出入口。
//

const std = @import("std");
// 跨目录的源码走 Zig 构建图里的具名模块：ohos 目录之外的相对路径不允许 @import。
const types = @import("sniplite_types");
const state = @import("state.zig");
const sys = @import("sys.zig");
const longshot = @import("longshot.zig");
const record = @import("record.zig");
const record_ui = @import("record_ui.zig");
const guide = @import("guide.zig");
// 长截图界面（工具栏、预览条、导出与退出确认）。
const longshot_ui = @import("longshot_ui.zig");
const ui_thread = @import("ui_thread.zig");
const text = @import("text.zig");
const clipboard = @import("clipboard.zig");
const image = @import("image.zig");
const dialogs = @import("dialogs.zig");
const capture = @import("capture.zig");
const compositor = @import("compositor.zig");
// T6：贴图、窗口识别、配置与设置窗。
const pins = @import("pins.zig");
const snap = @import("snap.zig");
const config = @import("config.zig");
const settings_ui = @import("settings_ui.zig");
// 杂项钩子：退出请求、保存面板、指针微调、工具提示定时器。
const misc = @import("misc.zig");
const surface = @import("surface.zig");
const ime = @import("ime.zig");
const clib = @import("clib.zig");

// 核心导出的入口，静态链入 libsniplite_core.a。
extern "c" fn snip_core_init(platform: ?*const types.Platform) bool;
extern "c" fn snip_core_shutdown() void;
extern "c" fn snip_core_version() [*:0]const u8;
extern "c" fn snip_core_on_hotkey(slot: u32) void;
extern "c" fn snip_core_on_text_input(text_utf8: [*]const u8, text_len: usize) void;
extern "c" fn snip_core_on_action(action: c_int) void;
extern "c" fn snip_core_on_pointer(event: *const types.PointerEvent) void;
extern "c" fn snip_core_on_key(event: *const types.KeyEvent) void;
extern "c" fn snip_core_ime_context(text_utf8: [*]u8, capacity: usize, out_len: *usize, cursor: *i32, anchor: *i32) bool;
extern "c" fn snip_core_pointer_capture_lost() void;
extern "c" fn snip_core_set_pictures(path: [*:0]const u8) void;
extern "c" fn snip_core_translate(english: [*:0]const u8) [*:0]const u8;
extern "c" fn snip_core_translate_for(lang: u32, english: [*:0]const u8) [*:0]const u8;
extern "c" fn snip_core_set_system(language: u32, dark: bool) void;
extern "c" fn snip_core_hotkey_label(slot: u32, out: *[32]u8) void;
extern "c" fn snip_core_hotkey_errors(unavailable: u32) void;
extern "c" fn snip_core_prefs_set_page(page: u32) void;
extern "c" fn snip_core_ocr_state(status: c_int) void;
extern "c" fn snip_core_overlay_cursor(display: i32, x: i32, y: i32, marker_width: *i32) types.Cursor;


// 核心持有的钩子表。进程内只有一份，start 装配，stop 之后核心不再使用它。
var vtable: types.Platform = .{};

fn nowMsHook(_: ?*anyopaque) callconv(.c) f64 {
    return state.monotonicMs();
}

// 文本标注的光标矩形（屏幕物理像素）；空矩形表示收起输入法。
// 核心在钩子非空时自己画静态光标，这里把光标交给原生输入法客户端。
fn imeSetCaret(_: ?*anyopaque, display_index: i32, caret_rect: types.Rect) callconv(.c) void {
    const info = state.displayInfo(display_index) orelse {
        std.log.warn("ime_set_caret：显示序号 {d} 没有登记", .{display_index});
        return;
    };
    const host_window = info.overlay_window_id;
    if (host_window == 0) {
        std.log.warn("ime_set_caret：显示序号 {d} 没有覆盖窗编号", .{display_index});
        return;
    }
    if (caret_rect.is_empty()) {
        ime.hide(host_window);
        return;
    }
    ime.show(host_window, info.id, caret_rect);
    refreshImeContext();
}

// 把核心当前的文本与选区交给输入法，让候选窗与组字状态跟得上编辑结果。
var ime_text_buffer: [8192 * 3]u8 = undefined;

fn refreshImeContext() void {
    var length: usize = 0;
    var cursor: i32 = 0;
    var anchor: i32 = 0;
    if (!snip_core_ime_context(&ime_text_buffer, ime_text_buffer.len, &length, &cursor, &anchor)) return;
    ime.setContext(ime_text_buffer[0..length], @intCast(@max(cursor, 0)), @intCast(@max(anchor, 0)));
}

// 输入法交来的文本与编辑键：设置窗字段由 settings_ui 处理，其余交给核心。
fn imeDeliverText(_: u32, utf8: []const u8) void {
    _ = textInput(utf8, false);
}

fn imeDeliverKey(window_id: u32, event: *const types.KeyEvent) void {
    if (!state.runtime.started) return;
    if (window_id != 0 and settings_ui.onKey(window_id, event.virtual_key, event.modifiers, event.is_down)) return;
    snip_core_on_key(event);
}

// 覆盖窗页面销毁：输入法会话一并收起，避免客户端留在已经不存在的窗口上。
fn imeWindowClosed(_: []const u8, window_id: u32) void {
    ime.onWindowClosed(window_id);
}

extern "c" fn OH_ArkUI_GetContextFromNapiValue(env: state.napi_env, value: state.napi_value, context: *?*anyopaque) c_int;

// ArkTS 页面把 UIContext 交给 native，覆盖窗的输入法客户端据此绑定到这个页面。
pub fn setImeContext(window_id: u32, value: state.napi_value) bool {
    if (window_id == 0) return false;
    var handle: ?*anyopaque = null;
    if (OH_ArkUI_GetContextFromNapiValue(state.runtime.env, value, &handle) != 0 or handle == null) {
        std.log.err("setImeContext：UIContext 转换失败（窗口 {d}）", .{window_id});
        return false;
    }
    return ime.setUIContext(window_id, handle);
}

// 每帧重试未完成的输入法绑定，再驱动设置窗动画。
fn frameTick(now_ms: f64) bool {
    ime.retry();
    return settings_ui.tick(now_ms);
}

// 本轮不做 HDR 输出：核心按 SDR 走，8 位结果照常保存与复制。
fn hdrOutput(_: ?*anyopaque, _: ?[*]const u8, _: usize, _: i32, _: ?[*]const u32, _: i32, _: i32) callconv(.c) bool {
    return false;
}

// 抓屏与冻结帧读取（capture.zig）。
fn captureBegin(_: ?*anyopaque, out_displays: *types.DisplayList) callconv(.c) bool {
    return capture.begin(out_displays);
}

fn captureMapCpu(_: ?*anyopaque, display_index: i32, display: *types.Display) callconv(.c) bool {
    return capture.mapCpu(display_index, display);
}

fn captureEnd(_: ?*anyopaque) callconv(.c) void {
    capture.end();
    compositor.forgetFrames();
    pins.pinEditEnd();
}

fn captureRead(_: ?*anyopaque, display: i32, rect: types.Rect, pixels: [*]u32) callconv(.c) bool {
    return capture.read(display, rect, pixels);
}

fn notify(_: ?*anyopaque, ok: bool, message: [*:0]const u8) callconv(.c) void {
    const translated = std.mem.span(snip_core_translate(message));
    _ = state.sendNotifyWindow(state.activeOverlayWindow(), if (ok) "info" else "error", translated);
}

fn pickerSample(_: ?*anyopaque, display: i32, rect: types.Rect, pixels: [*]u32) callconv(.c) bool {
    return capture.pickerSample(display, rect, pixels);
}

// 合成器钩子（compositor.zig）。
fn layerGet(_: ?*anyopaque, display_index: i32, kind: types.LayerKind) callconv(.c) types.LayerHandle {
    return compositor.layerGet(display_index, kind);
}

fn layerBindTexture(_: ?*anyopaque, layer: types.LayerHandle, native_texture: ?*anyopaque, width: i32, height: i32) callconv(.c) void {
    compositor.layerBindTexture(layer, native_texture, width, height);
}

fn layerSetSolid(_: ?*anyopaque, layer: types.LayerHandle, premul_bgra: u32) callconv(.c) void {
    compositor.layerSetSolid(layer, premul_bgra);
}

fn layerUploadDirty(_: ?*anyopaque, layer: types.LayerHandle, dirty: types.Rect, pixels: [*]const u32, full_width: i32, full_height: i32, stride: i32) callconv(.c) void {
    compositor.layerUploadDirty(layer, dirty, pixels, full_width, full_height, stride);
}

fn layerSetBox(_: ?*anyopaque, layer: types.LayerHandle, frame: types.Rect, opacity: u8, visible: bool) callconv(.c) void {
    compositor.layerSetBox(layer, frame, opacity, visible);
}

fn layerCommit(_: ?*anyopaque) callconv(.c) void {
    compositor.layerCommit();
}

// 装配钩子表并初始化核心。snap、贴图、配置与设置窗这几个钩子由本库自己实现。
pub fn start() bool {
    ime.init();
    ime.deliver = .{ .text = imeDeliverText, .key = imeDeliverKey };
    text.reset();
    image.reset();
    dialogs.reset();
    dialogs.install();
    // compositor.init 挂上整帧呈现、对话框与录屏条的重画入口。
    compositor.init();
    state.clipboard_read_image = clipboard.readImage;
    state.clipboard_read_text = clipboard.readText;
    vtable = .{
        // context 留空：钩子只使用进程内唯一的 state.runtime。
        .context = null,
        .now_ms = nowMsHook,
        .text_measure = text.textMeasure,
        .text_rasterize = text.textRasterize,
        .list_fonts = text.listFonts,
        .clipboard_write_image = clipboard.clipboardWriteImage,
        .clipboard_write_text = clipboard.clipboardWriteText,
        .image_save_file = image.imageSaveFile,
        .image_save_dialog = image.imageSaveDialog,
        .choose_color = dialogs.chooseColor,
        .confirm_exit = dialogs.confirmExit,
        .hdr_output = hdrOutput,
        .capture_begin = captureBegin,
        .capture_map_cpu = captureMapCpu,
        .capture_end = captureEnd,
        .capture_read = captureRead,
        .picker_sample = pickerSample,
        .layer_get = layerGet,
        .layer_bind_texture = layerBindTexture,
        .layer_set_solid = layerSetSolid,
        .layer_upload_dirty = layerUploadDirty,
        .layer_set_box = layerSetBox,
        .layer_commit = layerCommit,
        .long_capture_start = longshot.start,
        .record_start = record_ui.hookStart,
        .record_state = record_ui.hookState,
        .snap_query_async = snap.snapQueryHook,
        .pin_create = pins.pinCreate,
        .pin_toggle_all = pins.pinToggleAll,
        .pin_clipboard = pins.pinClipboard,
        .pin_close_all = pins.pinCloseAll,
        .ocr_recognize_async = pins.ocrRecognizeAsync,
        .qr_recognize_async = pins.qrRecognizeAsync,
        .notify = notify,
        .quick_save = pins.quickSave,
        .default_hotkey = defaultHotkey,
        .config_path = config.configPathHook,
        .config_read = config.configReadHook,
        .config_replace = config.configReplaceHook,
        .settings_show = settings_ui.settingsShowHook,
        .request_quit = misc.requestQuit,
        .ime_set_caret = imeSetCaret,
        .tooltip_timer = misc.tooltipTimer,
        .save_panel = misc.savePanel,
        .nudge_cursor = misc.nudgeCursor,
    };
    // 钩子表要在核心初始化前交给需要回调平台能力的模块（贴图的复制与另存为），
    // 贴图窗与设置窗的输入处理器与帧驱动也要在这里登记。
    state.hooks = &vtable;
    state.config_changed = settingsChanged;
    settings_ui.reset();
    misc.reset();
    bindKindHandlers();
    // 配置目录要在核心读配置之前定下来（上次在设置页选定的目录）。
    config.init();
    if (!snip_core_init(&vtable)) {
        state.hooks = null;
        state.config_changed = null;
        dialogs.reset();
        return false;
    }
    // 鸿蒙的文字识别由系统 Core Vision Kit 提供，没有可安装或卸载的模块。
    snip_core_ocr_state(4);
    tray_visible = true;
    // 自动保存落在应用沙箱的 files 目录（核心的 pictures 目录）。
    snip_core_set_pictures(@ptrCast(&state.runtime.files_dir));
    // 字体族列表是同步钩子要用的，启动时就向 ArkTS 要。
    text.requestFonts();
    // 全局快捷键与托盘可见性按核心当前的配置同步：设置页改动重启后也生效。
    sendHotkeys();
    syncTray();
    return true;
}

// 托盘图标当前是否显示。入口 Ability 启动常驻窗口之前已经添加过图标。
var tray_visible: bool = true;

// 打开设置窗并跳到指定页签（托盘「快捷键」入口用）。
pub fn openSettingsPage(page: u32) bool {
    if (!state.runtime.started) {
        std.log.warn("打开设置页签 {d}：核心还没有启动", .{page});
        return false;
    }
    snip_core_prefs_set_page(page);
    snip_core_on_action(8);
    std.log.info("打开设置窗并切到页签 {d}", .{page});
    return true;
}

// 贴图当前是否全部收起（托盘菜单标题用）。
pub fn pinsHidden() bool {
    return pins.isHidden();
}

// 设置页「启动后立刻截图」：权限确认之后由 ArkTS 调用一次，开启时派发抓图动作。
pub fn startupCapture() bool {
    if (!state.runtime.started) {
        std.log.warn("启动后立刻截图：核心还没有启动", .{});
        return false;
    }
    if (!sys.settings().open_capture) {
        std.log.info("启动后立刻截图：设置里没有开启", .{});
        return false;
    }
    snip_core_on_action(0);
    std.log.info("设置页：启动后立刻截图，已派发抓图动作", .{});
    return true;
}

// 状态栏托盘开关的镜像文件：入口 Ability 在核心启动之前用沙箱 filesDir 读它，决定是否注册图标。
const tray_state_file = "show_tray";
const o_wronly_creat_trunc: c_int = 0x1 | 0x40 | 0x200;

fn writeTrayState(want: bool) void {
    const files_dir = state.runtime.filesDir();
    if (files_dir.len == 0) return;
    var path_buf: [state.max_path]u8 = undefined;
    const path = std.fmt.bufPrint(path_buf[0 .. path_buf.len - 1], "{s}/{s}", .{ files_dir, tray_state_file }) catch {
        std.log.warn("托盘状态文件路径超出缓冲", .{});
        return;
    };
    path_buf[path.len] = 0;
    const path_z: [:0]u8 = path_buf[0..path.len :0];
    const fd = clib.open(path_z.ptr, o_wronly_creat_trunc, @as(c_uint, 0o600));
    if (fd < 0) {
        std.log.warn("写托盘状态文件失败：{s}（errno={d}）", .{ path, clib.errno() });
        return;
    }
    const payload = if (want) "1" else "0";
    const written = clib.write(fd, payload, payload.len);
    _ = clib.close(fd);
    if (written != payload.len) std.log.warn("托盘状态文件只写入 {d} 字节：{s}", .{ written, path });
}

// 设置页「显示托盘图标」写回后同步状态栏图标；状态栏由 ArkTS 侧维护。
fn syncTray() void {
    const want = sys.settings().show_tray;
    writeTrayState(want);
    if (want == tray_visible) return;
    var json_buf: [64]u8 = undefined;
    const json = std.fmt.bufPrint(&json_buf, "{{\"visible\":{},\"tooltip\":\"拾影\"}}", .{want}) catch return;
    if (!state.callHost("statusBar", json, null, null)) {
        std.log.err("发出 statusBar 失败：{s}", .{json});
        return;
    }
    tray_visible = want;
    std.log.info("托盘图标已{s}（设置页「显示托盘图标」）", .{if (want) "显示" else "隐藏"});
}

// 鸿蒙的全局快捷键默认值：核心初始化配置时按槽位给出，INI 里的用户设置覆盖它。
fn defaultHotkey(_: ?*anyopaque, slot: u32, out: *[32]u8) callconv(.c) void {
    const combo: ?[]const u8 = switch (slot) {
        0 => "Ctrl+Shift+A",
        3 => "Ctrl+Shift+V",
        4 => "Ctrl+Shift+H",
        5 => "Ctrl+Shift+C",
        6 => "Ctrl+Shift+R",
        7, 8 => "None",
        9 => "Ctrl+Shift+L",
        else => null,
    };
    if (combo) |value| {
        @memcpy(out[0..value.len], value);
        out[value.len] = 0;
    }
}

// 配置写回或切换配置目录后：快捷键重新注册、托盘可见性同步。
fn settingsChanged() void {
    sendHotkeys();
    syncTray();
}

// 关闭核心。钩子表随即失效，核心不会再调用它。
pub fn stop() void {
    ime.shutdown();
    // 先停掉录屏与长截图的采集线程，再释放核心与 UI 线程投递通道。
    longshot.shutdown();
    record_ui.shutdown();
    record.shutdown();
    pins.shutdown();
    settings_ui.reset();
    capture.end();
    compositor.shutdown();
    vtable = .{};
    state.hooks = null;
    state.config_changed = null;
    misc.reset();
    snip_core_shutdown();
    ui_thread.shutdown();
    dialogs.reset();
    image.reset();
    text.reset();
    state.clipboard_read_image = null;
    state.clipboard_read_text = null;
    state.present_frame = null;
    state.frame_tick = null;
    state.animation_active = null;
    state.dialog_refresh = null;
    state.record_refresh = null;
    state.long_refresh = null;
    state.guide_refresh = null;
    guide.shutdown();
    state.window_handlers = @splat(null);
    surface.reset();
}

// ---- 核心输入入口 ---------------------------------------------------------
//
// 指针与键盘事件统一走这里：两阶段同步钩子（confirm_exit、choose_color）要在用户点完
// 弹窗后重放触发本次钩子的那次输入，所以最近一次事件留在这个文件里，并交给 dialogs 记账。

pub var last_pointer_event: types.PointerEvent = .{};
pub var last_key_event: types.KeyEvent = .{};

// 覆盖窗指针移动或按键后按核心给出的光标意图切换系统光标；同一窗口同样式不重复发送。
var overlay_cursor_style: i32 = -1;
var overlay_cursor_window: u32 = 0;

pub fn updateOverlayCursor(window_id: u32, display_index: i32, x: i32, y: i32) void {
    if (!state.runtime.started or window_id == 0) return;
    var marker_width: i32 = 0;
    const kind = snip_core_overlay_cursor(display_index, x, y, &marker_width);
    const style: i32 = @intFromEnum(kind);
    if (style == overlay_cursor_style and window_id == overlay_cursor_window) return;
    overlay_cursor_style = style;
    overlay_cursor_window = window_id;
    if (!state.sendCursor(window_id, style)) {
        std.log.warn("发出 cursor 失败：窗口 {d} 样式 {d}", .{ window_id, style });
    }
}

pub fn onPointer(event: types.PointerEvent) void {
    last_pointer_event = event;
    dialogs.notePointer(&event);
    snip_core_on_pointer(&event);
}

pub fn onKey(event: types.KeyEvent) void {
    last_key_event = event;
    dialogs.noteKey(&event);
    snip_core_on_key(&event);
}

// 指针捕获丢失（触摸取消、窗口失焦）：核心按「这不是一次点击」处理，
// 正在进行的拖拽与框选就地收尾。
pub fn pointerCaptureLost() void {
    snip_core_pointer_capture_lost();
}

// 全局快捷键槽位数量，与 core/action.zig 的 HOTKEY_COUNT 一致。
pub const hotkey_count: u32 = 11;

pub fn version() []const u8 {
    return std.mem.span(snip_core_version());
}

// 全局快捷键槽位按下：槽位定义见 core/action.zig 的 HotkeySlot。
pub fn hotkey(slot: u32) bool {
    if (!state.runtime.started) return false;
    if (slot >= hotkey_count) return false;
    snip_core_on_hotkey(slot);
    return true;
}

// 全局快捷键表：把核心当前的组合键发给 ArkTS 注册（hotkeys op）。
// 核心按槽位保存组合键文本，空串或 None 表示该槽位当前没有绑定（OCR 缺失等）。
// 启动后发一次，配置文件每次写回后（改键在设置页生效）再发一次。
fn sendHotkeys() void {
    var buffer: [1024]u8 = undefined;
    const prefix = "{\"bindings\":[";
    @memcpy(buffer[0..prefix.len], prefix);
    var length: usize = prefix.len;
    var count: usize = 0;
    var slot: u32 = 0;
    while (slot < hotkey_count) : (slot += 1) {
        var label: [32]u8 = @splat(0);
        snip_core_hotkey_label(slot, &label);
        const combo = std.mem.sliceTo(&label, 0);
        if (combo.len == 0) continue;
        var quoted_buffer: [256]u8 = undefined;
        const quoted = state.jsonQuote(&quoted_buffer, combo) orelse {
            std.log.err("全局快捷键槽位 {d} 的组合键超出引号缓冲：{s}", .{ slot, combo });
            continue;
        };
        const entry = std.fmt.bufPrint(buffer[length..], "{s}{{\"slot\":{d},\"combo\":{s}}}", .{
            if (count == 0) "" else ",", slot, quoted,
        }) catch {
            std.log.err("全局快捷键表超出 {d} 字节缓冲，只发前 {d} 项", .{ buffer.len, count });
            break;
        };
        length += entry.len;
        count += 1;
    }
    if (length + 2 > buffer.len) {
        std.log.err("全局快捷键表超出 {d} 字节缓冲", .{buffer.len});
        return;
    }
    @memcpy(buffer[length..][0..2], "]}");
    length += 2;
    if (!state.callHost("hotkeys", buffer[0..length], hotkeysReply, null)) {
        std.log.err("发出 hotkeys 失败：{s}", .{buffer[0..length]});
        return;
    }
    std.log.info("已把 {d} 个全局快捷键发给 ArkTS 注册", .{count});
}

// hotkeys op 的答复：conflicts 为空表示全部注册成功，否则逐个写出被占用的槽位。
fn hotkeysReply(ok: bool, json: []const u8, _: ?*anyopaque) void {
    if (!ok) {
        std.log.err("ArkTS 注册全局快捷键失败：{s}", .{json});
        return;
    }
    var reply = state.parseReply(json) orelse return;
    defer reply.deinit();
    const conflicts = reply.array("conflicts") orelse {
        std.log.err("hotkeys 的答复里没有 conflicts：{s}", .{json});
        return;
    };
    var unavailable: u32 = 0;
    for (conflicts) |row| {
        const slot = state.objectInt(row, "slot") orelse -1;
        if (slot >= 0 and slot < hotkey_count) unavailable |= @as(u32, 1) << @intCast(slot);
    }
    snip_core_hotkey_errors(unavailable);
    settings_ui.refresh();
    if (conflicts.len == 0) {
        std.log.info("全局快捷键全部注册成功", .{});
        return;
    }
    for (conflicts) |row| {
        const slot = state.objectInt(row, "slot") orelse -1;
        const combo = state.objectString(row, "combo") orelse "?";
        var owners_text: [256]u8 = undefined;
        var used: usize = 0;
        if (state.objectStrings(row, "owners")) |owners| {
            for (owners) |owner| {
                const name = switch (owner) {
                    .string => |s| s,
                    else => continue,
                };
                const written = std.fmt.bufPrint(owners_text[used..], "{s}{s}", .{ if (used == 0) "" else "、", name }) catch break;
                used += written.len;
            }
        }
        std.log.warn("全局快捷键槽位 {d}（{s}）被占用：{s}", .{ slot, combo, owners_text[0..used] });
    }
}

// 核心动作：编号与 core/action.zig 的 Action 一致（0 到 15），ArkTS 侧的托盘菜单等走这里。
pub const action_count: u32 = 16;

pub fn action(command: u32) bool {
    if (!state.runtime.started) return false;
    if (command >= action_count) return false;
    snip_core_on_action(@intCast(command));
    return true;
}

// 录制状态（0 无会话、-1 忙、1 可暂停、2 可继续、3 仅可停止），托盘菜单按它增删录制项。
pub fn recordState() i32 {
    return record_ui.hookState();
}

// 托盘菜单的暂停/继续与停止入口：ending 为真结束录制，否则按当前状态暂停或继续。
pub fn recordCommand(ending: bool) bool {
    return record_ui.command(ending);
}

// 输入法交来的文本。composing 为真表示预编辑（未提交）文本，核心没有对应状态，
// 这里返回 false 表示未处理；提交文本直接送核心。设置窗的路径字段在编辑时截留这段文本。
pub fn textInput(utf8: []const u8, composing: bool) bool {
    if (!state.runtime.started) return false;
    if (composing) return false;
    if (settings_ui.onText(utf8)) return true;
    snip_core_on_text_input(utf8.ptr, utf8.len);
    return true;
}

// ---- 按窗口种类登记的处理器 -------------------------------------------------
//
// kind=pin、kind=settings 与 kind=long 的输入与重绘由本库的 pins.zig、settings_ui.zig、
// longshot_ui.zig 处理，处理器登记在 state.zig 的 window_handlers 表里；compositor 的输入分发按 kind 查它。

// 把本库自己实现的三种窗口的处理器登记进表里，并接上帧驱动。
fn bindKindHandlers() void {
    _ = state.registerWindowHandlers(pins.windowHandlers());
    _ = state.registerWindowHandlers(settings_ui.windowHandlers());
    _ = state.registerWindowHandlers(record_ui.windowHandlers());
    _ = state.registerWindowHandlers(longshot_ui.windowHandlers());
    _ = state.registerWindowHandlers(guide.windowHandlers());
    _ = state.registerWindowHandlers(.{ .kind = "overlay", .closed = imeWindowClosed });
    // 长截图工具栏与预览条靠 long_refresh 出帧：compositor.init 为空就是挂漏了，写一行 hilog。
    if (state.long_refresh == null) std.log.err("state.long_refresh 还没有登记，长截图窗口无法送显", .{});
    // 上一次运行留下的长截图界面状态在这里清掉（窗口与 surface 已由 ArkTS 与 compositor 收回）。
    longshot_ui.reset();
    state.frame_tick = frameTick;
    state.animation_active = settings_ui.animationActive;
}

// ---- surface 生命周期 ------------------------------------------------------
//
// 所有 kind 的 surface 都由 compositor 接管（SurfaceHolder 拿 OHNativeWindow、
// 按 kind 查 state.window_handlers 取 paint 与输入）；贴图窗与设置窗的像素由
// pins.zig、settings_ui.zig 在 paint 回调里给出，送显走 state.present_frame。
// ArkTS 交出 surface 的名称、窗口编号、屏幕编号与种类（overlay / pin / settings 等）。
pub fn attachSurface(surface_id: []const u8, window_id: u32, display_id: u32, kind: []const u8) bool {
    if (!compositor.attachSurface(surface_id, window_id, display_id, kind)) return false;
    // 设置窗自己出帧（present_frame）：surface 也要交给 settings_ui，它才能渲染。
    if (std.mem.eql(u8, kind, "settings")) return settings_ui.attachSurface(surface_id, window_id);
    return true;
}

// ArkTS 把 NodeContent 交给 native：合成器在槽位里建 XComponent 节点接管 surface 与输入。
pub fn setNode(surface_id: []const u8, content: ?*anyopaque) bool {
    return compositor.setNode(surface_id, content);
}

// 页面销毁时释放对应 surface；没有登记过的 surfaceId 一律返回 false。
// 设置窗自己的状态由合成器释放时回调的 closed 处理器清理。
pub fn detachSurface(surface_id: []const u8) bool {
    return compositor.detachSurface(surface_id);
}

// 窗口已显示：native 记录窗口就绪，之后才向它提交帧。
pub fn windowReady(window_id: u32) bool {
    return compositor.windowReady(window_id);
}

// 菜单与托盘标签走核心的 i18n 标签表。language 为 0 用核心当前语言（按 拾影.ini 的设置）；
// 其余按 config.Language 的编号（1 英文、2 简中、3 繁中、4 日文、5 韩文、6 法文、7 德文、8 西班牙文）。
// 状态栏面板的扩展进程里核心没有启动，读不到配置语言，调用方从系统语言算编号传进来。
pub fn translate(english: [:0]const u8, language: u32) []const u8 {
    if (language == 0) return std.mem.span(snip_core_translate(english.ptr));
    return std.mem.span(snip_core_translate_for(language, english.ptr));
}

// 系统语言（1..8，见 config.Language）与系统深色：核心的自动语言与自动主题都取这两个值。
// ArkTS 在 start 之后调用一次，其它平台在进程启动时同样设置。
pub fn setSystem(language: u32, dark: bool) bool {
    if (!state.runtime.started) return false;
    snip_core_set_system(language, dark);
    settings_ui.refresh();
    if (state.dialog_refresh) |refresh| {
        refresh("confirm");
        refresh("color");
    }
    if (state.record_refresh) |refresh| refresh();
    if (state.long_refresh) |refresh| refresh();
    compositor.refreshKind("pin");
    compositor.refreshKind("overlay");
    std.log.info("系统语言 {d}、系统深色 {} 已交给核心并刷新界面", .{ language, dark });
    return true;
}

// ArkTS 对一个异步 op 的答复，转给等待的请求。
pub fn hostResult(id: u32, ok: bool, json: []const u8) bool {
    return state.resolveHostResult(id, ok, json);
}

comptime {
    if (@sizeOf(types.Rect) != 16) @compileError("Rect 必须是 16 字节");
}
