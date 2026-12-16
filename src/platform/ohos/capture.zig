//
// capture.zig
//
// 冻结帧抓屏：对每个活着的屏幕调 OH_NativeDisplayManager_CaptureScreenPixelmap 取一帧，
// 读成预乘 BGRA 放在会话缓冲里。覆盖层、取色片与截图读取都从这份冻结帧拿像素，
// 不再采实时屏幕。每屏还负责向 ArkTS 申请覆盖窗（createWindow op）并在结束时销毁。
//

const std = @import("std");
const types = @import("sniplite_types");
const state = @import("state.zig");

const gpa = std.heap.c_allocator;

// 捕获失败时询问核心：去掉这个屏幕会不会截断请求（贴图、滚动、录屏要用）。
extern "c" fn snip_core_capture_requires(bounds: types.Rect) bool;

// ---- OH_NativeDisplayManager 与 PixelMap ----------------------------------

const DisplayHdrFormat = extern struct { count: u32, formats: ?[*]u32 };
const DisplayColorSpace = extern struct { count: u32, spaces: ?[*]u32 };

const DisplayInfo = extern struct {
    id: u32,
    name: [33]u8,
    is_alive: bool,
    width: i32,
    height: i32,
    physical_width: i32,
    physical_height: i32,
    refresh_rate: u32,
    available_width: u32,
    available_height: u32,
    density_dpi: f32,
    density_pixels: f32,
    scaled_density: f32,
    x_dpi: f32,
    y_dpi: f32,
    rotation: c_int,
    display_state: c_int,
    orientation: c_int,
    hdr_format: ?*DisplayHdrFormat,
    color_space: ?*DisplayColorSpace,
};

const DisplaysInfo = extern struct {
    count: u32,
    displays: [*]DisplayInfo,
};

extern "c" fn OH_NativeDisplayManager_CreateAllDisplays(all: *?*DisplaysInfo) c_int;
extern "c" fn OH_NativeDisplayManager_DestroyAllDisplays(all: ?*DisplaysInfo) void;
extern "c" fn OH_NativeDisplayManager_CaptureScreenPixelmap(display_id: u32, pixelmap: *?*anyopaque) c_int;
extern "c" fn OH_NativeDisplayManager_GetDisplayPosition(display_id: u64, x: *i32, y: *i32) c_int;

// 图像框架的 PixelMap：只用到读像素与尺寸这几件。
extern "c" fn OH_PixelmapImageInfo_Create(info: *?*anyopaque) c_int;
extern "c" fn OH_PixelmapImageInfo_Release(info: ?*anyopaque) c_int;
extern "c" fn OH_PixelmapNative_GetImageInfo(pixelmap: ?*anyopaque, info: ?*anyopaque) c_int;
extern "c" fn OH_PixelmapImageInfo_GetWidth(info: ?*anyopaque, width: *u32) c_int;
extern "c" fn OH_PixelmapImageInfo_GetHeight(info: ?*anyopaque, height: *u32) c_int;
extern "c" fn OH_PixelmapImageInfo_GetRowStride(info: ?*anyopaque, stride: *u32) c_int;
extern "c" fn OH_PixelmapImageInfo_GetPixelFormat(info: ?*anyopaque, format: *i32) c_int;
extern "c" fn OH_PixelmapNative_ReadPixels(pixelmap: ?*anyopaque, dest: [*]u8, size: *usize) c_int;
extern "c" fn OH_PixelmapNative_Release(pixelmap: ?*anyopaque) c_int;

const pixel_format_rgba_8888: i32 = 3;
const pixel_format_bgra_8888: i32 = 4;
const display_manager_ok: c_int = 0;
const display_manager_no_permission: c_int = 201;

// ---- 会话状态 -------------------------------------------------------------

const Frame = struct {
    display_id: u32,
    bounds: types.Rect,
    width: i32,
    height: i32,
    scale: f32,
    pixels: []u32,
    overlay_window: u32 = 0,
};

var frames: [types.MAX_DISPLAYS]Frame = undefined;

var frame_count: usize = 0;

// 覆盖窗请求的会话编号：答复可能晚于 capture_end 到达，按编号识别过期请求并通知销毁窗口。
var overlay_generation: u32 = 0;
const overlay_index_bits: u5 = 8;
const overlay_index_mask: usize = (1 << overlay_index_bits) - 1;

pub fn count() usize {
    return frame_count;
}

pub fn displayId(index: usize) ?u32 {
    if (index >= frame_count) return null;
    return frames[index].display_id;
}

pub fn displayIndexForId(id: u32) ?i32 {
    var i: usize = 0;
    while (i < frame_count) : (i += 1) {
        if (frames[i].display_id == id) return @intCast(i);
    }
    return null;
}

pub fn bounds(index: usize) ?types.Rect {
    if (index >= frame_count) return null;
    return frames[index].bounds;
}


pub fn framePixels(index: usize) ?[]const u32 {
    if (index >= frame_count) return null;
    return frames[index].pixels;
}

pub const FrameSize = struct { width: i32, height: i32 };

pub fn frameSize(index: usize) ?FrameSize {
    if (index >= frame_count) return null;
    return .{ .width = frames[index].width, .height = frames[index].height };
}

// ---- 抓屏 -----------------------------------------------------------------

const Candidate = struct { id: u32, left: i32, top: i32, width: i32, height: i32, scale: f32 };

// 把抓到的像素读成预乘 BGRA：PixelMap 若是 RGBA_8888 就交换红蓝。
fn readPixelmap(pixelmap: ?*anyopaque, allocator: std.mem.Allocator) ?struct { pixels: []u32, width: i32, height: i32 } {
    var info: ?*anyopaque = null;
    if (OH_PixelmapImageInfo_Create(&info) != 0 or info == null) {
        std.log.err("OH_PixelmapImageInfo_Create 失败", .{});
        return null;
    }
    defer _ = OH_PixelmapImageInfo_Release(info);
    if (OH_PixelmapNative_GetImageInfo(pixelmap, info) != 0) {
        std.log.err("OH_PixelmapNative_GetImageInfo 失败", .{});
        return null;
    }
    var width: u32 = 0;
    var height: u32 = 0;
    var row_stride: u32 = 0;
    var format: i32 = 0;
    _ = OH_PixelmapImageInfo_GetWidth(info, &width);
    _ = OH_PixelmapImageInfo_GetHeight(info, &height);
    _ = OH_PixelmapImageInfo_GetRowStride(info, &row_stride);
    _ = OH_PixelmapImageInfo_GetPixelFormat(info, &format);
    if (width == 0 or height == 0) {
        std.log.err("PixelMap 尺寸为 0", .{});
        return null;
    }
    if (format != pixel_format_rgba_8888 and format != pixel_format_bgra_8888) {
        std.log.err("不支持的 PixelMap 像素格式 {d}", .{format});
        return null;
    }
    // rowStride 是字节数：小于 width 乘 4 时按 width 紧凑排。
    const min_bytes: usize = @as(usize, width) * 4;
    const stride_bytes: usize = if (row_stride <= min_bytes) min_bytes else (row_stride + 3) & ~@as(usize, 3);
    const stride_pixels: usize = stride_bytes / 4;
    std.log.info("PixelMap {d}x{d} 行距 {d} 字节 格式 {d}", .{ width, height, row_stride, format });
    const swap_channels = format == pixel_format_rgba_8888;
    const pixels = allocator.alloc(u32, @as(usize, width) * @as(usize, height)) catch {
        std.log.err("分配冻结帧缓冲失败：{d}x{d}", .{ width, height });
        return null;
    };
    // 行距紧凑时直接读进冻结帧缓冲，省掉临时缓冲与一次整屏拷贝。
    if (stride_pixels == width) {
        var size: usize = stride_bytes * @as(usize, height);
        if (OH_PixelmapNative_ReadPixels(pixelmap, @ptrCast(pixels.ptr), &size) != 0) {
            std.log.err("OH_PixelmapNative_ReadPixels 失败（缓冲 {d} 字节）", .{size});
            allocator.free(pixels);
            return null;
        }
        if (swap_channels) {
            for (pixels) |*pixel| {
                const r = pixel.* & 0xFF;
                const g = (pixel.* >> 8) & 0xFF;
                const b = (pixel.* >> 16) & 0xFF;
                const a = (pixel.* >> 24) & 0xFF;
                pixel.* = (a << 24) | (r << 16) | (g << 8) | b;
            }
        }
        return .{ .pixels = pixels, .width = @intCast(width), .height = @intCast(height) };
    }
    const raw = allocator.alloc(u32, stride_pixels * @as(usize, height)) catch {
        std.log.err("分配抓屏缓冲失败：{d} 字节", .{stride_bytes * height});
        allocator.free(pixels);
        return null;
    };
    defer allocator.free(raw);
    var size: usize = stride_bytes * @as(usize, height);
    if (OH_PixelmapNative_ReadPixels(pixelmap, @ptrCast(raw.ptr), &size) != 0) {
        std.log.err("OH_PixelmapNative_ReadPixels 失败（缓冲 {d} 字节）", .{size});
        allocator.free(pixels);
        return null;
    }
    var row: usize = 0;
    while (row < height) : (row += 1) {
        const src = raw[row * stride_pixels ..][0..width];
        const dst = pixels[row * width ..][0..width];
        if (swap_channels) {
            for (src, dst) |pixel, *out| {
                const r = pixel & 0xFF;
                const g = (pixel >> 8) & 0xFF;
                const b = (pixel >> 16) & 0xFF;
                const a = (pixel >> 24) & 0xFF;
                out.* = (a << 24) | (r << 16) | (g << 8) | b;
            }
        } else {
            @memcpy(dst, src);
        }
    }
    return .{ .pixels = pixels, .width = @intCast(width), .height = @intCast(height) };
}

// 覆盖窗建好之后的路由：把 windowId 记到对应屏幕。
fn overlayCreated(ok: bool, json: []const u8, ctx: ?*anyopaque) void {
    const raw = @intFromPtr(ctx orelse return);
    const index = raw & overlay_index_mask;
    const generation: u32 = @intCast(raw >> overlay_index_bits);
    if (!ok) {
        std.log.err("屏幕 {d}: 建覆盖窗被拒绝：{s}", .{ index, json });
        return;
    }
    const window_id = state.replyWindowId(json) orelse {
        std.log.err("屏幕 {d}: 覆盖窗答复里没有合法的 windowId：{s}", .{ index, json });
        return;
    };
    if (generation != overlay_generation or index >= frame_count) {
        std.log.warn("屏幕 {d}: 覆盖窗答复到达时会话已经结束，销毁晚到的窗口 {d}", .{ index, window_id });
        if (!state.sendDestroyWindow(window_id, null, null)) {
            std.log.err("屏幕 {d}: 发不出晚到覆盖窗的 destroyWindow op", .{index});
        }
        return;
    }
    frames[index].overlay_window = window_id;
    state.display_infos[index].overlay_window_id = frames[index].overlay_window;
    std.log.info("屏幕 {d}: 覆盖窗 windowId={d}", .{ index, frames[index].overlay_window });
}

// 申请每屏一个覆盖窗（ArkTS 用独立子窗承载）；窗口的 surface 稍后由 ArkTS 经 attachSurface 交来。
fn requestOverlays() void {
    overlay_generation +%= 1;
    if (overlay_generation == 0) overlay_generation = 1;
    var index: usize = 0;
    while (index < frame_count) : (index += 1) {
        const request_key: usize = (@as(usize, overlay_generation) << overlay_index_bits) | index;
        if (!state.sendCreateWindow("overlay", frames[index].display_id, null, true, true, overlayCreated, @ptrFromInt(request_key))) {
            std.log.err("屏幕 {d}: 发不出 createWindow op", .{index});
        }
    }
}

pub fn begin(out_displays: *types.DisplayList) bool {
    if (frame_count != 0) {
        std.log.warn("capture_begin: 上一次抓屏没有结束，先释放", .{});
        end();
    }
    var all: ?*DisplaysInfo = null;
    const listed = OH_NativeDisplayManager_CreateAllDisplays(&all);
    if (listed != display_manager_ok or all == null) {
        std.log.err("OH_NativeDisplayManager_CreateAllDisplays 失败：{d}", .{listed});
        return false;
    }
    defer OH_NativeDisplayManager_DestroyAllDisplays(all);
    const info = all.?;
    std.log.info("CreateAllDisplays：{d} 个屏幕", .{info.count});
    var candidates: [types.MAX_DISPLAYS]Candidate = undefined;
    var candidate_count: usize = 0;
    var i: usize = 0;
    while (i < info.count and candidate_count < candidates.len) : (i += 1) {
        const display = info.displays[i];
        if (!display.is_alive or display.width <= 0 or display.height <= 0) continue;
        var x: i32 = 0;
        var y: i32 = 0;
        const positioned = OH_NativeDisplayManager_GetDisplayPosition(display.id, &x, &y);
        if (positioned != display_manager_ok) {
            std.log.warn("屏幕 {d}: 取不到位置（{d}），按原点处理", .{ display.id, positioned });
            x = 0;
            y = 0;
        }
        candidates[candidate_count] = .{
            .id = display.id,
            .left = x,
            .top = y,
            .width = display.width,
            .height = display.height,
            .scale = state.uiScale(),
        };
        candidate_count += 1;
    }
    if (candidate_count == 0) {
        std.log.err("没有找到可用的屏幕", .{});
        return false;
    }
    // 主屏排在最前（核心默认把第 0 个当活动屏幕），其余按位置排序。
    const primary = state.defaultDisplay();
    var k: usize = 1;
    while (k < candidate_count) : (k += 1) {
        var m: usize = k;
        while (m > 0) : (m -= 1) {
            const a = candidates[m - 1];
            const b = candidates[m];
            const a_primary = a.id == primary.id;
            const b_primary = b.id == primary.id;
            const ordered = if (a_primary != b_primary)
                a_primary
            else if (a.top != b.top)
                a.top < b.top
            else
                a.left <= b.left;
            if (ordered) break;
            candidates[m - 1] = b;
            candidates[m] = a;
        }
    }
    var captured: usize = 0;
    var missing = false;
    for (candidates[0..candidate_count]) |candidate| {
        var pixelmap: ?*anyopaque = null;
        std.log.info("屏幕 {d}: 开始抓屏（{d}x{d} @ {d},{d}）", .{ candidate.id, candidate.width, candidate.height, candidate.left, candidate.top });
        const result = OH_NativeDisplayManager_CaptureScreenPixelmap(candidate.id, &pixelmap);
        if (result != display_manager_ok or pixelmap == null) {
            if (result == display_manager_no_permission) {
                std.log.err("屏幕 {d}: 没有 CUSTOM_SCREEN_CAPTURE 权限，抓屏被拒绝", .{candidate.id});
            } else {
                std.log.err("屏幕 {d}: CaptureScreenPixelmap 失败：{d}", .{ candidate.id, result });
            }
            const area = types.Rect{
                .left = candidate.left,
                .top = candidate.top,
                .right = candidate.left + candidate.width,
                .bottom = candidate.top + candidate.height,
            };
            if (snip_core_capture_requires(area)) missing = true;
            continue;
        }
        defer _ = OH_PixelmapNative_Release(pixelmap);
        std.log.info("屏幕 {d}: PixelMap 已取到，开始读像素", .{candidate.id});
        const decoded = readPixelmap(pixelmap, gpa) orelse {
            const area = types.Rect{
                .left = candidate.left,
                .top = candidate.top,
                .right = candidate.left + candidate.width,
                .bottom = candidate.top + candidate.height,
            };
            if (snip_core_capture_requires(area)) missing = true;
            continue;
        };
        if (decoded.width != candidate.width or decoded.height != candidate.height) {
            std.log.warn("屏幕 {d}: 抓屏尺寸 {d}x{d} 与屏幕信息 {d}x{d} 不一致，按抓屏结果登记", .{ candidate.id, decoded.width, decoded.height, candidate.width, candidate.height });
        }
        const screen_bounds = types.Rect{
            .left = candidate.left,
            .top = candidate.top,
            .right = candidate.left + decoded.width,
            .bottom = candidate.top + decoded.height,
        };
        frames[captured] = .{
            .display_id = candidate.id,
            .bounds = screen_bounds,
            .width = decoded.width,
            .height = decoded.height,
            .scale = candidate.scale,
            .pixels = decoded.pixels,
        };
        out_displays.displays[captured] = .{
            .display_id = @intCast(candidate.id),
            .bounds = screen_bounds,
            .scale_factor = candidate.scale,
            .pixel_width = decoded.width,
            .pixel_height = decoded.height,
            .stride_pixels = decoded.width,
            .pixels_bgra = null,
            .native_texture = null,
            .is_hdr = false,
        };
        state.setDisplayInfo(captured, .{
            .id = candidate.id,
            .scale = candidate.scale,
            .width = decoded.width,
            .height = decoded.height,
            .left = candidate.left,
            .top = candidate.top,
        });
        captured += 1;
    }
    if (captured == 0 or missing) {
        if (captured == 0) std.log.err("所有屏幕都抓屏失败", .{}) else std.log.err("抓屏缺少核心需要的屏幕，放弃本次会话", .{});
        var index: usize = 0;
        while (index < captured) : (index += 1) gpa.free(frames[index].pixels);
        return false;
    }
    frame_count = captured;
    out_displays.count = @intCast(captured);
    std.log.info("抓屏完成：{d} 个屏幕", .{captured});
    requestOverlays();
    std.log.info("覆盖窗请求已发出", .{});
    return true;
}

pub fn mapCpu(display_index: i32, display: *types.Display) bool {
    if (display_index < 0 or @as(usize, @intCast(display_index)) >= frame_count) {
        std.log.err("capture_map_cpu: 屏幕序号 {d} 越界", .{display_index});
        return false;
    }
    const frame = &frames[@intCast(display_index)];
    display.pixels_bgra = frame.pixels.ptr;
    display.stride_pixels = frame.width;
    display.pixel_width = frame.width;
    display.pixel_height = frame.height;
    return true;
}

// 从冻结帧读一个矩形到紧密排列的行（取色片与截图输出的共同入口）。
fn readRect(display_index: i32, rect: types.Rect, pixels: [*]u32, limit_width: i32, limit_height: i32) bool {
    if (display_index < 0 or @as(usize, @intCast(display_index)) >= frame_count) return false;
    const frame = &frames[@intCast(display_index)];
    const width = rect.width();
    const height = rect.height();
    if (width <= 0 or height <= 0) return false;
    if (width > limit_width or height > limit_height) return false;
    if (rect.left < 0 or rect.top < 0 or rect.right > frame.width or rect.bottom > frame.height) return false;
    const w: usize = @intCast(width);
    var row: i32 = 0;
    while (row < height) : (row += 1) {
        const src = frame.pixels.ptr + @as(usize, @intCast(rect.top + row)) * @as(usize, @intCast(frame.width)) + @as(usize, @intCast(rect.left));
        const dst = pixels + @as(usize, @intCast(row)) * w;
        @memcpy(dst[0..w], src[0..w]);
    }
    return true;
}

pub fn read(display_index: i32, rect: types.Rect, pixels: [*]u32) bool {
    return readRect(display_index, rect, pixels, 1 << 20, 1 << 20);
}

// 取色片只读冻结帧，最多 25 x 19。
pub fn pickerSample(display_index: i32, rect: types.Rect, pixels: [*]u32) bool {
    return readRect(display_index, rect, pixels, 25, 19);
}

pub fn end() void {
    overlay_generation +%= 1;
    if (overlay_generation == 0) overlay_generation = 1;
    var index: usize = 0;
    while (index < frame_count) : (index += 1) {
        if (frames[index].overlay_window != 0) {
            if (!state.sendDestroyWindow(frames[index].overlay_window, null, null)) {
                std.log.warn("屏幕 {d}: 发不出 destroyWindow op", .{index});
            }
        }
        gpa.free(frames[index].pixels);
        frames[index] = undefined;
    }
    frame_count = 0;
    // 显示登记表留着：长截图的 long_capture_start、贴图、录制与窗口识别都要在
    // capture_end 之后按 display_index 查物理屏编号、尺寸与缩放。这里只把已经
    // 销毁的覆盖窗编号清掉，下次 capture_begin 枚举时会覆盖其余字段。
    for (&state.display_infos) |*info| info.overlay_window_id = 0;
}

comptime {
    // id、name[33]、isAlive 之后是 width；偏移必须与 SDK 头文件一致。
    if (@offsetOf(DisplayInfo, "width") != 40) @compileError("NativeDisplayManager_DisplayInfo 的 width 偏移不是 40");
}
