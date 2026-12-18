//
// config.zig
//
// 鸿蒙平台层的配置存取。
//

const std = @import("std");
const state = @import("state.zig");

// 与核心 app.max_ini 相同：超过这个大小的文件不读也不写。
const limit: usize = 1024 * 1024;

const file_name = "拾影.ini";
const legacy_file_name = "sniplite.ini";

const posix = std.posix;
const linux = std.os.linux;

// 用户通过设置页选定的配置目录（绝对路径）；为空时用沙箱的 files 目录。
var chosen_dir: [state.max_path]u8 = @splat(0);
var chosen_dir_len: usize = 0;

// 记录选定目录的文件，放在沙箱 files 目录里，与配置文件本身分开。
const marker_name = "configdir";

// 核心读取配置文件用的目录。
pub fn activeDir() []const u8 {
    if (chosen_dir_len > 0) return chosen_dir[0..chosen_dir_len];
    return state.runtime.filesDir();
}

// 配置文件在沙箱里的绝对路径，返回长度（不含结尾的 0）。
// 路径超出缓冲或核心尚未启动时返回 0。
pub fn configPath(out_path: [*]u8, out_cap: usize) usize {
    const dir = activeDir();
    if (dir.len == 0 or out_cap == 0) return 0;
    migrateLegacyName(dir);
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

// 原子写文件：先写同目录的 .tmp 文件，写满并 fsync 后改名覆盖。
fn writeAtomic(path_z: [*:0]const u8, utf8: [*]const u8, size: usize) bool {
    const path = std.mem.span(path_z);
    var temp_buffer: [state.max_path + 9]u8 = undefined;
    const temp_text = std.fmt.bufPrint(temp_buffer[0 .. temp_buffer.len - 1], "{s}.tmp", .{path}) catch {
        std.log.err("临时路径超出缓冲：{s}", .{path});
        return false;
    };
    temp_buffer[temp_text.len] = 0;
    const temp: [*:0]const u8 = @ptrCast(&temp_buffer);
    const flags: linux.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true };
    const fd = posix.openatZ(posix.AT.FDCWD, temp, flags, 0o600) catch |err| {
        std.log.err("创建临时文件失败：{s}（{t}）", .{ std.mem.span(temp), err });
        return false;
    };
    var written: usize = 0;
    while (written < size) {
        const rc = linux.write(fd, utf8 + written, size - written);
        if (linux.errno(rc) != .SUCCESS) {
            std.log.err("写临时文件失败：{s}（{s}）", .{ std.mem.span(temp), @tagName(linux.errno(rc)) });
            _ = linux.close(fd);
            _ = linux.unlink(temp);
            return false;
        }
        if (rc == 0) {
            std.log.err("写临时文件没有进展：{s}", .{std.mem.span(temp)});
            _ = linux.close(fd);
            _ = linux.unlink(temp);
            return false;
        }
        written += rc;
    }
    if (linux.errno(linux.fsync(fd)) != .SUCCESS) {
        std.log.err("文件 fsync 失败：{s}", .{std.mem.span(temp)});
        _ = linux.close(fd);
        _ = linux.unlink(temp);
        return false;
    }
    if (linux.errno(linux.close(fd)) != .SUCCESS) {
        std.log.err("关闭临时文件失败：{s}", .{std.mem.span(temp)});
        _ = linux.unlink(temp);
        return false;
    }
    if (linux.errno(linux.rename(temp, path_z)) != .SUCCESS) {
        std.log.err("改名失败：{s} → {s}", .{ std.mem.span(temp), path });
        _ = linux.unlink(temp);
        return false;
    }
    std.log.info("已写入 {s}（{d} 字节）", .{ path, size });
    return true;
}

// 原子替换配置文件。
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
    if (!writeAtomic(path_z, utf8, size)) return false;
    // 设置已经写回文件：平台层借此把新的全局快捷键表发给 ArkTS（改键重启后生效）。
    if (state.config_changed) |notify| notify();
    return true;
}

// ---- 配置目录切换 ---------------------------------------------------------

extern "c" fn snip_core_config_valid(utf8: [*]const u8, size: usize) bool;
extern "c" fn snip_core_reload_config() void;

// 把目录与文件名拼成以 0 结尾的绝对路径。
fn joinPath(buffer: *[state.max_path + 32]u8, dir: []const u8, name: []const u8) ?[*:0]const u8 {
    const text = std.fmt.bufPrint(buffer[0 .. buffer.len - 1], "{s}/{s}", .{ dir, name }) catch {
        std.log.err("路径超出缓冲：{s}/{s}", .{ dir, name });
        return null;
    };
    buffer[text.len] = 0;
    return @ptrCast(buffer);
}

// 把旧配置文件名迁到当前文件名，目标已存在时保留目标。
fn migrateLegacyName(dir: []const u8) void {
    var current_buffer: [state.max_path + 32]u8 = undefined;
    const current = joinPath(&current_buffer, dir, file_name) orelse return;
    const existing = posix.openatZ(posix.AT.FDCWD, current, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch |err| switch (err) {
        error.FileNotFound => {
            var legacy_buffer: [state.max_path + 32]u8 = undefined;
            const legacy = joinPath(&legacy_buffer, dir, legacy_file_name) orelse return;
            const result = linux.errno(linux.rename(legacy, current));
            if (result == .SUCCESS) {
                std.log.info("配置文件名已迁移：{s} → {s}", .{ std.mem.span(legacy), std.mem.span(current) });
            } else if (result != .NOENT) {
                std.log.warn("迁移配置文件名失败：{s} → {s}（{s}）", .{ std.mem.span(legacy), std.mem.span(current), @tagName(result) });
            }
            return;
        },
        else => {
            std.log.warn("检查配置文件失败：{s}（{t}）", .{ std.mem.span(current), err });
            return;
        },
    };
    _ = linux.close(existing);
}

// 目录存在并可打开。
fn dirUsable(dir: []const u8) bool {
    if (dir.len == 0 or dir.len >= state.max_path) return false;
    var buffer: [state.max_path]u8 = @splat(0);
    @memcpy(buffer[0..dir.len], dir);
    const dir_z: [*:0]const u8 = @ptrCast(&buffer);
    const fd = posix.openatZ(posix.AT.FDCWD, dir_z, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0) catch return false;
    _ = linux.close(fd);
    return true;
}

// 两个路径是否指向同一个目录：用户可见的 appdata 路径与沙箱 filesDir 是同一个目录，
// 只是前者经过文件访问层，改名会被拒绝。
fn sameDirectory(a: []const u8, b: []const u8) bool {
    var a_buffer: [state.max_path]u8 = @splat(0);
    var b_buffer: [state.max_path]u8 = @splat(0);
    if (a.len == 0 or b.len == 0 or a.len >= a_buffer.len or b.len >= b_buffer.len) return false;
    @memcpy(a_buffer[0..a.len], a);
    @memcpy(b_buffer[0..b.len], b);
    var a_stat: linux.Statx = undefined;
    var b_stat: linux.Statx = undefined;
    if (linux.errno(linux.statx(posix.AT.FDCWD, @ptrCast(&a_buffer), 0, linux.STATX.BASIC_STATS, &a_stat)) != .SUCCESS) return false;
    if (linux.errno(linux.statx(posix.AT.FDCWD, @ptrCast(&b_buffer), 0, linux.STATX.BASIC_STATS, &b_stat)) != .SUCCESS) return false;
    // 同一目录经用户可见路径挂载时设备号不同，inode 相同；这里按 inode 判定。
    return a_stat.ino == b_stat.ino;
}

// 启动时读出上次选定的配置目录；标记文件缺失或无效时用默认的沙箱目录。
pub fn init() void {
    chosen_dir_len = 0;
    const files_dir = state.runtime.filesDir();
    if (files_dir.len == 0) return;
    var marker_buffer: [state.max_path + 32]u8 = undefined;
    const marker = joinPath(&marker_buffer, files_dir, marker_name) orelse return;
    const fd = posix.openatZ(posix.AT.FDCWD, marker, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch |err| switch (err) {
        error.FileNotFound => return,
        else => {
            std.log.warn("打开配置目录标记失败：{t}", .{err});
            return;
        },
    };
    defer _ = linux.close(fd);
    var buffer: [state.max_path]u8 = undefined;
    const n = posix.read(fd, &buffer) catch |err| {
        std.log.warn("读取配置目录标记失败：{t}", .{err});
        return;
    };
    var end = n;
    while (end > 0 and (buffer[end - 1] == '\n' or buffer[end - 1] == '\r' or buffer[end - 1] == ' ')) end -= 1;
    if (end == 0 or end >= state.max_path or buffer[0] != '/') {
        std.log.warn("配置目录标记内容无效，使用默认沙箱目录", .{});
        return;
    }
    if (!dirUsable(buffer[0..end])) {
        std.log.warn("选定的配置目录不可访问，使用默认沙箱目录：{s}", .{buffer[0..end]});
        return;
    }
    // 选中的就是沙箱 files 目录本身（用户以可见路径选中）：按默认目录处理并清掉标记。
    if (sameDirectory(buffer[0..end], files_dir)) {
        if (linux.errno(linux.unlink(marker)) != .SUCCESS) {
            std.log.warn("删除配置目录标记失败：{s}", .{std.mem.span(marker)});
        }
        return;
    }
    @memcpy(chosen_dir[0..end], buffer[0..end]);
    chosen_dir[end] = 0;
    chosen_dir_len = end;
}

// 把当前配置文件的内容写到目标配置文件：设置每次改动都已写回文件，直接复制即可。
fn writeSnapshot(ini_z: [*:0]const u8) bool {
    var current_buffer: [state.max_path + 32]u8 = undefined;
    const current = joinPath(&current_buffer, activeDir(), file_name) orelse return false;
    var size: usize = 0;
    const bytes = configRead(current, &size) orelse {
        std.log.err("读取当前配置失败：{s}", .{std.mem.span(current)});
        return false;
    };
    defer std.c.free(bytes);
    if (size > limit) {
        std.log.err("当前配置文件超过 {d} 字节上限", .{limit});
        return false;
    }
    return writeAtomic(ini_z, bytes, size);
}

// 目标配置已存在且内容合法时沿用，否则把当前配置快照写过去。
fn prepareDirectory(ini_z: [*:0]const u8) bool {
    const existing = posix.openatZ(posix.AT.FDCWD, ini_z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch |err| switch (err) {
        error.FileNotFound => return writeSnapshot(ini_z),
        else => {
            std.log.err("检查目标配置失败：{s}（{t}）", .{ std.mem.span(ini_z), err });
            return false;
        },
    };
    const capacity = limit + 1;
    const buffer = heapAlloc(capacity) orelse {
        _ = linux.close(existing);
        return false;
    };
    defer std.c.free(buffer);
    var used: usize = 0;
    while (used < capacity) {
        const n = posix.read(existing, buffer[used..capacity]) catch |err| {
            _ = linux.close(existing);
            std.log.err("读取目标配置失败：{t}", .{err});
            return false;
        };
        if (n == 0) break;
        used += n;
    }
    _ = linux.close(existing);
    if (used <= limit and snip_core_config_valid(buffer, used)) return true;
    std.log.warn("目标配置内容无效，写入当前配置：{s}", .{std.mem.span(ini_z)});
    return writeSnapshot(ini_z);
}

// 切换配置目录：选默认沙箱目录时清掉标记；选其它目录时沿用目标配置或把当前配置带过去。
pub fn useConfigDirectory(path: []const u8) bool {
    const files_dir = state.runtime.filesDir();
    if (files_dir.len == 0 or path.len == 0 or path.len >= state.max_path or path[0] != '/') {
        std.log.err("配置目录非法：{s}", .{path});
        return false;
    }
    var trimmed = path;
    while (trimmed.len > 1 and trimmed[trimmed.len - 1] == '/') trimmed = trimmed[0 .. trimmed.len - 1];
    if (!dirUsable(trimmed)) {
        std.log.err("配置目录不可访问：{s}", .{trimmed});
        return false;
    }
    var marker_buffer: [state.max_path + 32]u8 = undefined;
    const marker = joinPath(&marker_buffer, files_dir, marker_name) orelse return false;
    if (std.mem.eql(u8, trimmed, files_dir) or sameDirectory(trimmed, files_dir)) {
        if (chosen_dir_len == 0) return true;
        if (linux.errno(linux.unlink(marker)) != .SUCCESS) {
            std.log.err("删除配置目录标记失败：{s}", .{std.mem.span(marker)});
            return false;
        }
        chosen_dir_len = 0;
        @memset(chosen_dir[0..], 0);
        snip_core_reload_config();
        if (state.config_changed) |notify| notify();
        std.log.info("配置目录改回 {s}", .{files_dir});
        return true;
    }
    var ini_buffer: [state.max_path + 32]u8 = undefined;
    migrateLegacyName(trimmed);
    const ini = joinPath(&ini_buffer, trimmed, file_name) orelse return false;
    if (!prepareDirectory(ini)) return false;
    if (!writeAtomic(marker, trimmed.ptr, trimmed.len)) {
        std.log.err("写入配置目录标记失败：{s}", .{std.mem.span(marker)});
        return false;
    }
    @memcpy(chosen_dir[0..trimmed.len], trimmed);
    chosen_dir[trimmed.len] = 0;
    chosen_dir_len = trimmed.len;
    snip_core_reload_config();
    if (state.config_changed) |notify| notify();
    std.log.info("配置目录改为 {s}", .{trimmed});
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
