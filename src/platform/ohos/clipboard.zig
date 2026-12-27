//
// clipboard.zig
//
// 系统剪贴板读写：OH_Pasteboard（libpasteboard.so）与 UDMF（libudmf.so）。
// 写入不需要权限；读取需要受限权限 ohos.permission.READ_PASTEBOARD，未授权时
// OH_Pasteboard_GetData 返回空，这里显式失败并写 hilog。
//

const std = @import("std");
const state = @import("state.zig");
const pixelmap_io = @import("pixelmap.zig");

const Pasteboard = opaque {};
const UdmfData = opaque {};
const UdmfRecord = opaque {};
const UdsPlainText = opaque {};
const UdsPixelMap = opaque {};
const UdsFileUri = opaque {};
pub const PixelmapNative = opaque {};
const PixelmapOptions = opaque {};
const ImageSource = opaque {};
const DecodingOptions = opaque {};

extern "c" fn OH_Pasteboard_Create() ?*Pasteboard;
extern "c" fn OH_Pasteboard_Destroy(pasteboard: ?*Pasteboard) void;
extern "c" fn OH_Pasteboard_GetData(pasteboard: ?*Pasteboard, status: *c_int) ?*UdmfData;
extern "c" fn OH_Pasteboard_SetData(pasteboard: ?*Pasteboard, data: ?*UdmfData) c_int;
extern "c" fn OH_Pasteboard_HasData(pasteboard: ?*Pasteboard) bool;
extern "c" fn OH_Pasteboard_HasType(pasteboard: ?*Pasteboard, kind: [*:0]const u8) bool;
extern "c" fn OH_UdmfData_Create() ?*UdmfData;
extern "c" fn OH_UdmfData_Destroy(data: ?*UdmfData) void;
extern "c" fn OH_UdmfData_AddRecord(data: ?*UdmfData, record: ?*UdmfRecord) c_int;
extern "c" fn OH_UdmfData_GetPrimaryPlainText(data: ?*UdmfData, plain_text: ?*UdsPlainText) c_int;
extern "c" fn OH_UdmfData_GetRecordCount(data: ?*UdmfData) c_int;
extern "c" fn OH_UdmfData_GetRecord(data: ?*UdmfData, index: c_uint) ?*UdmfRecord;
extern "c" fn OH_UdmfRecord_Create() ?*UdmfRecord;
extern "c" fn OH_UdmfRecord_Destroy(record: ?*UdmfRecord) void;
extern "c" fn OH_UdmfRecord_AddPlainText(record: ?*UdmfRecord, plain_text: ?*UdsPlainText) c_int;
extern "c" fn OH_UdmfRecord_AddPixelMap(record: ?*UdmfRecord, pixel_map: ?*UdsPixelMap) c_int;
extern "c" fn OH_UdmfRecord_GetPixelMap(record: ?*UdmfRecord, pixel_map: ?*UdsPixelMap) c_int;
extern "c" fn OH_UdmfRecord_GetFileUri(record: ?*UdmfRecord, file_uri: ?*UdsFileUri) c_int;
extern "c" fn OH_UdsPlainText_Create() ?*UdsPlainText;
extern "c" fn OH_UdsPlainText_Destroy(plain_text: ?*UdsPlainText) void;
extern "c" fn OH_UdsPlainText_SetContent(plain_text: ?*UdsPlainText, content: [*:0]const u8) c_int;
extern "c" fn OH_UdsPlainText_GetContent(plain_text: ?*UdsPlainText) ?[*:0]const u8;
extern "c" fn OH_UdsPixelMap_Create() ?*UdsPixelMap;
extern "c" fn OH_UdsPixelMap_Destroy(pixel_map: ?*UdsPixelMap) void;
extern "c" fn OH_UdsPixelMap_SetPixelMap(pixel_map: ?*UdsPixelMap, pixelmap: ?*PixelmapNative) c_int;
// 第二参数是调用方提供的 OH_PixelmapNative 输出对象，函数把内部 PixelMap 写进这个对象。
extern "c" fn OH_UdsPixelMap_GetPixelMap(pixel_map: ?*UdsPixelMap, pixelmap: *PixelmapNative) void;
extern "c" fn OH_UdsFileUri_Create() ?*UdsFileUri;
extern "c" fn OH_UdsFileUri_Destroy(file_uri: ?*UdsFileUri) void;
extern "c" fn OH_UdsFileUri_GetFileUri(file_uri: ?*UdsFileUri) ?[*:0]const u8;
extern "c" fn OH_UdsFileUri_GetFileType(file_uri: ?*UdsFileUri) ?[*:0]const u8;
extern "c" fn OH_ImageSourceNative_CreateFromUri(uri: [*]u8, uri_size: usize, source: *?*ImageSource) c_int;
extern "c" fn OH_ImageSourceNative_CreatePixelmap(source: ?*ImageSource, options: ?*DecodingOptions, pixelmap: *?*PixelmapNative) c_int;
extern "c" fn OH_ImageSourceNative_Release(source: ?*ImageSource) c_int;
extern "c" fn OH_DecodingOptions_Create(options: *?*DecodingOptions) c_int;
extern "c" fn OH_DecodingOptions_SetPixelFormat(options: ?*DecodingOptions, pixel_format: i32) c_int;
extern "c" fn OH_DecodingOptions_Release(options: ?*DecodingOptions) c_int;
extern "c" fn OH_PixelmapInitializationOptions_Create(options: *?*PixelmapOptions) c_int;
extern "c" fn OH_PixelmapInitializationOptions_SetWidth(options: ?*PixelmapOptions, width: u32) c_int;
extern "c" fn OH_PixelmapInitializationOptions_SetHeight(options: ?*PixelmapOptions, height: u32) c_int;
extern "c" fn OH_PixelmapInitializationOptions_SetPixelFormat(options: ?*PixelmapOptions, pixel_format: i32) c_int;
extern "c" fn OH_PixelmapInitializationOptions_SetAlphaType(options: ?*PixelmapOptions, alpha_type: i32) c_int;
extern "c" fn OH_PixelmapInitializationOptions_Release(options: ?*PixelmapOptions) c_int;
extern "c" fn OH_PixelmapNative_CreatePixelmap(data: [*]u8, data_len: usize, options: ?*PixelmapOptions, pixelmap: *?*PixelmapNative) c_int;
extern "c" fn OH_PixelmapNative_CreateEmptyPixelmap(options: ?*PixelmapOptions, pixelmap: *?*PixelmapNative) c_int;
extern "c" fn OH_PixelmapNative_Destroy(pixelmap: *?*PixelmapNative) c_int;

const udmf_ok: c_int = 0;
const pasteboard_ok: c_int = 0;
const pixel_format_bgra_8888: i32 = 4;
const pixel_alpha_premul: i32 = 2;

// 把 text 复制成以 0 结尾的临时字节；含内嵌 NUL 的文本不能写进剪贴板。
fn nullTerminated(text: []const u8) ?[:0]u8 {
    if (text.len == 0 or std.mem.indexOfScalar(u8, text, 0) != null) return null;
    const copy = std.heap.c_allocator.allocSentinel(u8, text.len, 0) catch return null;
    @memcpy(copy[0..text.len], text);
    return copy;
}

// ---- 写入 -----------------------------------------------------------------

fn writeTextImpl(text: []const u8) bool {
    const content = nullTerminated(text) orelse {
        std.log.err("剪贴板文本为空或含内嵌 NUL，拒绝写入（{d} 字节）", .{text.len});
        return false;
    };
    defer std.heap.c_allocator.free(content);
    const pasteboard = OH_Pasteboard_Create() orelse {
        std.log.err("OH_Pasteboard_Create 失败", .{});
        return false;
    };
    defer OH_Pasteboard_Destroy(pasteboard);
    const plain = OH_UdsPlainText_Create() orelse {
        std.log.err("创建纯文本 UDS 失败", .{});
        return false;
    };
    defer OH_UdsPlainText_Destroy(plain);
    var code = OH_UdsPlainText_SetContent(plain, content.ptr);
    if (code != udmf_ok) {
        std.log.err("OH_UdsPlainText_SetContent 失败: {d}", .{code});
        return false;
    }
    const record = OH_UdmfRecord_Create() orelse {
        std.log.err("创建 UDMF 记录失败", .{});
        return false;
    };
    defer OH_UdmfRecord_Destroy(record);
    code = OH_UdmfRecord_AddPlainText(record, plain);
    if (code != udmf_ok) {
        std.log.err("OH_UdmfRecord_AddPlainText 失败: {d}", .{code});
        return false;
    }
    const data = OH_UdmfData_Create() orelse {
        std.log.err("创建 UDMF 数据失败", .{});
        return false;
    };
    defer OH_UdmfData_Destroy(data);
    code = OH_UdmfData_AddRecord(data, record);
    if (code != udmf_ok) {
        std.log.err("OH_UdmfData_AddRecord 失败: {d}", .{code});
        return false;
    }
    code = OH_Pasteboard_SetData(pasteboard, data);
    if (code != pasteboard_ok) {
        std.log.err("OH_Pasteboard_SetData(文本) 失败: {d}", .{code});
        return false;
    }
    std.log.info("剪贴板写入文本 {d} 字节", .{text.len});
    return true;
}

// 设置页字段复制与剪切共用同一套写入实现。
pub fn writeText(text: []const u8) bool {
    return writeTextImpl(text);
}

// 由 BGRA 像素（alpha 预乘）创建 PixelMap，剪贴板写入与 PNG/JPEG 编码共用。
// 行距大于宽度时先整理成紧排；调用方用 destroyPixelmap 释放，失败返回 null 并写 hilog。
pub fn createPixelmap(pixels: [*]const u32, width: i32, height: i32, stride_pixels: i32) ?*PixelmapNative {
    if (width <= 0 or height <= 0 or stride_pixels < width) {
        std.log.err("PixelMap 图像尺寸非法: {d}x{d} stride={d}", .{ width, height, stride_pixels });
        return null;
    }
    const w: usize = @intCast(width);
    const h: usize = @intCast(height);
    const stride: usize = @intCast(stride_pixels);
    var repacked: ?[]u32 = null;
    if (stride != w) {
        repacked = std.heap.c_allocator.alloc(u32, w * h) catch {
            std.log.err("PixelMap 重排缓冲分配失败: {d}x{d}", .{ w, h });
            return null;
        };
        for (0..h) |y| @memcpy(repacked.?[y * w ..][0..w], pixels[y * stride ..][0..w]);
    }
    defer if (repacked) |buffer| std.heap.c_allocator.free(buffer);
    const source: [*]const u32 = if (repacked) |buffer| buffer.ptr else pixels;
    var options: ?*PixelmapOptions = null;
    if (OH_PixelmapInitializationOptions_Create(&options) != 0 or options == null) {
        std.log.err("创建 PixelMap 选项失败", .{});
        return null;
    }
    defer _ = OH_PixelmapInitializationOptions_Release(options);
    if (OH_PixelmapInitializationOptions_SetWidth(options, @intCast(width)) != 0 or
        OH_PixelmapInitializationOptions_SetHeight(options, @intCast(height)) != 0 or
        OH_PixelmapInitializationOptions_SetPixelFormat(options, pixel_format_bgra_8888) != 0 or
        OH_PixelmapInitializationOptions_SetAlphaType(options, pixel_alpha_premul) != 0)
    {
        std.log.err("设置 PixelMap 选项失败", .{});
        return null;
    }
    var pixelmap: ?*PixelmapNative = null;
    const data_ptr: [*]u8 = @ptrCast(@constCast(source));
    const code = OH_PixelmapNative_CreatePixelmap(data_ptr, w * h * 4, options, &pixelmap);
    if (code != 0 or pixelmap == null) {
        std.log.err("OH_PixelmapNative_CreatePixelmap 失败: {d}", .{code});
        return null;
    }
    return pixelmap;
}

pub fn destroyPixelmap(pixelmap: ?*PixelmapNative) void {
    if (pixelmap == null) return;
    var handle = pixelmap;
    const code = OH_PixelmapNative_Destroy(&handle);
    if (code != 0) std.log.warn("OH_PixelmapNative_Destroy 失败: {d}", .{code});
}

fn writeImageImpl(pixels: [*]const u32, width: i32, height: i32, stride_pixels: i32) bool {
    const pixelmap = createPixelmap(pixels, width, height, stride_pixels) orelse return false;
    defer destroyPixelmap(pixelmap);
    const pasteboard = OH_Pasteboard_Create() orelse {
        std.log.err("OH_Pasteboard_Create 失败", .{});
        return false;
    };
    defer OH_Pasteboard_Destroy(pasteboard);
    const uds = OH_UdsPixelMap_Create() orelse {
        std.log.err("创建 PixelMap UDS 失败", .{});
        return false;
    };
    defer OH_UdsPixelMap_Destroy(uds);
    var code = OH_UdsPixelMap_SetPixelMap(uds, pixelmap);
    if (code != udmf_ok) {
        std.log.err("OH_UdsPixelMap_SetPixelMap 失败: {d}", .{code});
        return false;
    }
    const record = OH_UdmfRecord_Create() orelse {
        std.log.err("创建 UDMF 记录失败", .{});
        return false;
    };
    defer OH_UdmfRecord_Destroy(record);
    code = OH_UdmfRecord_AddPixelMap(record, uds);
    if (code != udmf_ok) {
        std.log.err("OH_UdmfRecord_AddPixelMap 失败: {d}", .{code});
        return false;
    }
    const data = OH_UdmfData_Create() orelse {
        std.log.err("创建 UDMF 数据失败", .{});
        return false;
    };
    defer OH_UdmfData_Destroy(data);
    code = OH_UdmfData_AddRecord(data, record);
    if (code != udmf_ok) {
        std.log.err("OH_UdmfData_AddRecord 失败: {d}", .{code});
        return false;
    }
    code = OH_Pasteboard_SetData(pasteboard, data);
    if (code != pasteboard_ok) {
        std.log.err("OH_Pasteboard_SetData(图像) 失败: {d}", .{code});
        return false;
    }
    std.log.info("剪贴板写入图像 {d}x{d}", .{ width, height });
    return true;
}

// ---- 读取：T6 的 pin_clipboard 与贴剪贴板文本调用 -------------------------

// 读取剪贴板纯文本。返回 UTF-8 字节，内存由 std.heap.c_allocator 分配，调用方用同一个
// allocator 释放；没有文本或读不到时返回 null 并写 hilog。
pub fn readText() ?[]u8 {
    const pasteboard = OH_Pasteboard_Create() orelse {
        std.log.err("OH_Pasteboard_Create 失败", .{});
        return null;
    };
    defer OH_Pasteboard_Destroy(pasteboard);
    if (!OH_Pasteboard_HasData(pasteboard)) {
        std.log.info("剪贴板没有数据，读不到文本", .{});
        return null;
    }
    var status: c_int = 0;
    const data = OH_Pasteboard_GetData(pasteboard, &status) orelse {
        std.log.err("OH_Pasteboard_GetData(文本) 失败: status={d}（READ_PASTEBOARD 未授权时通常是 201）", .{status});
        return null;
    };
    defer OH_UdmfData_Destroy(data);
    const plain = OH_UdsPlainText_Create() orelse {
        std.log.err("创建纯文本 UDS 失败", .{});
        return null;
    };
    defer OH_UdsPlainText_Destroy(plain);
    const code = OH_UdmfData_GetPrimaryPlainText(data, plain);
    if (code != udmf_ok) {
        std.log.info("剪贴板没有纯文本记录（UDMF 返回 {d}）", .{code});
        return null;
    }
    const content = OH_UdsPlainText_GetContent(plain) orelse return null;
    const text = std.mem.span(content);
    if (text.len == 0) return null;
    const copy = std.heap.c_allocator.alloc(u8, text.len) catch {
        std.log.err("剪贴板文本复制缓冲分配失败: {d} 字节", .{text.len});
        return null;
    };
    @memcpy(copy, text);
    std.log.info("剪贴板读出文本 {d} 字节", .{text.len});
    return copy;
}

// 读取剪贴板图像。返回紧排 BGRA（行距等于 width、自上而下、alpha 预乘）；
// pixels 由 std.heap.c_allocator 分配，调用方用同一个 allocator 释放。
// 没有图像、没有权限或像素格式不支持时返回 null 并写 hilog。
pub fn readImage() ?state.ClipboardImage {
    const pasteboard = OH_Pasteboard_Create() orelse {
        std.log.err("OH_Pasteboard_Create 失败", .{});
        return null;
    };
    defer OH_Pasteboard_Destroy(pasteboard);
    if (!OH_Pasteboard_HasData(pasteboard)) {
        std.log.info("剪贴板没有图像数据", .{});
        return null;
    }
    var status: c_int = 0;
    const data = OH_Pasteboard_GetData(pasteboard, &status) orelse {
        std.log.err("OH_Pasteboard_GetData(图像) 失败: status={d}（READ_PASTEBOARD 未授权时通常是 201）", .{status});
        return null;
    };
    defer OH_UdmfData_Destroy(data);
    const record_count = OH_UdmfData_GetRecordCount(data);
    const count: c_uint = @intCast(@max(0, record_count));
    // 先找 pixelMap，再退回文件 URI：同一份剪贴板可能同时带两种表示。
    var index: c_uint = 0;
    while (index < count) : (index += 1) {
        const record = OH_UdmfData_GetRecord(data, index) orelse continue;
        const uds = OH_UdsPixelMap_Create() orelse {
            std.log.err("创建 PixelMap UDS 失败", .{});
            return null;
        };
        const got_pixelmap = OH_UdmfRecord_GetPixelMap(record, uds) == udmf_ok;
        if (!got_pixelmap) {
            OH_UdsPixelMap_Destroy(uds);
            continue;
        }
        defer OH_UdsPixelMap_Destroy(uds);
        var options: ?*PixelmapOptions = null;
        if (OH_PixelmapInitializationOptions_Create(&options) != 0 or options == null) {
            std.log.err("创建 PixelMap 输出选项失败", .{});
            return null;
        }
        defer _ = OH_PixelmapInitializationOptions_Release(options);
        if (OH_PixelmapInitializationOptions_SetWidth(options, 1) != 0 or
            OH_PixelmapInitializationOptions_SetHeight(options, 1) != 0 or
            OH_PixelmapInitializationOptions_SetPixelFormat(options, pixel_format_bgra_8888) != 0 or
            OH_PixelmapInitializationOptions_SetAlphaType(options, pixel_alpha_premul) != 0)
        {
            std.log.err("设置 PixelMap 输出选项失败", .{});
            return null;
        }
        var pixelmap: ?*PixelmapNative = null;
        const code = OH_PixelmapNative_CreateEmptyPixelmap(options, &pixelmap);
        if (code != 0 or pixelmap == null) {
            std.log.err("OH_PixelmapNative_CreateEmptyPixelmap 失败: {d}", .{code});
            return null;
        }
        defer destroyPixelmap(pixelmap);
        OH_UdsPixelMap_GetPixelMap(uds, pixelmap.?);
        return readPixelmap(pixelmap.?);
    }
    index = 0;
    while (index < count) : (index += 1) {
        const record = OH_UdmfData_GetRecord(data, index) orelse continue;
        const file_uri = OH_UdsFileUri_Create() orelse {
            std.log.err("创建文件 URI UDS 失败", .{});
            return null;
        };
        const got_uri = OH_UdmfRecord_GetFileUri(record, file_uri) == udmf_ok;
        if (!got_uri) {
            OH_UdsFileUri_Destroy(file_uri);
            continue;
        }
        defer OH_UdsFileUri_Destroy(file_uri);
        const uri_ptr = OH_UdsFileUri_GetFileUri(file_uri) orelse {
            std.log.warn("剪贴板文件 URI 记录没有 URI 字符串", .{});
            continue;
        };
        const uri = std.mem.span(uri_ptr);
        const file_type = if (OH_UdsFileUri_GetFileType(file_uri)) |ptr| std.mem.span(ptr) else "";
        if (!looksLikeImageUri(file_type, uri)) {
            std.log.info("剪贴板文件 URI 不是图片（类型 {s}）：{s}", .{ file_type, uri });
            continue;
        }
        if (readFileUriImage(uri)) |image| return image;
    }
    std.log.info("剪贴板数据里没有 pixelMap 记录（共 {d} 条）", .{record_count});
    return null;
}

// 文件 URI 记录的类型可能是 general.image，也可能只有扩展名可判。
fn looksLikeImageUri(file_type: []const u8, uri: []const u8) bool {
    if (std.mem.startsWith(u8, file_type, "general.image") or std.mem.startsWith(u8, file_type, "image/")) return true;
    const tail = if (std.mem.indexOfAny(u8, uri, "?#")) |mark| uri[0..mark] else uri;
    const dot = std.mem.lastIndexOfScalar(u8, tail, '.') orelse return false;
    const ext = tail[dot + 1 ..];
    return std.ascii.eqlIgnoreCase(ext, "png") or std.ascii.eqlIgnoreCase(ext, "jpg") or
        std.ascii.eqlIgnoreCase(ext, "jpeg") or std.ascii.eqlIgnoreCase(ext, "bmp") or
        std.ascii.eqlIgnoreCase(ext, "gif") or std.ascii.eqlIgnoreCase(ext, "webp");
}

// 用 ImageSource 解码文件 URI，再走统一的 PixelMap 读取得到预乘 BGRA。
fn readFileUriImage(uri: []const u8) ?state.ClipboardImage {
    var source: ?*ImageSource = null;
    const created = OH_ImageSourceNative_CreateFromUri(@constCast(uri.ptr), uri.len, &source);
    if (created != 0 or source == null) {
        std.log.err("OH_ImageSourceNative_CreateFromUri 失败: {d}（{s}）", .{ created, uri });
        return null;
    }
    defer _ = OH_ImageSourceNative_Release(source);
    var options: ?*DecodingOptions = null;
    if (OH_DecodingOptions_Create(&options) != 0 or options == null) {
        std.log.err("创建解码选项失败", .{});
        return null;
    }
    defer _ = OH_DecodingOptions_Release(options);
    const format_code = OH_DecodingOptions_SetPixelFormat(options, pixel_format_bgra_8888);
    if (format_code != 0) {
        std.log.err("OH_DecodingOptions_SetPixelFormat 失败: {d}", .{format_code});
        return null;
    }
    var pixelmap: ?*PixelmapNative = null;
    const decoded = OH_ImageSourceNative_CreatePixelmap(source, options, &pixelmap);
    if (decoded != 0 or pixelmap == null) {
        std.log.err("OH_ImageSourceNative_CreatePixelmap 失败: {d}（{s}）", .{ decoded, uri });
        return null;
    }
    defer destroyPixelmap(pixelmap);
    std.log.info("剪贴板文件 URI 解码为图像：{s}", .{uri});
    return readPixelmap(pixelmap.?);
}

// 剪贴板里的 PixelMap 交给统一读取函数换成预乘 BGRA。
fn readPixelmap(pixelmap: *PixelmapNative) ?state.ClipboardImage {
    const image = pixelmap_io.read(pixelmap, std.heap.c_allocator, 32768) orelse return null;
    return .{ .pixels = image.pixels, .width = image.width, .height = image.height };
}

// ---- 核心钩子 -------------------------------------------------------------

pub fn clipboardWriteImage(_: ?*anyopaque, pixels: [*]const u32, width: i32, height: i32, stride_pixels: i32) callconv(.c) bool {
    return writeImageImpl(pixels, width, height, stride_pixels);
}

pub fn clipboardWriteText(_: ?*anyopaque, text_utf8: [*]const u8, text_len: usize) callconv(.c) bool {
    return writeTextImpl(text_utf8[0..text_len]);
}
