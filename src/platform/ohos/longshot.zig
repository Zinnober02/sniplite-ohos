//
// longshot.zig
//
// 长截图平台钩子：用 OH_AVScreenCapture 连续抓帧交给核心 stitcher（snip_core_stitch_*），
// 并向目标窗口注入滚轮（OH_Input_InjectMouseEvent 轴事件）。没有 CONTROL_DEVICE 时先走
// OH_Input_RequestInjection 的弹窗授权；授权被拒就取消长截图并写 hilog。
// 长截图工具栏、预览与导出属于 capture overlay UI 与核心，不在本文件里。
//

const std = @import("std");
const types = @import("sniplite_types");
const state = @import("state.zig");
const ui_thread = @import("ui_thread.zig");

// ---- 核心导出的 C ABI ------------------------------------------------------

extern "c" fn snip_core_stitch_begin(width: i32, height: i32, first_frame_bgra: ?[*]const u32, stride_pixels: i32) bool;
extern "c" fn snip_core_stitch_feed(frame_bgra: ?[*]const u32, stride_pixels: i32) i32;
extern "c" fn snip_core_stitch_cancel() void;
extern "c" fn snip_core_stitch_source(width: i32, height: i32, view: *types.Rect, size: *types.Size) ?[*]const u32;

// ---- SDK 声明 --------------------------------------------------------------

const OH_AVScreenCapture = opaque {};
const OH_AVBuffer = opaque {};
const OH_NativeBuffer = opaque {};

const OH_AudioCaptureInfo = extern struct {
    audioSampleRate: i32,
    audioChannels: i32,
    audioSource: i32,
};

const OH_AudioEncInfo = extern struct {
    audioBitrate: i32,
    audioCodecformat: i32,
};

const OH_AudioInfo = extern struct {
    micCapInfo: OH_AudioCaptureInfo,
    innerCapInfo: OH_AudioCaptureInfo,
    audioEncInfo: OH_AudioEncInfo,
};

const OH_VideoCaptureInfo = extern struct {
    displayId: u64,
    missionIDs: ?[*]i32,
    missionIDsLen: i32,
    videoFrameWidth: i32,
    videoFrameHeight: i32,
    videoSource: i32,
};

const OH_VideoEncInfo = extern struct {
    videoCodec: i32,
    videoBitrate: i32,
    videoFrameRate: i32,
};

const OH_VideoInfo = extern struct {
    videoCapInfo: OH_VideoCaptureInfo,
    videoEncInfo: OH_VideoEncInfo,
};

const OH_RecorderInfo = extern struct {
    url: ?[*]u8,
    urlLen: u32,
    fileFormat: i32,
};

const OH_AVScreenCaptureConfig = extern struct {
    captureMode: i32,
    dataType: i32,
    audioInfo: OH_AudioInfo,
    videoInfo: OH_VideoInfo,
    recorderInfo: OH_RecorderInfo,
};

const OH_Rect = extern struct {
    x: i32,
    y: i32,
    width: i32,
    height: i32,
};

const OH_NativeBuffer_Config = extern struct {
    width: i32,
    height: i32,
    format: i32,
    usage: i32,
    stride: i32,
};

const CaptureStateCb = *const fn (capture: ?*OH_AVScreenCapture, state_code: i32, user_data: ?*anyopaque) callconv(.c) void;
const CaptureErrorCb = *const fn (capture: ?*OH_AVScreenCapture, error_code: i32, user_data: ?*anyopaque) callconv(.c) void;
const CaptureDataCb = *const fn (capture: ?*OH_AVScreenCapture, buffer: ?*OH_AVBuffer, buffer_type: i32, timestamp: i64, user_data: ?*anyopaque) callconv(.c) void;

extern "c" fn OH_AVScreenCapture_Create() ?*OH_AVScreenCapture;
extern "c" fn OH_AVScreenCapture_Init(capture: ?*OH_AVScreenCapture, config: OH_AVScreenCaptureConfig) i32;
extern "c" fn OH_AVScreenCapture_SetStateCallback(capture: ?*OH_AVScreenCapture, callback: CaptureStateCb, user_data: ?*anyopaque) i32;
extern "c" fn OH_AVScreenCapture_SetErrorCallback(capture: ?*OH_AVScreenCapture, callback: CaptureErrorCb, user_data: ?*anyopaque) i32;
extern "c" fn OH_AVScreenCapture_SetDataCallback(capture: ?*OH_AVScreenCapture, callback: CaptureDataCb, user_data: ?*anyopaque) i32;
extern "c" fn OH_AVScreenCapture_SetCaptureArea(capture: ?*OH_AVScreenCapture, display_id: u64, area: *OH_Rect) i32;
extern "c" fn OH_AVScreenCapture_StartScreenCapture(capture: ?*OH_AVScreenCapture) i32;
extern "c" fn OH_AVScreenCapture_StopScreenCapture(capture: ?*OH_AVScreenCapture) i32;
extern "c" fn OH_AVScreenCapture_Release(capture: ?*OH_AVScreenCapture) i32;

extern "c" fn OH_AVBuffer_GetAddr(buffer: ?*OH_AVBuffer) ?[*]u8;
extern "c" fn OH_AVBuffer_GetNativeBuffer(buffer: ?*OH_AVBuffer) ?*OH_NativeBuffer;
extern "c" fn OH_NativeBuffer_GetConfig(buffer: ?*OH_NativeBuffer, config: *OH_NativeBuffer_Config) void;
extern "c" fn OH_NativeBuffer_Unreference(buffer: ?*OH_NativeBuffer) i32;

// 输入注入。
const InputMouseEvent = opaque {};
const InputInjectAuthorizeCb = *const fn (status: i32) callconv(.c) void;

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

// ---- 常量（与 SDK 头一致）-------------------------------------------------

const capture_mode_specified_screen: i32 = 1;
const data_type_original_stream: i32 = 0;
const video_source_surface_rgba: i32 = 2;
const video_codec_h264: i32 = 2;
const buffer_type_video: i32 = 0;
const pixel_fmt_rgba_8888: i32 = 12;
const pixel_fmt_bgra_8888: i32 = 20;
const mouse_action_axis_begin: i32 = 4;
const mouse_action_axis_update: i32 = 5;
const mouse_action_axis_end: i32 = 6;
const mouse_axis_scroll_vertical: i32 = 0;
// Input_InjectionStatus
const injection_unauthorized: i32 = 0;
const injection_authorizing: i32 = 1;
const injection_authorized: i32 = 2;
// Input_Result
const input_permission_denied: i32 = 201;
const input_injection_authorizing: i32 = 3900005;
const input_injection_frequent: i32 = 3900006;
const input_injection_authorized: i32 = 3900007;
const input_injection_authorized_others: i32 = 3900008;
// 一个滚轮刻度 15 度；向后滚动（页面向下）取正值。
const wheel_notch_degrees: f32 = 15.0;

// 自动滚动周期：与其它平台一致，0.65 秒一次；连续两次没有新增行就停止自动滚动。
const scroll_interval_ms: f64 = 650.0;
const scroll_misses_limit: i32 = 2;
// 验证入口的录制时长。
const probe_duration_ms: f64 = 8000.0;
const probe_scan_width: i32 = 64;
const probe_scan_height: i32 = 64;

const Timespec = extern struct {
    sec: i64,
    nsec: i64,
};
const clock_monotonic: c_int = 1;
extern "c" fn clock_gettime(clock_id: c_int, ts: *Timespec) c_int;
extern "c" fn nanosleep(req: *const Timespec, rem: ?*Timespec) c_int;

fn nowMs() f64 {
    var ts: Timespec = undefined;
    if (clock_gettime(clock_monotonic, &ts) != 0) @panic("clock_gettime(CLOCK_MONOTONIC) 失败");
    return @as(f64, @floatFromInt(ts.sec)) * 1000.0 + @as(f64, @floatFromInt(ts.nsec)) / 1_000_000.0;
}

fn sleepMs(ms: u64) void {
    const req = Timespec{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * 1_000_000) };
    _ = nanosleep(&req, null);
}

// ---- 会话状态 --------------------------------------------------------------

const Session = struct {
    active: bool = false,
    probe: bool = false,
    capture: ?*OH_AVScreenCapture = null,
    display_id: u64 = 0,
    region: types.Rect = .{},
    width: i32 = 0,
    height: i32 = 0,
    stitch_started: bool = false,
    frames: u64 = 0,
    rows: i32 = 0,
    last_rows: i32 = 0,
    misses: i32 = 0,
    next_scroll_ms: f64 = 0,
    inject_authorized: bool = false,
    inject_requested: bool = false,
    inject_failures: u32 = 0,
    injected: bool = false,
    scroll_stopped: bool = false,
    deadline_ms: f64 = 0,
    ticker: ?std.Thread = null,
};

// 进程内只有一个长截图会话；内存永不释放，旧回调靠 generation 判定失效。
var session: Session = .{};
var generation: std.atomic.Value(u32) = .init(0);

const EventKind = enum { state_change, capture_error, tick, injection_status };

const Event = struct {
    gen: u32,
    kind: EventKind,
    code: i32,
};

const Frame = struct {
    gen: u32,
    width: i32,
    height: i32,
    pixels: []u32,
};

fn postEvent(kind: EventKind, code: i32) void {
    const gen = generation.load(.acquire);
    const allocator = std.heap.c_allocator;
    const event = allocator.create(Event) catch {
        std.log.err("长截图事件分配失败", .{});
        return;
    };
    event.* = .{ .gen = gen, .kind = kind, .code = code };
    if (!ui_thread.post(handleEvent, event)) {
        allocator.destroy(event);
        std.log.err("长截图事件投递到 UI 线程失败", .{});
    }
}

// ---- 采集回调（OH_AVScreenCapture 的线程）---------------------------------

fn captureStateCallback(capture: ?*OH_AVScreenCapture, code: i32, user_data: ?*anyopaque) callconv(.c) void {
    _ = capture;
    const gen: u32 = @intCast(@intFromPtr(user_data));
    std.log.info("长截图采集状态变化 code={d} gen={d}", .{ code, gen });
    postEvent(.state_change, code);
}

fn captureErrorCallback(capture: ?*OH_AVScreenCapture, error_code: i32, user_data: ?*anyopaque) callconv(.c) void {
    _ = capture;
    _ = user_data;
    std.log.err("长截图采集错误 code={d}", .{error_code});
    postEvent(.capture_error, error_code);
}

// 把采集回调交来的 RGBA 缓冲拷成核心用的 BGRA（0xAARRGGBB，alpha 固定 0xFF）。
fn copyFrame(gen: u32, addr: [*]const u8, width: i32, height: i32, stride_bytes: i32, format: i32) void {
    if (width < 16 or height < 16 or stride_bytes < width * 4) {
        std.log.err("长截图帧参数非法 {d}x{d} stride={d}", .{ width, height, stride_bytes });
        return;
    }
    const allocator = std.heap.c_allocator;
    const pixels = allocator.alloc(u32, @as(usize, @intCast(width)) * @as(usize, @intCast(height))) catch {
        std.log.err("长截图帧内存分配失败", .{});
        return;
    };
    const w: usize = @intCast(width);
    const h: usize = @intCast(height);
    const stride: usize = @intCast(stride_bytes);
    const rgba = format == pixel_fmt_rgba_8888;
    const bgra = format == pixel_fmt_bgra_8888;
    if (!rgba and !bgra) {
        std.log.err("长截图帧像素格式不支持 format={d}", .{format});
        allocator.free(pixels);
        return;
    }
    var y: usize = 0;
    while (y < h) : (y += 1) {
        const row = addr + y * stride;
        const dst = pixels[y * w ..][0..w];
        if (rgba) {
            var x: usize = 0;
            while (x < w) : (x += 1) {
                dst[x] = 0xFF000000 | (@as(u32, row[x * 4]) << 16) | (@as(u32, row[x * 4 + 1]) << 8) | @as(u32, row[x * 4 + 2]);
            }
        } else {
            var x: usize = 0;
            while (x < w) : (x += 1) {
                dst[x] = 0xFF000000 | (@as(u32, row[x * 4 + 2]) << 16) | (@as(u32, row[x * 4 + 1]) << 8) | @as(u32, row[x * 4]);
            }
        }
    }
    const frame = allocator.create(Frame) catch {
        allocator.free(pixels);
        std.log.err("长截图帧结构分配失败", .{});
        return;
    };
    frame.* = .{ .gen = gen, .width = width, .height = height, .pixels = pixels };
    if (!ui_thread.post(handleFrame, frame)) {
        allocator.free(pixels);
        allocator.destroy(frame);
        std.log.err("长截图帧投递到 UI 线程失败", .{});
    }
}

fn captureDataCallback(capture: ?*OH_AVScreenCapture, buffer: ?*OH_AVBuffer, buffer_type: i32, timestamp: i64, user_data: ?*anyopaque) callconv(.c) void {
    _ = capture;
    _ = timestamp;
    if (buffer_type != buffer_type_video) return;
    const gen: u32 = @intCast(@intFromPtr(user_data));
    const buf = buffer orelse return;
    const native = OH_AVBuffer_GetNativeBuffer(buf) orelse {
        std.log.err("长截图帧缺少 OH_NativeBuffer", .{});
        return;
    };
    defer _ = OH_NativeBuffer_Unreference(native);
    var config: OH_NativeBuffer_Config = undefined;
    OH_NativeBuffer_GetConfig(native, &config);
    const addr = OH_AVBuffer_GetAddr(buf) orelse {
        std.log.err("长截图帧地址为空", .{});
        return;
    };
    copyFrame(gen, addr, config.width, config.height, config.stride, config.format);
}

// ---- 核心调用（都在 UI 线程）----------------------------------------------

// 核心是否还有活动 stitcher：snip_core_stitch_source 在没有 stitcher 或没有内容时返回 null。
fn stitcherAlive() bool {
    var view: types.Rect = .{};
    var size: types.Size = .{};
    return snip_core_stitch_source(probe_scan_width, probe_scan_height, &view, &size) != null;
}

fn feedFrame(frame: *Frame) void {
    if (!session.stitch_started) {
        if (!snip_core_stitch_begin(frame.width, frame.height, frame.pixels.ptr, frame.width)) {
            std.log.err("核心 snip_core_stitch_begin 失败 {d}x{d}", .{ frame.width, frame.height });
            abortSession(false);
            return;
        }
        session.stitch_started = true;
        session.width = frame.width;
        session.height = frame.height;
        session.frames += 1;
        session.rows = frame.height;
        session.last_rows = session.rows;
        session.misses = 0;
        session.next_scroll_ms = nowMs() + scroll_interval_ms;
        std.log.info("长截图第一帧 {d}x{d} region=[{d},{d},{d},{d}]", .{ frame.width, frame.height, session.region.left, session.region.top, session.region.right, session.region.bottom });
        return;
    }
    if (frame.width != session.width or frame.height != session.height) {
        std.log.warn("长截图帧尺寸变化 {d}x{d}，丢弃", .{ frame.width, frame.height });
        return;
    }
    const rows = snip_core_stitch_feed(frame.pixels.ptr, frame.width);
    session.frames += 1;
    if (rows <= 0) {
        std.log.info("核心已释放 stitcher，长截图采集收尾", .{});
        stopSession(false);
        return;
    }
    session.rows = rows;
}

// ---- 滚轮注入（UI 线程）---------------------------------------------------

// 注入一次滚轮：一条 begin/update/end 轴序列，每个刻度 15 度，向下滚动为正。
fn injectWheel(notches: u32) i32 {
    var event: ?*InputMouseEvent = OH_Input_CreateMouseEvent() orelse {
        std.log.err("OH_Input_CreateMouseEvent 返回空", .{});
        return -1;
    };
    defer OH_Input_DestroyMouseEvent(&event);
    const center_x = session.region.left + @divTrunc(session.region.width(), 2);
    const center_y = session.region.top + @divTrunc(session.region.height(), 2);
    OH_Input_SetMouseEventDisplayId(event, @intCast(session.display_id));
    OH_Input_SetMouseEventDisplayX(event, center_x);
    OH_Input_SetMouseEventDisplayY(event, center_y);
    OH_Input_SetMouseEventAxisType(event, mouse_axis_scroll_vertical);
    OH_Input_SetMouseEventAction(event, mouse_action_axis_begin);
    OH_Input_SetMouseEventAxisValue(event, wheel_notch_degrees);
    var ret = OH_Input_InjectMouseEvent(event);
    if (ret != 0) return ret;
    var i: u32 = 1;
    while (i < notches) : (i += 1) {
        OH_Input_SetMouseEventAction(event, mouse_action_axis_update);
        OH_Input_SetMouseEventAxisValue(event, wheel_notch_degrees);
        ret = OH_Input_InjectMouseEvent(event);
        if (ret != 0) {
            OH_Input_SetMouseEventAction(event, mouse_action_axis_end);
            _ = OH_Input_InjectMouseEvent(event);
            return ret;
        }
    }
    OH_Input_SetMouseEventAction(event, mouse_action_axis_end);
    return OH_Input_InjectMouseEvent(event);
}

fn injectionAuthorizedCallback(status: i32) callconv(.c) void {
    const text = switch (status) {
        injection_unauthorized => "未授权",
        injection_authorizing => "授权中",
        injection_authorized => "已授权",
        else => "未知状态",
    };
    std.log.info("注入授权回调 status={d}（{s}）", .{ status, text });
    postEvent(.injection_status, status);
}

// 没有授权也没有 CONTROL_DEVICE 时申请弹窗授权。返回 true 表示本 tick 已推进授权状态。
fn requestInjection() void {
    session.inject_requested = true;
    const ret = OH_Input_RequestInjection(injectionAuthorizedCallback);
    switch (ret) {
        0 => std.log.info("已弹出注入授权弹窗，等待用户确认", .{}),
        input_injection_authorized => {
            session.inject_authorized = true;
            session.inject_requested = false;
            std.log.info("系统报告已有注入授权", .{});
        },
        input_injection_authorizing => {
            session.inject_requested = false;
            std.log.info("注入授权正在处理中", .{});
        },
        input_injection_frequent => {
            session.inject_requested = false;
            std.log.warn("注入授权申请过于频繁，稍后重试", .{});
        },
        input_injection_authorized_others => {
            session.inject_requested = false;
            std.log.err("注入授权给了其它应用，无法注入滚轮", .{});
            abortSession(true);
        },
        else => {
            session.inject_requested = false;
            std.log.err("OH_Input_RequestInjection 失败 ret={d}", .{ret});
            abortSession(true);
        },
    }
}

fn tickAuthorization() void {
    if (session.inject_requested) return;
    var status: i32 = injection_unauthorized;
    const qret = OH_Input_QueryAuthorizedStatus(&status);
    if (qret == 0) {
        switch (status) {
            injection_authorized => {
                session.inject_authorized = true;
                std.log.info("注入授权状态为已授权", .{});
                return;
            },
            injection_authorizing => {
                std.log.info("注入授权状态为授权中，等待结果", .{});
                return;
            },
            else => {},
        }
    } else {
        std.log.warn("OH_Input_QueryAuthorizedStatus 失败 ret={d}", .{qret});
    }
    requestInjection();
}

fn scrollStep() void {
    const step_px = @min(240, @divTrunc(session.height, 3));
    const notches: u32 = @intCast(std.math.clamp(@divTrunc(step_px, 60), 1, 4));
    const ret = injectWheel(notches);
    if (ret == 0) {
        if (session.inject_failures != 0) std.log.info("滚轮注入恢复正常", .{});
        session.inject_failures = 0;
        if (!session.injected) {
            session.injected = true;
            const center_x = session.region.left + @divTrunc(session.region.width(), 2);
            const center_y = session.region.top + @divTrunc(session.region.height(), 2);
            std.log.info("滚轮注入成功：displayId={d} point=({d},{d}) notches={d}", .{ session.display_id, center_x, center_y, notches });
        }
        session.next_scroll_ms = nowMs() + scroll_interval_ms;
        return;
    }
    if (ret == input_permission_denied) {
        std.log.warn("滚轮注入没有权限，改为申请注入授权", .{});
        session.inject_authorized = false;
        session.inject_requested = false;
        session.next_scroll_ms = nowMs() + scroll_interval_ms;
        return;
    }
    session.inject_failures += 1;
    std.log.err("滚轮注入失败 ret={d}（第 {d} 次）", .{ ret, session.inject_failures });
    if (session.inject_failures >= 5) {
        abortSession(true);
    } else {
        session.next_scroll_ms = nowMs() + scroll_interval_ms;
    }
}

// ---- 会话生命周期（UI 线程）-----------------------------------------------

fn stopCapture() void {
    if (session.capture) |capture| {
        const stop_ret = OH_AVScreenCapture_StopScreenCapture(capture);
        if (stop_ret != 0) std.log.warn("停止长截图采集返回 {d}", .{stop_ret});
        const release_ret = OH_AVScreenCapture_Release(capture);
        if (release_ret != 0) std.log.warn("释放长截图采集返回 {d}", .{release_ret});
        session.capture = null;
    }
}

// 结束会话：停采集、停滚动线程、清状态。cancel_core 为真时取消核心的 stitcher。
fn stopSession(cancel_core: bool) void {
    if (!session.active) return;
    const frames = session.frames;
    const rows = session.rows;
    if (cancel_core and session.stitch_started) snip_core_stitch_cancel();
    session.active = false;
    const gen = generation.load(.acquire);
    generation.store(gen +% 1, .release);
    if (session.ticker) |thread| {
        thread.join();
        session.ticker = null;
    }
    stopCapture();
    const was_probe = session.probe;
    session = .{};
    std.log.info("长截图采集结束：probe={} frames={d} rows={d}", .{ was_probe, frames, rows });
}

fn abortSession(cancel_core: bool) void {
    stopSession(cancel_core);
}

fn finishProbe() void {
    if (session.stitch_started) {
        var view: types.Rect = .{};
        var size: types.Size = .{};
        if (snip_core_stitch_source(probe_scan_width, probe_scan_height, &view, &size) != null) {
            std.log.info("longProbe 拼接结果 {d}x{d}（rows={d}）", .{ size.width, size.height, session.rows });
        }
    }
    stopSession(true);
}

fn onUiStateChange(code: i32) void {
    switch (code) {
        0 => std.log.info("长截图采集已开始", .{}),
        1, 2, 3, 4, 10 => {
            std.log.warn("长截图采集被系统结束 code={d}", .{code});
            abortSession(true);
        },
        else => {},
    }
}

fn onUiTick() void {
    const now = nowMs();
    if (session.probe and now >= session.deadline_ms) {
        finishProbe();
        return;
    }
    if (session.stitch_started and !stitcherAlive()) {
        std.log.info("核心已结束长截图，停止采集", .{});
        stopSession(false);
        return;
    }
    if (!session.stitch_started) return;
    if (session.scroll_stopped) return;
    if (!session.inject_authorized) {
        tickAuthorization();
        return;
    }
    if (now < session.next_scroll_ms) return;
    if (session.rows == session.last_rows) {
        session.misses += 1;
    } else {
        session.misses = 0;
    }
    session.last_rows = session.rows;
    if (session.misses >= scroll_misses_limit) {
        session.scroll_stopped = true;
        std.log.info("连续 {d} 次滚动没有新增内容，停止自动滚动 rows={d}", .{ session.misses, session.rows });
        if (session.probe) finishProbe();
        return;
    }
    scrollStep();
}

fn tickerMain(gen: u32) void {
    while (generation.load(.acquire) == gen) {
        sleepMs(100);
        if (generation.load(.acquire) != gen) break;
        postEvent(.tick, 0);
    }
}

fn handleEvent(data: ?*anyopaque) callconv(.c) void {
    const event: *Event = @ptrCast(@alignCast(data orelse return));
    const allocator = std.heap.c_allocator;
    defer allocator.destroy(event);
    if (!session.active or event.gen != generation.load(.acquire)) return;
    switch (event.kind) {
        .state_change => onUiStateChange(event.code),
        .capture_error => {
            std.log.err("长截图采集错误，结束会话 code={d}", .{event.code});
            abortSession(true);
        },
        .tick => onUiTick(),
        .injection_status => {
            switch (event.code) {
                injection_authorized => {
                    session.inject_authorized = true;
                    session.inject_requested = false;
                    std.log.info("注入授权已通过，开始滚轮注入", .{});
                },
                injection_unauthorized => {
                    std.log.err("用户拒绝了注入授权，取消长截图", .{});
                    abortSession(true);
                },
                injection_authorizing => {
                    session.inject_requested = false;
                    std.log.info("注入授权仍在处理中", .{});
                },
                else => {
                    session.inject_requested = false;
                    std.log.warn("注入授权回调状态 {d}", .{event.code});
                },
            }
        },
    }
}

fn handleFrame(data: ?*anyopaque) callconv(.c) void {
    const frame: *Frame = @ptrCast(@alignCast(data orelse return));
    const allocator = std.heap.c_allocator;
    defer {
        allocator.free(frame.pixels);
        allocator.destroy(frame);
    }
    if (!session.active or frame.gen != generation.load(.acquire)) return;
    feedFrame(frame);
}

// ---- 启动 ------------------------------------------------------------------

fn begin(display_id: u64, region: types.Rect, as_probe: bool) bool {
    if (session.active) {
        std.log.err("已有长截图会话在进行", .{});
        return false;
    }
    const width = region.width();
    const height = region.height();
    if (width < 16 or height < 16) {
        std.log.err("长截图区域太小 {d}x{d}", .{ width, height });
        return false;
    }
    const capture = OH_AVScreenCapture_Create() orelse {
        std.log.err("OH_AVScreenCapture_Create 失败", .{});
        return false;
    };
    const config = OH_AVScreenCaptureConfig{
        .captureMode = capture_mode_specified_screen,
        .dataType = data_type_original_stream,
        .audioInfo = .{
            .micCapInfo = .{ .audioSampleRate = 0, .audioChannels = 0, .audioSource = 0 },
            .innerCapInfo = .{ .audioSampleRate = 0, .audioChannels = 0, .audioSource = 0 },
            .audioEncInfo = .{ .audioBitrate = 0, .audioCodecformat = 0 },
        },
        .videoInfo = .{
            .videoCapInfo = .{
                .displayId = display_id,
                .missionIDs = null,
                .missionIDsLen = 0,
                .videoFrameWidth = width,
                .videoFrameHeight = height,
                .videoSource = video_source_surface_rgba,
            },
            .videoEncInfo = .{ .videoCodec = video_codec_h264, .videoBitrate = 8000000, .videoFrameRate = 30 },
        },
        .recorderInfo = .{ .url = null, .urlLen = 0, .fileFormat = 0 },
    };
    const init_ret = OH_AVScreenCapture_Init(capture, config);
    if (init_ret != 0) {
        std.log.err("OH_AVScreenCapture_Init 失败 ret={d}", .{init_ret});
        _ = OH_AVScreenCapture_Release(capture);
        return false;
    }
    const gen = generation.load(.acquire) +% 1;
    generation.store(gen, .release);
    const user_data: ?*anyopaque = @ptrFromInt(@as(usize, gen));
    if (OH_AVScreenCapture_SetStateCallback(capture, captureStateCallback, user_data) != 0 or
        OH_AVScreenCapture_SetErrorCallback(capture, captureErrorCallback, user_data) != 0 or
        OH_AVScreenCapture_SetDataCallback(capture, captureDataCallback, user_data) != 0)
    {
        std.log.err("登记长截图采集回调失败", .{});
        _ = OH_AVScreenCapture_Release(capture);
        return false;
    }
    var area = OH_Rect{ .x = region.left, .y = region.top, .width = width, .height = height };
    const area_ret = OH_AVScreenCapture_SetCaptureArea(capture, display_id, &area);
    if (area_ret != 0) {
        std.log.err("OH_AVScreenCapture_SetCaptureArea 失败 ret={d}", .{area_ret});
        _ = OH_AVScreenCapture_Release(capture);
        return false;
    }
    session = .{
        .active = true,
        .probe = as_probe,
        .capture = capture,
        .display_id = display_id,
        .region = region,
        .deadline_ms = if (as_probe) nowMs() + probe_duration_ms else 0,
    };
    const start_ret = OH_AVScreenCapture_StartScreenCapture(capture);
    if (start_ret != 0) {
        std.log.err("OH_AVScreenCapture_StartScreenCapture 失败 ret={d}", .{start_ret});
        session = .{};
        _ = OH_AVScreenCapture_Release(capture);
        return false;
    }
    const thread = std.Thread.spawn(.{}, tickerMain, .{gen}) catch {
        std.log.err("长截图定时线程创建失败", .{});
        _ = OH_AVScreenCapture_StopScreenCapture(capture);
        _ = OH_AVScreenCapture_Release(capture);
        session = .{};
        return false;
    };
    session.ticker = thread;
    std.log.info("长截图采集已启动 displayId={d} region=[{d},{d},{d},{d}] probe={}", .{ display_id, region.left, region.top, region.right, region.bottom, as_probe });
    return true;
}

// snip_platform_t.long_capture_start。
pub fn start(_: ?*anyopaque, display_index: i32, region: types.Rect) callconv(.c) bool {
    const info = state.displayInfo(display_index) orelse {
        std.log.err("long_capture_start: display_index {d} 未登记，无法确定 OH 物理屏 id", .{display_index});
        return false;
    };
    return begin(info.id, region, false);
}

// 设备验证入口：不显示窗口，抓帧送核心 stitcher 并注入滚轮，8 秒后自动收尾。
pub fn probe(display_id: u64, left: i32, top: i32, right: i32, bottom: i32) bool {
    if (!state.runtime.started) {
        std.log.err("longProbe: 核心未启动", .{});
        return false;
    }
    if (left < 0 or top < 0 or right <= left or bottom <= top) {
        std.log.err("longProbe: 区域非法 [{d},{d},{d},{d}]", .{ left, top, right, bottom });
        return false;
    }
    const region = types.Rect{ .left = left, .top = top, .right = right, .bottom = bottom };
    if (!begin(display_id, region, true)) return false;
    std.log.info("longProbe 已启动 displayId={d} region=[{d},{d},{d},{d}]", .{ display_id, left, top, right, bottom });
    return true;
}

// 关闭进程时停掉采集与滚动线程（platform.stop 调用）。
pub fn shutdown() void {
    if (session.active) stopSession(true);
}
