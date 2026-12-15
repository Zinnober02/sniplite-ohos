//
// surface.zig
//
// 贴图窗与设置窗的画面去向：一个 surface 由 ArkTS 交来的 surfaceId 文本标识（形如
// w<windowId>，不保证是数字），整帧 BGRA 像素经 state.present_frame 交给呈现方
// （compositor.zig 的 Vulkan 交换链上传与 present）。
//
// 这里不自己往窗口缓冲里写：OHNativeWindow 由 compositor 从 ArkUI 的 SurfaceHolder 拿到，
// 交换链也只在那里，所以本文件只做 surface 的记录与格式检查。
//

const std = @import("std");
const state = @import("state.zig");

// surfaceId 文本的最大长度。
pub const max_id_len = 63;

// 一个正在呈现的 surface：编号文本与最近一次提交的尺寸。
pub const Surface = struct {
    id_text: [max_id_len + 1]u8 = @splat(0),
    id_len: usize = 0,
    width: u32 = 0,
    height: u32 = 0,

    // 记录一个 surface：surfaceId 是非空文本，原样转交给呈现方。
    pub fn attach(surface_id_text: []const u8) ?Surface {
        if (surface_id_text.len == 0 or surface_id_text.len > max_id_len) {
            std.log.err("surfaceId 长度不合法：{d} 字节", .{surface_id_text.len});
            return null;
        }
        var surface = Surface{ .id_len = surface_id_text.len };
        @memcpy(surface.id_text[0..surface_id_text.len], surface_id_text);
        return surface;
    }

    // surfaceId 文本，交给呈现方指明目标。
    pub fn id(self: *const Surface) []const u8 {
        return self.id_text[0..self.id_len];
    }

    // 记下这个 surface 的 text 是否就是给定的 surfaceId 文本。
    pub fn matches(self: *const Surface, surface_id_text: []const u8) bool {
        return std.mem.eql(u8, self.id(), surface_id_text);
    }

    // 页面销毁或窗口关闭：记下尺寸失效，呈现方会收到同样的通知。
    pub fn detach(self: *Surface) void {
        self.width = 0;
        self.height = 0;
    }

    // 提交一整帧 BGRA 像素（宽度与高度必须与像素缓冲一致）。
    pub fn present(self: *Surface, pixels: []const u32, width: u32, height: u32) bool {
        if (width == 0 or height == 0) {
            std.log.err("提交空尺寸的帧：{d}x{d}", .{ width, height });
            return false;
        }
        if (pixels.len < @as(usize, width) * @as(usize, height)) {
            std.log.err("像素缓冲长度 {d} 不足 {d}x{d}", .{ pixels.len, width, height });
            return false;
        }
        const sink = state.present_frame orelse {
            warnSinkMissing();
            return false;
        };
        if (!sink(self.id(), pixels, @intCast(width), @intCast(height))) {
            std.log.err("呈现方拒绝了 surface {s} 的 {d}x{d} 帧", .{ self.id(), width, height });
            return false;
        }
        self.width = width;
        self.height = height;
        return true;
    }
};

var sink_warned: bool = false;

// 呈现方（compositor）还没有挂上时只提示一次，避免逐帧刷屏。
fn warnSinkMissing() void {
    if (sink_warned) return;
    sink_warned = true;
    std.log.err("整帧呈现路径还没有挂上：state.present_frame 为空（需要 compositor 的 Vulkan 上传与交换链）", .{});
}

// 呈现方挂上以后重新允许提示，platform 启动时调用。
pub fn resetWarnings() void {
    sink_warned = false;
}
