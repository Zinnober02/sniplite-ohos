//
// ime.zig
//
// 覆盖窗文字标注的输入法客户端：绑定系统输入法，把提交文本、预上屏、回车、退格与光标移动
// 经 UI 线程交给核心；回调可能在输入法线程，不直接调用核心。
//

const std = @import("std");
const types = @import("sniplite_types");
const state = @import("state.zig");
const ui_thread = @import("ui_thread.zig");

const gpa = std.heap.c_allocator;

// 临界区都很短，用自旋锁避免依赖 Io 的阻塞互斥。
const SpinLock = struct {
    state: std.atomic.Mutex = .unlocked,

    fn lock(self: *SpinLock) void {
        while (!self.state.tryLock()) std.atomic.spinLoopHint();
    }

    fn unlock(self: *SpinLock) void {
        self.state.unlock();
    }
};

// ---- IME Kit NDK 接口 -------------------------------------------------------

const TextEditorProxy = opaque {};
const TextConfig = opaque {};
const AttachOptions = opaque {};
const InputMethodProxy = opaque {};
const CursorInfo = opaque {};
const PrivateCommand = opaque {};

const GetTextConfigFn = *const fn (proxy: ?*TextEditorProxy, config: ?*TextConfig) callconv(.c) void;
const InsertTextFn = *const fn (proxy: ?*TextEditorProxy, text: ?[*]const u16, length: usize) callconv(.c) void;
const DeleteForwardFn = *const fn (proxy: ?*TextEditorProxy, length: i32) callconv(.c) void;
const DeleteBackwardFn = *const fn (proxy: ?*TextEditorProxy, length: i32) callconv(.c) void;
const SendKeyboardStatusFn = *const fn (proxy: ?*TextEditorProxy, status: c_int) callconv(.c) void;
const SendEnterKeyFn = *const fn (proxy: ?*TextEditorProxy, enter_key_type: c_int) callconv(.c) void;
const MoveCursorFn = *const fn (proxy: ?*TextEditorProxy, direction: c_int) callconv(.c) void;
const HandleSetSelectionFn = *const fn (proxy: ?*TextEditorProxy, start: i32, end: i32) callconv(.c) void;
const HandleExtendActionFn = *const fn (proxy: ?*TextEditorProxy, action: c_int) callconv(.c) void;
const GetTextOfCursorFn = *const fn (proxy: ?*TextEditorProxy, number: i32, text: ?[*]u16, length: ?*usize) callconv(.c) void;
const GetTextIndexAtCursorFn = *const fn (proxy: ?*TextEditorProxy) callconv(.c) i32;
const ReceivePrivateCommandFn = *const fn (proxy: ?*TextEditorProxy, command: ?[*]?*PrivateCommand, size: usize) callconv(.c) i32;
const SetPreviewTextFn = *const fn (proxy: ?*TextEditorProxy, text: ?[*]const u16, length: usize, start: i32, end: i32) callconv(.c) i32;
const FinishTextPreviewFn = *const fn (proxy: ?*TextEditorProxy) callconv(.c) void;

extern "c" fn OH_TextEditorProxy_Create() ?*TextEditorProxy;
extern "c" fn OH_TextEditorProxy_Destroy(proxy: *TextEditorProxy) void;
extern "c" fn OH_TextEditorProxy_SetGetTextConfigFunc(proxy: *TextEditorProxy, func: GetTextConfigFn) c_int;
extern "c" fn OH_TextEditorProxy_SetInsertTextFunc(proxy: *TextEditorProxy, func: InsertTextFn) c_int;
extern "c" fn OH_TextEditorProxy_SetDeleteForwardFunc(proxy: *TextEditorProxy, func: DeleteForwardFn) c_int;
extern "c" fn OH_TextEditorProxy_SetDeleteBackwardFunc(proxy: *TextEditorProxy, func: DeleteBackwardFn) c_int;
extern "c" fn OH_TextEditorProxy_SetSendKeyboardStatusFunc(proxy: *TextEditorProxy, func: SendKeyboardStatusFn) c_int;
extern "c" fn OH_TextEditorProxy_SetSendEnterKeyFunc(proxy: *TextEditorProxy, func: SendEnterKeyFn) c_int;
extern "c" fn OH_TextEditorProxy_SetMoveCursorFunc(proxy: *TextEditorProxy, func: MoveCursorFn) c_int;
extern "c" fn OH_TextEditorProxy_SetHandleSetSelectionFunc(proxy: *TextEditorProxy, func: HandleSetSelectionFn) c_int;
extern "c" fn OH_TextEditorProxy_SetHandleExtendActionFunc(proxy: *TextEditorProxy, func: HandleExtendActionFn) c_int;
extern "c" fn OH_TextEditorProxy_SetGetLeftTextOfCursorFunc(proxy: *TextEditorProxy, func: GetTextOfCursorFn) c_int;
extern "c" fn OH_TextEditorProxy_SetGetRightTextOfCursorFunc(proxy: *TextEditorProxy, func: GetTextOfCursorFn) c_int;
extern "c" fn OH_TextEditorProxy_SetGetTextIndexAtCursorFunc(proxy: *TextEditorProxy, func: GetTextIndexAtCursorFn) c_int;
extern "c" fn OH_TextEditorProxy_SetReceivePrivateCommandFunc(proxy: *TextEditorProxy, func: ReceivePrivateCommandFn) c_int;
extern "c" fn OH_TextEditorProxy_SetSetPreviewTextFunc(proxy: *TextEditorProxy, func: SetPreviewTextFn) c_int;
extern "c" fn OH_TextEditorProxy_SetFinishTextPreviewFunc(proxy: *TextEditorProxy, func: FinishTextPreviewFn) c_int;
extern "c" fn OH_TextConfig_SetPreviewTextSupport(config: *TextConfig, supported: bool) c_int;
extern "c" fn OH_AttachOptions_Create(show_keyboard: bool) ?*AttachOptions;
extern "c" fn OH_AttachOptions_Destroy(options: *AttachOptions) void;
extern "c" fn OH_InputMethodController_Attach(proxy: *TextEditorProxy, options: *AttachOptions, input_method_proxy: *?*InputMethodProxy) c_int;
extern "c" fn OH_InputMethodController_AttachWithUIContext(context: ?*anyopaque, proxy: *TextEditorProxy, options: *AttachOptions, input_method_proxy: *?*InputMethodProxy) c_int;
extern "c" fn OH_InputMethodController_Detach(proxy: *InputMethodProxy) c_int;
extern "c" fn OH_InputMethodProxy_ShowTextInput(proxy: *InputMethodProxy, options: *AttachOptions) c_int;
extern "c" fn OH_InputMethodProxy_HideKeyboard(proxy: *InputMethodProxy) c_int;
extern "c" fn OH_InputMethodProxy_NotifyConfigurationChange(proxy: *InputMethodProxy, enter_key: c_int, text_type: c_int) c_int;
extern "c" fn OH_InputMethodProxy_NotifySelectionChange(proxy: *InputMethodProxy, text: [*]u16, length: usize, start: c_int, end: c_int) c_int;
extern "c" fn OH_InputMethodProxy_NotifyCursorUpdate(proxy: *InputMethodProxy, info: *CursorInfo) c_int;
extern "c" fn OH_CursorInfo_Create(left: f64, top: f64, width: f64, height: f64) ?*CursorInfo;
extern "c" fn OH_CursorInfo_Destroy(info: *CursorInfo) void;

const enter_key_unspecified: c_int = 0;
const text_input_multiline: c_int = 1;
const keyboard_status_show: c_int = 2;
const keyboard_status_hide: c_int = 1;
const err_detached: c_int = 12800009;
const max_context_units: usize = 8192;

// ---- 会话与回调 -------------------------------------------------------------

const Session = struct {
    owner: u32 = 0,
    display_id: u64 = 0,
    rect: types.Rect = .{},
    wants: bool = false,
    showing: bool = false,
    last_attempt_ms: f64 = -1000.0,
};

var session: Session = .{};
var generation = std.atomic.Value(u64).init(0);
var expecting = std.atomic.Value(bool).init(false);
var proxy: ?*TextEditorProxy = null;
var options: ?*AttachOptions = null;
var input_proxy: ?*InputMethodProxy = null;

var preview_mutex: SpinLock = .{};
var preview_text: ?[]u8 = null;

const ContextSnapshot = struct {
    units: [max_context_units]u16 = undefined,
    len: usize = 0,
    cursor: i32 = 0,
    anchor: i32 = 0,
};

var context_mutex: SpinLock = .{};
var context: ContextSnapshot = .{};
var encode_buffer: [max_context_units]u16 = undefined;
var context_error_code = std.atomic.Value(c_int).init(0);

var captured_keys: [16]u32 = @splat(0);
var captured_count: usize = 0;

const UIContextEntry = struct { window_id: u32 = 0, context: ?*anyopaque = null };
var ui_contexts: [8]UIContextEntry = @splat(.{});

pub fn setUIContext(window_id: u32, handle: ?*anyopaque) bool {
    if (window_id == 0 or handle == null) return false;
    for (&ui_contexts) |*entry| {
        if (entry.window_id != window_id and entry.window_id != 0) continue;
        entry.window_id = window_id;
        entry.context = handle;
        std.log.info("输入法 UIContext 已登记（窗口 {d}）", .{window_id});
        return true;
    }
    std.log.warn("输入法 UIContext 登记表已满（窗口 {d}）", .{window_id});
    return false;
}

fn uiContextFor(window_id: u32) ?*anyopaque {
    for (ui_contexts) |entry| {
        if (entry.window_id == window_id and entry.context != null) return entry.context;
    }
    return null;
}

fn forgetUIContext(window_id: u32) void {
    for (&ui_contexts) |*entry| {
        if (entry.window_id != window_id) continue;
        entry.* = .{};
        return;
    }
}

const ActionKind = enum(u8) { text, delete_backward, delete_forward, enter, move_cursor, set_selection };

const Action = struct {
    next: ?*Action = null,
    kind: ActionKind,
    text: ?[]u8 = null,
    count: i32 = 0,
    direction: c_int = 0,
    start: i32 = 0,
    end: i32 = 0,
    generation: u64 = 0,
};

var queue_mutex: SpinLock = .{};
var queue_head: ?*Action = null;
var queue_tail: ?*Action = null;
var queue_posted: bool = false;

// ---- 平台交付入口 -----------------------------------------------------------

pub const Deliver = struct {
    text: ?*const fn (window_id: u32, utf8: []const u8) void = null,
    key: ?*const fn (window_id: u32, event: *const types.KeyEvent) void = null,
};

pub var deliver: Deliver = .{};

// 字段编辑器按 UTF-16 下标接收输入法设置的选区；覆盖窗文字标注不注册它。
pub var selection_handler: ?*const fn (window_id: u32, start: i32, end: i32) void = null;

fn deliverText(utf8: []const u8) void {
    if (utf8.len == 0) return;
    if (deliver.text) |callback| {
        std.log.info("输入法文本交到核心：{d} 字节", .{utf8.len});
        callback(session.owner, utf8);
    }
}

fn deliverKey(key: types.KeyCode, virtual_key: u32) void {
    if (deliver.key) |callback| {
        const event = types.KeyEvent{ .key = key, .modifiers = 0, .is_down = true, .virtual_key = virtual_key };
        callback(session.owner, &event);
    }
}

fn deliverDirection(direction: c_int) void {
    switch (direction) {
        1 => deliverKey(.up, 0x26),
        2 => deliverKey(.down, 0x28),
        3 => deliverKey(.left, 0x25),
        4 => deliverKey(.right, 0x27),
        else => {},
    }
}

// ---- 输入法回调 -------------------------------------------------------------

fn noteImeResponded() void {
    expecting.store(false, .seq_cst);
}

fn utf16ToUtf8(units: []const u16) ?[]u8 {
    if (units.len == 0) return null;
    return std.unicode.utf16LeToUtf8Alloc(gpa, units) catch |err| {
        std.log.warn("输入法文本转 UTF-8 失败：{s}", .{@errorName(err)});
        return null;
    };
}

fn replacePreview(text: ?[]u8) void {
    preview_mutex.lock();
    defer preview_mutex.unlock();
    if (preview_text) |old| gpa.free(old);
    preview_text = text;
}

fn takePreview() ?[]u8 {
    preview_mutex.lock();
    defer preview_mutex.unlock();
    const text = preview_text;
    preview_text = null;
    return text;
}

fn clearPreview() void {
    replacePreview(null);
}

fn previewPresent() bool {
    preview_mutex.lock();
    defer preview_mutex.unlock();
    return preview_text != null;
}

fn isComposing() bool {
    return expecting.load(.seq_cst) or previewPresent();
}

fn clearContext() void {
    context_mutex.lock();
    context.len = 0;
    context.cursor = 0;
    context.anchor = 0;
    context_mutex.unlock();
}

fn encodeContext(utf8: []const u8, out: []u16) ?usize {
    var index: usize = 0;
    var count: usize = 0;
    while (index < utf8.len) {
        const length = std.unicode.utf8ByteSequenceLength(utf8[index]) catch return null;
        if (index + length > utf8.len) return null;
        const codepoint = std.unicode.utf8Decode(utf8[index..][0..length]) catch return null;
        if (codepoint < 0x10000) {
            if (count + 1 > out.len) return null;
            out[count] = @intCast(codepoint);
            count += 1;
        } else {
            if (count + 2 > out.len) return null;
            const value = codepoint - 0x10000;
            out[count] = @intCast((value >> 10) + 0xD800);
            out[count + 1] = @intCast((value & 0x3FF) + 0xDC00);
            count += 2;
        }
        index += length;
    }
    return count;
}

fn utf16IndexAt(utf8: []const u8, byte_offset: usize) i32 {
    var index: usize = 0;
    var units: i32 = 0;
    const end = @min(byte_offset, utf8.len);
    while (index < end) {
        const length = std.unicode.utf8ByteSequenceLength(utf8[index]) catch {
            index += 1;
            units += 1;
            continue;
        };
        if (index + length > end) break;
        const codepoint = std.unicode.utf8Decode(utf8[index..][0..length]) catch break;
        units += if (codepoint >= 0x10000) 2 else 1;
        index += length;
    }
    return units;
}

fn clampCursor() usize {
    if (context.cursor <= 0) return 0;
    const cursor: usize = @intCast(context.cursor);
    return @min(cursor, context.len);
}

fn pushSelection() void {
    const active = input_proxy orelse return;
    context_mutex.lock();
    const length = context.len;
    const start = @min(context.cursor, context.anchor);
    const end = @max(context.cursor, context.anchor);
    context_mutex.unlock();
    if (length == 0) {
        var dummy: [1]u16 = .{0};
        const code = OH_InputMethodProxy_NotifySelectionChange(active, dummy[0..].ptr, 0, 0, 0);
        logContextFailure(code, 0, 0, 0);
        return;
    }
    const code = OH_InputMethodProxy_NotifySelectionChange(active, context.units[0..length].ptr, length, start, end);
    logContextFailure(code, length, start, end);
}

fn logContextFailure(code: c_int, length: usize, start: i32, end: i32) void {
    if (context_error_code.swap(code, .seq_cst) == code) return;
    if (code != 0) std.log.warn("输入法选区通知返回 {d}（长度 {d}，选区 {d}..{d}）", .{ code, length, start, end });
}

pub fn setContext(text_utf8: []const u8, cursor_byte: usize, anchor_byte: usize) void {
    const count = encodeContext(text_utf8, &encode_buffer) orelse blk: {
        std.log.warn("输入法上下文超出 {d} 个 UTF-16 单元，仅保留光标", .{max_context_units});
        break :blk 0;
    };
    const cursor = utf16IndexAt(text_utf8, cursor_byte);
    const anchor = utf16IndexAt(text_utf8, anchor_byte);
    context_mutex.lock();
    if (count > 0) @memcpy(context.units[0..count], encode_buffer[0..count]);
    context.len = count;
    context.cursor = cursor;
    context.anchor = anchor;
    context_mutex.unlock();
    if (input_proxy != null) pushSelection();
}

fn onGetTextConfig(_: ?*TextEditorProxy, config: ?*TextConfig) callconv(.c) void {
    const cfg = config orelse return;
    const code = OH_TextConfig_SetPreviewTextSupport(cfg, true);
    if (code != 0) std.log.warn("输入法配置设置预上屏返回 {d}", .{code});
    std.log.info("输入法请求文本配置：预上屏支持已开启", .{});
}

fn onInsertText(_: ?*TextEditorProxy, text: ?[*]const u16, length: usize) callconv(.c) void {
    noteImeResponded();
    clearPreview();
    if (length == 0) return;
    const units = text orelse return;
    const value = utf16ToUtf8(units[0..length]) orelse return;
    enqueue(.{ .kind = .text, .text = value, .generation = generation.load(.seq_cst) });
}

fn onDeleteForward(_: ?*TextEditorProxy, length: i32) callconv(.c) void {
    noteImeResponded();
    enqueue(.{ .kind = .delete_forward, .count = if (length < 1) 1 else length, .generation = generation.load(.seq_cst) });
}

fn onDeleteBackward(_: ?*TextEditorProxy, length: i32) callconv(.c) void {
    noteImeResponded();
    enqueue(.{ .kind = .delete_backward, .count = if (length < 1) 1 else length, .generation = generation.load(.seq_cst) });
}

fn onKeyboardStatus(_: ?*TextEditorProxy, status: c_int) callconv(.c) void {
    if (status == keyboard_status_show or status == keyboard_status_hide) {
        std.log.info("输入法键盘状态：{s}", .{if (status == keyboard_status_show) "显示" else "隐藏"});
    }
}

fn onEnterKey(_: ?*TextEditorProxy, _: c_int) callconv(.c) void {
    noteImeResponded();
    if (takePreview()) |value| {
        enqueue(.{ .kind = .text, .text = value, .generation = generation.load(.seq_cst) });
        return;
    }
    enqueue(.{ .kind = .enter, .generation = generation.load(.seq_cst) });
}

fn onMoveCursor(_: ?*TextEditorProxy, direction: c_int) callconv(.c) void {
    noteImeResponded();
    enqueue(.{ .kind = .move_cursor, .direction = direction, .generation = generation.load(.seq_cst) });
}

fn onSetSelection(_: ?*TextEditorProxy, start: i32, end: i32) callconv(.c) void {
    noteImeResponded();
    enqueue(.{ .kind = .set_selection, .start = start, .end = end, .generation = generation.load(.seq_cst) });
}

fn onExtendAction(_: ?*TextEditorProxy, _: c_int) callconv(.c) void {}

fn onGetLeftText(_: ?*TextEditorProxy, number: i32, text: ?[*]u16, length: ?*usize) callconv(.c) void {
    fillCursorText(number, text, length, true);
}

fn onGetRightText(_: ?*TextEditorProxy, number: i32, text: ?[*]u16, length: ?*usize) callconv(.c) void {
    fillCursorText(number, text, length, false);
}

fn fillCursorText(number: i32, text: ?[*]u16, length: ?*usize, left: bool) void {
    const out = length orelse return;
    const buffer = text orelse {
        out.* = 0;
        return;
    };
    const capacity = out.*;
    if (number <= 0 or capacity == 0) {
        out.* = 0;
        return;
    }
    const want: usize = @intCast(number);
    context_mutex.lock();
    defer context_mutex.unlock();
    const cursor = clampCursor();
    const slice = if (left) blk: {
        const start = cursor -| want;
        break :blk context.units[start..cursor];
    } else blk: {
        const end = @min(context.len, cursor + want);
        break :blk context.units[cursor..end];
    };
    const copied = @min(slice.len, capacity);
    @memcpy(buffer[0..copied], slice[0..copied]);
    out.* = copied;
}

fn onGetTextIndexAtCursor(_: ?*TextEditorProxy) callconv(.c) i32 {
    context_mutex.lock();
    defer context_mutex.unlock();
    return context.cursor;
}

fn onPrivateCommand(_: ?*TextEditorProxy, _: ?[*]?*PrivateCommand, _: usize) callconv(.c) i32 {
    return 0;
}

fn onSetPreviewText(_: ?*TextEditorProxy, text: ?[*]const u16, length: usize, _: i32, _: i32) callconv(.c) i32 {
    noteImeResponded();
    if (length == 0) {
        clearPreview();
        return 0;
    }
    const units = text orelse return 0;
    replacePreview(utf16ToUtf8(units[0..length]));
    std.log.info("输入法预上屏 {d} 个 UTF-16 单元", .{length});
    return 0;
}

fn onFinishTextPreview(_: ?*TextEditorProxy) callconv(.c) void {
    noteImeResponded();
    if (takePreview()) |value| {
        enqueue(.{ .kind = .text, .text = value, .generation = generation.load(.seq_cst) });
    }
}

// ---- 动作队列 ---------------------------------------------------------------

fn freeAction(action: *Action) void {
    if (action.text) |text| gpa.free(text);
    gpa.destroy(action);
}

fn freeQueue() void {
    queue_mutex.lock();
    const head = queue_head;
    queue_head = null;
    queue_tail = null;
    queue_posted = false;
    queue_mutex.unlock();
    var cursor = head;
    while (cursor) |action| {
        const next = action.next;
        freeAction(action);
        cursor = next;
    }
}

fn enqueue(action: Action) void {
    const node = gpa.create(Action) catch {
        if (action.text) |text| gpa.free(text);
        std.log.err("输入法动作分配失败", .{});
        return;
    };
    node.* = action;
    node.next = null;
    var wake = false;
    queue_mutex.lock();
    if (queue_tail) |tail| tail.next = node else queue_head = node;
    queue_tail = node;
    if (!queue_posted) {
        queue_posted = true;
        wake = true;
    }
    queue_mutex.unlock();
    if (wake and !ui_thread.post(drainActions, null)) {
        std.log.err("输入法动作投不到 UI 线程", .{});
        freeQueue();
    }
}

fn applyAction(action: *const Action) void {
    if (action.generation != generation.load(.seq_cst)) {
        std.log.info("丢弃过期的输入法动作", .{});
        return;
    }
    switch (action.kind) {
        .text => if (action.text) |text| deliverText(text),
        .delete_backward => {
            var i: i32 = 0;
            while (i < action.count) : (i += 1) deliverKey(.backspace, 0x08);
        },
        .delete_forward => {
            var i: i32 = 0;
            while (i < action.count) : (i += 1) deliverKey(.delete, 0x2E);
        },
        .enter => deliverKey(.enter, 0x0D),
        .move_cursor => deliverDirection(action.direction),
        .set_selection => if (selection_handler) |handler| handler(session.owner, action.start, action.end),
    }
}

fn drainActions(_: ?*anyopaque) callconv(.c) void {
    var head: ?*Action = null;
    queue_mutex.lock();
    head = queue_head;
    queue_head = null;
    queue_tail = null;
    queue_posted = false;
    queue_mutex.unlock();
    while (head) |action| {
        const next = action.next;
        applyAction(action);
        freeAction(action);
        head = next;
    }
}

// ---- 绑定与显示 -------------------------------------------------------------

fn ensureProxy() bool {
    if (proxy != null) return true;
    const created = OH_TextEditorProxy_Create() orelse {
        std.log.err("输入法代理创建失败", .{});
        return false;
    };
    checkSetter("GetTextConfig", OH_TextEditorProxy_SetGetTextConfigFunc(created, onGetTextConfig));
    checkSetter("InsertText", OH_TextEditorProxy_SetInsertTextFunc(created, onInsertText));
    checkSetter("DeleteForward", OH_TextEditorProxy_SetDeleteForwardFunc(created, onDeleteForward));
    checkSetter("DeleteBackward", OH_TextEditorProxy_SetDeleteBackwardFunc(created, onDeleteBackward));
    checkSetter("SendKeyboardStatus", OH_TextEditorProxy_SetSendKeyboardStatusFunc(created, onKeyboardStatus));
    checkSetter("SendEnterKey", OH_TextEditorProxy_SetSendEnterKeyFunc(created, onEnterKey));
    checkSetter("MoveCursor", OH_TextEditorProxy_SetMoveCursorFunc(created, onMoveCursor));
    checkSetter("HandleSetSelection", OH_TextEditorProxy_SetHandleSetSelectionFunc(created, onSetSelection));
    checkSetter("HandleExtendAction", OH_TextEditorProxy_SetHandleExtendActionFunc(created, onExtendAction));
    checkSetter("GetLeftText", OH_TextEditorProxy_SetGetLeftTextOfCursorFunc(created, onGetLeftText));
    checkSetter("GetRightText", OH_TextEditorProxy_SetGetRightTextOfCursorFunc(created, onGetRightText));
    checkSetter("GetTextIndexAtCursor", OH_TextEditorProxy_SetGetTextIndexAtCursorFunc(created, onGetTextIndexAtCursor));
    checkSetter("ReceivePrivateCommand", OH_TextEditorProxy_SetReceivePrivateCommandFunc(created, onPrivateCommand));
    checkSetter("SetPreviewText", OH_TextEditorProxy_SetSetPreviewTextFunc(created, onSetPreviewText));
    checkSetter("FinishTextPreview", OH_TextEditorProxy_SetFinishTextPreviewFunc(created, onFinishTextPreview));
    proxy = created;
    return true;
}

fn checkSetter(name: []const u8, code: c_int) void {
    if (code != 0) std.log.warn("输入法代理设置 {s} 返回 {d}", .{ name, code });
}

fn ensureOptions() bool {
    if (options != null) return true;
    options = OH_AttachOptions_Create(true) orelse {
        std.log.err("输入法绑定选项创建失败", .{});
        return false;
    };
    return true;
}

fn notifyConfiguration() void {
    const active = input_proxy orelse return;
    const code = OH_InputMethodProxy_NotifyConfigurationChange(active, enter_key_unspecified, text_input_multiline);
    if (code != 0) std.log.warn("输入法配置通知返回 {d}", .{code});
}

fn updateCursor() void {
    const active = input_proxy orelse return;
    const width: f64 = @floatFromInt(@max(1, session.rect.width()));
    const height: f64 = @floatFromInt(@max(1, session.rect.height()));
    const info = OH_CursorInfo_Create(@floatFromInt(session.rect.left), @floatFromInt(session.rect.top), width, height) orelse return;
    defer OH_CursorInfo_Destroy(info);
    const code = OH_InputMethodProxy_NotifyCursorUpdate(active, info);
    if (code != 0) std.log.warn("输入法光标通知返回 {d}", .{code});
}

fn detachInput() void {
    const active = input_proxy orelse return;
    input_proxy = null;
    const code = OH_InputMethodController_Detach(active);
    if (code != 0) std.log.warn("输入法解绑返回 {d}", .{code});
}

fn attemptShow(force: bool) void {
    if (session.owner == 0 or !session.wants) return;
    const now = state.monotonicMs();
    if (!force and now - session.last_attempt_ms < 200.0) return;
    session.last_attempt_ms = now;
    if (!ensureProxy() or !ensureOptions()) return;
    if (input_proxy == null) {
        var out: ?*InputMethodProxy = null;
        const ui_context = uiContextFor(session.owner);
        const code = if (ui_context) |handle|
            OH_InputMethodController_AttachWithUIContext(handle, proxy.?, options.?, &out)
        else
            OH_InputMethodController_Attach(proxy.?, options.?, &out);
        if (code != 0 or out == null) {
            std.log.warn("输入法绑定返回 {d}（窗口 {d}），稍后重试", .{ code, session.owner });
            return;
        }
        input_proxy = out;
        std.log.info("输入法已绑定（窗口 {d}，{s} UIContext）", .{ session.owner, if (ui_context != null) "带" else "无" });
    }
    const show_code = OH_InputMethodProxy_ShowTextInput(input_proxy.?, options.?);
    if (show_code == 0) {
        session.showing = true;
        std.log.info("输入法已显示（窗口 {d}）", .{session.owner});
        notifyConfiguration();
        updateCursor();
        if (context.len > 0) pushSelection();
        return;
    }
    std.log.warn("输入法显示返回 {d}", .{show_code});
    if (show_code == err_detached) detachInput();
}

fn closeSession(notify_keyboard: bool) void {
    if (session.owner != 0) {
        if (notify_keyboard and session.showing) {
            if (input_proxy) |active| {
                const code = OH_InputMethodProxy_HideKeyboard(active);
                if (code != 0 and code != err_detached) std.log.warn("隐藏输入法返回 {d}", .{code});
            }
        }
        detachInput();
        std.log.info("输入法会话结束（窗口 {d}）", .{session.owner});
    }
    session = .{};
    clearPreview();
    clearContext();
    clearCaptured();
    expecting.store(false, .seq_cst);
    _ = generation.fetchAdd(1, .seq_cst);
}

pub fn init() void {
    freeQueue();
    session = .{};
    proxy = null;
    options = null;
    input_proxy = null;
    clearPreview();
    clearContext();
    clearCaptured();
    ui_contexts = @splat(.{});
    context_error_code.store(0, .seq_cst);
    expecting.store(false, .seq_cst);
}

pub fn shutdown() void {
    closeSession(false);
    if (proxy) |created| {
        OH_TextEditorProxy_Destroy(created);
        proxy = null;
    }
    if (options) |created| {
        OH_AttachOptions_Destroy(created);
        options = null;
    }
    freeQueue();
    ui_contexts = @splat(.{});
    deliver = .{};
}

pub fn show(window_id: u32, display_id: u64, rect: types.Rect) void {
    if (window_id == 0 or rect.is_empty()) return;
    if (session.owner != window_id) {
        closeSession(true);
        session.owner = window_id;
        session.display_id = display_id;
        session.wants = true;
        session.last_attempt_ms = -1000.0;
        std.log.info("输入法会话开始（窗口 {d}）", .{window_id});
    }
    session.wants = true;
    session.rect = rect;
    if (session.showing) {
        updateCursor();
        return;
    }
    attemptShow(true);
}

pub fn hide(window_id: u32) void {
    if (session.owner == 0) return;
    if (window_id != 0 and session.owner != window_id) return;
    closeSession(true);
}

pub fn onWindowClosed(window_id: u32) void {
    forgetUIContext(window_id);
    if (session.owner == 0 or session.owner != window_id) return;
    closeSession(false);
}

pub fn retry() void {
    if (session.owner == 0 or !session.wants or session.showing) return;
    attemptShow(false);
}

pub fn isActive() bool {
    return session.owner != 0 and session.wants;
}

pub fn isComposingNow() bool {
    return isComposing();
}

pub fn hasInputSurface() bool {
    return session.showing and input_proxy != null;
}

pub fn deliverTypedText(codepoint: u32) void {
    if (codepoint == 0 or codepoint > 0x10FFFF) return;
    const c: u21 = @intCast(codepoint);
    var buffer: [4]u8 = undefined;
    const length = std.unicode.utf8Encode(c, &buffer) catch return;
    deliverText(buffer[0..length]);
}

pub fn noteKeyPassedToIme() void {
    expecting.store(true, .seq_cst);
}

fn clearCaptured() void {
    captured_count = 0;
}

fn captureKey(virtual_key: u32) void {
    for (captured_keys[0..captured_count]) |existing| {
        if (existing == virtual_key) return;
    }
    if (captured_count < captured_keys.len) {
        captured_keys[captured_count] = virtual_key;
        captured_count += 1;
    }
}

fn releaseCaptured(virtual_key: u32) bool {
    var index: usize = 0;
    while (index < captured_count) : (index += 1) {
        if (captured_keys[index] != virtual_key) continue;
        captured_keys[index] = captured_keys[captured_count - 1];
        captured_count -= 1;
        return true;
    }
    return false;
}

fn isModifierKey(virtual_key: u32) bool {
    return switch (virtual_key) {
        0x10, 0x11, 0x12, 0x5B => true,
        else => false,
    };
}

fn isCommandKey(virtual_key: u32) bool {
    return switch (virtual_key) {
        0x25, 0x26, 0x27, 0x28, 0x09, 0x0D, 0x08, 0x2E, 0x1B, 0x24, 0x23, 0x21, 0x22, 0x2D => true,
        0x70...0x7B => true,
        else => false,
    };
}

fn isDigitKey(virtual_key: u32) bool {
    return (virtual_key >= 0x30 and virtual_key <= 0x39) or (virtual_key >= 0x60 and virtual_key <= 0x69);
}

fn isLetterKey(virtual_key: u32) bool {
    return virtual_key >= 0x41 and virtual_key <= 0x5A;
}

fn isTextKey(virtual_key: u32) bool {
    if (isLetterKey(virtual_key) or virtual_key == 0x20) return true;
    return switch (virtual_key) {
        0xBA, 0xBB, 0xBC, 0xBD, 0xBE, 0xBF, 0xC0, 0xDB, 0xDC, 0xDD, 0xDE => true,
        else => false,
    };
}

fn isComposableKey(virtual_key: u32) bool {
    return isLetterKey(virtual_key) or virtual_key == 0x20;
}

fn characterOf(virtual_key: u32, modifiers: u32, unicode: u32) u32 {
    if (unicode >= 0x21 and unicode <= 0x7E) return unicode;
    const shift = modifiers & types.MOD_SHIFT != 0;
    if (virtual_key >= 0x30 and virtual_key <= 0x39) {
        if (shift) {
            if (virtual_key == 0x30) return ')';
            return "!@#$%^&*("[@intCast(virtual_key - 0x31)];
        }
        return '0' + (virtual_key - 0x30);
    }
    if (virtual_key >= 0x60 and virtual_key <= 0x69) return '0' + (virtual_key - 0x60);
    if (isLetterKey(virtual_key)) return if (shift) virtual_key else virtual_key + 0x20;
    if (virtual_key == 0x20) return ' ';
    return 0;
}

pub const PreIme = enum { pass, consume, app };

pub fn preImeKey(key: *const types.KeyEvent, unicode: u32) PreIme {
    if (!isActive()) return .pass;
    const virtual_key = key.virtual_key;
    if (virtual_key == 0 or isModifierKey(virtual_key)) return .pass;
    if (!key.is_down) return if (releaseCaptured(virtual_key)) .app else .pass;
    if (key.modifiers & types.MOD_SUPER != 0) return .pass;
    if (isComposing()) return .pass;
    const modifiers = key.modifiers;
    const ctrl = modifiers & types.MOD_CTRL != 0;
    const alt = modifiers & types.MOD_ALT != 0;
    if (ctrl and !alt and virtual_key == 0x20) return .pass;
    if (ctrl or alt) {
        captureKey(virtual_key);
        return .app;
    }
    if (isCommandKey(virtual_key)) {
        captureKey(virtual_key);
        return .app;
    }
    if (isDigitKey(virtual_key)) {
        captureKey(virtual_key);
        const codepoint = characterOf(virtual_key, modifiers, unicode);
        if (codepoint != 0) deliverTypedText(codepoint);
        return .consume;
    }
    if (isTextKey(virtual_key)) {
        if (hasInputSurface()) {
            if (isComposableKey(virtual_key)) noteKeyPassedToIme();
            return .pass;
        }
        const codepoint = characterOf(virtual_key, modifiers, unicode);
        if (codepoint != 0) {
            captureKey(virtual_key);
            deliverTypedText(codepoint);
            return .consume;
        }
    }
    return .pass;
}

comptime {
    if (@sizeOf(@TypeOf(generation.raw)) != 8) @compileError("输入法会话代号必须是 64 位");
}
