//
// sys.zig
//
// 鸿蒙系统能力中多个文件共用的部分：核心设置快照、可见窗口布局表与指针位置。
//

const std = @import("std");

// ---- 核心设置快照 ----------------------------------------------------------

// snip_settings_t：字段顺序与 snip_core.h 一致。
pub const NativeSettings = extern struct {
    show_tray: bool,
    autostart: bool,
    open_capture: bool,
    yield_fullscreen: bool,
    pin_top: bool,
    pin_text: bool,
    rec_border: bool,
    rec_cursor: bool,
    app_prefix: bool,
    app_title: bool,
    ocr_table: bool,
    capture_gdi: bool,
    fps: i32,
    rec_quality: i32,
    rec_kbps: i32,
    rec_countdown: i32,
    rec_format: i32,
    rec_audio: i32,
    detect_mode: i32,
    rec_click_fx: bool,
    hdr_output: bool,
    ocr_enabled: bool,
    save_jpeg: bool,
};

extern "c" fn snip_core_settings() NativeSettings;

// 核心当前的设置快照。
pub fn settings() NativeSettings {
    return snip_core_settings();
}

// ---- 可见窗口布局 ----------------------------------------------------------

// 一个可见窗口在屏幕坐标系里的矩形（OH_WindowManager 的 WindowRect）。
pub const WindowRect = extern struct { pos_x: i32, pos_y: i32, width: u32, height: u32 };

extern "c" fn OH_WindowManager_GetAllWindowLayoutInfoList(display_id: i64, list: *[*]WindowRect, count: *usize) i32;
extern "c" fn OH_WindowManager_ReleaseAllWindowLayoutInfoList(list: [*]WindowRect) void;

// 某块屏幕上按窗口层级排列的可见窗口矩形（最上层的在前）。返回的切片用
// releaseWindowLayouts 释放；查询失败或没有窗口时返回 null 并写 hilog。
pub fn windowLayouts(display_id: u64) ?[]WindowRect {
    if (display_id > @as(u64, @intCast(std.math.maxInt(i64)))) {
        std.log.err("屏幕编号 {d} 超出窗口布局查询范围", .{display_id});
        return null;
    }
    var list: [*]WindowRect = undefined;
    var count: usize = 0;
    const rc = OH_WindowManager_GetAllWindowLayoutInfoList(@intCast(display_id), &list, &count);
    if (rc != 0 or count == 0) {
        std.log.warn("取屏幕 {d} 的窗口布局失败：ret={d}，窗口数={d}", .{ display_id, rc, count });
        return null;
    }
    return list[0..count];
}

pub fn releaseWindowLayouts(list: []WindowRect) void {
    OH_WindowManager_ReleaseAllWindowLayoutInfoList(list.ptr);
}

// ---- 指针位置 --------------------------------------------------------------

extern "c" fn OH_Input_GetPointerLocation(display_id: *i32, display_x: *f64, display_y: *f64) c_int;

pub const PointerLocation = struct {
    // 指针所在屏幕的 OH 物理屏编号。
    display_id: i32,
    // 屏幕坐标系里的位置（物理像素）。
    x: f64,
    y: f64,
};

// 当前指针所在的屏幕与位置；取不到返回 null 并写 hilog。
pub fn pointerLocation() ?PointerLocation {
    var display_id: i32 = 0;
    var x: f64 = 0.0;
    var y: f64 = 0.0;
    if (OH_Input_GetPointerLocation(&display_id, &x, &y) != 0) {
        std.log.warn("取指针位置失败", .{});
        return null;
    }
    return .{ .display_id = display_id, .x = x, .y = y };
}

comptime {
    if (@sizeOf(NativeSettings) != 44) @compileError("NativeSettings 的布局与 snip_settings_t 不一致");
}
