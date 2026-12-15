//
// platform.zig
//
// 鸿蒙平台后端：装配核心使用的 snip_platform_t，并封装核心导出的入口。
//
// 方案第 6 节的钩子按文件分给后续任务：抓屏与合成在 capture.zig、compositor.zig，
// 输入在 input.zig，文本、剪贴板、图像、对话框在 text.zig、clipboard.zig、image.zig、
// dialogs.zig，长截图与录屏在 longshot.zig、record.zig，贴图、窗口识别、配置与
// 设置窗在 pins.zig、snap.zig、config.zig、settings_ui.zig。它们接入前，对应钩子留空：
// 核心对每个钩子都有空指针判定，留空即禁用该功能，不会假装成功。
//

const std = @import("std");
// 跨目录的源码走 Zig 构建图里的具名模块：ohos 目录之外的相对路径不允许 @import。
const types = @import("sniplite_types");
const state = @import("state.zig");
const longshot = @import("longshot.zig");
const record = @import("record.zig");
const record_ui = @import("record_ui.zig");
const ui_thread = @import("ui_thread.zig");
const text = @import("text.zig");
const clipboard = @import("clipboard.zig");
const image = @import("image.zig");
const dialogs = @import("dialogs.zig");
// T6：贴图、窗口识别、配置与设置窗。
const pins = @import("pins.zig");
const snap = @import("snap.zig");
const config = @import("config.zig");
const settings_ui = @import("settings_ui.zig");

// 核心导出的入口，静态链入 libsniplite_core.a。
extern "c" fn snip_core_init(platform: ?*const types.Platform) bool;
extern "c" fn snip_core_shutdown() void;
extern "c" fn snip_core_version() [*:0]const u8;
extern "c" fn snip_core_on_hotkey(slot: u32) void;
extern "c" fn snip_core_on_text_input(text_utf8: [*]const u8, text_len: usize) void;
extern "c" fn snip_core_on_action(action: c_int) void;
extern "c" fn snip_core_on_pointer(event: *const types.PointerEvent) void;
extern "c" fn snip_core_on_key(event: *const types.KeyEvent) void;
extern "c" fn snip_core_set_pictures(path: [*:0]const u8) void;


// 核心持有的钩子表。进程内只有一份，start 装配，stop 之后核心不再使用它。
var vtable: types.Platform = .{};

fn nowMs(_: ?*anyopaque) callconv(.c) f64 {
    return state.monotonicMs();
}

// 本轮不做 HDR 输出：核心按 SDR 走，8 位结果照常保存与复制。
fn hdrOutput(_: ?*anyopaque, _: ?[*]const u8, _: usize, _: i32, _: ?[*]const u32, _: i32, _: i32) callconv(.c) bool {
    return false;
}

// 装配钩子表并初始化核心。snap、贴图、配置与设置窗这几个钩子由本库自己实现，
// 其余钩子留给方案第 10 节里对应的任务。
pub fn start() bool {
    text.reset();
    image.reset();
    dialogs.reset();
    dialogs.install();
    state.clipboard_read_image = clipboard.readImage;
    state.clipboard_read_text = clipboard.readText;
    vtable = .{
        // context 留空：钩子只使用进程内唯一的 state.runtime。
        .context = null,
        .now_ms = nowMs,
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
        .long_capture_start = longshot.start,
        .record_start = record_ui.hookStart,
        .record_state = record_ui.hookState,
        .snap_query_async = snap.snapQueryHook,
        .pin_create = pins.pinCreate,
        .pin_toggle_all = pins.pinToggleAll,
        .pin_move_editor = pins.pinMoveEditor,
        .pin_clipboard = pins.pinClipboard,
        .pin_close_all = pins.pinCloseAll,
        .quick_save = pins.quickSave,
        .config_path = config.configPathHook,
        .config_read = config.configReadHook,
        .config_replace = config.configReplaceHook,
        .settings_show = settings_ui.settingsShowHook,
    };
    // 钩子表要在核心初始化前交给需要回调平台能力的模块（贴图的复制与另存为），
    // 贴图窗与设置窗的输入处理器与帧驱动也要在这里登记。
    state.hooks = &vtable;
    settings_ui.reset();
    bindKindHandlers();
    if (!snip_core_init(&vtable)) {
        state.hooks = null;
        dialogs.reset();
        return false;
    }
    // 自动保存落在应用沙箱的 files 目录（核心的 pictures 目录）。
    snip_core_set_pictures(@ptrCast(&state.runtime.files_dir));
    // 字体族列表是同步钩子要用的，启动时就向 ArkTS 要。
    text.requestFonts();
    return true;
}

// 关闭核心。钩子表随即失效，核心不会再调用它。
pub fn stop() void {
    // 先停掉录屏与长截图的采集线程，再释放核心与 UI 线程投递通道。
    longshot.shutdown();
    record_ui.shutdown();
    record.shutdown();
    pins.shutdown();
    settings_ui.reset();
    vtable = .{};
    state.hooks = null;
    snip_core_shutdown();
    ui_thread.shutdown();
    dialogs.reset();
    image.reset();
    text.reset();
    state.clipboard_read_image = null;
    state.clipboard_read_text = null;
}

// 指针输入转发：先记下触发输入（两阶段重放用），再送核心。
pub fn onPointer(event: types.PointerEvent) void {
    dialogs.notePointer(&event);
    snip_core_on_pointer(&event);
}

// 键盘输入转发：同上。
pub fn onKey(event: types.KeyEvent) void {
    dialogs.noteKey(&event);
    snip_core_on_key(&event);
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

// 核心动作：编号与 core/action.zig 的 Action 一致（0 到 15），ArkTS 侧的托盘菜单等走这里。
pub const action_count: u32 = 16;

pub fn action(command: u32) bool {
    if (!state.runtime.started) return false;
    if (command >= action_count) return false;
    snip_core_on_action(@intCast(command));
    return true;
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
// kind=pin 与 kind=settings 的输入与重绘由本库的 pins.zig、settings_ui.zig 处理，
// 处理器登记在 state.zig 的 window_handlers 表里，compositor 的输入分发直接查它。

pub fn registerWindowHandlers(handlers: state.WindowHandlers) bool {
    return state.registerWindowHandlers(handlers);
}

// 帧驱动：compositor 在每次 present 与输入后回调一次，驱动设置窗的涟漪动画。
pub fn frameTick(now_ms: f64) void {
    if (state.frame_tick) |handler| handler(now_ms);
}

// 把本库自己实现的两种窗口的处理器登记进表里，并接上帧驱动。
fn bindKindHandlers() void {
    _ = state.registerWindowHandlers(pins.windowHandlers());
    _ = state.registerWindowHandlers(settings_ui.windowHandlers());
    state.frame_tick = settings_ui.tick;
}

// ---- surface 生命周期 ------------------------------------------------------
//
// kind=pin 与 kind=settings 的 surface 由本库自己呈现（surface.zig 的 CPU 提交），
// kind=main 与 kind=overlay 留给 compositor.zig。

pub fn attachSurface(surface_id: []const u8, window_id: u32, display_id: u32, kind: []const u8) bool {
    if (std.mem.eql(u8, kind, "pin")) return pins.attachSurface(surface_id, window_id);
    if (std.mem.eql(u8, kind, "settings")) return settings_ui.attachSurface(surface_id, window_id);
    std.log.err("attachSurface 尚未实现：surfaceId={s} windowId={d} displayId={d} kind={s}", .{ surface_id, window_id, display_id, kind });
    return false;
}

// 页面销毁时释放对应 surface；没有登记过的 surfaceId 一律返回 false。
pub fn detachSurface(surface_id: []const u8) bool {
    if (pins.detachSurface(surface_id)) return true;
    if (settings_ui.detachSurface(surface_id)) return true;
    std.log.err("detachSurface 尚未实现：surfaceId={s}", .{surface_id});
    return false;
}

// XComponent 尺寸变化：作为 layer 上传与交换链重建的依据。
pub fn surfaceResized(surface_id: []const u8, width: u32, height: u32) bool {
    if (pins.surfaceResized(surface_id, width, height)) return true;
    if (settings_ui.surfaceResized(surface_id, width, height)) return true;
    std.log.err("surfaceResized 尚未实现：surfaceId={s} {d}x{d}", .{ surface_id, width, height });
    return false;
}

// 窗口已显示：native 记录窗口就绪，之后才向它提交帧。
pub fn windowReady(window_id: u32) bool {
    if (pins.ownsWindow(window_id) or settings_ui.ownsWindow(window_id)) {
        std.log.debug("窗口 {d} 已显示（贴图或设置窗）", .{window_id});
        return true;
    }
    std.log.err("windowReady 尚未实现：windowId={d}", .{window_id});
    return false;
}

// 贴图窗的命令：菜单与快捷键都走这里，命令编号见 pins.zig 的 command。
pub fn pinCommand(window_id: u32, code: u32) bool {
    if (!state.runtime.started) return false;
    return pins.command(window_id, code);
}

// ArkTS 对一个异步 op 的答复，转给等待的请求。
pub fn hostResult(id: u32, ok: bool, json: []const u8) bool {
    return state.resolveHostResult(id, ok, json);
}

comptime {
    if (@sizeOf(types.Rect) != 16) @compileError("Rect 必须是 16 字节");
}