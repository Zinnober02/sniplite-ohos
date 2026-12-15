//
// config.zig
//
// 鸿蒙平台层的配置存取：sniplite.ini 位于应用沙箱的 files 目录，
// 写入先写同目录的临时文件再改名，读者只会看到完整的文件。
//

const std = @import("std");
const state = @import("state.zig");

// 与核心 app.max_ini 相同：超过这个大小的文件不读也不写。
const limit: usize = 1024 * 1024;

const file_name = "sniplite.ini";

const posix = std.posix;
const linux = std.os.linux;

// 配置文件在沙箱里的绝对路径，返回长度（不含结尾的 0）。
// 路径超出缓冲或核心尚未启动时返回 0。
pub fn configPath(out_path: [*]u8, out_cap: usize) usize {
    const dir = state.runtime.filesDir();
    if (dir.len == 0 or out_cap == 0) return 0;
    const text = std.fmt.bufPrint(out_path[0..out_cap], "{s}/{s}", .{ dir, file_name }) catch {
        std.log.err("配置路径超出 {d} 字节缓冲", .{out_cap});
        return 0;
    };
    return text.len;
}

// 读取配置文件。文件不存在按空文档处理（核心据此用默认值）；
// 返回的内存由核心用 std.c.free 释放，因此必须来自 libc 堆。
// 打开失败、读取中断或文件超过上限都返回 null 并写 hilog。
pub fn configRead(path_z: [*:0]const u8, size: *usize) ?[*]u8 {
    size.* = 0;
    const fd = posix.openatZ(posix.AT.FDCWD, path_z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch |err| switch (err) {
        error.FileNotFound => return emptyDocument(),
        else => {
            std.log.err("打开配置文件失败：{s}（{t}）", .{ std.mem.span(path_z), err });
            return null;
        },
    };
    defer _ = linux.close(fd);

    var capacity: usize = 64 * 1024;
    var buffer = heapAlloc(capacity) orelse return null;
    var used: usize = 0;
    while (true) {
        if (used == capacity) {
            if (capacity > limit) {
                std.c.free(buffer);
                std.log.err("配置文件超过 {d} 字节上限：{s}", .{ limit, std.mem.span(path_z) });
                return null;
            }
            const grown = @min(capacity * 2, limit + 1);
            const next = std.c.realloc(@ptrCast(buffer), grown) orelse {
                std.c.free(buffer);
                std.log.err("读取配置文件时分配内存失败", .{});
                return null;
            };
            buffer = @ptrCast(next);
            capacity = grown;
        }
        const n = posix.read(fd, buffer[used..capacity]) catch |err| {
            std.c.free(buffer);
            std.log.err("读取配置文件失败：{s}（{t}）", .{ std.mem.span(path_z), err });
            return null;
        };
        if (n == 0) break;
        used += n;
    }
    if (used > limit) {
        std.c.free(buffer);
        std.log.err("配置文件超过 {d} 字节上限：{s}", .{ limit, std.mem.span(path_z) });
        return null;
    }
    size.* = used;
    std.log.info("读取配置文件 {s}（{d} 字节）", .{ std.mem.span(path_z), used });
    return buffer;
}

// 原子替换配置文件：先写同目录的 .tmp 文件，写满并 fsync 后改名覆盖。
pub fn configReplace(path_z: [*:0]const u8, utf8: [*]const u8, size: usize) bool {
    const path = std.mem.span(path_z);
    if (path.len == 0) {
        std.log.err("替换配置文件时路径为空", .{});
        return false;
    }
    if (size > limit) {
        std.log.err("写入内容超过 {d} 字节上限", .{limit});
        return false;
    }
    var temp_buffer: [state.max_path + 9]u8 = undefined;
    const temp_text = std.fmt.bufPrint(temp_buffer[0 .. temp_buffer.len - 1], "{s}.tmp", .{path}) catch {
        std.log.err("配置文件的临时路径超出缓冲：{s}", .{path});
        return false;
    };
    temp_buffer[temp_text.len] = 0;
    const temp: [*:0]const u8 = @ptrCast(&temp_buffer);
    const flags: linux.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true };
    const fd = posix.openatZ(posix.AT.FDCWD, temp, flags, 0o600) catch |err| {
        std.log.err("创建临时配置文件失败：{s}（{t}）", .{ std.mem.span(temp), err });
        return false;
    };
    var written: usize = 0;
    while (written < size) {
        const rc = linux.write(fd, utf8 + written, size - written);
        if (posix.errno(rc) != .SUCCESS) {
            std.log.err("写临时配置文件失败：{s}（{s}）", .{ std.mem.span(temp), @tagName(posix.errno(rc)) });
            _ = linux.close(fd);
            _ = linux.unlink(temp);
            return false;
        }
        if (rc == 0) {
            std.log.err("写临时配置文件没有进展：{s}", .{std.mem.span(temp)});
            _ = linux.close(fd);
            _ = linux.unlink(temp);
            return false;
        }
        written += rc;
    }
    if (posix.errno(linux.fsync(fd)) != .SUCCESS) {
        std.log.err("配置文件 fsync 失败：{s}", .{std.mem.span(temp)});
        _ = linux.close(fd);
        _ = linux.unlink(temp);
        return false;
    }
    if (posix.errno(linux.close(fd)) != .SUCCESS) {
        std.log.err("关闭临时配置文件失败：{s}", .{std.mem.span(temp)});
        _ = linux.unlink(temp);
        return false;
    }
    if (posix.errno(linux.rename(temp, path_z)) != .SUCCESS) {
        std.log.err("改名配置文件失败：{s} → {s}", .{ std.mem.span(temp), path });
        _ = linux.unlink(temp);
        return false;
    }
    std.log.info("已写入配置文件 {s}（{d} 字节）", .{ path, size });
    // 设置已经写回文件：平台层借此把新的全局快捷键表发给 ArkTS（改键重启后生效）。
    if (state.after_config_replace) |notify| notify();
    return true;
}

// 不存在的配置文件按空文档处理：返回一个 libc 堆上的空缓冲，核心会释放它。
fn emptyDocument() ?[*]u8 {
    const buffer = heapAlloc(1) orelse return null;
    buffer[0] = 0;
    return buffer;
}

fn heapAlloc(size: usize) ?[*]u8 {
    const raw = std.c.malloc(size) orelse {
        std.log.err("分配 {d} 字节失败", .{size});
        return null;
    };
    return @ptrCast(raw);
}

// ---- 平台钩子 -------------------------------------------------------------

pub fn configPathHook(_: ?*anyopaque, out_path: [*]u8, out_cap: usize) callconv(.c) usize {
    return configPath(out_path, out_cap);
}

pub fn configReadHook(path_z: [*:0]const u8, size: *usize) callconv(.c) ?[*]u8 {
    return configRead(path_z, size);
}

pub fn configReplaceHook(path_z: [*:0]const u8, utf8: [*]const u8, size: usize) callconv(.c) bool {
    return configReplace(path_z, utf8, size);
}