//
// image.zig
//
// 图像保存：PNG/JPEG 走 OH_ImagePackerNative（libimage_packer.so），BMP 由这里按
// 32 位自底向上格式写出；自动保存的命名与重名后缀来自核心（snip_core_file_stem /
// snip_core_file_suffix），保存对话框经 host op savePath 拿 fd 后写文件。
//

const std = @import("std");
const types = @import("sniplite_types");
const state = @import("state.zig");
const clipboard = @import("clipboard.zig");
const dialogs = @import("dialogs.zig");
const sys = @import("sys.zig");
const config = @import("config.zig");

// ---- 核心导出 -------------------------------------------------------------

extern "c" fn snip_core_output_dir(recording: bool) [*:0]const u8;
extern "c" fn snip_core_file_stem(date: *const [6]u16, out: [*]u8, capacity: usize) bool;
extern "c" fn snip_core_file_suffix(index: u32, out: *[5]u8) bool;
extern "c" fn snip_core_set_output_dir(recording: bool, path: [*:0]const u8) bool;
extern "c" fn snip_core_set_last_dir(path: [*:0]const u8) void;
extern "c" fn snip_core_translate(english: [*:0]const u8) [*:0]const u8;

// ---- OH_ImagePackerNative -------------------------------------------------

const ImagePacker = opaque {};
const PackingOptions = opaque {};

// Image_String / Image_MimeType。
const ImageMimeType = extern struct {
    data: ?[*]u8,
    size: usize,
};

extern "c" fn OH_ImagePackerNative_Create(packer: *?*ImagePacker) c_int;
extern "c" fn OH_ImagePackerNative_Release(packer: ?*ImagePacker) c_int;
extern "c" fn OH_ImagePackerNative_PackToFileFromPixelmap(packer: ?*ImagePacker, options: ?*PackingOptions, pixelmap: ?*clipboard.PixelmapNative, fd: i32) c_int;
extern "c" fn OH_PackingOptions_Create(options: *?*PackingOptions) c_int;
extern "c" fn OH_PackingOptions_Release(options: ?*PackingOptions) c_int;
extern "c" fn OH_PackingOptions_SetMimeType(options: ?*PackingOptions, format: *ImageMimeType) c_int;
extern "c" fn OH_PackingOptions_SetQuality(options: ?*PackingOptions, quality: u32) c_int;

// ---- libc 文件与时间 ------------------------------------------------------

const O_WRONLY: c_int = 0x1;
const O_CREAT: c_int = 0x40;
const O_EXCL: c_int = 0x80;
const O_TRUNC: c_int = 0x200;
const EEXIST: c_int = 17;

const clib = @import("clib.zig");

const Tm = clib.Tm;
const open = clib.open;
const write = clib.write;
const read = clib.read;
const close = clib.close;
const unlink = clib.unlink;
const time = clib.time;
const localtime_r = clib.localtime_r;
const errno = clib.errno;

// 一次写满；短写时继续，错误返回 false。
fn writeAll(fd: c_int, bytes: []const u8) bool {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const written = write(fd, bytes.ptr + offset, bytes.len - offset);
        if (written <= 0) {
            if (written < 0 and errno() == 4) continue; // EINTR
            std.log.err("写文件失败: fd={d} errno={d}", .{ fd, errno() });
            return false;
        }
        offset += @intCast(written);
    }
    return true;
}

// ---- 文件名与路径 ---------------------------------------------------------

const path_cap = 1600;

fn extensionFor(format: types.ImageFormat) []const u8 {
    return switch (format) {
        .png => "png",
        .jpeg => "jpg",
        .bmp => "bmp",
    };
}

// 从文件名或 URI 的末段取扩展名并映射到图像格式；不认识的扩展名返回 null。
fn formatFromSuffix(name: []const u8) ?types.ImageFormat {
    var end = name.len;
    if (std.mem.indexOfAny(u8, name, "?#")) |mark| end = mark;
    const tail = name[0..end];
    const base = if (std.mem.lastIndexOfScalar(u8, tail, '/')) |i| tail[i + 1 ..] else tail;
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return null;
    const ext = base[dot + 1 ..];
    if (std.ascii.eqlIgnoreCase(ext, "png")) return .png;
    if (std.ascii.eqlIgnoreCase(ext, "jpg") or std.ascii.eqlIgnoreCase(ext, "jpeg")) return .jpeg;
    if (std.ascii.eqlIgnoreCase(ext, "bmp")) return .bmp;
    return null;
}

fn localDate() ?[6]u16 {
    var now: c_long = time(null);
    if (now <= 0) {
        std.log.err("获取当前时间失败", .{});
        return null;
    }
    var tm: Tm = undefined;
    if (localtime_r(&now, &tm) == null) {
        std.log.err("localtime_r 失败", .{});
        return null;
    }
    const year: u16 = @intCast(@max(1970, @min(2100, tm.year + 1900)));
    const month: u16 = @intCast(@min(12, @max(1, tm.mon + 1)));
    const day: u16 = @intCast(@min(31, @max(1, tm.mday)));
    const hour: u16 = @intCast(@min(23, @max(0, tm.hour)));
    const minute: u16 = @intCast(@min(59, @max(0, tm.min)));
    const second: u16 = @intCast(@min(59, @max(0, tm.sec)));
    return .{ year, month, day, hour, minute, second };
}

// 由核心的命名规则得到当前时间戳文件名的主干（不含扩展名），自动保存与另存为共用。
fn timestampStem(out: *[96]u8) ?[]const u8 {
    const date = localDate() orelse return null;
    if (!snip_core_file_stem(&date, out, out.len)) {
        std.log.err("snip_core_file_stem 失败", .{});
        return null;
    }
    const stem = std.mem.sliceTo(out, 0);
    if (stem.len == 0) return null;
    return stem;
}

// 在输出目录里以独占方式建出下一个可用的时间戳文件。
const Reserved = struct { path: [:0]u8, fd: c_int };

fn reserveAutoPath(format: types.ImageFormat, out: *[path_cap]u8) ?Reserved {
    const dir = std.mem.span(snip_core_output_dir(false));
    if (dir.len == 0) {
        std.log.err("输出目录为空：核心的 pictures 目录未设置", .{});
        return null;
    }
    var stem_buf: [96]u8 = undefined;
    const stem = timestampStem(&stem_buf) orelse return null;
    const ext = extensionFor(format);
    var suffix: [5]u8 = undefined;
    var index: u32 = 0;
    while (snip_core_file_suffix(index, &suffix)) : (index += 1) {
        const suffix_text = std.mem.sliceTo(&suffix, 0);
        const used = std.fmt.bufPrint(out, "{s}/{s}{s}.{s}", .{ dir, stem, suffix_text, ext }) catch {
            std.log.err("保存路径过长: 目录 {s}", .{dir});
            return null;
        };
        if (used.len + 1 >= out.len) return null;
        out[used.len] = 0;
        const path: [:0]u8 = out[0..used.len :0];
        const fd = open(path.ptr, O_WRONLY | O_CREAT | O_EXCL, @as(c_uint, 0o600));
        if (fd >= 0) return .{ .path = path, .fd = fd };
        if (errno() == EEXIST) continue;
        std.log.err("无法创建图像文件 {s}: errno={d}", .{ path, errno() });
        return null;
    }
    std.log.err("重名后缀尝试耗尽，无法保存 {s} 下的图像", .{dir});
    return null;
}

// ---- 编码 -----------------------------------------------------------------

fn writeBmp(fd: c_int, pixels: [*]const u32, width: i32, height: i32, stride_pixels: i32) bool {
    const w: usize = @intCast(width);
    const h: usize = @intCast(height);
    const stride: usize = @intCast(stride_pixels);
    const row_bytes: u64 = @as(u64, w) * 4;
    const total: u64 = 54 + row_bytes * @as(u64, h);
    if (total > std.math.maxInt(u32) or row_bytes > std.math.maxInt(u32)) {
        std.log.err("BMP 尺寸过大: {d}x{d}", .{ width, height });
        return false;
    }
    var header: [54]u8 = @splat(0);
    header[0] = 'B';
    header[1] = 'M';
    std.mem.writeInt(u32, header[2..6], @intCast(total), .little);
    std.mem.writeInt(u32, header[10..14], 54, .little);
    std.mem.writeInt(u32, header[14..18], 40, .little);
    std.mem.writeInt(i32, header[18..22], width, .little);
    std.mem.writeInt(i32, header[22..26], height, .little);
    std.mem.writeInt(u16, header[26..28], 1, .little);
    std.mem.writeInt(u16, header[28..30], 32, .little);
    std.mem.writeInt(u32, header[30..34], 0, .little);
    std.mem.writeInt(u32, header[34..38], @intCast(row_bytes * @as(u64, h)), .little);
    std.mem.writeInt(i32, header[38..42], 2835, .little);
    std.mem.writeInt(i32, header[42..46], 2835, .little);
    if (!writeAll(fd, &header)) return false;
    // 32 位 BMP 用正高度时自底向上存储，每行就是 BGRA 原始字节。
    const row_len: usize = @intCast(row_bytes);
    var y: usize = h;
    while (y > 0) {
        y -= 1;
        const row_ptr: [*]const u8 = @ptrCast(pixels + y * stride);
        if (!writeAll(fd, row_ptr[0..row_len])) return false;
    }
    return true;
}

fn packWithPacker(fd: c_int, format: types.ImageFormat, pixels: [*]const u32, width: i32, height: i32, stride_pixels: i32) bool {
    const pixelmap = clipboard.createPixelmap(pixels, width, height, stride_pixels) orelse return false;
    defer clipboard.destroyPixelmap(pixelmap);
    var packer: ?*ImagePacker = null;
    if (OH_ImagePackerNative_Create(&packer) != 0 or packer == null) {
        std.log.err("OH_ImagePackerNative_Create 失败", .{});
        return false;
    }
    defer _ = OH_ImagePackerNative_Release(packer);
    var options: ?*PackingOptions = null;
    if (OH_PackingOptions_Create(&options) != 0 or options == null) {
        std.log.err("OH_PackingOptions_Create 失败", .{});
        return false;
    }
    defer _ = OH_PackingOptions_Release(options);
    const mime_text: []const u8 = if (format == .jpeg) "image/jpeg" else "image/png";
    var mime = ImageMimeType{ .data = @constCast(mime_text.ptr), .size = mime_text.len };
    var code = OH_PackingOptions_SetMimeType(options, &mime);
    if (code != 0) {
        std.log.err("OH_PackingOptions_SetMimeType 失败: {d}", .{code});
        return false;
    }
    if (format == .jpeg) {
        code = OH_PackingOptions_SetQuality(options, 90);
        if (code != 0) {
            std.log.err("OH_PackingOptions_SetQuality 失败: {d}", .{code});
            return false;
        }
    }
    code = OH_ImagePackerNative_PackToFileFromPixelmap(packer, options, pixelmap, @intCast(fd));
    if (code != 0) {
        std.log.err("OH_ImagePackerNative_PackToFileFromPixelmap 失败: {d}（格式 {s}）", .{ code, mime_text });
        return false;
    }
    return true;
}

fn encodeToFd(fd: c_int, format: types.ImageFormat, pixels: [*]const u32, width: i32, height: i32, stride_pixels: i32) bool {
    return switch (format) {
        .bmp => writeBmp(fd, pixels, width, height, stride_pixels),
        .png, .jpeg => packWithPacker(fd, format, pixels, width, height, stride_pixels),
    };
}

// ---- 宿主通知 -------------------------------------------------------------

fn notify(level: []const u8, text: []const u8) void {
    if (!state.runtime.started) return;
    if (!state.sendNotify(level, text)) std.log.warn("notify op 发送失败", .{});
}

// ---- 自动保存与命名保存 ---------------------------------------------------

fn saveAutomatic(format: types.ImageFormat, pixels: [*]const u32, width: i32, height: i32, stride_pixels: i32) bool {
    var path_buf: [path_cap]u8 = undefined;
    const reserved = reserveAutoPath(format, &path_buf) orelse {
        notify("error", std.mem.span(snip_core_translate("Save failed")));
        return false;
    };
    const ok = encodeToFd(reserved.fd, format, pixels, width, height, stride_pixels);
    const closed = close(reserved.fd) == 0;
    if (!ok or !closed) {
        _ = unlink(reserved.path.ptr);
        std.log.err("自动保存失败: {s}", .{reserved.path});
        notify("error", std.mem.span(snip_core_translate("Save failed")));
        return false;
    }
    std.log.info("已保存 {d}x{d} {s}: {s}", .{ width, height, @tagName(format), reserved.path });
    notify("info", std.mem.span(snip_core_translate("Saved")));
    return true;
}

fn saveNamed(path: [:0]const u8, format: types.ImageFormat, pixels: [*]const u32, width: i32, height: i32, stride_pixels: i32) bool {
    const fd = open(path.ptr, O_WRONLY | O_CREAT | O_TRUNC, @as(c_uint, 0o600));
    if (fd < 0) {
        std.log.err("无法打开图像文件 {s}: errno={d}", .{ path, errno() });
        return false;
    }
    const ok = encodeToFd(fd, format, pixels, width, height, stride_pixels);
    const closed = close(fd) == 0;
    if (!ok or !closed) {
        _ = unlink(path.ptr);
        std.log.err("保存失败: {s}", .{path});
        return false;
    }
    std.log.info("已保存 {d}x{d} {s}: {s}", .{ width, height, @tagName(format), path });
    return true;
}

// ---- 保存对话框（异步） ----------------------------------------------------

// 另存为对话框：先保留一份像素副本，等 savePath 返回所选格式与 fd 后再编码到临时文件并拷贝。
var save_pending: bool = false;
var save_result_ready: bool = false;
var save_result_ok: bool = false;
var save_pixels: ?[]u32 = null;
var save_width: i32 = 0;
var save_height: i32 = 0;
var save_temp_path: [path_cap]u8 = @splat(0);
var save_temp_len: usize = 0;
var save_trigger: dialogs.SavedInput = .none;
// 贴图「另存为」没有核心会话要重放，保存完成后只提示结果。
var save_from_pin: bool = false;

// 外部（长截图）流程在保存对话框结束后需要重放自己的触发，注册这个回调后由它接管；
// 没有注册时，image.zig 重放触发本次保存的核心输入事件。
pub const SaveDoneHandler = *const fn (ok: bool, ctx: ?*anyopaque) void;
var save_done_handler: ?SaveDoneHandler = null;
var save_done_ctx: ?*anyopaque = null;

pub fn setSaveDoneHandler(handler: ?SaveDoneHandler, ctx: ?*anyopaque) void {
    save_done_handler = handler;
    save_done_ctx = ctx;
}

// 保存对话框是否正在等 savePath 答复；长截图宿主在 stitch_finish 返回 false 后据此决定保持等待还是放开重试。
pub fn saveDialogPending() bool {
    return save_pending;
}

fn tempPath() ?[:0]const u8 {
    const dir = state.runtime.filesDir();
    if (dir.len == 0) {
        std.log.err("沙箱 filesDir 为空，无法准备另存为临时文件", .{});
        return null;
    }
    const used = std.fmt.bufPrint(&save_temp_path, "{s}/.sniplite-save.tmp", .{dir}) catch {
        std.log.err("临时文件路径过长", .{});
        return null;
    };
    if (used.len + 1 >= save_temp_path.len) return null;
    save_temp_path[used.len] = 0;
    save_temp_len = used.len;
    return save_temp_path[0..used.len :0];
}

fn removeTemp() void {
    if (save_temp_len == 0) return;
    _ = unlink(save_temp_path[0..save_temp_len :0].ptr);
    save_temp_len = 0;
}

fn clearSavePixels() void {
    if (save_pixels) |pixels| std.heap.c_allocator.free(pixels);
    save_pixels = null;
    save_width = 0;
    save_height = 0;
}

fn abortSave(notify_error: bool) void {
    removeTemp();
    clearSavePixels();
    if (notify_error) notify("error", std.mem.span(snip_core_translate("Save failed")));
    if (save_done_handler) |handler| handler(false, save_done_ctx);
}

// 另存为成功的唯一目录记忆入口，写进核心的 last_dir。
fn rememberLastDir(directory: []const u8) void {
    if (directory.len == 0 or directory.len >= state.max_path) {
        std.log.warn("另存为目录为空或过长，跳过 last_dir 记录：{d} 字节", .{directory.len});
        return;
    }
    if (directory[0] != '/') {
        std.log.warn("另存为目录不是绝对路径，跳过 last_dir 记录：{s}", .{directory});
        return;
    }
    var buffer: [state.max_path]u8 = @splat(0);
    @memcpy(buffer[0..directory.len], directory);
    snip_core_set_last_dir(buffer[0..directory.len :0].ptr);
    std.log.info("另存为目录已记住：{s}", .{directory});
}

fn formatFromSuffixName(name: []const u8) ?types.ImageFormat {
    if (std.ascii.eqlIgnoreCase(name, "png")) return .png;
    if (std.ascii.eqlIgnoreCase(name, "jpg") or std.ascii.eqlIgnoreCase(name, "jpeg")) return .jpeg;
    if (std.ascii.eqlIgnoreCase(name, "bmp")) return .bmp;
    return null;
}

fn savePathResult(ok: bool, json: []const u8, _: ?*anyopaque) void {
    save_pending = false;
    if (!ok) {
        std.log.warn("savePath op 未成功: {s}", .{json});
        // 失败答复是 {"error": "...", "cancelled": true}；cancelled 表示用户自己取消，不必再报保存失败。
        var cancelled = false;
        if (state.parseReply(json)) |parsed_reply| {
            var error_reply = parsed_reply;
            defer error_reply.deinit();
            cancelled = error_reply.boolean("cancelled") orelse false;
        }
        if (!cancelled) notify("error", std.mem.span(snip_core_translate("Save failed")));
        abortSave(false);
        return;
    }
    const Reply = struct {
        fd: i64,
        uri: ?[]const u8 = null,
        suffixIndex: ?i64 = null,
        suffix: ?[]const u8 = null,
        directory: ?[]const u8 = null,
    };
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const reply = std.json.parseFromSliceLeaky(Reply, arena.allocator(), json, .{ .ignore_unknown_fields = true }) catch |err| {
        std.log.err("savePath 结果无法解析（{s}）: {s}", .{ @errorName(err), json });
        abortSave(true);
        return;
    };
    if (reply.fd < 0 or reply.fd > std.math.maxInt(i32)) {
        std.log.err("savePath 返回非法 fd: {d}", .{reply.fd});
        abortSave(true);
        return;
    }
    const uri = reply.uri orelse "";
    // 保存对话框的格式选择优先，suffixIndex 是 fileSuffixChoices 的下标。
    var chosen: ?types.ImageFormat = if (reply.suffix) |suffix| formatFromSuffixName(suffix) else null;
    if (chosen == null) {
        if (reply.suffixIndex) |index| {
            chosen = switch (index) {
                0 => .png,
                1 => .jpeg,
                else => null,
            };
        }
    }
    if (chosen == null) chosen = formatFromSuffix(uri);
    const format = chosen orelse {
        std.log.err("保存对话框没有给出 PNG/JPEG 格式选择：suffixIndex={d} suffix={s} uri={s}", .{ reply.suffixIndex orelse -1, reply.suffix orelse "", uri });
        _ = close(@intCast(reply.fd));
        abortSave(true);
        return;
    };
    // 用户改了扩展名就说明所选格式与文件后缀不一致，显式失败避免写错格式。
    if (formatFromSuffix(uri)) |from_uri| {
        if (from_uri != format) {
            std.log.err("保存目标扩展名与所选格式不一致: 所选 {s}，URI={s}", .{ @tagName(format), uri });
            _ = close(@intCast(reply.fd));
            abortSave(true);
            return;
        }
    }
    const pixels = save_pixels orelse {
        std.log.err("savePath 返回时没有待保存的像素副本", .{});
        _ = close(@intCast(reply.fd));
        abortSave(true);
        return;
    };
    const temp = tempPath() orelse {
        _ = close(@intCast(reply.fd));
        abortSave(true);
        return;
    };
    const temp_fd = open(temp.ptr, O_WRONLY | O_CREAT | O_TRUNC, @as(c_uint, 0o600));
    if (temp_fd < 0) {
        std.log.err("无法创建临时图像文件 {s}: errno={d}", .{ temp, errno() });
        _ = close(@intCast(reply.fd));
        abortSave(true);
        return;
    }
    const encoded = encodeToFd(temp_fd, format, pixels.ptr, save_width, save_height, save_width);
    const temp_closed = close(temp_fd) == 0;
    if (!encoded or !temp_closed) {
        _ = close(@intCast(reply.fd));
        abortSave(true);
        return;
    }
    const source_fd = open(temp.ptr, 0, @as(c_uint, 0));
    if (source_fd < 0) {
        std.log.err("无法打开临时图像文件 {s}: errno={d}", .{ temp, errno() });
        _ = close(@intCast(reply.fd));
        abortSave(true);
        return;
    }
    var buf: [64 * 1024]u8 = undefined;
    var copied: u64 = 0;
    var copy_ok = true;
    while (true) {
        const got = read(source_fd, &buf, buf.len);
        if (got < 0) {
            if (errno() == 4) continue;
            std.log.err("读临时图像文件失败: errno={d}", .{errno()});
            copy_ok = false;
            break;
        }
        if (got == 0) break;
        if (!writeAll(@intCast(reply.fd), buf[0..@intCast(got)])) {
            copy_ok = false;
            break;
        }
        copied += @intCast(got);
    }
    _ = close(source_fd);
    const closed = close(@intCast(reply.fd)) == 0;
    removeTemp();
    if (!copy_ok or !closed) {
        std.log.err("保存到目标失败: {s}", .{uri});
        abortSave(true);
        return;
    }
    clearSavePixels();
    rememberLastDir(reply.directory orelse "");
    std.log.info("已另存为 {d} 字节（{s}）: {s}", .{ copied, @tagName(format), uri });
    notify("info", std.mem.span(snip_core_translate("Saved")));
    save_result_ready = true;
    save_result_ok = true;
    save_pending = false;
    if (save_done_handler) |handler| {
        handler(true, save_done_ctx);
        return;
    }
    if (save_from_pin) {
        save_from_pin = false;
        save_result_ready = false;
        return;
    }
    const trigger = save_trigger;
    save_trigger = .none;
    dialogs.replay(trigger);
    if (save_result_ready) {
        std.log.warn("另存为完成但重放没有再次进入 image_save_dialog，丢弃结果", .{});
        save_result_ready = false;
    }
}

// ---- 核心钩子 -------------------------------------------------------------

pub fn imageSaveFile(_: ?*anyopaque, path_utf8: [*:0]const u8, format: types.ImageFormat, pixels: [*]const u32, width: i32, height: i32, stride_pixels: i32) callconv(.c) bool {
    if (width <= 0 or height <= 0 or stride_pixels < width) {
        std.log.err("image_save_file 参数非法: {d}x{d} stride={d} 格式={d}", .{ width, height, stride_pixels, @intFromEnum(format) });
        return false;
    }
    const format_code = @intFromEnum(format);
    if (format_code < 0 or format_code > 2) {
        std.log.err("image_save_file 未知格式: {d}", .{format_code});
        return false;
    }
    const path = std.mem.span(path_utf8);
    if (path.len == 0) return saveAutomatic(format, pixels, width, height, stride_pixels);
    if (path.len >= path_cap) {
        std.log.err("image_save_file 路径过长: {d} 字节", .{path.len});
        return false;
    }
    var buffer: [path_cap]u8 = @splat(0);
    @memcpy(buffer[0..path.len], path);
    return saveNamed(buffer[0..path.len :0], format, pixels, width, height, stride_pixels);
}

fn startSaveDialog(default_name_utf8: [*:0]const u8, pixels: [*]const u32, width: i32, height: i32, stride_pixels: i32, replay: bool, host_window_id: u32) bool {
    if (host_window_id == 0) {
        std.log.err("另存为对话框缺少宿主窗口编号", .{});
        return false;
    }
    if (width <= 0 or height <= 0 or stride_pixels < width) {
        std.log.err("image_save_dialog 参数非法: {d}x{d} stride={d}", .{ width, height, stride_pixels });
        return false;
    }
    const settings = sys.settings();
    const format: types.ImageFormat = if (settings.save_jpeg) .jpeg else .png;
    var stem_buf: [96]u8 = undefined;
    const given = std.mem.span(default_name_utf8);
    var stem: []const u8 = undefined;
    if (given.len != 0) {
        if (std.mem.indexOfAny(u8, given, "/\\") != null) {
            std.log.err("另存为建议文件名含路径分隔符: {s}", .{given});
            return false;
        }
        stem = given;
    } else {
        stem = timestampStem(&stem_buf) orelse {
            notify("error", std.mem.span(snip_core_translate("Save failed")));
            return false;
        };
    }
    if (stem.len == 0 or stem.len > 160) {
        std.log.err("另存为建议文件名非法: {d} 字节", .{stem.len});
        return false;
    }
    var name_buf: [200]u8 = undefined;
    const file_name = std.fmt.bufPrint(&name_buf, "{s}.{s}", .{ stem, extensionFor(format) }) catch return false;
    var quoted: [1024]u8 = undefined;
    const quoted_name = state.jsonQuote(&quoted, file_name) orelse {
        std.log.err("另存为建议文件名转义失败", .{});
        return false;
    };
    // 保存 picker 挂在发起保存的窗口上，窗口编号由调用方明确给出。
    var json_buf: [1200]u8 = undefined;
    const json = std.fmt.bufPrint(&json_buf, "{{\"suggestedName\":{s},\"windowId\":{d}}}", .{ quoted_name, host_window_id }) catch return false;
    const w: usize = @intCast(width);
    const h: usize = @intCast(height);
    const stride: usize = @intCast(stride_pixels);
    const copy = std.heap.c_allocator.alloc(u32, w * h) catch {
        std.log.err("另存为像素副本分配失败: {d}x{d}", .{ width, height });
        notify("error", std.mem.span(snip_core_translate("Save failed")));
        return false;
    };
    for (0..h) |y| @memcpy(copy[y * w ..][0..w], pixels[y * stride ..][0..w]);
    clearSavePixels();
    save_pixels = copy;
    save_width = width;
    save_height = height;
    save_trigger = if (replay) dialogs.savedInput() else .none;
    save_from_pin = !replay;
    save_pending = true;
    if (!state.callHost("savePath", json, savePathResult, null)) {
        save_pending = false;
        save_from_pin = false;
        clearSavePixels();
        std.log.err("savePath op 发送失败", .{});
        return false;
    }
    return true;
}

pub fn imageSaveDialog(_: ?*anyopaque, default_name_utf8: [*:0]const u8, pixels: [*]const u32, width: i32, height: i32, stride_pixels: i32) callconv(.c) bool {
    if (save_result_ready) {
        const ok = save_result_ok;
        save_result_ready = false;
        save_result_ok = false;
        return ok;
    }
    if (save_pending) {
        std.log.warn("另存为对话框已经打开，忽略重复请求", .{});
        return false;
    }
    const host_window_id = state.last_input_window_id;
    if (host_window_id == 0) {
        std.log.err("另存为对话框：没有可用的输入窗口作为选择器宿主", .{});
        return false;
    }
    _ = startSaveDialog(default_name_utf8, pixels, width, height, stride_pixels, true, host_window_id);
    return false;
}

// 贴图另存为：打开保存对话框，返回是否成功发起；完成后不重放核心输入。
// window_id 是贴图窗编号，保存 picker 挂在贴图窗上。
pub fn savePinDialog(window_id: u32, pixels: [*]const u32, width: i32, height: i32, stride_pixels: i32) bool {
    if (save_pending) {
        std.log.warn("另存为对话框已经打开，忽略贴图另存为请求", .{});
        return false;
    }
    return startSaveDialog("", pixels, width, height, stride_pixels, false, window_id);
}

// ---- 目录选择（设置页用，T6 调用） ----------------------------------------

const PickPurpose = enum { save_dir, rec_dir, config_dir };

var pick_pending: bool = false;
var pick_purpose: PickPurpose = .save_dir;
// 配置目录切换完成后由设置页注册的回调刷新画布。
pub var on_config_dir_picked: ?*const fn () void = null;

fn pickFolderResult(ok: bool, json: []const u8, _: ?*anyopaque) void {
    pick_pending = false;
    if (!ok) {
        std.log.warn("pickFolder op 未成功: {s}", .{json});
        return;
    }
    const Reply = struct { path: ?[]const u8 = null };
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const reply = std.json.parseFromSliceLeaky(Reply, arena.allocator(), json, .{ .ignore_unknown_fields = true }) catch |err| {
        std.log.err("pickFolder 结果无法解析（{s}）: {s}", .{ @errorName(err), json });
        return;
    };
    const path = reply.path orelse {
        std.log.err("pickFolder 结果缺少 path: {s}", .{json});
        return;
    };
    if (path.len == 0 or path.len >= state.max_path or path[0] != '/') {
        std.log.err("pickFolder 返回的路径非法: {s}", .{path});
        return;
    }
    if (pick_purpose == .config_dir) {
        if (!config.useConfigDirectory(path)) {
            std.log.err("切换配置目录失败: {s}", .{path});
            notify("error", std.mem.span(snip_core_translate("Could not change the configuration folder. The original file was kept.")));
            return;
        }
        if (on_config_dir_picked) |notify_changed| notify_changed();
        return;
    }
    const recording = pick_purpose == .rec_dir;
    var buffer: [state.max_path]u8 = @splat(0);
    @memcpy(buffer[0..path.len], path);
    if (!snip_core_set_output_dir(recording, buffer[0..path.len :0].ptr)) {
        std.log.err("snip_core_set_output_dir 失败: {s}", .{path});
        return;
    }
    std.log.info("输出目录改为 {s}（录屏={}）", .{ path, recording });
}

// 打开目录选择器：初始目录按用途取（保存目录 / 录屏目录 / 配置目录）。
// 立即返回 true 表示请求已经发出；选择结果异步到达。
fn pickDirectory(purpose: PickPurpose, host_window_id: u32) bool {
    if (host_window_id == 0) {
        std.log.err("目录选择器缺少宿主窗口编号", .{});
        return false;
    }
    if (pick_pending) {
        std.log.warn("目录选择器已经打开，忽略重复请求", .{});
        return false;
    }
    const current: []const u8 = switch (purpose) {
        .save_dir => std.mem.span(snip_core_output_dir(false)),
        .rec_dir => std.mem.span(snip_core_output_dir(true)),
        .config_dir => config.activeDir(),
    };
    var quoted: [state.max_path + 16]u8 = undefined;
    const initial = state.jsonQuote(&quoted, current) orelse {
        std.log.err("初始目录过长: {d} 字节", .{current.len});
        return false;
    };
    var json_buf: [state.max_path + 64]u8 = undefined;
    const json = std.fmt.bufPrint(&json_buf, "{{\"initialPath\":{s},\"windowId\":{d}}}", .{ initial, host_window_id }) catch return false;
    pick_purpose = purpose;
    pick_pending = true;
    if (!state.callHost("pickFolder", json, pickFolderResult, null)) {
        pick_pending = false;
        std.log.err("pickFolder op 发送失败", .{});
        return false;
    }
    return true;
}

// 选择输出目录：recording 为真时改录屏目录；window_id 是设置窗的窗口编号。
pub fn pickFolder(recording: bool, window_id: u32) bool {
    return pickDirectory(if (recording) .rec_dir else .save_dir, window_id);
}

// 选择配置目录；window_id 是设置窗的窗口编号。
pub fn pickConfigDir(window_id: u32) bool {
    return pickDirectory(.config_dir, window_id);
}

// 核心停止时清掉未结算状态与临时文件。
pub fn reset() void {
    removeTemp();
    clearSavePixels();
    save_pending = false;
    save_result_ready = false;
    save_from_pin = false;
    save_result_ok = false;
    save_trigger = .none;
    save_done_handler = null;
    save_done_ctx = null;
    pick_pending = false;
    pick_purpose = .save_dir;
    on_config_dir_picked = null;
}
