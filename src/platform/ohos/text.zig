//
// text.zig
//
// 文本测量、栅格化与自绘文字：OH_Drawing typography（libnative_drawing.so）。
// 核心的 text_measure / text_rasterize 钩子按核心给定尺寸输出 8 位 alpha mask；
// list_fonts 是同步枚举，字体族列表在启动时经 host op fonts 异步回填到缓存。
//

const std = @import("std");
const types = @import("sniplite_types");
const state = @import("state.zig");

// ---- OH_Drawing 类型与声明 -------------------------------------------------

pub const FontCollection = opaque {};
pub const TypographyStyle = opaque {};
pub const TextStyle = opaque {};
pub const TypographyCreate = opaque {};
pub const Typography = opaque {};
pub const Bitmap = opaque {};
pub const Canvas = opaque {};
pub const Brush = opaque {};
pub const Pen = opaque {};
pub const Rect = opaque {};
pub const RoundRect = opaque {};

const BitmapFormat = extern struct {
    color_format: c_int,
    alpha_format: c_int,
};

pub const ImageInfo = extern struct {
    width: i32,
    height: i32,
    color_type: c_int,
    alpha_type: c_int,
};

pub const color_format_rgba_8888: c_int = 4;
pub const color_format_bgra_8888: c_int = 5;
pub const alpha_format_opaque: c_int = 1;
pub const alpha_format_premul: c_int = 2;
const font_weight_normal: c_int = 3;
const font_weight_bold: c_int = 6;
const font_style_normal: c_int = 0;
const font_style_italic: c_int = 1;

extern "c" fn OH_Drawing_CreateSharedFontCollection() ?*FontCollection;
extern "c" fn OH_Drawing_CreateTypographyStyle() ?*TypographyStyle;
extern "c" fn OH_Drawing_DestroyTypographyStyle(style: ?*TypographyStyle) void;
extern "c" fn OH_Drawing_CreateTextStyle() ?*TextStyle;
extern "c" fn OH_Drawing_DestroyTextStyle(style: ?*TextStyle) void;
extern "c" fn OH_Drawing_SetTextStyleColor(style: *TextStyle, color: u32) void;
extern "c" fn OH_Drawing_SetTextStyleFontSize(style: *TextStyle, font_size: f64) void;
extern "c" fn OH_Drawing_SetTextStyleFontWeight(style: *TextStyle, weight: c_int) void;
extern "c" fn OH_Drawing_SetTextStyleFontStyle(style: *TextStyle, font_style: c_int) void;
extern "c" fn OH_Drawing_SetTextStyleFontFamilies(style: *TextStyle, count: c_int, families: [*]const [*:0]const u8) void;
extern "c" fn OH_Drawing_CreateTypographyHandler(style: *TypographyStyle, collection: *FontCollection) ?*TypographyCreate;
extern "c" fn OH_Drawing_DestroyTypographyHandler(handler: ?*TypographyCreate) void;
extern "c" fn OH_Drawing_TypographyHandlerPushTextStyle(handler: *TypographyCreate, style: *TextStyle) void;
extern "c" fn OH_Drawing_TypographyHandlerPopTextStyle(handler: *TypographyCreate) void;
extern "c" fn OH_Drawing_TypographyHandlerAddText(handler: *TypographyCreate, text: [*:0]const u8) void;
extern "c" fn OH_Drawing_CreateTypography(handler: *TypographyCreate) ?*Typography;
extern "c" fn OH_Drawing_DestroyTypography(typography: ?*Typography) void;
extern "c" fn OH_Drawing_TypographyLayout(typography: *Typography, max_width: f64) void;
extern "c" fn OH_Drawing_TypographyPaint(typography: *Typography, canvas: *Canvas, x: f64, y: f64) void;
extern "c" fn OH_Drawing_TypographyGetHeight(typography: *Typography) f64;
extern "c" fn OH_Drawing_TypographyGetLongestLine(typography: *Typography) f64;
extern "c" fn OH_Drawing_BitmapCreate() ?*Bitmap;
extern "c" fn OH_Drawing_BitmapDestroy(bitmap: ?*Bitmap) void;
extern "c" fn OH_Drawing_BitmapBuild(bitmap: *Bitmap, width: u32, height: u32, format: *const BitmapFormat) void;
extern "c" fn OH_Drawing_BitmapCreateFromPixels(info: *ImageInfo, pixels: *anyopaque, row_bytes: u32) ?*Bitmap;
extern "c" fn OH_Drawing_BitmapReadPixels(bitmap: *Bitmap, info: *const ImageInfo, pixels: *anyopaque, row_bytes: usize, src_x: i32, src_y: i32) bool;
extern "c" fn OH_Drawing_CanvasCreate() ?*Canvas;
extern "c" fn OH_Drawing_CanvasDestroy(canvas: ?*Canvas) void;
extern "c" fn OH_Drawing_CanvasBind(canvas: *Canvas, bitmap: *Bitmap) void;
extern "c" fn OH_Drawing_CanvasClear(canvas: *Canvas, color: u32) void;
extern "c" fn OH_Drawing_BrushCreate() ?*Brush;
extern "c" fn OH_Drawing_BrushDestroy(brush: ?*Brush) void;
extern "c" fn OH_Drawing_BrushSetColor(brush: *Brush, color: u32) void;
extern "c" fn OH_Drawing_BrushSetAntiAlias(brush: *Brush, anti_alias: bool) void;
extern "c" fn OH_Drawing_CanvasAttachBrush(canvas: *Canvas, brush: *const Brush) void;
extern "c" fn OH_Drawing_CanvasDetachBrush(canvas: *Canvas) void;
extern "c" fn OH_Drawing_PenCreate() ?*Pen;
extern "c" fn OH_Drawing_PenDestroy(pen: ?*Pen) void;
extern "c" fn OH_Drawing_PenSetColor(pen: *Pen, color: u32) void;
extern "c" fn OH_Drawing_PenSetWidth(pen: *Pen, width: f32) void;
extern "c" fn OH_Drawing_PenSetAntiAlias(pen: *Pen, anti_alias: bool) void;
extern "c" fn OH_Drawing_CanvasAttachPen(canvas: *Canvas, pen: *const Pen) void;
extern "c" fn OH_Drawing_CanvasDetachPen(canvas: *Canvas) void;
extern "c" fn OH_Drawing_RectCreate(left: f32, top: f32, right: f32, bottom: f32) ?*Rect;
extern "c" fn OH_Drawing_RectDestroy(rect: ?*Rect) void;
extern "c" fn OH_Drawing_RoundRectCreate(rect: *const Rect, x_rad: f32, y_rad: f32) ?*RoundRect;
extern "c" fn OH_Drawing_RoundRectDestroy(round_rect: ?*RoundRect) void;
extern "c" fn OH_Drawing_CanvasDrawRect(canvas: *Canvas, rect: *const Rect) void;
extern "c" fn OH_Drawing_CanvasDrawRoundRect(canvas: *Canvas, round_rect: *const RoundRect) void;
extern "c" fn OH_Drawing_CanvasDrawLine(canvas: *Canvas, x1: f32, y1: f32, x2: f32, y2: f32) void;

// 排版时不给宽度限制，测量与栅格化共用同一个宽度，保证两者行数与断行完全一致。
const layout_width: f64 = 100_000.0;

// 单次栅格化的像素数上限：超过说明参数异常，直接报错返回，避免分配失控。
const max_raster_pixels: u64 = 64 * 1024 * 1024;

// 日志节流：前几条全记，之后每 256 条记一条，保证 hilog 里有证据又不会刷屏。
const log_burst = 8;
var measure_calls: u64 = 0;
var raster_calls: u64 = 0;

// ---- 字符串转换 ------------------------------------------------------------

const TextZ = struct {
    stack: [512]u8 = undefined,
    heap: ?[:0]u8 = null,

    // 把 text 复制成以 0 结尾的字节；含内嵌 NUL 的文本无法交给 OH_Drawing。
    fn init(self: *TextZ, text: []const u8) bool {
        if (text.len == 0 or std.mem.indexOfScalar(u8, text, 0) != null) return false;
        if (text.len < self.stack.len) {
            @memcpy(self.stack[0..text.len], text);
            self.stack[text.len] = 0;
            return true;
        }
        const copy = std.heap.c_allocator.allocSentinel(u8, text.len, 0) catch return false;
        @memcpy(copy[0..text.len], text);
        self.heap = copy;
        return true;
    }

    fn deinit(self: *TextZ) void {
        if (self.heap) |copy| std.heap.c_allocator.free(copy);
        self.heap = null;
    }

    fn ptr(self: *const TextZ) [*:0]const u8 {
        if (self.heap) |copy| return copy.ptr;
        return @ptrCast(&self.stack);
    }
};

// 共享字体集合：文档要求跨多个 TypographyCreate 共用一份，创建一次后进程存活期间不释放。
var shared_collection: ?*FontCollection = null;

fn fontCollection() ?*FontCollection {
    if (shared_collection) |collection| return collection;
    const collection = OH_Drawing_CreateSharedFontCollection() orelse {
        std.log.err("创建共享字体集合失败", .{});
        return null;
    };
    shared_collection = collection;
    return collection;
}

// 一次排版持有的全部 OH_Drawing 对象；样式与 handler 要到 typography 销毁之后才能释放。
const Built = struct {
    typography: *Typography,
    typo_style: *TypographyStyle,
    text_style: *TextStyle,
    handler: *TypographyCreate,

    fn deinit(self: *Built) void {
        OH_Drawing_DestroyTypography(self.typography);
        OH_Drawing_DestroyTypographyHandler(self.handler);
        OH_Drawing_DestroyTextStyle(self.text_style);
        OH_Drawing_DestroyTypographyStyle(self.typo_style);
    }
};

// 按 snip_font_t 创建排版对象；调用方用 Built.deinit() 释放全部对象。
fn buildTypography(font: *const types.Font, text: []const u8, color_argb: u32, text_z: *TextZ) ?Built {
    if (font.pixel_size <= 0.0 or font.pixel_size > 2048.0) {
        std.log.err("文本字号非法: {d}", .{font.pixel_size});
        return null;
    }
    if (!text_z.init(text)) {
        std.log.err("文本为空或含内嵌 NUL，无法排版（{d} 字节）", .{text.len});
        return null;
    }
    const collection = fontCollection() orelse return null;
    const typo_style = OH_Drawing_CreateTypographyStyle() orelse {
        std.log.err("创建 typography 样式失败", .{});
        return null;
    };
    const text_style = OH_Drawing_CreateTextStyle() orelse {
        OH_Drawing_DestroyTypographyStyle(typo_style);
        std.log.err("创建文本样式失败", .{});
        return null;
    };
    OH_Drawing_SetTextStyleColor(text_style, color_argb);
    OH_Drawing_SetTextStyleFontSize(text_style, @floatCast(font.pixel_size));
    OH_Drawing_SetTextStyleFontWeight(text_style, if (font.bold) font_weight_bold else font_weight_normal);
    OH_Drawing_SetTextStyleFontStyle(text_style, if (font.italic) font_style_italic else font_style_normal);
    var family_list: [1][*:0]const u8 = undefined;
    if (font.family) |family| {
        if (family[0] != 0) {
            family_list[0] = family;
            OH_Drawing_SetTextStyleFontFamilies(text_style, 1, &family_list);
        } else if (font.monospace) {
            family_list[0] = "monospace";
            OH_Drawing_SetTextStyleFontFamilies(text_style, 1, &family_list);
        }
    } else if (font.monospace) {
        family_list[0] = "monospace";
        OH_Drawing_SetTextStyleFontFamilies(text_style, 1, &family_list);
    }
    const handler = OH_Drawing_CreateTypographyHandler(typo_style, collection) orelse {
        OH_Drawing_DestroyTextStyle(text_style);
        OH_Drawing_DestroyTypographyStyle(typo_style);
        std.log.err("创建 typography 句柄失败", .{});
        return null;
    };
    OH_Drawing_TypographyHandlerPushTextStyle(handler, text_style);
    OH_Drawing_TypographyHandlerAddText(handler, text_z.ptr());
    OH_Drawing_TypographyHandlerPopTextStyle(handler);
    const typography = OH_Drawing_CreateTypography(handler) orelse {
        OH_Drawing_DestroyTypographyHandler(handler);
        OH_Drawing_DestroyTextStyle(text_style);
        OH_Drawing_DestroyTypographyStyle(typo_style);
        std.log.err("创建 typography 失败", .{});
        return null;
    };
    return .{ .typography = typography, .typo_style = typo_style, .text_style = text_style, .handler = handler };
}

// ---- 测量与栅格化 ---------------------------------------------------------

pub fn measure(font: *const types.Font, text: []const u8) types.Size {
    if (text.len == 0) return .{};
    var text_z: TextZ = .{};
    defer text_z.deinit();
    var built = buildTypography(font, text, 0xFFFFFFFF, &text_z) orelse return .{};
    defer built.deinit();
    OH_Drawing_TypographyLayout(built.typography, layout_width);
    const line = OH_Drawing_TypographyGetLongestLine(built.typography);
    const height = OH_Drawing_TypographyGetHeight(built.typography);
    if (!std.math.isFinite(line) or !std.math.isFinite(height) or line <= 0.0 or height <= 0.0) {
        std.log.err("typography 返回非法尺寸: line={d} height={d}", .{ line, height });
        return .{};
    }
    const width: i32 = @intFromFloat(@ceil(line));
    const pixels_high: i32 = @intFromFloat(@ceil(height));
    // 与 macOS、Windows 一致留 2 像素余量给抗锯齿。
    return .{ .width = width + 2, .height = pixels_high + 2 };
}

// 按给定行宽测量排版后的尺寸，换行宽度与 drawText 一致；宽高同样含 2 像素
// 抗锯齿余量。文字为空、max_width 不是正数或排版失败时返回 0x0。
pub fn measureWrapped(font: *const types.Font, content: []const u8, max_width: f32) types.Size {
    if (content.len == 0 or max_width <= 0.0) return .{};
    var text_z: TextZ = .{};
    defer text_z.deinit();
    var built = buildTypography(font, content, 0xFFFFFFFF, &text_z) orelse return .{};
    defer built.deinit();
    OH_Drawing_TypographyLayout(built.typography, @floatCast(max_width));
    const line = OH_Drawing_TypographyGetLongestLine(built.typography);
    const height = OH_Drawing_TypographyGetHeight(built.typography);
    if (!std.math.isFinite(line) or !std.math.isFinite(height) or line <= 0.0 or height <= 0.0) {
        std.log.err("typography 返回非法尺寸: line={d} height={d}", .{ line, height });
        return .{};
    }
    const width: i32 = @intFromFloat(@ceil(line));
    const pixels_high: i32 = @intFromFloat(@ceil(height));
    return .{ .width = width + 2, .height = pixels_high + 2 };
}

pub fn rasterize(font: *const types.Font, text: []const u8, alpha_buf: [*]u8, width: i32, height: i32, stride_bytes: i32) void {
    if (text.len == 0 or width <= 0 or height <= 0 or stride_bytes < width) {
        std.log.err("text_rasterize 参数非法: {d}x{d} stride={d} text={d}字节", .{ width, height, stride_bytes, text.len });
        return;
    }
    const pixel_count: u64 = @as(u64, @intCast(width)) * @as(u64, @intCast(height));
    if (pixel_count > max_raster_pixels) {
        std.log.err("text_rasterize 尺寸过大: {d}x{d}", .{ width, height });
        return;
    }
    var text_z: TextZ = .{};
    defer text_z.deinit();
    var built = buildTypography(font, text, 0xFFFFFFFF, &text_z) orelse return;
    defer built.deinit();
    const typography = built.typography;
    const bitmap = OH_Drawing_BitmapCreate() orelse {
        std.log.err("创建文本位图失败", .{});
        return;
    };
    defer OH_Drawing_BitmapDestroy(bitmap);
    const format = BitmapFormat{ .color_format = color_format_rgba_8888, .alpha_format = alpha_format_premul };
    OH_Drawing_BitmapBuild(bitmap, @intCast(width), @intCast(height), &format);
    const canvas = OH_Drawing_CanvasCreate() orelse {
        std.log.err("创建文本画布失败", .{});
        return;
    };
    defer OH_Drawing_CanvasDestroy(canvas);
    OH_Drawing_CanvasBind(canvas, bitmap);
    OH_Drawing_CanvasClear(canvas, 0);
    OH_Drawing_TypographyLayout(typography, layout_width);
    OH_Drawing_TypographyPaint(typography, canvas, 1.0, 1.0);
    // 白字在透明底上预乘后四个通道都等于覆盖率，取每像素首字节作为 alpha。
    const row_bytes: usize = @as(usize, @intCast(width)) * 4;
    const scratch = std.heap.c_allocator.alloc(u8, row_bytes * @as(usize, @intCast(height))) catch {
        std.log.err("文本栅格化缓冲分配失败: {d}x{d}", .{ width, height });
        return;
    };
    defer std.heap.c_allocator.free(scratch);
    const info = ImageInfo{ .width = width, .height = height, .color_type = color_format_rgba_8888, .alpha_type = alpha_format_premul };
    if (!OH_Drawing_BitmapReadPixels(bitmap, &info, scratch.ptr, row_bytes, 0, 0)) {
        std.log.err("OH_Drawing_BitmapReadPixels 失败: {d}x{d}", .{ width, height });
        return;
    }
    const stride: usize = @intCast(stride_bytes);
    const row: usize = @intCast(width);
    for (0..@intCast(height)) |y| {
        const src = scratch[y * row_bytes ..];
        const dst = alpha_buf[y * stride ..];
        for (0..row) |x| dst[x] = src[x * 4];
    }
    raster_calls += 1;
    if (raster_calls <= log_burst or raster_calls % 256 == 0) {
        std.log.info("text_rasterize #{d}: {d}x{d} 字号={d} 粗体={} 文本={d} 字节", .{ raster_calls, width, height, font.pixel_size, font.bold, text.len });
    }
}

// ---- 画布与图形（对话框自绘用） --------------------------------------------

// 绑定一块 BGRA 像素缓冲作为画布；pixels 由调用方提供与回收，行距是 width*4。
pub const Frame = struct {
    bitmap: *Bitmap,
    canvas: *Canvas,
};

pub fn beginFrame(pixels: [*]u32, width: i32, height: i32) ?Frame {
    if (width <= 0 or height <= 0) return null;
    var info = ImageInfo{ .width = width, .height = height, .color_type = color_format_bgra_8888, .alpha_type = alpha_format_opaque };
    const row_bytes: u32 = @intCast(@as(usize, @intCast(width)) * 4);
    const bitmap = OH_Drawing_BitmapCreateFromPixels(&info, @ptrCast(pixels), row_bytes) orelse {
        std.log.err("OH_Drawing_BitmapCreateFromPixels 失败: {d}x{d}", .{ width, height });
        return null;
    };
    const canvas = OH_Drawing_CanvasCreate() orelse {
        OH_Drawing_BitmapDestroy(bitmap);
        std.log.err("OH_Drawing_CanvasCreate 失败", .{});
        return null;
    };
    OH_Drawing_CanvasBind(canvas, bitmap);
    return .{ .bitmap = bitmap, .canvas = canvas };
}

pub fn endFrame(frame: Frame) void {
    OH_Drawing_CanvasDestroy(frame.canvas);
    OH_Drawing_BitmapDestroy(frame.bitmap);
}

// 清成不透明底色（rgb 为 0xRRGGBB）。
pub fn clearFrame(frame: Frame, rgb: u32) void {
    OH_Drawing_CanvasClear(frame.canvas, 0xFF000000 | (rgb & 0xFFFFFF));
}

// 不透明填充矩形；rgb 为 0xRRGGBB。
pub fn fillRect(canvas: *Canvas, x: f32, y: f32, w: f32, h: f32, rgb: u32) void {
    const rect = OH_Drawing_RectCreate(x, y, x + w, y + h) orelse return;
    defer OH_Drawing_RectDestroy(rect);
    const brush = OH_Drawing_BrushCreate() orelse return;
    defer OH_Drawing_BrushDestroy(brush);
    OH_Drawing_BrushSetAntiAlias(brush, true);
    OH_Drawing_BrushSetColor(brush, 0xFF000000 | (rgb & 0xFFFFFF));
    OH_Drawing_CanvasAttachBrush(canvas, brush);
    OH_Drawing_CanvasDrawRect(canvas, rect);
    OH_Drawing_CanvasDetachBrush(canvas);
}

pub fn fillRoundRect(canvas: *Canvas, x: f32, y: f32, w: f32, h: f32, radius: f32, rgb: u32) void {
    const rect = OH_Drawing_RectCreate(x, y, x + w, y + h) orelse return;
    defer OH_Drawing_RectDestroy(rect);
    const round = OH_Drawing_RoundRectCreate(rect, radius, radius) orelse return;
    defer OH_Drawing_RoundRectDestroy(round);
    const brush = OH_Drawing_BrushCreate() orelse return;
    defer OH_Drawing_BrushDestroy(brush);
    OH_Drawing_BrushSetAntiAlias(brush, true);
    OH_Drawing_BrushSetColor(brush, 0xFF000000 | (rgb & 0xFFFFFF));
    OH_Drawing_CanvasAttachBrush(canvas, brush);
    OH_Drawing_CanvasDrawRoundRect(canvas, round);
    OH_Drawing_CanvasDetachBrush(canvas);
}

pub fn strokeRoundRect(canvas: *Canvas, x: f32, y: f32, w: f32, h: f32, radius: f32, line_width: f32, rgb: u32) void {
    const rect = OH_Drawing_RectCreate(x, y, x + w, y + h) orelse return;
    defer OH_Drawing_RectDestroy(rect);
    const round = OH_Drawing_RoundRectCreate(rect, radius, radius) orelse return;
    defer OH_Drawing_RoundRectDestroy(round);
    const pen = OH_Drawing_PenCreate() orelse return;
    defer OH_Drawing_PenDestroy(pen);
    OH_Drawing_PenSetAntiAlias(pen, true);
    OH_Drawing_PenSetWidth(pen, line_width);
    OH_Drawing_PenSetColor(pen, 0xFF000000 | (rgb & 0xFFFFFF));
    OH_Drawing_CanvasAttachPen(canvas, pen);
    OH_Drawing_CanvasDrawRoundRect(canvas, round);
    OH_Drawing_CanvasDetachPen(canvas);
}

pub fn strokeRect(canvas: *Canvas, x: f32, y: f32, w: f32, h: f32, line_width: f32, rgb: u32) void {
    const rect = OH_Drawing_RectCreate(x, y, x + w, y + h) orelse return;
    defer OH_Drawing_RectDestroy(rect);
    const pen = OH_Drawing_PenCreate() orelse return;
    defer OH_Drawing_PenDestroy(pen);
    OH_Drawing_PenSetAntiAlias(pen, true);
    OH_Drawing_PenSetWidth(pen, line_width);
    OH_Drawing_PenSetColor(pen, 0xFF000000 | (rgb & 0xFFFFFF));
    OH_Drawing_CanvasAttachPen(canvas, pen);
    OH_Drawing_CanvasDrawRect(canvas, rect);
    OH_Drawing_CanvasDetachPen(canvas);
}

pub fn strokeLine(canvas: *Canvas, x1: f32, y1: f32, x2: f32, y2: f32, line_width: f32, rgb: u32) void {
    const pen = OH_Drawing_PenCreate() orelse return;
    defer OH_Drawing_PenDestroy(pen);
    OH_Drawing_PenSetAntiAlias(pen, true);
    OH_Drawing_PenSetWidth(pen, line_width);
    OH_Drawing_PenSetColor(pen, 0xFF000000 | (rgb & 0xFFFFFF));
    OH_Drawing_CanvasAttachPen(canvas, pen);
    OH_Drawing_CanvasDrawLine(canvas, x1, y1, x2, y2);
    OH_Drawing_CanvasDetachPen(canvas);
}

// ---- 自绘文字（对话框用） --------------------------------------------------

// 在给定画布上从左上角 (x, y) 画一段文字，按 max_width 换行；返回排版高度（物理像素）。
pub fn drawText(canvas: *Canvas, font: *const types.Font, text: []const u8, color_argb: u32, x: f32, y: f32, max_width: f32) f32 {
    if (text.len == 0 or max_width <= 0.0) return 0.0;
    var text_z: TextZ = .{};
    defer text_z.deinit();
    var built = buildTypography(font, text, color_argb, &text_z) orelse return 0.0;
    defer built.deinit();
    OH_Drawing_TypographyLayout(built.typography, @floatCast(max_width));
    OH_Drawing_TypographyPaint(built.typography, canvas, @floatCast(x), @floatCast(y));
    return @floatCast(OH_Drawing_TypographyGetHeight(built.typography));
}

// ---- 核心钩子 -------------------------------------------------------------

pub fn textMeasure(_: ?*anyopaque, font: *const types.Font, text_utf8: [*]const u8, text_len: usize) callconv(.c) types.Size {
    const size = measure(font, text_utf8[0..text_len]);
    measure_calls += 1;
    if (measure_calls <= log_burst or measure_calls % 256 == 0) {
        std.log.info("text_measure #{d}: 字号={d} 粗体={} 文本={d} 字节 → {d}x{d}", .{ measure_calls, font.pixel_size, font.bold, text_len, size.width, size.height });
    }
    return size;
}

pub fn textRasterize(_: ?*anyopaque, font: *const types.Font, text_utf8: [*]const u8, text_len: usize, alpha_buf: [*]u8, width: i32, height: i32, stride_bytes: i32) callconv(.c) void {
    rasterize(font, text_utf8[0..text_len], alpha_buf, width, height, stride_bytes);
}

// ---- 字体族列表 -----------------------------------------------------------

const max_families = 256;
const max_family_bytes = 96;

// 以 0 结尾存一份字体族名，list_fonts 的回调只借用本次调用。
const FamilyName = struct {
    bytes: [max_family_bytes + 1]u8 = undefined,
    len: usize = 0,
};

var families: [max_families]FamilyName = undefined;
var family_count: usize = 0;
var fonts_requested: bool = false;

fn storeFamily(name: []const u8) void {
    if (name.len == 0 or name.len > max_family_bytes or family_count >= max_families) return;
    for (families[0..family_count]) |existing| {
        if (existing.len == name.len and std.mem.eql(u8, existing.bytes[0..existing.len], name)) return;
    }
    var entry = &families[family_count];
    @memcpy(entry.bytes[0..name.len], name);
    entry.bytes[name.len] = 0;
    entry.len = name.len;
    family_count += 1;
}

fn fontsResult(ok: bool, json: []const u8, _: ?*anyopaque) void {
    if (!ok) {
        std.log.warn("fonts op 失败: {s}", .{json});
        return;
    }
    const Reply = struct { families: []const []const u8 };
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const reply = std.json.parseFromSliceLeaky(Reply, arena.allocator(), json, .{ .ignore_unknown_fields = true }) catch |err| {
        std.log.err("fonts op 结果无法解析（{s}）: {s}", .{ @errorName(err), json });
        return;
    };
    family_count = 0;
    for (reply.families) |name| storeFamily(name);
    std.log.info("fonts op 回填 {d} 个字体族（收到 {d} 个）", .{ family_count, reply.families.len });
}

// 启动时请求字体族列表；核心要求 list_fonts 同步，所以先缓存再枚举。
pub fn requestFonts() void {
    if (fonts_requested) return;
    fonts_requested = true;
    if (!state.callHost("fonts", "{}", fontsResult, null)) {
        // 宿主暂时发不出去时允许下次 list_fonts 再试。
        fonts_requested = false;
        std.log.warn("fonts op 发送失败（宿主未就绪）", .{});
    }
}

pub fn listFonts(add: *const fn (?*anyopaque, [*:0]const u8) callconv(.c) void, user: ?*anyopaque) callconv(.c) void {
    for (families[0..family_count]) |*entry| {
        entry.bytes[entry.len] = 0;
        add(user, @ptrCast(&entry.bytes));
    }
    if (family_count == 0 and !fonts_requested) requestFonts();
}

// 进程或核心停止时清空缓存；字体请求可重新发起。
pub fn reset() void {
    family_count = 0;
    fonts_requested = false;
    measure_calls = 0;
    raster_calls = 0;
}

