//
// surface.zig
//
// 贴图窗与设置窗的呈现：从 ArkTS 交来的 surfaceId 建立 OHNativeWindow，
// 用 CPU 写缓冲的方式提交整帧 BGRA 图像。覆盖窗与主窗的 Vulkan 合成在
// compositor.zig，两类窗口各自管自己的 surface。
//

const std = @import("std");

// 原生窗口与缓冲句柄。OHNativeWindow 在 C 侧是不透明结构，这里只持有指针。
pub const Window = ?*anyopaque;
const Buffer = *anyopaque;

// NativeWindowOperation：set native window buffer geometry (width, height)。
const op_set_buffer_geometry: c_int = 0;
const op_set_format: c_int = 3;

// OH_NativeBuffer_Format 里我们会写的两种格式。
const format_rgba_8888: i32 = 12;
const format_bgra_8888: i32 = 20;

// buffer_handle.h 的 BufferHandle。布局与 C 一致，下面的 comptime 检查会拦住偏差。
const BufferHandle = extern struct {
    fd: i32,
    width: i32,
    stride: i32,
    height: i32,
    size: i32,
    format: i32,
    usage: u64,
    vir_addr: ?*anyopaque,
    key: i32,
    phy_addr: u64,
    reserve_fds: u32,
    reserve_ints: u32,
};

// external_window.h 的 Region：rects 为空表示整帧都是脏区。
const RegionRect = extern struct { x: i32, y: i32, w: u32, h: u32 };
const Region = extern struct { rects: ?[*]RegionRect = null, rect_number: i32 = 0 };

const PollFd = extern struct { fd: c_int, events: i16, revents: i16 };
const poll_in: c_short = 0x001;

extern "c" fn OH_NativeWindow_CreateNativeWindowFromSurfaceId(surface_id: u64, window: *Window) c_int;
extern "c" fn OH_NativeWindow_DestroyNativeWindow(window: Window) void;
extern "c" fn OH_NativeWindow_NativeWindowHandleOpt(window: Window, code: c_int, ...) c_int;
extern "c" fn OH_NativeWindow_NativeWindowRequestBuffer(window: Window, buffer: *?*anyopaque, fence_fd: *c_int) c_int;
extern "c" fn OH_NativeWindow_NativeWindowFlushBuffer(window: Window, buffer: Buffer, fence_fd: c_int, region: Region) c_int;
extern "c" fn OH_NativeWindow_NativeWindowAbortBuffer(window: Window, buffer: Buffer) c_int;
extern "c" fn OH_NativeWindow_GetBufferHandleFromNative(buffer: Buffer) ?*BufferHandle;
extern "c" fn poll(fds: [*]PollFd, count: c_ulong, timeout_ms: c_int) c_int;

// 一个正在呈现的窗口：原生窗口句柄与最近一次提交的缓冲尺寸。
pub const Surface = struct {
    window: *anyopaque,
    surface_id: u64,
    width: u32 = 0,
    height: u32 = 0,

    // 由 surfaceId 建立原生窗口。surfaceId 是 ArkTS 给出的十进制数字串。
    pub fn attach(surface_id_text: []const u8) ?Surface {
        const surface_id = std.fmt.parseInt(u64, surface_id_text, 10) catch {
            std.log.err("surfaceId 不是十进制整数：{s}", .{surface_id_text});
            return null;
        };
        var window: Window = null;
        const rc = OH_NativeWindow_CreateNativeWindowFromSurfaceId(surface_id, &window);
        if (rc != 0 or window == null) {
            std.log.err("从 surfaceId {d} 建立原生窗口失败：{d}", .{ surface_id, rc });
            return null;
        }
        // 统一按 BGRA_8888 写缓冲，省掉逐像素换序。
        const setup = OH_NativeWindow_NativeWindowHandleOpt(window, op_set_format, format_bgra_8888);
        if (setup != 0) {
            std.log.warn("设置 BGRA_8888 缓冲格式失败：{d}，提交时按句柄格式处理", .{setup});
        }
        return .{ .window = window.?, .surface_id = surface_id };
    }

    // 页面销毁或窗口关闭时释放原生窗口句柄。
    pub fn detach(self: *Surface) void {
        OH_NativeWindow_DestroyNativeWindow(self.window);
        self.width = 0;
        self.height = 0;
    }

    // 提交一整帧 BGRA 像素：宽度与高度必须与像素缓冲一致。
    pub fn present(self: *Surface, pixels: []const u32, width: u32, height: u32) bool {
        if (width == 0 or height == 0) {
            std.log.err("提交空尺寸的帧：{d}x{d}", .{ width, height });
            return false;
        }
        if (pixels.len < @as(usize, width) * @as(usize, height)) {
            std.log.err("像素缓冲长度 {d} 不足 {d}x{d}", .{ pixels.len, width, height });
            return false;
        }
        if (width != self.width or height != self.height) {
            const rc = OH_NativeWindow_NativeWindowHandleOpt(self.window, op_set_buffer_geometry, @as(i32, @intCast(width)), @as(i32, @intCast(height)));
            if (rc != 0) {
                std.log.err("设置缓冲几何 {d}x{d} 失败：{d}", .{ width, height, rc });
                return false;
            }
            self.width = width;
            self.height = height;
        }

        var buffer: ?*anyopaque = null;
        var fence: c_int = -1;
        const requested = OH_NativeWindow_NativeWindowRequestBuffer(self.window, &buffer, &fence);
        if (requested != 0 or buffer == null) {
            std.log.err("申请窗口缓冲失败：{d}", .{requested});
            if (fence >= 0) _ = std.os.linux.close(fence);
            return false;
        }
        // 生产前等消费者交还这个缓冲；拿不到就放弃这一帧。
        if (!waitFence(fence)) {
            std.log.err("等待窗口缓冲的同步栅栏超时", .{});
            _ = OH_NativeWindow_NativeWindowAbortBuffer(self.window, buffer.?);
            return false;
        }

        const handle = OH_NativeWindow_GetBufferHandleFromNative(buffer.?) orelse {
            std.log.err("窗口缓冲没有句柄", .{});
            _ = OH_NativeWindow_NativeWindowAbortBuffer(self.window, buffer.?);
            return false;
        };
        if (!copyRows(handle, pixels, width, height)) {
            _ = OH_NativeWindow_NativeWindowAbortBuffer(self.window, buffer.?);
            return false;
        }
        const flushed = OH_NativeWindow_NativeWindowFlushBuffer(self.window, buffer.?, -1, .{});
        if (flushed != 0) {
            std.log.err("提交窗口缓冲失败：{d}", .{flushed});
            return false;
        }
        return true;
    }
};

// 等同步栅栏。没有栅栏（负 fd）表示缓冲已经可用。
fn waitFence(fence: c_int) bool {
    if (fence < 0) return true;
    defer _ = std.os.linux.close(fence);
    var descriptors = [1]PollFd{.{ .fd = fence, .events = poll_in, .revents = 0 }};
    const rc = poll(&descriptors, descriptors.len, 1000);
    if (rc < 0) {
        std.log.err("poll 同步栅栏失败：{d}", .{rc});
        return false;
    }
    return rc > 0;
}

// 把整帧像素写进缓冲内存：句柄里的 stride 可能大于宽度，按行拷贝。
fn copyRows(handle: *BufferHandle, pixels: []const u32, width: u32, height: u32) bool {
    const target = handle.vir_addr orelse {
        std.log.err("窗口缓冲没有可写地址", .{});
        return false;
    };
    if (handle.width < @as(i32, @intCast(width)) or handle.height < @as(i32, @intCast(height)) or handle.stride < handle.width) {
        std.log.err("窗口缓冲尺寸 {d}x{d}（stride {d}）小于要写的内容", .{ handle.width, handle.height, handle.stride });
        return false;
    }
    const stride: usize = @intCast(handle.stride);
    const rows: usize = @intCast(height);
    if (handle.size > 0 and (stride * rows * @sizeOf(u32)) > @as(usize, @intCast(handle.size))) {
        std.log.err("窗口缓冲大小 {d} 装不下 {d} 行、stride {d} 的图像", .{ handle.size, rows, stride });
        return false;
    }
    const base: [*]u32 = @ptrCast(@alignCast(target));
    switch (handle.format) {
        format_bgra_8888 => {
            for (0..rows) |y| {
                @memcpy(base[y * stride ..][0..width], pixels[y * width ..][0..width]);
            }
        },
        format_rgba_8888 => {
            // 句柄是 RGBA8888 时把每个像素的红蓝换过来。
            for (0..rows) |y| {
                const row = pixels[y * width ..][0..width];
                for (row, 0..) |pixel, x| {
                    base[y * stride + x] = (pixel & 0xFF00FF00) | ((pixel & 0x00FF0000) >> 16) | ((pixel & 0x000000FF) << 16);
                }
            }
        },
        else => {
            std.log.err("不支持的窗口缓冲格式：{d}", .{handle.format});
            return false;
        },
    }
    return true;
}

comptime {
    if (@sizeOf(BufferHandle) != 64) @compileError("BufferHandle 必须是 64 字节");
    if (@offsetOf(BufferHandle, "vir_addr") != 32) @compileError("BufferHandle.virAddr 的偏移不对");
}
