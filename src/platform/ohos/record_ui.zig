//
// record_ui.zig
//
// 录屏控制条的宿主侧实现：窗口生命周期、布局、绘制、输入与状态机驱动。
// 布局、文案与按钮命中全部交给核心（snip_core_record_*），控制条像素由 compositor 的
// 整窗口送显接口提交（经 state.record_handlers / state.record_refresh 解耦）。
// 窗口由 shell（T4）的 createWindow(role=record) 创建；采集、编码与保存在 record.zig。
//

const std = @import("std");
const types = @import("sniplite_types");
const state = @import("state.zig");
const ui_thread = @import("ui_thread.zig");
const record = @import("record.zig");

// ---- 核心导出的 C ABI ------------------------------------------------------

// 与 include/snip_core.h 的 snip_record_bar_t 一致。
const RecordBar = extern struct {
    width: i32,
    height: i32,
    format: i32,
    fps: i32,
    audio: i32,
    seconds: i32,
    countdown: i32,
    hover: i32,
    cursor: bool,
    clicks: bool,
    live: bool,
    phase: u8,
    muted: bool,
    pending: bool,
    dim_dot: bool,
    audio_lost: bool,
    pressed: i32,
    missing_audio: i32,
    file_bytes: u64,
    other_fps: i32,
    saved_countdown: i32,
    format_changed: bool,
    quality: i32,
    kbps: i32,
    clock: extern struct {
        origin: u64,
        paused_at: u64,
        deadline: u64,
        remaining: i32,
        next_ms: u32,
    },
};

const PointerResult = extern struct {
    action: i32,
    hint: bool,
    redraw: bool,
};

extern "c" fn snip_core_record_init(bar: *RecordBar, as_gif: bool) void;
extern "c" fn snip_core_record_size(bar: *const RecordBar, scale: f32) types.Size;
extern "c" fn snip_core_record_bar(bar: *const RecordBar, scale: f32, x: i32, y: i32, pixels: ?[*]u32) i32;
extern "c" fn snip_core_record_pointer(bar: *RecordBar, kind: types.PointerKind, hit: i32) PointerResult;
extern "c" fn snip_core_record_action(bar: *RecordBar, control: i32, now_ms: u64) i32;
extern "c" fn snip_core_record_ack(bar: *RecordBar, ok: bool, now_ms: u64) bool;
extern "c" fn snip_core_record_started(bar: *RecordBar, now_ms: u64) bool;
extern "c" fn snip_core_record_finish(bar: *RecordBar) bool;
extern "c" fn snip_core_record_tick(bar: *RecordBar, now_ms: u64) i32;
extern "c" fn snip_core_record_status(bar: *const RecordBar) i32;
extern "c" fn snip_core_record_remember(bar: *const RecordBar) void;
extern "c" fn snip_core_record_bitrate(bar: *const RecordBar) u32;
extern "c" fn snip_core_record_notice(buf: *[256]u8, interrupted: bool, active: i32, missing: i32, lost: i32) [*:0]const u8;
extern "c" fn snip_core_record_audio(bar: *RecordBar, active: i32, interrupted: i32) bool;

// ---- libc ------------------------------------------------------------------

extern "c" fn c_open(path: [*:0]const u8, flags: c_int, mode: c_uint) c_int;
extern "c" fn close(fd: c_int) c_int;
extern "c" fn read(fd: c_int, buf: [*]u8, len: usize) isize;
extern "c" fn write(fd: c_int, buf: [*]const u8, len: usize) isize;
extern "c" fn nanosleep(req: *const Timespec, rem: ?*Timespec) c_int;

const o_rdonly: c_int = 0;
const Timespec = extern struct { sec: i64, nsec: i64 };
const clock_monotonic: c_int = 1;
extern "c" fn clock_gettime(clock_id: c_int, ts: *Timespec) c_int;

fn nowMs() f64 {
    var ts: Timespec = undefined;
    if (clock_gettime(clock_monotonic, &ts) != 0) @panic("clock_gettime(CLOCK_MONOTONIC) 失败");
    return @as(f64, @floatFromInt(ts.sec)) * 1000.0 + @as(f64, @floatFromInt(ts.nsec)) / 1_000_000.0;
}

fn nowMsU64() u64 {
    return @intFromFloat(nowMs());
}

fn sleepMs(ms: u64) void {
    const req = Timespec{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * 1_000_000) };
    _ = nanosleep(&req, null);
}

// ---- 常量（与 include/snip_core.h 一致）------------------------------------

const control_format: i32 = 1;
const control_start: i32 = 7;
const control_cancel: i32 = 8;

const fx_ignore: i32 = 0;
const fx_redraw: i32 = 1;
const fx_layout: i32 = 2;
const fx_cursor: i32 = 3;
const fx_mute: i32 = 4;
const fx_countdown: i32 = 5;
const fx_start: i32 = 6;
const fx_start_counted: i32 = 7;
const fx_pause_stream: i32 = 8;
const fx_resume_stream: i32 = 9;
const fx_discard: i32 = 10;
const fx_save: i32 = 11;

const tick_idle: i32 = 0;
const tick_redraw: i32 = 1;
const tick_measure: i32 = 2;
const tick_begin: i32 = 3;

const phase_idle: u8 = 0;
const phase_countdown: u8 = 1;
const phase_preparing: u8 = 2;
const phase_recording: u8 = 3;
const phase_paused: u8 = 4;
const phase_finalizing: u8 = 5;
const phase_recovering: u8 = 6;

const format_gif: i32 = 1;

// ---- 会话状态 --------------------------------------------------------------

const Ui = struct {
    active: bool = false,
    gen: u32 = 0,
    bar: RecordBar = undefined,
    scale: f32 = 1.0,
    display_id: u64 = 0,
    display_width: i32 = 0,
    display_height: i32 = 0,
    region: types.Rect = .{},
    bar_w: i32 = 0,
    bar_h: i32 = 0,
    window_id: u32 = 0,
    window_rect: types.Rect = .{},
    dragging: bool = false,
    drag_origin_x: i32 = 0,
    drag_origin_y: i32 = 0,
    drag_window_x: i32 = 0,
    drag_window_y: i32 = 0,
    ticker: ?std.Thread = null,
    discard_requested: bool = false,
    warned_refresh: bool = false,
    pixels: ?[]u32 = null,
};

var ui: Ui = .{};
var ui_generation: std.atomic.Value(u32) = .init(0);

const TickEvent = struct { gen: u32 };

fn postTick(gen: u32) void {
    const allocator = std.heap.c_allocator;
    const event = allocator.create(TickEvent) catch return;
    event.* = .{ .gen = gen };
    if (!ui_thread.post(handleTick, event)) allocator.destroy(event);
}

fn tickerThread(gen: u32) void {
    while (ui_generation.load(.acquire) == gen) {
        sleepMs(100);
        if (ui_generation.load(.acquire) != gen) break;
        postTick(gen);
    }
}

fn handleTick(data: ?*anyopaque) callconv(.c) void {
    const event: *TickEvent = @ptrCast(@alignCast(data orelse return));
    const allocator = std.heap.c_allocator;
    defer allocator.destroy(event);
    if (!ui.active or event.gen != ui.gen) return;
    onTick();
}

// ---- 宿主 op ---------------------------------------------------------------

fn hostCreateWindow() bool {
    var json_buf: [256]u8 = undefined;
    const json = std.fmt.bufPrint(&json_buf, "{{\"role\":\"record\",\"displayId\":{d},\"rect\":[{d},{d},{d},{d}],\"immersive\":false,\"topmost\":true}}", .{
        ui.display_id, ui.window_rect.left, ui.window_rect.top, ui.window_rect.right, ui.window_rect.bottom,
    }) catch {
        std.log.err("createWindow 请求过长", .{});
        return false;
    };
    if (!state.callHost("createWindow", json, onWindowCreated, null)) {
        std.log.err("调用宿主 op createWindow 失败", .{});
        return false;
    }
    return true;
}

fn windowIdFromJson(json: []const u8) ?u32 {
    const parsed = std.json.parseFromSlice(std.json.Value, std.heap.c_allocator, json, .{}) catch return null;
    defer parsed.deinit();
    switch (parsed.value) {
        .object => |object| {
            const value = object.get("windowId") orelse return null;
            return switch (value) {
                .integer => |n| if (n > 0 and n <= std.math.maxInt(u32)) @intCast(n) else null,
                else => null,
            };
        },
        else => return null,
    }
}

fn onWindowCreated(ok: bool, json: []const u8, ctx: ?*anyopaque) void {
    _ = ctx;
    if (!ui.active) return;
    if (!ok) {
        std.log.err("createWindow 失败：{s}", .{json});
        notifyError("无法创建录屏控制条窗口");
        cleanupUi();
        return;
    }
    const window_id = windowIdFromJson(json) orelse {
        std.log.err("createWindow 返回的 windowId 无法解析：{s}", .{json});
        notifyError("录屏控制条窗口编号无效");
        cleanupUi();
        return;
    };
    ui.window_id = window_id;
    std.log.info("录屏控制条窗口已创建 windowId={d} rect=[{d},{d},{d},{d}]", .{ window_id, ui.window_rect.left, ui.window_rect.top, ui.window_rect.right, ui.window_rect.bottom });
    refresh();
}

fn hostDestroyWindow() void {
    if (ui.window_id == 0) return;
    var json_buf: [64]u8 = undefined;
    const json = std.fmt.bufPrint(&json_buf, "{{\"windowId\":{d}}}", .{ui.window_id}) catch return;
    if (!state.callHost("destroyWindow", json, null, null)) std.log.warn("调用宿主 op destroyWindow 失败 windowId={d}", .{ui.window_id});
    ui.window_id = 0;
}

fn hostSetWindowRect(rect: types.Rect) void {
    if (ui.window_id == 0) return;
    var json_buf: [128]u8 = undefined;
    const json = std.fmt.bufPrint(&json_buf, "{{\"windowId\":{d},\"rect\":[{d},{d},{d},{d}]}}", .{ ui.window_id, rect.left, rect.top, rect.right, rect.bottom }) catch return;
    if (!state.callHost("setWindowRect", json, null, null)) std.log.warn("调用宿主 op setWindowRect 失败 windowId={d}", .{ui.window_id});
}

fn jsonEscape(text: []const u8, out: []u8) ?[]const u8 {
    var len: usize = 0;
    for (text) |ch| {
        switch (ch) {
            '"', '\\' => {
                if (len + 2 >= out.len) return null;
                out[len] = '\\';
                out[len + 1] = ch;
                len += 2;
            },
            '\n' => {
                if (len + 2 >= out.len) return null;
                out[len] = '\\';
                out[len + 1] = 'n';
                len += 2;
            },
            '\r' => {
                if (len + 2 >= out.len) return null;
                out[len] = '\\';
                out[len + 1] = 'r';
                len += 2;
            },
            '\t' => {
                if (len + 2 >= out.len) return null;
                out[len] = '\\';
                out[len + 1] = 't';
                len += 2;
            },
            else => {
                if (len + 1 >= out.len) return null;
                out[len] = ch;
                len += 1;
            },
        }
    }
    return out[0..len];
}

fn hostNotify(text: []const u8, level: []const u8) void {
    var escaped_buf: [512]u8 = undefined;
    const escaped = jsonEscape(text, &escaped_buf) orelse {
        std.log.err("notify 文本过长", .{});
        return;
    };
    var json_buf: [768]u8 = undefined;
    const json = std.fmt.bufPrint(&json_buf, "{{\"text\":\"{s}\",\"level\":\"{s}\"}}", .{ escaped, level }) catch {
        std.log.err("notify 请求过长", .{});
        return;
    };
    if (!state.callHost("notify", json, null, null)) std.log.warn("调用宿主 op notify 失败", .{});
}

fn notifyError(text: []const u8) void {
    hostNotify(text, "error");
}

// ---- 布局与重绘 ------------------------------------------------------------

fn computeBarSize() bool {
    const size = snip_core_record_size(&ui.bar, ui.scale);
    if (size.width <= 0 or size.height <= 0) {
        std.log.err("核心给出的控制条尺寸非法 {d}x{d}", .{ size.width, size.height });
        return false;
    }
    ui.bar_w = size.width;
    ui.bar_h = size.height;
    return true;
}

fn clampToDisplay(x: i32, y: i32, w: i32, h: i32) types.Rect {
    const max_x = @max(0, ui.display_width - w);
    const max_y = @max(0, ui.display_height - h);
    const left = std.math.clamp(x, 0, max_x);
    const top = std.math.clamp(y, 0, max_y);
    return .{ .left = left, .top = top, .right = left + w, .bottom = top + h };
}

// 控制条优先放在选区下方，放不下改放上方，再夹到屏幕内。
fn placeBar() types.Rect {
    const gap: i32 = 8;
    var x = ui.region.right - ui.bar_w;
    var y = ui.region.bottom + gap;
    if (y + ui.bar_h > ui.display_height) y = ui.region.top - ui.bar_h - gap;
    if (y < 0) y = ui.region.bottom + gap;
    if (x < 0) x = 0;
    return clampToDisplay(x, y, ui.bar_w, ui.bar_h);
}

fn refresh() void {
    if (!ui.active) return;
    if (state.record_refresh) |callback| {
        callback();
        return;
    }
    if (!ui.warned_refresh) {
        ui.warned_refresh = true;
        std.log.warn("compositor 还没有登记 record_refresh，录屏控制条无法送显", .{});
    }
}

// ---- state.record_handlers 的实现（由 compositor / input 调用）--------------

fn paintHandler(width: i32, height: i32, pixels: [*]u32) callconv(.c) bool {
    if (!ui.active) return false;
    if (!computeBarSize()) return false;
    if (width < ui.bar_w or height < ui.bar_h) {
        std.log.warn("控制条送显缓冲 {d}x{d} 小于布局 {d}x{d}", .{ width, height, ui.bar_w, ui.bar_h });
        return false;
    }
    _ = snip_core_record_bar(&ui.bar, ui.scale, -1, -1, pixels);
    return true;
}

fn pointerHandler(phase: types.PointerKind, x: i32, y: i32) callconv(.c) bool {
    if (!ui.active) return false;
    const hit = snip_core_record_bar(&ui.bar, ui.scale, x, y, null);
    // 背景拖动：用窗口内坐标加上窗口位置还原指针的屏幕位置。
    switch (phase) {
        .down => {
            if (hit == 0) {
                ui.dragging = true;
                ui.drag_origin_x = ui.window_rect.left + x;
                ui.drag_origin_y = ui.window_rect.top + y;
                ui.drag_window_x = ui.window_rect.left;
                ui.drag_window_y = ui.window_rect.top;
            }
        },
        .move => {
            if (ui.dragging) {
                const screen_x = ui.window_rect.left + x;
                const screen_y = ui.window_rect.top + y;
                const dx = screen_x - ui.drag_origin_x;
                const dy = screen_y - ui.drag_origin_y;
                const rect = clampToDisplay(ui.drag_window_x + dx, ui.drag_window_y + dy, ui.bar_w, ui.bar_h);
                if (!rect.equals(ui.window_rect)) {
                    ui.window_rect = rect;
                    hostSetWindowRect(rect);
                }
                return true;
            }
        },
        .up => {
            if (ui.dragging) {
                ui.dragging = false;
                _ = snip_core_record_pointer(&ui.bar, .up, 0);
                refresh();
                return true;
            }
        },
        else => return true,
    }
    const result = snip_core_record_pointer(&ui.bar, phase, hit);
    if (result.redraw) refresh();
    if (phase == .up and result.action != 0) performAction(result.action);
    return true;
}

fn keyHandler(key: types.KeyCode, is_down: bool, modifiers: u32) callconv(.c) bool {
    if (!ui.active) return false;
    if (key != .enter and key != .escape) return false;
    if (!is_down) return true;
    if (modifiers != 0) return false;
    if (ui.bar.live) return false;
    if (ui.bar.phase == phase_finalizing) return false;
    performAction(if (key == .enter) control_start else control_cancel);
    return true;
}

// ---- 状态机 -----------------------------------------------------------------

fn performAction(control: i32) void {
    const effect = snip_core_record_action(&ui.bar, control, nowMsU64());
    switch (effect) {
        fx_ignore => return,
        fx_layout => {
            if (!computeBarSize()) {
                notifyError("录屏控制条布局失败");
                cleanupUi();
                return;
            }
            // 格式切换可能改变控制条尺寸：保持左上角，只调整大小并夹到屏幕内。
            const rect = clampToDisplay(ui.window_rect.left, ui.window_rect.top, ui.bar_w, ui.bar_h);
            if (!rect.equals(ui.window_rect)) {
                ui.window_rect = rect;
                hostSetWindowRect(rect);
            }
        },
        fx_cursor, fx_mute, fx_redraw, fx_countdown => {},
        fx_start, fx_start_counted => {
            startRecording();
            return;
        },
        fx_pause_stream, fx_resume_stream => {
            const paused = effect == fx_pause_stream;
            const ok = record.setPaused(paused);
            if (!ok) std.log.err("录屏{s}失败", .{ if (paused) "暂停" else "继续" });
            if (snip_core_record_ack(&ui.bar, ok, nowMsU64())) refresh();
            return;
        },
        fx_discard => {
            finishRecording(true);
            return;
        },
        fx_save => {
            finishRecording(false);
            return;
        },
        else => std.log.warn("未知的录屏效果 {d}", .{effect}),
    }
    refresh();
}

fn startRecording() void {
    snip_core_record_remember(&ui.bar);
    const as_gif = ui.bar.format == format_gif;
    const bitrate = snip_core_record_bitrate(&ui.bar);
    if (!record.startCapture(as_gif, ui.bar.fps, bitrate)) {
        std.log.err("录屏启动失败", .{});
        notifyError("录屏启动失败");
        cleanupUi();
        return;
    }
    refresh();
}

fn finishRecording(discard: bool) void {
    if (!ui.bar.live) {
        // 控制条还在准备阶段：直接关会话，核心的取消效果已经确认过状态。
        cleanupUi();
        return;
    }
    ui.discard_requested = discard;
    _ = snip_core_record_finish(&ui.bar);
    record.finish(discard);
    refresh();
}

fn onTick() void {
    const now = nowMsU64();
    const tick = snip_core_record_tick(&ui.bar, now);
    switch (tick) {
        tick_begin => performAction(control_start),
        tick_measure => {
            ui.bar.file_bytes = record.fileBytes();
            refresh();
        },
        tick_redraw => refresh(),
        tick_idle => {},
        else => {},
    }
}

// ---- 保存与收尾 --------------------------------------------------------------

const SaveCopy = struct {
    path: [state.max_path]u8,
    len: usize,
};

fn baseName(path: []const u8) []const u8 {
    var start: usize = 0;
    for (path, 0..) |ch, i| {
        if (ch == '/') start = i + 1;
    }
    return path[start..];
}

fn onSavePathResult(ok: bool, json: []const u8, ctx: ?*anyopaque) void {
    const allocator = std.heap.c_allocator;
    const copy: *SaveCopy = @ptrCast(@alignCast(ctx orelse return));
    defer allocator.destroy(copy);
    if (!ok) {
        std.log.info("用户取消另存或选择器失败：{s}（文件仍保存在沙箱）", .{json});
        return;
    }
    const fd = openFdFromJson(json) orelse {
        std.log.err("savePath 返回的 fd 无法解析：{s}", .{json});
        return;
    };
    const src_path = copy.path[0..copy.len :0];
    const src_fd = c_open(src_path.ptr, o_rdonly, 0);
    if (src_fd < 0) {
        std.log.err("打开待另存文件失败 {s}", .{copy.path[0..copy.len]});
        _ = close(fd);
        return;
    }
    defer _ = close(src_fd);
    var buffer: [64 * 1024]u8 = undefined;
    var total: u64 = 0;
    while (true) {
        const n = read(src_fd, &buffer, buffer.len);
        if (n < 0) {
            std.log.err("读取待另存文件失败", .{});
            _ = close(fd);
            return;
        }
        if (n == 0) break;
        const chunk = buffer[0..@intCast(n)];
        const written = write(fd, chunk.ptr, chunk.len);
        if (written != @as(isize, @intCast(chunk.len))) {
            std.log.err("写入另存文件失败 written={d}/{d}", .{ written, chunk.len });
            _ = close(fd);
            return;
        }
        total += chunk.len;
    }
    if (close(fd) != 0) std.log.warn("关闭另存文件失败", .{});
    std.log.info("录屏已另存 {d} 字节", .{total});
}

fn openFdFromJson(json: []const u8) ?c_int {
    const parsed = std.json.parseFromSlice(std.json.Value, std.heap.c_allocator, json, .{}) catch return null;
    defer parsed.deinit();
    switch (parsed.value) {
        .object => |object| {
            const value = object.get("fd") orelse return null;
            return switch (value) {
                .integer => |n| if (n >= 0 and n <= std.math.maxInt(c_int)) @intCast(n) else null,
                else => null,
            };
        },
        else => return null,
    }
}

fn requestSaveCopy(path: []const u8) void {
    const allocator = std.heap.c_allocator;
    if (path.len >= state.max_path) {
        std.log.err("另存路径过长", .{});
        return;
    }
    const copy = allocator.create(SaveCopy) catch {
        std.log.err("另存上下文分配失败", .{});
        return;
    };
    @memcpy(copy.path[0..path.len], path);
    copy.len = path.len;
    copy.path[path.len] = 0;
    var json_buf: [state.max_path + 64]u8 = undefined;
    const name = baseName(path);
    var escaped_buf: [256]u8 = undefined;
    const escaped = jsonEscape(name, &escaped_buf) orelse name;
    const json = std.fmt.bufPrint(&json_buf, "{{\"suggestedName\":\"{s}\"}}", .{escaped}) catch {
        allocator.destroy(copy);
        std.log.err("savePath 请求过长", .{});
        return;
    };
    if (!state.callHost("savePath", json, onSavePathResult, copy)) {
        allocator.destroy(copy);
        std.log.warn("调用宿主 op savePath 失败，文件保留在沙箱", .{});
    }
}

fn recordStarted(_: ?*anyopaque) callconv(.c) void {
    if (!ui.active) return;
    if (snip_core_record_started(&ui.bar, nowMsU64())) refresh();
}

fn recordFinished(_: ?*anyopaque, ok: bool, path: [*:0]const u8) callconv(.c) void {
    if (!ui.active) return;
    const saved = ok and !ui.discard_requested;
    if (saved) {
        var notice_buf: [256]u8 = undefined;
        const lost: i32 = if (ui.bar.audio_lost) ui.bar.missing_audio else 0;
        const notice = snip_core_record_notice(&notice_buf, false, ui.bar.audio, ui.bar.missing_audio, lost);
        const text = std.mem.span(notice);
        var line_buf: [state.max_path + 300]u8 = undefined;
        const line = std.fmt.bufPrint(&line_buf, "{s}   {s}", .{ text, path }) catch text;
        hostNotify(line, "info");
        std.log.info("录屏已保存：{s}", .{path});
        requestSaveCopy(std.mem.span(path));
    } else if (!ui.discard_requested) {
        hostNotify("录制失败", "error");
        std.log.err("录屏保存失败", .{});
    }
    cleanupUi();
}

fn recordFailed(_: ?*anyopaque, message: [*:0]const u8) callconv(.c) void {
    if (!ui.active) return;
    std.log.err("录屏失败：{s}", .{std.mem.span(message)});
    notifyError("录屏失败");
    cleanupUi();
}

fn cleanupUi() void {
    if (!ui.active) return;
    ui.active = false;
    state.record_handlers = null;
    const gen = ui_generation.load(.acquire);
    ui_generation.store(gen +% 1, .release);
    if (ui.ticker) |thread| {
        thread.join();
        ui.ticker = null;
    }
    hostDestroyWindow();
    record.cancel();
    if (ui.pixels) |pixels| {
        std.heap.c_allocator.free(pixels);
        ui.pixels = null;
    }
    ui.discard_requested = false;
    ui.warned_refresh = false;
    std.log.info("录屏控制条会话结束", .{});
}

// ---- 钩子与验证入口 ----------------------------------------------------------

// snip_platform_t.record_start：显示控制条并建立录屏会话。
pub fn hookStart(_: ?*anyopaque, display_index: i32, region: types.Rect, as_gif: bool) callconv(.c) void {
    if (!open(display_index, region, as_gif)) {
        std.log.err("record_start 未建立录屏会话", .{});
    }
}

// snip_platform_t.record_state：没有会话返回 0，否则返回核心状态（可为负）。
pub fn hookState() callconv(.c) c_int {
    if (ui.active) return snip_core_record_status(&ui.bar);
    if (record.active()) return -1;
    return 0;
}

pub fn open(display_index: i32, region: types.Rect, as_gif: bool) bool {
    if (ui.active) {
        std.log.err("已有录屏控制条会话", .{});
        return false;
    }
    if (region.width() < 16 or region.height() < 16) {
        std.log.err("录屏区域太小 {d}x{d}", .{ region.width(), region.height() });
        return false;
    }
    const info = state.displayInfo(display_index) orelse {
        std.log.err("record_start: display_index {d} 未登记，无法确定 OH 物理屏 id", .{display_index});
        return false;
    };
    if (info.width <= 0 or info.height <= 0) {
        std.log.err("record_start: 显示 {d} 的屏幕尺寸未登记", .{display_index});
        return false;
    }
    ui = .{
        .active = true,
        .bar = undefined,
        .scale = if (info.scale > 0) info.scale else 1.0,
        .display_id = info.id,
        .display_width = info.width,
        .display_height = info.height,
        .region = region,
    };
    snip_core_record_init(&ui.bar, as_gif);
    // 控制条在录制时显示采集尺寸，宿主负责填宽高（与其它平台一致）。
    ui.bar.width = region.width();
    ui.bar.height = region.height();
    // 当前只录视频轨：把音频位清掉并让控制条显示音频缺失。
    if (snip_core_record_audio(&ui.bar, 0, 0)) std.log.warn("录屏不含音频：MP4 只写视频轨", .{});
    if (!computeBarSize()) {
        ui.active = false;
        return false;
    }
    ui.window_rect = placeBar();
    const listener = record.Listener{ .ctx = null, .onStarted = recordStarted, .onFinished = recordFinished, .onFailed = recordFailed };
    if (!record.beginSession(info.id, region, listener)) {
        ui.active = false;
        std.log.err("record.beginSession 失败", .{});
        return false;
    }
    const next_gen = ui_generation.load(.acquire) +% 1;
    ui_generation.store(next_gen, .release);
    ui.gen = next_gen;
    const thread = std.Thread.spawn(.{}, tickerThread, .{next_gen}) catch {
        std.log.err("录屏控制条定时线程创建失败", .{});
        ui.active = false;
        record.cancel();
        return false;
    };
    ui.ticker = thread;
    state.record_handlers = .{ .paint = paintHandler, .pointer = pointerHandler, .key = keyHandler };
    if (!hostCreateWindow()) {
        cleanupUi();
        return false;
    }
    std.log.info("录屏控制条会话已建立 displayId={d} region=[{d},{d},{d},{d}] rect=[{d},{d},{d},{d}] {s}", .{
        info.id, region.left, region.top, region.right, region.bottom,
        ui.window_rect.left, ui.window_rect.top, ui.window_rect.right, ui.window_rect.bottom,
        if (as_gif) "gif" else "mp4",
    });
    return true;
}

// 关闭进程时释放控制条窗口与会话（platform.stop 调用）。
pub fn shutdown() void {
    if (ui.active) {
        cleanupUi();
        return;
    }
    state.record_handlers = null;
}
