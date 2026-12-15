//
// record.zig
//
// 录屏平台钩子的引擎部分：OH_AVScreenCapture 采集，MP4 走 libnative_media_venc.so 的 H.264
// 编码与 libnative_media_avmuxer.so 的 MP4 封装；GIF 走核心 record/gif.zig。
// 控制条与窗口在 record_ui.zig，本文件只负责采集、编码、封装、保存与状态。
// 采集与编码回调在别的线程，事件经 ui_thread 投到 UI 线程后再调核心与宿主。
//

const std = @import("std");
const types = @import("sniplite_types");
const state = @import("state.zig");
const ui_thread = @import("ui_thread.zig");

// ---- 核心导出的 C ABI ------------------------------------------------------

extern "c" fn snip_core_rec_begin(width: i32, height: i32, fps: i32) bool;
extern "c" fn snip_core_rec_delta(frame_bgra: ?[*]const u32, stride_pixels: i32, previous: ?[*]const u32, previous_stride: i32) bool;
extern "c" fn snip_core_rec_flush_at(stream: ?*anyopaque, end_ms: f64, final: bool) bool;
extern "c" fn snip_core_rec_cancel() void;
extern "c" fn snip_core_output_dir(recording: bool) [*:0]const u8;
extern "c" fn snip_core_file_stem(date: *const [6]u16, out: [*]u8, capacity: usize) bool;
extern "c" fn snip_core_file_suffix(index: u32, out: *[5]u8) bool;

// ---- libc ------------------------------------------------------------------

extern "c" fn open(path: [*:0]const u8, flags: c_int, mode: c_uint) c_int;
extern "c" fn close(fd: c_int) c_int;
extern "c" fn lseek(fd: c_int, offset: i64, whence: c_int) i64;
extern "c" fn rename(old_path: [*:0]const u8, new_path: [*:0]const u8) c_int;
extern "c" fn unlink(path: [*:0]const u8) c_int;
extern "c" fn mkdir(path: [*:0]const u8, mode: c_uint) c_int;
extern "c" fn getpid() c_int;
extern "c" fn time(tloc: ?*c_long) c_long;
extern "c" fn localtime_r(timep: *const c_long, result: *Tm) ?*Tm;
extern "c" fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
extern "c" fn fclose(stream: *anyopaque) c_int;
extern "c" fn nanosleep(req: *const Timespec, rem: ?*Timespec) c_int;

const o_rdwr: c_int = 2;
const o_creat: c_int = 0o100;
const o_excl: c_int = 0o200;
const seek_end: c_int = 2;

// musl on aarch64 的 struct tm。
const Tm = extern struct {
    sec: i32,
    min: i32,
    hour: i32,
    mday: i32,
    mon: i32,
    year: i32,
    wday: i32,
    yday: i32,
    isdst: i32,
    gmtoff: c_long,
    zone: ?[*:0]const u8,
};

const Timespec = extern struct {
    sec: i64,
    nsec: i64,
};
const clock_monotonic: c_int = 1;
extern "c" fn clock_gettime(clock_id: c_int, ts: *Timespec) c_int;

fn nowMs() f64 {
    var ts: Timespec = undefined;
    if (clock_gettime(clock_monotonic, &ts) != 0) @panic("clock_gettime(CLOCK_MONOTONIC) 失败");
    return @as(f64, @floatFromInt(ts.sec)) * 1000.0 + @as(f64, @floatFromInt(ts.nsec)) / 1_000_000.0;
}

fn sleepMs(ms: u64) void {
    const req = Timespec{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * 1_000_000) };
    _ = nanosleep(&req, null);
}

// ---- OH_AVScreenCapture ----------------------------------------------------

const OH_AVScreenCapture = opaque {};
const OH_AVBuffer = opaque {};
const OH_NativeBuffer = opaque {};
const OHNativeWindow = opaque {};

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
extern "c" fn OH_AVScreenCapture_StartScreenCaptureWithSurface(capture: ?*OH_AVScreenCapture, window: ?*OHNativeWindow) i32;
extern "c" fn OH_AVScreenCapture_StopScreenCapture(capture: ?*OH_AVScreenCapture) i32;
extern "c" fn OH_AVScreenCapture_PauseScreenCapture(capture: ?*OH_AVScreenCapture) i32;
extern "c" fn OH_AVScreenCapture_ResumeScreenCapture(capture: ?*OH_AVScreenCapture) i32;
extern "c" fn OH_AVScreenCapture_Release(capture: ?*OH_AVScreenCapture) i32;

extern "c" fn OH_AVBuffer_GetAddr(buffer: ?*OH_AVBuffer) ?[*]u8;
extern "c" fn OH_AVBuffer_GetNativeBuffer(buffer: ?*OH_AVBuffer) ?*OH_NativeBuffer;
extern "c" fn OH_AVBuffer_GetBufferAttr(buffer: ?*OH_AVBuffer, attr: *OH_AVCodecBufferAttr) i32;
extern "c" fn OH_AVBuffer_SetBufferAttr(buffer: ?*OH_AVBuffer, attr: *const OH_AVCodecBufferAttr) i32;
extern "c" fn OH_NativeBuffer_GetConfig(buffer: ?*OH_NativeBuffer, config: *OH_NativeBuffer_Config) void;
extern "c" fn OH_NativeBuffer_Unreference(buffer: ?*OH_NativeBuffer) i32;
extern "c" fn OH_NativeWindow_DestroyNativeWindow(window: *OHNativeWindow) void;

// ---- 视频编码器与封装器 ----------------------------------------------------

const OH_AVCodec = opaque {};
const OH_AVMuxer = opaque {};
const OH_AVFormat = opaque {};

const OH_AVCodecBufferAttr = extern struct {
    pts: i64,
    size: i32,
    offset: i32,
    flags: u32,
};

const CodecErrorCb = *const fn (codec: ?*OH_AVCodec, error_code: i32, user_data: ?*anyopaque) callconv(.c) void;
const CodecStreamChangedCb = *const fn (codec: ?*OH_AVCodec, format: ?*OH_AVFormat, user_data: ?*anyopaque) callconv(.c) void;
const CodecInputCb = *const fn (codec: ?*OH_AVCodec, index: u32, buffer: ?*OH_AVBuffer, user_data: ?*anyopaque) callconv(.c) void;
const CodecOutputCb = *const fn (codec: ?*OH_AVCodec, index: u32, buffer: ?*OH_AVBuffer, user_data: ?*anyopaque) callconv(.c) void;

const OH_AVCodecCallback = extern struct {
    onError: CodecErrorCb,
    onStreamChanged: CodecStreamChangedCb,
    onNeedInputBuffer: CodecInputCb,
    onNewOutputBuffer: CodecOutputCb,
};

extern "c" fn OH_VideoEncoder_CreateByMime(mime: [*:0]const u8) ?*OH_AVCodec;
extern "c" fn OH_VideoEncoder_Configure(codec: ?*OH_AVCodec, format: ?*OH_AVFormat) i32;
extern "c" fn OH_VideoEncoder_GetSurface(codec: ?*OH_AVCodec, window: *?*OHNativeWindow) i32;
extern "c" fn OH_VideoEncoder_RegisterCallback(codec: ?*OH_AVCodec, callback: OH_AVCodecCallback, user_data: ?*anyopaque) i32;
extern "c" fn OH_VideoEncoder_Prepare(codec: ?*OH_AVCodec) i32;
extern "c" fn OH_VideoEncoder_Start(codec: ?*OH_AVCodec) i32;
extern "c" fn OH_VideoEncoder_Stop(codec: ?*OH_AVCodec) i32;
extern "c" fn OH_VideoEncoder_Flush(codec: ?*OH_AVCodec) i32;
extern "c" fn OH_VideoEncoder_Destroy(codec: ?*OH_AVCodec) i32;
extern "c" fn OH_VideoEncoder_NotifyEndOfStream(codec: ?*OH_AVCodec) i32;
extern "c" fn OH_VideoEncoder_FreeOutputBuffer(codec: ?*OH_AVCodec, index: u32) i32;

extern "c" fn OH_AVMuxer_Create(fd: i32, format: i32) ?*OH_AVMuxer;
extern "c" fn OH_AVMuxer_AddTrack(muxer: ?*OH_AVMuxer, track_index: *i32, track_format: ?*OH_AVFormat) i32;
extern "c" fn OH_AVMuxer_Start(muxer: ?*OH_AVMuxer) i32;
extern "c" fn OH_AVMuxer_WriteSampleBuffer(muxer: ?*OH_AVMuxer, track_index: u32, sample: ?*OH_AVBuffer) i32;
extern "c" fn OH_AVMuxer_Stop(muxer: ?*OH_AVMuxer) i32;
extern "c" fn OH_AVMuxer_Destroy(muxer: ?*OH_AVMuxer) i32;

extern "c" fn OH_AVFormat_Create() ?*OH_AVFormat;
extern "c" fn OH_AVFormat_CreateVideoFormat(mime_type: [*:0]const u8, width: i32, height: i32) ?*OH_AVFormat;
extern "c" fn OH_AVFormat_Destroy(format: ?*OH_AVFormat) void;
extern "c" fn OH_AVFormat_SetIntValue(format: ?*OH_AVFormat, key: [*:0]const u8, value: i32) bool;
extern "c" fn OH_AVFormat_SetLongValue(format: ?*OH_AVFormat, key: [*:0]const u8, value: i64) bool;
extern "c" fn OH_AVFormat_SetDoubleValue(format: ?*OH_AVFormat, key: [*:0]const u8, value: f64) bool;
extern "c" fn OH_AVFormat_SetStringValue(format: ?*OH_AVFormat, key: [*:0]const u8, value: [*:0]const u8) bool;

extern "c" const OH_MD_KEY_CODEC_MIME: [*:0]const u8;
extern "c" const OH_MD_KEY_WIDTH: [*:0]const u8;
extern "c" const OH_MD_KEY_HEIGHT: [*:0]const u8;
extern "c" const OH_MD_KEY_PIXEL_FORMAT: [*:0]const u8;
extern "c" const OH_MD_KEY_FRAME_RATE: [*:0]const u8;
extern "c" const OH_MD_KEY_BITRATE: [*:0]const u8;
extern "c" const OH_MD_KEY_VIDEO_ENCODE_BITRATE_MODE: [*:0]const u8;

// ---- 常量（与 SDK 头一致）-------------------------------------------------

const capture_mode_specified_screen: i32 = 1;
const data_type_original_stream: i32 = 0;
const video_source_surface_rgba: i32 = 2;
const video_codec_h264: i32 = 2;
const buffer_type_video: i32 = 0;
const pixel_fmt_rgba_8888: i32 = 12;
const pixel_fmt_bgra_8888: i32 = 20;
const av_output_format_mpeg_4: i32 = 2;
const av_pixel_format_nv12: i32 = 2;
const bitrate_mode_cbr: i32 = 0;
const buffer_flag_eos: u32 = 1 << 0;

const probe_bitrate: u32 = 8_000_000;
const probe_fps: i32 = 30;
const probe_duration_ms: u64 = 5000;
const eos_timeout_ms: u32 = 10_000;

// ---- 引擎状态 --------------------------------------------------------------

pub const Listener = struct {
    ctx: ?*anyopaque = null,
    // 采集真正开始（UI 线程）。
    onStarted: ?*const fn (ctx: ?*anyopaque) callconv(.c) void = null,
    // 保存结束（UI 线程）。ok 为假时 path 为空串。
    onFinished: ?*const fn (ctx: ?*anyopaque, ok: bool, path: [*:0]const u8) callconv(.c) void = null,
    // 启动或采集失败（UI 线程）。message 是 hilog 里同样的静态描述。
    onFailed: ?*const fn (ctx: ?*anyopaque, message: [*:0]const u8) callconv(.c) void = null,
};

const Mode = enum { mp4, gif };

const Engine = struct {
    active: bool = false,
    running: bool = false,
    finishing: bool = false,
    gen: u32 = 0,
    mode: Mode = .mp4,
    display_id: u64 = 0,
    region: types.Rect = .{},
    fps: i32 = 0,
    bitrate: u32 = 0,
    listener: Listener = .{},
    discard: bool = false,
    interrupted: bool = false,
    // 视频管线
    capture: ?*OH_AVScreenCapture = null,
    encoder: ?*OH_AVCodec = null,
    muxer: ?*OH_AVMuxer = null,
    encoder_window: ?*OHNativeWindow = null,
    track_id: i32 = -1,
    out_fd: c_int = -1,
    eos: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),
    written_samples: std.atomic.Value(u32) = .init(0),
    // 编码输出回调线程独占
    first_pts_seen: bool = false,
    last_timestamp: i64 = 0,
    last_encode_pts: i64 = 0,
    // GIF
    gif_stream: ?*anyopaque = null,
    gif_prev: ?[]u32 = null,
    gif_first: bool = true,
    gif_width: i32 = 0,
    gif_height: i32 = 0,
    gif_origin_ms: f64 = 0,
    gif_last_ms: f64 = 0,
    gif_pause_started_ms: f64 = 0,
    gif_pause_total_ms: f64 = 0,
    // 输出文件
    dir_buf: [state.max_path]u8 = undefined,
    dir_len: usize = 0,
    stem_buf: [128]u8 = undefined,
    stem_len: usize = 0,
    ext: []const u8 = "",
    temp_path: [state.max_path]u8 = undefined,
    temp_len: usize = 0,
    final_path: [state.max_path]u8 = undefined,
    final_len: usize = 0,
    // 线程与结果
    finalize_thread: ?std.Thread = null,
    probe_thread: ?std.Thread = null,
    final_ok: bool = false,
    probe: bool = false,
};

// 进程内只有一个录屏引擎；内存不释放，旧回调靠 gen 判定失效。
var engine: Engine = .{};
var active_gen: std.atomic.Value(u32) = .init(0);

const UiEventKind = enum {
    capture_started,
    capture_interrupted,
    capture_error,
    finalized,
    probe_stop,
};

const UiEvent = struct {
    gen: u32,
    kind: UiEventKind,
    code: i32,
};

const GifFrame = struct {
    gen: u32,
    width: i32,
    height: i32,
    ts_ms: f64,
    pixels: []u32,
};

fn postEvent(gen: u32, kind: UiEventKind, code: i32) void {
    const allocator = std.heap.c_allocator;
    const event = allocator.create(UiEvent) catch {
        std.log.err("录屏事件分配失败", .{});
        return;
    };
    event.* = .{ .gen = gen, .kind = kind, .code = code };
    if (!ui_thread.post(handleUiEvent, event)) {
        allocator.destroy(event);
        std.log.err("录屏事件投递到 UI 线程失败", .{});
    }
}

// ---- 采集回调（OH_AVScreenCapture 的线程）---------------------------------

fn captureStateCallback(capture: ?*OH_AVScreenCapture, code: i32, user_data: ?*anyopaque) callconv(.c) void {
    _ = capture;
    const gen: u32 = @intCast(@intFromPtr(user_data));
    std.log.info("录屏采集状态变化 code={d}", .{code});
    switch (code) {
        0 => postEvent(gen, .capture_started, code),
        1, 2, 3, 4, 10 => postEvent(gen, .capture_interrupted, code),
        else => {},
    }
}

fn captureErrorCallback(capture: ?*OH_AVScreenCapture, error_code: i32, user_data: ?*anyopaque) callconv(.c) void {
    _ = capture;
    const gen: u32 = @intCast(@intFromPtr(user_data));
    std.log.err("录屏采集错误 code={d}", .{error_code});
    postEvent(gen, .capture_error, error_code);
}

fn copyGifFrame(gen: u32, addr: [*]const u8, width: i32, height: i32, stride_bytes: i32, format: i32, ts_ms: f64) void {
    if (width < 16 or height < 16 or stride_bytes < width * 4) {
        std.log.err("GIF 帧参数非法 {d}x{d} stride={d}", .{ width, height, stride_bytes });
        return;
    }
    const allocator = std.heap.c_allocator;
    const pixels = allocator.alloc(u32, @as(usize, @intCast(width)) * @as(usize, @intCast(height))) catch {
        std.log.err("GIF 帧内存分配失败", .{});
        return;
    };
    const w: usize = @intCast(width);
    const h: usize = @intCast(height);
    const stride: usize = @intCast(stride_bytes);
    const rgba = format == pixel_fmt_rgba_8888;
    if (!rgba and format != pixel_fmt_bgra_8888) {
        std.log.err("GIF 帧像素格式不支持 format={d}", .{format});
        allocator.free(pixels);
        return;
    }
    var y: usize = 0;
    while (y < h) : (y += 1) {
        const row = addr + y * stride;
        const dst = pixels[y * w ..][0..w];
        var x: usize = 0;
        while (x < w) : (x += 1) {
            if (rgba) {
                dst[x] = 0xFF000000 | (@as(u32, row[x * 4]) << 16) | (@as(u32, row[x * 4 + 1]) << 8) | @as(u32, row[x * 4 + 2]);
            } else {
                dst[x] = 0xFF000000 | (@as(u32, row[x * 4 + 2]) << 16) | (@as(u32, row[x * 4 + 1]) << 8) | @as(u32, row[x * 4]);
            }
        }
    }
    const frame = allocator.create(GifFrame) catch {
        allocator.free(pixels);
        std.log.err("GIF 帧结构分配失败", .{});
        return;
    };
    frame.* = .{ .gen = gen, .width = width, .height = height, .ts_ms = ts_ms, .pixels = pixels };
    if (!ui_thread.post(handleGifFrame, frame)) {
        allocator.free(pixels);
        allocator.destroy(frame);
        std.log.err("GIF 帧投递到 UI 线程失败", .{});
    }
}

fn captureDataCallback(capture: ?*OH_AVScreenCapture, buffer: ?*OH_AVBuffer, buffer_type: i32, timestamp: i64, user_data: ?*anyopaque) callconv(.c) void {
    _ = capture;
    if (buffer_type != buffer_type_video) return;
    const gen: u32 = @intCast(@intFromPtr(user_data));
    const buf = buffer orelse return;
    const native = OH_AVBuffer_GetNativeBuffer(buf) orelse {
        std.log.err("GIF 帧缺少 OH_NativeBuffer", .{});
        return;
    };
    defer _ = OH_NativeBuffer_Unreference(native);
    var config: OH_NativeBuffer_Config = undefined;
    OH_NativeBuffer_GetConfig(native, &config);
    const addr = OH_AVBuffer_GetAddr(buf) orelse {
        std.log.err("GIF 帧地址为空", .{});
        return;
    };
    copyGifFrame(gen, addr, config.width, config.height, config.stride, config.format, @as(f64, @floatFromInt(timestamp)) / 1_000_000.0);
}

// ---- 编码器回调（编解码线程）----------------------------------------------

fn encoderError(codec: ?*OH_AVCodec, error_code: i32, user_data: ?*anyopaque) callconv(.c) void {
    _ = codec;
    _ = user_data;
    std.log.err("视频编码器错误 code={d}", .{error_code});
    engine.failed.store(true, .release);
}

fn encoderStreamChanged(codec: ?*OH_AVCodec, format: ?*OH_AVFormat, user_data: ?*anyopaque) callconv(.c) void {
    _ = codec;
    _ = format;
    _ = user_data;
}

fn encoderNeedInput(codec: ?*OH_AVCodec, index: u32, buffer: ?*OH_AVBuffer, user_data: ?*anyopaque) callconv(.c) void {
    _ = codec;
    _ = index;
    _ = buffer;
    _ = user_data;
}

// 输出缓冲直接写进封装器。PTS 归一化与 SDK 样例一致：首帧从 0 开始，后续按时间戳差累加。
fn encoderOutput(codec: ?*OH_AVCodec, index: u32, buffer: ?*OH_AVBuffer, user_data: ?*anyopaque) callconv(.c) void {
    _ = user_data;
    const handle = codec orelse return;
    const buf = buffer orelse return;
    var attr: OH_AVCodecBufferAttr = undefined;
    if (OH_AVBuffer_GetBufferAttr(buf, &attr) != 0) {
        std.log.err("读取编码器输出缓冲属性失败", .{});
        engine.failed.store(true, .release);
        return;
    }
    if (attr.flags & buffer_flag_eos != 0) {
        _ = OH_VideoEncoder_FreeOutputBuffer(handle, index);
        engine.eos.store(true, .release);
        return;
    }
    const raw_pts = attr.pts;
    if (!engine.first_pts_seen) {
        engine.first_pts_seen = true;
        engine.last_timestamp = raw_pts;
        engine.last_encode_pts = 0;
        attr.pts = 0;
    } else {
        engine.last_encode_pts += @divTrunc(raw_pts - engine.last_timestamp, 1000);
        engine.last_timestamp = raw_pts;
        attr.pts = engine.last_encode_pts;
    }
    if (OH_AVBuffer_SetBufferAttr(buf, &attr) != 0) {
        std.log.err("设置编码器输出缓冲 PTS 失败", .{});
        engine.failed.store(true, .release);
    } else {
        const muxer = engine.muxer orelse {
            std.log.err("编码器输出时封装器为空", .{});
            engine.failed.store(true, .release);
            _ = OH_VideoEncoder_FreeOutputBuffer(handle, index);
            return;
        };
        const ret = OH_AVMuxer_WriteSampleBuffer(muxer, @intCast(engine.track_id), buf);
        if (ret != 0) {
            std.log.err("写入 MP4 封装样本失败 ret={d}", .{ret});
            engine.failed.store(true, .release);
        } else {
            _ = engine.written_samples.fetchAdd(1, .acq_rel);
        }
    }
    _ = OH_VideoEncoder_FreeOutputBuffer(handle, index);
}

// ---- 输出路径 --------------------------------------------------------------

fn toCString(buf: []const u8) [*:0]const u8 {
    return @ptrCast(buf.ptr);
}

fn ensureDir(buf: []u8) void {
    // 逐段创建目录；已存在时 mkdir 会失败，交给后面的文件创建判定。
    var i: usize = 1;
    while (i < buf.len) : (i += 1) {
        if (buf[i] != '/') continue;
        const saved = buf[i];
        buf[i] = 0;
        _ = mkdir(toCString(buf), 0o770);
        buf[i] = saved;
    }
    _ = mkdir(toCString(buf), 0o770);
}

fn resolveOutputDir() bool {
    const core_dir = std.mem.span(snip_core_output_dir(true));
    var text: []const u8 = core_dir;
    if (text.len == 0 or text[0] != '/') {
        const files = state.runtime.filesDir();
        if (files.len == 0 or files[0] != '/') {
            std.log.err("录屏输出目录不可用：核心目录为空且沙箱 filesDir 未就绪", .{});
            return false;
        }
        text = std.fmt.bufPrint(engine.dir_buf[0 .. state.max_path - 1], "{s}/recordings", .{files}) catch {
            std.log.err("录屏输出目录路径过长", .{});
            return false;
        };
    } else {
        if (text.len >= state.max_path - 1) {
            std.log.err("录屏输出目录路径过长", .{});
            return false;
        }
        @memcpy(engine.dir_buf[0..text.len], text);
        text = engine.dir_buf[0..text.len];
    }
    engine.dir_buf[text.len] = 0;
    engine.dir_len = text.len;
    ensureDir(engine.dir_buf[0 .. engine.dir_len + 1]);
    return true;
}

fn buildStem() bool {
    var t: c_long = time(null);
    var tm: Tm = undefined;
    if (localtime_r(&t, &tm) == null) {
        std.log.err("localtime_r 失败", .{});
        return false;
    }
    const date = [6]u16{
        @intCast(@max(0, tm.year + 1900)),
        @intCast(@max(1, @min(12, tm.mon + 1))),
        @intCast(@max(1, @min(31, tm.mday))),
        @intCast(@max(0, @min(23, tm.hour))),
        @intCast(@max(0, @min(59, tm.min))),
        @intCast(@max(0, @min(59, tm.sec))),
    };
    var raw: [64]u8 = undefined;
    if (!snip_core_file_stem(&date, &raw, raw.len)) {
        std.log.err("核心 snip_core_file_stem 失败", .{});
        return false;
    }
    const stem = std.mem.sliceTo(&raw, 0);
    if (stem.len == 0 or stem.len >= engine.stem_buf.len) {
        std.log.err("录屏文件名主干长度为 {d}，不可用", .{stem.len});
        return false;
    }
    @memcpy(engine.stem_buf[0..stem.len], stem);
    engine.stem_len = stem.len;
    return true;
}

fn buildTempPath() bool {
    const ms: i64 = @intFromFloat(nowMs());
    const text = std.fmt.bufPrintSentinel(engine.temp_path[0 .. state.max_path - 1], "{s}/.sniplite-rec-{d}-{d}.part.{s}", .{ engine.dir_buf[0..engine.dir_len], getpid(), ms, engine.ext }, 0) catch {
        std.log.err("录屏临时文件路径过长", .{});
        return false;
    };
    engine.temp_len = text.len;
    return true;
}

// 用核心的后缀规则找一个没被占用的最终文件名，先占位再改名覆盖。
fn publishTempFile() bool {
    if (engine.temp_len == 0 or engine.dir_len == 0 or engine.stem_len == 0) return false;
    var suffix: [5]u8 = undefined;
    var index: u32 = 0;
    while (index < 1000) : (index += 1) {
        if (!snip_core_file_suffix(index, &suffix)) break;
        const tail = std.mem.sliceTo(&suffix, 0);
        const path = std.fmt.bufPrintSentinel(engine.final_path[0 .. state.max_path - 1], "{s}/{s}{s}.{s}", .{ engine.dir_buf[0..engine.dir_len], engine.stem_buf[0..engine.stem_len], tail, engine.ext }, 0) catch {
            std.log.err("录屏输出文件路径过长", .{});
            return false;
        };
        const fd = open(path.ptr, o_rdwr | o_creat | o_excl, 0o660);
        if (fd < 0) continue;
        _ = close(fd);
        if (rename(toCString(engine.temp_path[0..engine.temp_len]), path.ptr) != 0) {
            std.log.err("录屏临时文件改名失败", .{});
            _ = unlink(path.ptr);
            return false;
        }
        engine.final_len = path.len;
        return true;
    }
    std.log.err("找不到可用的录屏输出文件名", .{});
    return false;
}

fn tempFileBytes() u64 {
    if (engine.out_fd >= 0) {
        const end = lseek(engine.out_fd, 0, seek_end);
        if (end > 0) return @intCast(end);
    }
    return 0;
}

// ---- 启动 ------------------------------------------------------------------

fn cleanupCapabilities() void {
    if (engine.capture) |capture| {
        _ = OH_AVScreenCapture_StopScreenCapture(capture);
        _ = OH_AVScreenCapture_Release(capture);
        engine.capture = null;
    }
}

fn cleanupMp4() void {
    cleanupCapabilities();
    if (engine.encoder) |enc| {
        _ = OH_VideoEncoder_Stop(enc);
        _ = OH_VideoEncoder_Flush(enc);
        _ = OH_VideoEncoder_Destroy(enc);
        engine.encoder = null;
    }
    if (engine.muxer) |muxer| {
        _ = OH_AVMuxer_Stop(muxer);
        _ = OH_AVMuxer_Destroy(muxer);
        engine.muxer = null;
    }
    if (engine.encoder_window) |window| {
        OH_NativeWindow_DestroyNativeWindow(window);
        engine.encoder_window = null;
    }
    if (engine.out_fd >= 0) {
        _ = close(engine.out_fd);
        engine.out_fd = -1;
    }
    if (engine.temp_len != 0) {
        _ = unlink(toCString(engine.temp_path[0..engine.temp_len]));
        engine.temp_len = 0;
    }
}

fn cleanupGif() void {
    cleanupCapabilities();
    snip_core_rec_cancel();
    if (engine.gif_stream) |stream| {
        _ = fclose(stream);
        engine.gif_stream = null;
    }
    if (engine.gif_prev) |prev| {
        std.heap.c_allocator.free(prev);
        engine.gif_prev = null;
    }
    if (engine.temp_len != 0) {
        _ = unlink(toCString(engine.temp_path[0..engine.temp_len]));
        engine.temp_len = 0;
    }
}

// 建 OH_AVScreenCapture：指定屏 + 矩形区域。surface 为空时用数据回调（GIF），否则用 Surface 模式（MP4）。
fn createCapture(user_data: ?*anyopaque, surface: ?*OHNativeWindow) ?*OH_AVScreenCapture {
    const capture = OH_AVScreenCapture_Create() orelse {
        std.log.err("OH_AVScreenCapture_Create 失败", .{});
        return null;
    };
    const config = OH_AVScreenCaptureConfig{
        .captureMode = capture_mode_specified_screen,
        .dataType = data_type_original_stream,
        .audioInfo = .{
            // 音频参数清零：当前只录视频。
            .micCapInfo = .{ .audioSampleRate = 0, .audioChannels = 0, .audioSource = 0 },
            .innerCapInfo = .{ .audioSampleRate = 0, .audioChannels = 0, .audioSource = 0 },
            .audioEncInfo = .{ .audioBitrate = 0, .audioCodecformat = 0 },
        },
        .videoInfo = .{
            .videoCapInfo = .{
                .displayId = engine.display_id,
                .missionIDs = null,
                .missionIDsLen = 0,
                .videoFrameWidth = engine.region.width(),
                .videoFrameHeight = engine.region.height(),
                .videoSource = video_source_surface_rgba,
            },
            .videoEncInfo = .{ .videoCodec = video_codec_h264, .videoBitrate = @intCast(@min(engine.bitrate, 100_000_000)), .videoFrameRate = engine.fps },
        },
        .recorderInfo = .{ .url = null, .urlLen = 0, .fileFormat = 0 },
    };
    const init_ret = OH_AVScreenCapture_Init(capture, config);
    if (init_ret != 0) {
        std.log.err("OH_AVScreenCapture_Init 失败 ret={d}", .{init_ret});
        _ = OH_AVScreenCapture_Release(capture);
        return null;
    }
    if (OH_AVScreenCapture_SetStateCallback(capture, captureStateCallback, user_data) != 0 or
        OH_AVScreenCapture_SetErrorCallback(capture, captureErrorCallback, user_data) != 0)
    {
        std.log.err("登记录屏采集回调失败", .{});
        _ = OH_AVScreenCapture_Release(capture);
        return null;
    }
    if (surface == null) {
        if (OH_AVScreenCapture_SetDataCallback(capture, captureDataCallback, user_data) != 0) {
            std.log.err("登记录屏数据回调失败", .{});
            _ = OH_AVScreenCapture_Release(capture);
            return null;
        }
    }
    var area = OH_Rect{ .x = engine.region.left, .y = engine.region.top, .width = engine.region.width(), .height = engine.region.height() };
    const area_ret = OH_AVScreenCapture_SetCaptureArea(capture, engine.display_id, &area);
    if (area_ret != 0) {
        std.log.err("OH_AVScreenCapture_SetCaptureArea 失败 ret={d}", .{area_ret});
        _ = OH_AVScreenCapture_Release(capture);
        return null;
    }
    return capture;
}

fn startMp4() bool {
    engine.out_fd = open(toCString(engine.temp_path[0..engine.temp_len]), o_rdwr | o_creat | o_excl, 0o660);
    if (engine.out_fd < 0) {
        std.log.err("创建录屏临时文件失败 {s}", .{engine.temp_path[0..engine.temp_len]});
        return false;
    }
    engine.muxer = OH_AVMuxer_Create(engine.out_fd, av_output_format_mpeg_4) orelse {
        std.log.err("OH_AVMuxer_Create 失败", .{});
        return false;
    };
    const mime: [*:0]const u8 = "video/avc";
    const track_format = OH_AVFormat_CreateVideoFormat(mime, engine.region.width(), engine.region.height()) orelse {
        std.log.err("OH_AVFormat_CreateVideoFormat 失败", .{});
        return false;
    };
    defer OH_AVFormat_Destroy(track_format);
    if (!OH_AVFormat_SetDoubleValue(track_format, OH_MD_KEY_FRAME_RATE, @floatFromInt(engine.fps))) {
        std.log.err("设置封装轨道帧率失败", .{});
        return false;
    }
    if (!OH_AVFormat_SetIntValue(track_format, OH_MD_KEY_WIDTH, engine.region.width()) or
        !OH_AVFormat_SetIntValue(track_format, OH_MD_KEY_HEIGHT, engine.region.height()) or
        !OH_AVFormat_SetStringValue(track_format, OH_MD_KEY_CODEC_MIME, mime))
    {
        std.log.err("设置封装轨道参数失败", .{});
        return false;
    }
    var track_id: i32 = -1;
    const add_ret = OH_AVMuxer_AddTrack(engine.muxer, &track_id, track_format);
    if (add_ret != 0 or track_id < 0) {
        std.log.err("OH_AVMuxer_AddTrack 失败 ret={d}", .{add_ret});
        return false;
    }
    engine.track_id = track_id;
    engine.encoder = OH_VideoEncoder_CreateByMime(mime) orelse {
        std.log.err("OH_VideoEncoder_CreateByMime 失败", .{});
        return false;
    };
    const format = OH_AVFormat_Create() orelse {
        std.log.err("OH_AVFormat_Create 失败", .{});
        return false;
    };
    defer OH_AVFormat_Destroy(format);
    if (!OH_AVFormat_SetIntValue(format, OH_MD_KEY_WIDTH, engine.region.width()) or
        !OH_AVFormat_SetIntValue(format, OH_MD_KEY_HEIGHT, engine.region.height()) or
        !OH_AVFormat_SetIntValue(format, OH_MD_KEY_PIXEL_FORMAT, av_pixel_format_nv12) or
        !OH_AVFormat_SetDoubleValue(format, OH_MD_KEY_FRAME_RATE, @floatFromInt(engine.fps)) or
        !OH_AVFormat_SetIntValue(format, OH_MD_KEY_VIDEO_ENCODE_BITRATE_MODE, bitrate_mode_cbr) or
        !OH_AVFormat_SetLongValue(format, OH_MD_KEY_BITRATE, @intCast(engine.bitrate)))
    {
        std.log.err("设置视频编码器参数失败", .{});
        return false;
    }
    const config_ret = OH_VideoEncoder_Configure(engine.encoder, format);
    if (config_ret != 0) {
        std.log.err("OH_VideoEncoder_Configure 失败 ret={d}", .{config_ret});
        return false;
    }
    var surface: ?*OHNativeWindow = null;
    const surface_ret = OH_VideoEncoder_GetSurface(engine.encoder, &surface);
    if (surface_ret != 0 or surface == null) {
        std.log.err("OH_VideoEncoder_GetSurface 失败 ret={d}", .{surface_ret});
        return false;
    }
    engine.encoder_window = surface;
    const callbacks = OH_AVCodecCallback{
        .onError = encoderError,
        .onStreamChanged = encoderStreamChanged,
        .onNeedInputBuffer = encoderNeedInput,
        .onNewOutputBuffer = encoderOutput,
    };
    if (OH_VideoEncoder_RegisterCallback(engine.encoder, callbacks, null) != 0) {
        std.log.err("OH_VideoEncoder_RegisterCallback 失败", .{});
        return false;
    }
    if (OH_VideoEncoder_Prepare(engine.encoder) != 0) {
        std.log.err("OH_VideoEncoder_Prepare 失败", .{});
        return false;
    }
    const user_data: ?*anyopaque = @ptrFromInt(@as(usize, engine.gen));
    engine.capture = createCapture(user_data, engine.encoder_window) orelse return false;
    if (OH_AVMuxer_Start(engine.muxer) != 0) {
        std.log.err("OH_AVMuxer_Start 失败", .{});
        return false;
    }
    if (OH_VideoEncoder_Start(engine.encoder) != 0) {
        std.log.err("OH_VideoEncoder_Start 失败", .{});
        return false;
    }
    const start_ret = OH_AVScreenCapture_StartScreenCaptureWithSurface(engine.capture, engine.encoder_window);
    if (start_ret != 0) {
        std.log.err("OH_AVScreenCapture_StartScreenCaptureWithSurface 失败 ret={d}", .{start_ret});
        return false;
    }
    return true;
}

fn startGif() bool {
    const stream = fopen(toCString(engine.temp_path[0..engine.temp_len]), "wbx") orelse {
        std.log.err("创建 GIF 临时文件失败 {s}", .{engine.temp_path[0..engine.temp_len]});
        return false;
    };
    engine.gif_stream = stream;
    engine.gif_first = true;
    engine.gif_origin_ms = 0;
    engine.gif_last_ms = 0;
    engine.gif_pause_started_ms = 0;
    engine.gif_pause_total_ms = 0;
    const user_data: ?*anyopaque = @ptrFromInt(@as(usize, engine.gen));
    engine.capture = createCapture(user_data, null) orelse return false;
    const start_ret = OH_AVScreenCapture_StartScreenCapture(engine.capture);
    if (start_ret != 0) {
        std.log.err("OH_AVScreenCapture_StartScreenCapture 失败 ret={d}", .{start_ret});
        return false;
    }
    return true;
}

// ---- 收尾 ------------------------------------------------------------------

fn resetEngine() void {
    const gen = engine.gen;
    engine.active = false;
    engine.running = false;
    engine.finishing = false;
    engine.finalize_thread = null;
    if (engine.probe_thread) |thread| {
        thread.join();
        engine.probe_thread = null;
    }
    engine.listener = .{};
    engine.gen = gen +% 1;
    active_gen.store(0, .release);
    if (engine.gif_prev) |prev| {
        std.heap.c_allocator.free(prev);
        engine.gif_prev = null;
    }
    engine.gif_stream = null;
    engine.dir_len = 0;
    engine.stem_len = 0;
    engine.temp_len = 0;
    engine.final_len = 0;
    engine.ext = "";
    engine.track_id = -1;
    engine.final_ok = false;
    engine.probe = false;
    engine.discard = false;
    engine.eos.store(false, .release);
    engine.failed.store(false, .release);
    engine.written_samples.store(0, .release);
    engine.first_pts_seen = false;
}

fn notifyFinished(ok: bool) void {
    const path: [*:0]const u8 = if (engine.final_len == 0 or !ok) "" else toCString(engine.final_path[0..engine.final_len + 1]);
    if (engine.listener.onFinished) |callback| {
        callback(engine.listener.ctx, ok, path);
    } else {
        std.log.info("录屏结束 ok={} path={s}", .{ ok, path });
    }
    resetEngine();
}

fn notifyFailed(message: [*:0]const u8) void {
    if (engine.listener.onFailed) |callback| {
        callback(engine.listener.ctx, message);
    } else {
        std.log.err("录屏失败：{s}", .{message});
    }
    resetEngine();
}

fn failStart(what: [*:0]const u8) bool {
    std.log.err("录屏启动失败：{s}", .{what});
    if (engine.mode == .gif) cleanupGif() else cleanupMp4();
    resetEngine();
    return false;
}

fn finalizeMp4Thread() void {
    const gen = engine.gen;
    if (engine.capture) |capture| {
        const stop_ret = OH_AVScreenCapture_StopScreenCapture(capture);
        if (stop_ret != 0) std.log.warn("停止录屏采集返回 {d}", .{stop_ret});
    }
    if (engine.encoder) |enc| {
        if (OH_VideoEncoder_NotifyEndOfStream(enc) != 0) {
            std.log.err("OH_VideoEncoder_NotifyEndOfStream 失败", .{});
            engine.failed.store(true, .release);
        }
    }
    var waited: u32 = 0;
    while (waited < eos_timeout_ms and !engine.eos.load(.acquire) and !engine.failed.load(.acquire)) {
        sleepMs(5);
        waited += 5;
    }
    if (!engine.eos.load(.acquire) and !engine.failed.load(.acquire)) {
        std.log.err("等待编码器 EOS 超时（{d} 毫秒）", .{eos_timeout_ms});
        engine.failed.store(true, .release);
    }
    if (engine.capture) |capture| {
        _ = OH_AVScreenCapture_Release(capture);
        engine.capture = null;
    }
    if (engine.encoder) |enc| {
        _ = OH_VideoEncoder_Stop(enc);
        _ = OH_VideoEncoder_Flush(enc);
        _ = OH_VideoEncoder_Destroy(enc);
        engine.encoder = null;
    }
    if (engine.muxer) |muxer| {
        const stop_ret = OH_AVMuxer_Stop(muxer);
        if (stop_ret != 0) {
            std.log.err("OH_AVMuxer_Stop 失败 ret={d}", .{stop_ret});
            engine.failed.store(true, .release);
        }
        _ = OH_AVMuxer_Destroy(muxer);
        engine.muxer = null;
    }
    if (engine.encoder_window) |window| {
        OH_NativeWindow_DestroyNativeWindow(window);
        engine.encoder_window = null;
    }
    if (engine.out_fd >= 0) {
        _ = close(engine.out_fd);
        engine.out_fd = -1;
    }
    var ok = !engine.failed.load(.acquire) and !engine.discard and engine.written_samples.load(.acquire) > 0;
    if (ok) ok = publishTempFile();
    if (!ok and engine.temp_len != 0) {
        _ = unlink(toCString(engine.temp_path[0..engine.temp_len]));
        engine.temp_len = 0;
    }
    engine.final_ok = ok;
    std.log.info("MP4 录屏结束：ok={} samples={d}", .{ ok, engine.written_samples.load(.acquire) });
    postEvent(gen, .finalized, if (ok) 1 else 0);
}

// GIF 收尾在 UI 线程同步完成：先停采集，再把最后一帧的停留时间补到当前时刻。
fn finalizeGif(discard: bool) void {
    cleanupCapabilities();
    var ok = false;
    if (!discard and !engine.failed.load(.acquire) and !engine.gif_first) ok = true;
    if (ok) {
        const end_ms = gifElapsedMs(nowMs());
        if (!snip_core_rec_flush_at(engine.gif_stream, end_ms, true)) {
            std.log.err("GIF 最后一帧写盘失败", .{});
            ok = false;
        }
    }
    if (!ok) snip_core_rec_cancel();
    if (engine.gif_stream) |stream| {
        const close_ret = fclose(stream);
        engine.gif_stream = null;
        if (close_ret != 0) {
            std.log.err("GIF 文件关闭失败", .{});
            ok = false;
        }
    }
    if (engine.gif_prev) |prev| {
        std.heap.c_allocator.free(prev);
        engine.gif_prev = null;
    }
    if (ok) ok = publishTempFile();
    if (!ok and engine.temp_len != 0) {
        _ = unlink(toCString(engine.temp_path[0..engine.temp_len]));
        engine.temp_len = 0;
    }
    engine.final_ok = ok;
    std.log.info("GIF 录屏结束：ok={}", .{ok});
    notifyFinished(ok);
}

fn gifElapsedMs(now_ms: f64) f64 {
    const elapsed = now_ms - engine.gif_origin_ms - engine.gif_pause_total_ms;
    return if (elapsed < 0) 0 else elapsed;
}

// ---- GIF 帧处理（UI 线程）-------------------------------------------------

fn gifFeed(frame: *GifFrame) void {
    if (!engine.active or engine.finishing or frame.gen != engine.gen) return;
    const t = gifElapsedMs(frame.ts_ms);
    if (engine.gif_first) {
        if (!snip_core_rec_begin(frame.width, frame.height, engine.fps)) {
            std.log.err("核心 snip_core_rec_begin 失败 {d}x{d} fps={d}", .{ frame.width, frame.height, engine.fps });
            engine.failed.store(true, .release);
            requestFinish(true, false);
            return;
        }
        engine.gif_origin_ms = frame.ts_ms;
        engine.gif_first = false;
        engine.gif_width = frame.width;
        engine.gif_height = frame.height;
        engine.gif_last_ms = 0;
        if (!snip_core_rec_delta(frame.pixels.ptr, frame.width, null, 0)) {
            std.log.err("GIF 首帧编码失败", .{});
            engine.failed.store(true, .release);
            requestFinish(true, false);
            return;
        }
        const prev = std.heap.c_allocator.dupe(u32, frame.pixels) catch {
            std.log.err("GIF 上一帧内存分配失败", .{});
            engine.failed.store(true, .release);
            requestFinish(true, false);
            return;
        };
        engine.gif_prev = prev;
        return;
    }
    if (frame.width != engine.gif_width or frame.height != engine.gif_height) {
        std.log.warn("GIF 帧尺寸变化 {d}x{d}，丢弃", .{ frame.width, frame.height });
        return;
    }
    // 先把上一帧的显示时间补到本帧时间，再写入本帧。
    if (t >= engine.gif_last_ms) {
        if (!snip_core_rec_flush_at(engine.gif_stream, t, false)) {
            std.log.err("GIF 中间帧写盘失败", .{});
            engine.failed.store(true, .release);
            requestFinish(true, false);
            return;
        }
    }
    const prev = engine.gif_prev orelse {
        std.log.err("GIF 上一帧缺失", .{});
        engine.failed.store(true, .release);
        requestFinish(true, false);
        return;
    };
    if (!snip_core_rec_delta(frame.pixels.ptr, frame.width, prev.ptr, engine.gif_width)) {
        std.log.err("GIF 帧编码失败", .{});
        engine.failed.store(true, .release);
        requestFinish(true, false);
        return;
    }
    @memcpy(prev, frame.pixels);
    engine.gif_last_ms = t;
}

fn handleGifFrame(data: ?*anyopaque) callconv(.c) void {
    const frame: *GifFrame = @ptrCast(@alignCast(data orelse return));
    const allocator = std.heap.c_allocator;
    defer {
        allocator.free(frame.pixels);
        allocator.destroy(frame);
    }
    gifFeed(frame);
}

// ---- UI 线程事件 -----------------------------------------------------------

fn handleUiEvent(data: ?*anyopaque) callconv(.c) void {
    const event: *UiEvent = @ptrCast(@alignCast(data orelse return));
    const allocator = std.heap.c_allocator;
    defer allocator.destroy(event);
    if (!engine.active or event.gen != engine.gen) return;
    switch (event.kind) {
        .capture_started => {
            if (engine.finishing) return;
            if (!engine.running) {
                engine.running = true;
                std.log.info("录屏采集已开始", .{});
            }
            if (engine.listener.onStarted) |callback| callback(engine.listener.ctx);
        },
        .capture_interrupted => {
            if (engine.finishing) return;
            std.log.warn("录屏采集被系统结束 code={d}，收尾保存已有内容", .{event.code});
            requestFinish(false, true);
        },
        .capture_error => {
            if (engine.finishing) return;
            std.log.err("录屏采集错误 code={d}", .{event.code});
            engine.failed.store(true, .release);
            requestFinish(false, true);
        },
        .finalized => {
            if (!engine.finishing) return;
            if (engine.finalize_thread) |thread| {
                thread.join();
                engine.finalize_thread = null;
            }
            notifyFinished(engine.final_ok);
        },
        .probe_stop => {
            std.log.info("录屏到达自动停止时间，停止并保存", .{});
            requestFinish(false, false);
        },
    }
}

// 触发收尾。discard 为真时丢弃临时文件；interrupted 表示采集被系统结束。
fn requestFinish(discard: bool, interrupted: bool) void {
    if (!engine.active or engine.finishing) return;
    if (!engine.running) {
        std.log.warn("录屏尚未开始采集就请求结束", .{});
        if (engine.mode == .gif) cleanupGif() else cleanupMp4();
        notifyFinished(false);
        return;
    }
    engine.finishing = true;
    engine.discard = discard or engine.failed.load(.acquire);
    if (interrupted) engine.interrupted = true;
    if (engine.mode == .gif) {
        finalizeGif(engine.discard);
        return;
    }
    const thread = std.Thread.spawn(.{}, finalizeMp4Thread, .{}) catch {
        std.log.err("录屏收尾线程创建失败", .{});
        engine.failed.store(true, .release);
        cleanupMp4();
        notifyFailed("录屏收尾线程创建失败");
        return;
    };
    engine.finalize_thread = thread;
}

// ---- 验证入口与后台线程 ----------------------------------------------------

fn probeTimer(gen: u32) void {
    var waited: u64 = 0;
    while (waited < probe_duration_ms) {
        sleepMs(50);
        waited += 50;
        if (active_gen.load(.acquire) != gen) return;
    }
    std.log.info("recordProbe 到达录制时长", .{});
    postEvent(gen, .probe_stop, 0);
}

fn probeStarted(_: ?*anyopaque) callconv(.c) void {
    std.log.info("recordProbe 采集已开始", .{});
}

fn probeFinished(_: ?*anyopaque, ok: bool, path: [*:0]const u8) callconv(.c) void {
    if (ok) {
        const bytes = if (engine.final_len != 0) statSize(engine.final_path[0..engine.final_len]) else 0;
        std.log.info("recordProbe 完成：path={s} bytes={d}", .{ path, bytes });
    } else {
        std.log.err("recordProbe 结束但保存失败", .{});
    }
}

fn probeFailed(_: ?*anyopaque, message: [*:0]const u8) callconv(.c) void {
    std.log.err("recordProbe 失败：{s}", .{message});
}

fn statSize(path: []const u8) u64 {
    // 只读打开再 lseek 求长度，不依赖 stat 结构体布局。
    var buf: [state.max_path]u8 = undefined;
    if (path.len >= buf.len) return 0;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    const fd = open(toCString(buf[0 .. path.len + 1]), 0, 0);
    if (fd < 0) return 0;
    defer _ = close(fd);
    const end = lseek(fd, 0, seek_end);
    return if (end > 0) @intCast(end) else 0;
}

// ---- 对外接口（UI 线程）---------------------------------------------------

// 建立录屏会话（还没有开始采集）：由 record_ui 在 record_start 钩子里调用。
pub fn beginSession(display_id: u64, region: types.Rect, listener: Listener) bool {
    if (engine.active) {
        std.log.err("已有录屏会话在进行", .{});
        return false;
    }
    if (region.width() < 16 or region.height() < 16) {
        std.log.err("录屏区域太小 {d}x{d}", .{ region.width(), region.height() });
        return false;
    }
    engine.gen +%= 1;
    const next_gen = engine.gen;
    engine.active = true;
    engine.running = false;
    engine.finishing = false;
    engine.display_id = display_id;
    engine.region = region;
    engine.listener = listener;
    engine.discard = false;
    engine.interrupted = false;
    engine.probe = false;
    engine.failed.store(false, .release);
    engine.eos.store(false, .release);
    engine.written_samples.store(0, .release);
    engine.first_pts_seen = false;
    engine.final_len = 0;
    engine.temp_len = 0;
    active_gen.store(next_gen, .release);
    return true;
}

// 开始采集与编码。as_gif 取核心控制条的当前格式；fps 与 bitrate 也取自控制条。
pub fn startCapture(as_gif: bool, fps: i32, bitrate: u32) bool {
    if (!engine.active or engine.running or engine.finishing) {
        std.log.err("录屏会话状态不允许开始采集", .{});
        return false;
    }
    if (fps <= 0) return failStart("帧率非法");
    if (!as_gif and bitrate == 0) return failStart("码率非法");
    engine.mode = if (as_gif) .gif else .mp4;
    engine.fps = fps;
    engine.bitrate = if (as_gif) 0 else bitrate;
    engine.ext = if (as_gif) "gif" else "mp4";
    if (!resolveOutputDir()) return failStart("输出目录不可用");
    if (!buildStem()) return failStart("文件名主干生成失败");
    if (!buildTempPath()) return failStart("临时文件路径生成失败");
    const ok = if (as_gif) startGif() else startMp4();
    if (!ok) {
        if (as_gif) cleanupGif() else cleanupMp4();
        std.log.err("录屏启动失败，清理资源", .{});
        resetEngine();
        return false;
    }
    engine.running = true;
    std.log.info("录屏采集已启动 displayId={d} region=[{d},{d},{d},{d}] {s} fps={d} bitrate={d}", .{
        engine.display_id, engine.region.left, engine.region.top, engine.region.right, engine.region.bottom,
        if (as_gif) "gif" else "mp4", fps, engine.bitrate,
    });
    return true;
}

// 暂停或继续采集；返回系统调用是否成功。
pub fn setPaused(paused: bool) bool {
    if (!engine.active or !engine.running or engine.finishing) return false;
    const capture = engine.capture orelse return false;
    const ret = if (paused) OH_AVScreenCapture_PauseScreenCapture(capture) else OH_AVScreenCapture_ResumeScreenCapture(capture);
    if (ret != 0) {
        std.log.err("录屏{s}失败 ret={d}", .{ if (paused) "暂停" else "继续", ret });
        return false;
    }
    if (engine.mode == .gif) {
        const now = nowMs();
        if (paused) {
            engine.gif_pause_started_ms = now;
        } else if (engine.gif_pause_started_ms > 0) {
            engine.gif_pause_total_ms += now - engine.gif_pause_started_ms;
            engine.gif_pause_started_ms = 0;
        }
    }
    return true;
}

// 请求停止并保存；discard 为真时丢弃临时文件。
pub fn finish(discard: bool) void {
    if (!engine.active) {
        std.log.warn("没有录屏会话却收到结束请求", .{});
        return;
    }
    requestFinish(discard, false);
}

pub fn active() bool {
    return engine.active;
}

pub fn running() bool {
    return engine.active and engine.running and !engine.finishing;
}

pub fn fileBytes() u64 {
    return tempFileBytes();
}

// 设备验证入口：真实走采集→编码→封装→保存链路，固定录制 5 秒后自动收尾。
pub fn probe(display_id: u64, left: i32, top: i32, right: i32, bottom: i32, gif: bool) bool {
    if (!state.runtime.started) {
        std.log.err("recordProbe: 核心未启动", .{});
        return false;
    }
    if (left < 0 or top < 0 or right <= left or bottom <= top) {
        std.log.err("recordProbe: 区域非法 [{d},{d},{d},{d}]", .{ left, top, right, bottom });
        return false;
    }
    const region = types.Rect{ .left = left, .top = top, .right = right, .bottom = bottom };
    const listener = Listener{ .ctx = null, .onStarted = probeStarted, .onFinished = probeFinished, .onFailed = probeFailed };
    if (!beginSession(display_id, region, listener)) return false;
    engine.probe = true;
    const gen = engine.gen;
    if (!startCapture(gif, probe_fps, probe_bitrate)) return false;
    const thread = std.Thread.spawn(.{}, probeTimer, .{gen}) catch {
        std.log.err("recordProbe 定时线程创建失败", .{});
        finish(true);
        return false;
    };
    engine.probe_thread = thread;
    std.log.info("recordProbe 已启动 displayId={d} region=[{d},{d},{d},{d}] gif={}", .{ display_id, left, top, right, bottom, gif });
    return true;
}

// 关闭进程时停掉采集（platform.stop 调用）。
pub fn shutdown() void {
    if (!engine.active) return;
    if (engine.finishing) {
        if (engine.finalize_thread) |thread| {
            thread.join();
            engine.finalize_thread = null;
        }
        notifyFinished(engine.final_ok);
        return;
    }
    if (engine.running) {
        engine.finishing = true;
        engine.discard = true;
        if (engine.mode == .gif) {
            finalizeGif(true);
        } else {
            cleanupMp4();
            notifyFinished(false);
        }
        return;
    }
    if (engine.mode == .gif) cleanupGif() else cleanupMp4();
    resetEngine();
}

// 取消会话：还没开始采集时直接释放引擎；已经开始的走正常收尾。
pub fn cancel() void {
    if (!engine.active) return;
    if (engine.finishing) return;
    if (engine.running) {
        requestFinish(true, false);
        return;
    }
    if (engine.mode == .gif) cleanupGif() else cleanupMp4();
    resetEngine();
}
