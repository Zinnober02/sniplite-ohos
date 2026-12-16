//
// pixelmap.zig
//
// PixelMap 读取：统一处理行距、通道顺序与 alpha 预乘，输出 BGRA。
//

const std = @import("std");

const pixel_format_rgba_8888: i32 = 3;
const pixel_format_bgra_8888: i32 = 4;
const pixel_alpha_opaque: i32 = 1;
const pixel_alpha_unpremul: i32 = 3;

extern "c" fn OH_PixelmapImageInfo_Create(info: *?*anyopaque) c_int;
extern "c" fn OH_PixelmapImageInfo_Release(info: ?*anyopaque) c_int;
extern "c" fn OH_PixelmapNative_GetImageInfo(pixelmap: ?*anyopaque, info: ?*anyopaque) c_int;
extern "c" fn OH_PixelmapImageInfo_GetWidth(info: ?*anyopaque, width: *u32) c_int;
extern "c" fn OH_PixelmapImageInfo_GetHeight(info: ?*anyopaque, height: *u32) c_int;
extern "c" fn OH_PixelmapImageInfo_GetRowStride(info: ?*anyopaque, stride: *u32) c_int;
extern "c" fn OH_PixelmapImageInfo_GetPixelFormat(info: ?*anyopaque, format: *i32) c_int;
extern "c" fn OH_PixelmapImageInfo_GetAlphaType(info: ?*anyopaque, alpha: *i32) c_int;
extern "c" fn OH_PixelmapNative_ReadPixels(pixelmap: ?*anyopaque, dest: [*]u8, size: *usize) c_int;

pub const Image = struct { pixels: []u32, width: i32, height: i32 };

fn normalize(value: u32, swap_channels: bool, force_opaque: bool, unpremul: bool) u32 {
    var red = value & 0xFF;
    const green = (value >> 8) & 0xFF;
    var blue = (value >> 16) & 0xFF;
    var alpha = (value >> 24) & 0xFF;
    if (swap_channels) {
        const temp = red;
        red = blue;
        blue = temp;
    }
    if (force_opaque) alpha = 255;
    if (unpremul and alpha != 255 and alpha != 0) {
        red = (red * alpha + 127) / 255;
        blue = (blue * alpha + 127) / 255;
    }
    const green_out = if (unpremul and alpha != 255 and alpha != 0) (green * alpha + 127) / 255 else green;
    return (alpha << 24) | (red << 16) | (green_out << 8) | blue;
}

// 读出一张 BGRA 图像；调用方负责释放 pixels。
pub fn read(pixelmap: ?*anyopaque, allocator: std.mem.Allocator, max_dimension: u32) ?Image {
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
    var alpha_type: i32 = 0;
    if (OH_PixelmapImageInfo_GetWidth(info, &width) != 0 or
        OH_PixelmapImageInfo_GetHeight(info, &height) != 0 or
        OH_PixelmapImageInfo_GetPixelFormat(info, &format) != 0 or
        OH_PixelmapImageInfo_GetAlphaType(info, &alpha_type) != 0)
    {
        std.log.err("读取 PixelMap 信息字段失败", .{});
        return null;
    }
    _ = OH_PixelmapImageInfo_GetRowStride(info, &row_stride);
    if (width == 0 or height == 0 or width > max_dimension or height > max_dimension) {
        std.log.err("PixelMap 尺寸非法：{d}x{d}", .{ width, height });
        return null;
    }
    if (format != pixel_format_bgra_8888 and format != pixel_format_rgba_8888) {
        std.log.err("不支持的 PixelMap 像素格式 {d}", .{format});
        return null;
    }
    const row_bytes: usize = @as(usize, width) * 4;
    const stride_bytes: usize = if (row_stride < row_bytes) row_bytes else (@as(usize, row_stride) + 3) & ~@as(usize, 3);
    const swap_channels = format == pixel_format_rgba_8888;
    const force_opaque = alpha_type == pixel_alpha_opaque;
    const unpremul = alpha_type == pixel_alpha_unpremul;
    const count: usize = @as(usize, width) * @as(usize, height);
    const pixels = allocator.alloc(u32, count) catch {
        std.log.err("分配 PixelMap 像素缓冲失败：{d}x{d}", .{ width, height });
        return null;
    };
    errdefer allocator.free(pixels);
    if (stride_bytes == row_bytes) {
        var size: usize = row_bytes * @as(usize, height);
        if (OH_PixelmapNative_ReadPixels(pixelmap, @ptrCast(pixels.ptr), &size) != 0) {
            std.log.err("OH_PixelmapNative_ReadPixels 失败（缓冲 {d} 字节）", .{size});
            allocator.free(pixels);
            return null;
        }
        for (pixels) |*pixel| pixel.* = normalize(pixel.*, swap_channels, force_opaque, unpremul);
        return .{ .pixels = pixels, .width = @intCast(width), .height = @intCast(height) };
    }
    const stride_pixels: usize = stride_bytes / 4;
    const raw = allocator.alloc(u32, stride_pixels * @as(usize, height)) catch {
        std.log.err("分配 PixelMap 行缓冲失败：{d} 字节", .{stride_bytes * height});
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
    const w: usize = width;
    const h: usize = height;
    for (0..h) |y| {
        for (0..w) |x| {
            pixels[y * w + x] = normalize(raw[y * stride_pixels + x], swap_channels, force_opaque, unpremul);
        }
    }
    std.log.info("PixelMap {d}x{d} 行距 {d} 字节 格式 {d}", .{ width, height, row_stride, format });
    return .{ .pixels = pixels, .width = @intCast(width), .height = @intCast(height) };
}