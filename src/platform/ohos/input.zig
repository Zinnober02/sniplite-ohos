//
// input.zig
//
// 鸿蒙输入：在 native 建的 XComponent 节点上注册 ArkUI 节点事件，把 touch / mouse /
// key / focus / axis 事件翻译成核心的 snip_pointer_event_t 与 snip_key_event_t。
//
// XComponent 的 C 回调里没有轴事件，滚轮只能走节点事件 NODE_ON_AXIS；节点事件要求
// 节点由本侧建立（ArkTS 自建节点的 registerNodeEvent 返回 ARKUI_ERROR_CODE_ARKTS_NODE_NOT_SUPPORTED），
// 所以节点由这里建、由 compositor 挂进 ArkTS 给的 NodeContent。
//

const std = @import("std");
const types = @import("sniplite_types");
const compositor = @import("compositor.zig");
const state = @import("state.zig");
const ime = @import("ime.zig");

// ---- libace_ndk.z.so 的 ArkUI NDK 声明 ------------------------------------

pub const NodeHandle = ?*anyopaque;
pub const NodeContentHandle = ?*anyopaque;
pub const SurfaceHolder = ?*anyopaque;
pub const SurfaceCallback = ?*anyopaque;

// ArkUI_NativeAPIVariantKind：ARKUI_NATIVE_NODE = 0。
const native_node_variant: c_int = 0;

// ArkUI_NodeType / ArkUI_NodeAttributeType 里用到的取值。
const node_xcomponent: c_int = 12;
const attr_id: c_int = 5;
const attr_focusable: c_int = 39;
const attr_default_focus: c_int = 40;
const attr_focus_on_touch: c_int = 84;
const attr_xcomponent_type: c_int = 12001;
const xcomponent_type_surface: i32 = 0;

// ArkUI_NodeEventType 里用到的取值。
const event_touch: c_int = 0;
const event_area_change: c_int = 3;
const event_focus: c_int = 4;
const event_blur: c_int = 5;
const event_hover: c_int = 9;
const event_mouse: c_int = 10;
const event_click: c_int = 6;
const event_key: c_int = 21;
const event_key_pre_ime: c_int = 22;
const event_axis: c_int = 25;

// ArkUI_UIInputEvent_Type。
// ArkUI_UIInputEvent_Type：TOUCH=1、AXIS=2、MOUSE=3、KEY=4（见 ui_input_event.h）。
const uitype_touch: c_int = 1;
const uitype_mouse: c_int = 3;
const uitype_axis: c_int = 2;
const uitype_key: c_int = 4;
const source_mouse: c_int = 1;

// UI_TOUCH_EVENT_ACTION_*。
const touch_cancel: c_int = 0;
const touch_down: c_int = 1;
const touch_move: c_int = 2;
const touch_up: c_int = 3;

// UI_MOUSE_EVENT_ACTION_*。
const mouse_press: c_int = 1;
const mouse_release: c_int = 2;
const mouse_move: c_int = 3;
const mouse_cancel: c_int = 13;

// UI_MOUSE_EVENT_BUTTON_*。
const mouse_button_left: c_int = 1;
const mouse_button_right: c_int = 2;
const mouse_button_middle: c_int = 3;

// ArkUI_KeyEventType。
const key_down: c_int = 0;

// ArkUI_AttributeItem：value、size、string、object。
const AttributeItem = extern struct {
    value: ?[*]const u32,
    size: i32,
    string: ?[*:0]const u8,
    object: ?*anyopaque,
};

// ArkUI_NativeNodeAPI_1 的字段顺序与 native_node.h 一致。函数指针都占 8 字节，
// 字段位置由 comptime 检查固定在 registerNodeEvent 与 addNodeEventReceiver 上。
const NativeNodeApi = extern struct {
    version: i32,
    createNode: ?*const fn (node_type: c_int) callconv(.c) NodeHandle,
    disposeNode: ?*const fn (node: NodeHandle) callconv(.c) void,
    addChild: ?*anyopaque,
    removeChild: ?*anyopaque,
    insertChildAfter: ?*anyopaque,
    insertChildBefore: ?*anyopaque,
    insertChildAt: ?*anyopaque,
    setAttribute: ?*const fn (node: NodeHandle, attribute: c_int, item: *const AttributeItem) callconv(.c) c_int,
    getAttribute: ?*anyopaque,
    resetAttribute: ?*anyopaque,
    registerNodeEvent: ?*const fn (node: NodeHandle, event_type: c_int, target_id: i32, user_data: ?*anyopaque) callconv(.c) c_int,
    unregisterNodeEvent: ?*const fn (node: NodeHandle, event_type: c_int) callconv(.c) void,
    registerNodeEventReceiver: ?*anyopaque,
    unregisterNodeEventReceiver: ?*anyopaque,
    markDirty: ?*anyopaque,
    getTotalChildCount: ?*anyopaque,
    getChildAt: ?*anyopaque,
    getFirstChild: ?*anyopaque,
    getLastChild: ?*anyopaque,
    getPreviousSibling: ?*anyopaque,
    getNextSibling: ?*anyopaque,
    registerNodeCustomEvent: ?*anyopaque,
    unregisterNodeCustomEvent: ?*anyopaque,
    registerNodeCustomEventReceiver: ?*anyopaque,
    unregisterNodeCustomEventReceiver: ?*anyopaque,
    setMeasuredSize: ?*anyopaque,
    setLayoutPosition: ?*anyopaque,
    getMeasuredSize: ?*anyopaque,
    getLayoutPosition: ?*anyopaque,
    measureNode: ?*anyopaque,
    layoutNode: ?*anyopaque,
    addNodeEventReceiver: ?*const fn (node: NodeHandle, receiver: *const fn (event: ?*anyopaque) callconv(.c) void) callconv(.c) c_int,
    removeNodeEventReceiver: ?*anyopaque,
    addNodeCustomEventReceiver: ?*anyopaque,
    removeNodeCustomEventReceiver: ?*anyopaque,
    setUserData: ?*anyopaque,
    getUserData: ?*anyopaque,
    setLengthMetricUnit: ?*anyopaque,
    getParent: ?*anyopaque,
    removeAllChildren: ?*anyopaque,
};

comptime {
    if (@offsetOf(NativeNodeApi, "registerNodeEvent") != 88) @compileError("registerNodeEvent 的偏移不是 88");
    if (@offsetOf(NativeNodeApi, "addNodeEventReceiver") != 256) @compileError("addNodeEventReceiver 的偏移不是 256");
}

extern "c" fn OH_ArkUI_QueryModuleInterfaceByName(variant: c_int, struct_name: [*:0]const u8) ?*anyopaque;
extern "c" fn OH_ArkUI_GetNodeContentFromNapiValue(env: ?*anyopaque, value: ?*anyopaque, content: *NodeContentHandle) c_int;
extern "c" fn OH_ArkUI_NodeContent_AddNode(content: NodeContentHandle, node: NodeHandle) c_int;
extern "c" fn OH_ArkUI_NodeContent_RemoveNode(content: NodeContentHandle, node: NodeHandle) c_int;
extern "c" fn OH_ArkUI_SurfaceHolder_Create(node: NodeHandle) SurfaceHolder;
extern "c" fn OH_ArkUI_SurfaceHolder_Dispose(holder: SurfaceHolder) void;
extern "c" fn OH_ArkUI_SurfaceHolder_SetUserData(holder: SurfaceHolder, data: ?*anyopaque) c_int;
extern "c" fn OH_ArkUI_SurfaceHolder_GetUserData(holder: SurfaceHolder) ?*anyopaque;
extern "c" fn OH_ArkUI_XComponent_GetNativeWindow(holder: SurfaceHolder) ?*anyopaque;
extern "c" fn OH_ArkUI_SurfaceHolder_AddSurfaceCallback(holder: SurfaceHolder, callback: SurfaceCallback) c_int;
extern "c" fn OH_ArkUI_SurfaceCallback_Create() SurfaceCallback;
extern "c" fn OH_ArkUI_SurfaceCallback_Dispose(callback: SurfaceCallback) void;
extern "c" fn OH_ArkUI_SurfaceCallback_SetSurfaceCreatedEvent(callback: SurfaceCallback, handler: ?*const fn (holder: SurfaceHolder) callconv(.c) void) void;
extern "c" fn OH_ArkUI_SurfaceCallback_SetSurfaceChangedEvent(callback: SurfaceCallback, handler: ?*const fn (holder: SurfaceHolder, width: u64, height: u64) callconv(.c) void) void;
extern "c" fn OH_ArkUI_SurfaceCallback_SetSurfaceDestroyedEvent(callback: SurfaceCallback, handler: ?*const fn (holder: SurfaceHolder) callconv(.c) void) void;

extern "c" fn OH_ArkUI_NodeEvent_GetEventType(event: ?*anyopaque) c_int;
extern "c" fn OH_ArkUI_NodeEvent_GetInputEvent(event: ?*anyopaque) ?*anyopaque;
extern "c" fn OH_ArkUI_NodeEvent_GetUserData(event: ?*anyopaque) ?*anyopaque;
extern "c" fn OH_ArkUI_UIInputEvent_GetType(event: ?*anyopaque) c_int;
extern "c" fn OH_ArkUI_UIInputEvent_GetSourceType(event: ?*anyopaque) c_int;
extern "c" fn OH_ArkUI_UIInputEvent_GetAction(event: ?*anyopaque) c_int;
extern "c" fn OH_ArkUI_UIInputEvent_GetTargetDisplayId(event: ?*anyopaque) c_int;
extern "c" fn OH_ArkUI_PointerEvent_GetWindowX(event: ?*anyopaque) f32;
extern "c" fn OH_ArkUI_PointerEvent_GetX(event: ?*anyopaque) f32;
extern "c" fn OH_ArkUI_PointerEvent_GetY(event: ?*anyopaque) f32;
extern "c" fn OH_ArkUI_PointerEvent_GetDisplayX(event: ?*anyopaque) f32;
extern "c" fn OH_ArkUI_PointerEvent_GetDisplayY(event: ?*anyopaque) f32;
extern "c" fn OH_ArkUI_PointerEvent_GetWindowY(event: ?*anyopaque) f32;
extern "c" fn OH_ArkUI_PointerEvent_GetGlobalDisplayX(event: ?*anyopaque) f32;
extern "c" fn OH_ArkUI_PointerEvent_GetGlobalDisplayY(event: ?*anyopaque) f32;
extern "c" fn OH_ArkUI_MouseEvent_GetMouseButton(event: ?*anyopaque) c_int;
extern "c" fn OH_ArkUI_MouseEvent_GetMouseAction(event: ?*anyopaque) c_int;
extern "c" fn OH_ArkUI_AxisEvent_GetVerticalAxisValue(event: ?*anyopaque) f64;
extern "c" fn OH_ArkUI_AxisEvent_GetHorizontalAxisValue(event: ?*anyopaque) f64;
extern "c" fn OH_ArkUI_KeyEvent_GetType(event: ?*anyopaque) c_int;
extern "c" fn OH_ArkUI_KeyEvent_GetKeyCode(event: ?*anyopaque) c_int;
extern "c" fn OH_ArkUI_KeyEvent_GetUnicode(event: ?*anyopaque) u32;
extern "c" fn OH_ArkUI_KeyEvent_SetConsumed(event: ?*anyopaque, consumed: bool) void;

// ---- 节点与事件 -----------------------------------------------------------

// 要注册的节点事件：触屏、鼠标、悬停、点击、键盘、焦点、轴事件、区域变化。
// 点击事件单独注册：ArkTS 侧把一次按下加抬起合成为 NODE_ON_CLICK 时只有它有。
const registered_events = [_]c_int{ event_touch, event_mouse, event_hover, event_click, event_key, event_key_pre_ime, event_focus, event_blur, event_axis, event_area_change };

var node_api_cache: ?*NativeNodeApi = null;

// ArkUI 的节点接口表。取不到时返回 null，调用点按失败处理。
fn nodeApi() ?*NativeNodeApi {
    if (node_api_cache) |api| return api;
    const found = OH_ArkUI_QueryModuleInterfaceByName(native_node_variant, "ArkUI_NativeNodeAPI_1") orelse {
        std.log.err("OH_ArkUI_QueryModuleInterfaceByName 取不到 ArkUI_NativeNodeAPI_1", .{});
        return null;
    };
    node_api_cache = @ptrCast(@alignCast(found));
    return node_api_cache;
}

// 每个 surface 的 ArkUI 节点与 surface holder。surface 销毁时按引用顺序拆。
pub const NodeBinding = struct {
    node: NodeHandle = null,
    holder: SurfaceHolder = null,
    callback: SurfaceCallback = null,
    content: NodeContentHandle = null,
};

// 建节点过程中已经拿到的 ArkUI 对象。任何一步失败都要按这个顺序放掉：
// 先摘 surface 回调，再放 holder，最后释放节点，否则节点与 surface 会留在树上泄漏。
const PartialNode = struct {
    node: NodeHandle = null,
    holder: SurfaceHolder = null,
    callback: SurfaceCallback = null,
};

fn releasePartial(partial: *PartialNode) void {
    if (partial.callback) |callback| OH_ArkUI_SurfaceCallback_Dispose(callback);
    if (partial.holder) |holder| OH_ArkUI_SurfaceHolder_Dispose(holder);
    if (partial.node) |node| disposeNode(node);
    partial.* = .{};
}

// 释放一个 ArkUI 节点；接口表取不到时退回不释放并写明。
fn disposeNode(node: NodeHandle) void {
    if (node == null) return;
    const api = nodeApi() orelse {
        std.log.warn("节点接口表取不到，节点没有释放", .{});
        return;
    };
    const dispose = api.disposeNode orelse {
        std.log.warn("节点接口表没有 disposeNode，节点没有释放", .{});
        return;
    };
    dispose(node);
}

// 在 ArkTS 交来的 NodeContent 里建一个 XComponent 节点，并挂上 surface 回调与输入事件。
// surface_index 当成句柄的负载传给 ArkUI，回调里凭它找回本侧记录。
pub fn bindSurface(content: NodeContentHandle, surface_index: usize) ?NodeBinding {
    const api = nodeApi() orelse return null;
    var partial = PartialNode{};
    errdefer releasePartial(&partial);
    const create_node = api.createNode orelse {
        std.log.err("节点接口表没有 createNode", .{});
        return null;
    };
    const set_attribute = api.setAttribute orelse {
        std.log.err("节点接口表没有 setAttribute", .{});
        return null;
    };
    const node = create_node(node_xcomponent) orelse {
        std.log.err("createNode(ARKUI_NODE_XCOMPONENT) 失败", .{});
        return null;
    };
    partial.node = node;
    const surface_kind: u32 = @bitCast(xcomponent_type_surface);
    var item = AttributeItem{ .value = @ptrCast(&surface_kind), .size = 1, .string = null, .object = null };
    if (set_attribute(node, attr_xcomponent_type, &item) != 0) {
        std.log.err("setAttribute(NODE_XCOMPONENT_TYPE=SURFACE) 失败", .{});
        return null;
    }
    var on: u32 = 1;
    item = .{ .value = @ptrCast(&on), .size = 1, .string = null, .object = null };
    if (set_attribute(node, attr_focusable, &item) != 0) std.log.warn("setAttribute(NODE_FOCUSABLE) 失败", .{});
    if (set_attribute(node, attr_default_focus, &item) != 0) std.log.warn("setAttribute(NODE_DEFAULT_FOCUS) 失败", .{});
    if (set_attribute(node, attr_focus_on_touch, &item) != 0) std.log.warn("setAttribute(NODE_FOCUS_ON_TOUCH) 失败", .{});
    var name_item = AttributeItem{ .value = null, .size = 0, .string = "sniplite-surface", .object = null };
    _ = set_attribute(node, attr_id, &name_item);

    const holder = OH_ArkUI_SurfaceHolder_Create(node) orelse {
        std.log.err("OH_ArkUI_SurfaceHolder_Create 失败", .{});
        return null;
    };
    partial.holder = holder;
    const callback = OH_ArkUI_SurfaceCallback_Create() orelse {
        std.log.err("OH_ArkUI_SurfaceCallback_Create 失败", .{});
        return null;
    };
    partial.callback = callback;
    OH_ArkUI_SurfaceCallback_SetSurfaceCreatedEvent(callback, onSurfaceCreated);
    OH_ArkUI_SurfaceCallback_SetSurfaceChangedEvent(callback, onSurfaceChanged);
    OH_ArkUI_SurfaceCallback_SetSurfaceDestroyedEvent(callback, onSurfaceDestroyed);
    if (OH_ArkUI_SurfaceHolder_SetUserData(holder, @ptrFromInt(surface_index + 1)) != 0) {
        std.log.err("OH_ArkUI_SurfaceHolder_SetUserData 失败", .{});
        return null;
    }
    if (OH_ArkUI_SurfaceHolder_AddSurfaceCallback(holder, callback) != 0) {
        std.log.err("OH_ArkUI_SurfaceHolder_AddSurfaceCallback 失败", .{});
        return null;
    }
    const register = api.registerNodeEvent orelse {
        std.log.err("节点接口表没有 registerNodeEvent", .{});
        return null;
    };
    const add_receiver = api.addNodeEventReceiver orelse {
        std.log.err("节点接口表没有 addNodeEventReceiver", .{});
        return null;
    };
    const user: ?*anyopaque = @ptrFromInt(surface_index + 1);
    for (registered_events) |kind| {
        if (register(node, kind, 0, user) != 0) std.log.warn("registerNodeEvent({d}) 失败", .{kind});
    }
    if (add_receiver(node, nodeEventReceiver) != 0) std.log.err("addNodeEventReceiver 失败", .{});
    if (OH_ArkUI_NodeContent_AddNode(content, node) != 0) {
        std.log.err("OH_ArkUI_NodeContent_AddNode 失败", .{});
        return null;
    }
    // 节点已经交给 NodeContent，从这里起归调用方（compositor 的 surface 记录）管。
    partial = .{};
    return .{ .node = node, .holder = holder, .callback = callback, .content = content };
}

// 摘掉 surface 回调与节点事件，并把节点从 NodeContent 上取下。
pub fn unbindSurface(binding: NodeBinding) void {
    if (binding.callback) |callback| OH_ArkUI_SurfaceCallback_Dispose(callback);
    if (binding.node) |node| {
        if (nodeApi()) |api| {
            if (api.unregisterNodeEvent) |unregister| {
                for (registered_events) |kind| {
                    unregister(node, kind);
                }
            }
        }
        if (binding.content) |content| {
            if (OH_ArkUI_NodeContent_RemoveNode(content, node) != 0) std.log.warn("OH_ArkUI_NodeContent_RemoveNode 失败", .{});
        }
        // 摘出树之后节点由本侧释放，否则每开关一次窗口就留下一个节点。
        disposeNode(node);
    }
    if (binding.holder) |holder| OH_ArkUI_SurfaceHolder_Dispose(holder);
}

// ArkTS 的 NodeContent napi 值转成句柄。
pub fn contentFromNapi(env: ?*anyopaque, value: ?*anyopaque) NodeContentHandle {
    var content: NodeContentHandle = null;
    if (OH_ArkUI_GetNodeContentFromNapiValue(env, value, &content) != 0) {
        std.log.err("OH_ArkUI_GetNodeContentFromNapiValue 失败", .{});
        return null;
    }
    return content;
}

// holder 上存着 surface 下标加一。
pub fn surfaceIndexOf(holder: SurfaceHolder) ?usize {
    const raw = OH_ArkUI_SurfaceHolder_GetUserData(holder) orelse return null;
    const value = @intFromPtr(raw);
    if (value == 0) return null;
    return value - 1;
}

fn onSurfaceCreated(holder: SurfaceHolder) callconv(.c) void {
    const index = surfaceIndexOf(holder) orelse return;
    const window = OH_ArkUI_XComponent_GetNativeWindow(holder) orelse {
        std.log.err("surface {d} 创建回调没有拿到 native window", .{index});
        return;
    };
    compositor.onSurfaceCreated(index, window);
}

fn onSurfaceChanged(holder: SurfaceHolder, width: u64, height: u64) callconv(.c) void {
    const index = surfaceIndexOf(holder) orelse return;
    compositor.onSurfaceResized(index, @intCast(width), @intCast(height));
}

fn onSurfaceDestroyed(holder: SurfaceHolder) callconv(.c) void {
    const index = surfaceIndexOf(holder) orelse return;
    compositor.onSurfaceDestroyed(index);
}

// ---- 事件翻译 -------------------------------------------------------------

// 修饰键状态由键盘事件自己维护：指针事件上没有统一的修饰键查询。
var modifiers: u32 = 0;

// 双击判定：与 Windows/macOS 平台一样，第二次左键按下直接发 double_click，
// 不再发 down，松开仍然按 up 处理。
const max_click_tracks = 8;
const double_click_ms: f64 = 500.0;
const double_click_distance: i32 = 16;
const ClickTrack = struct { active: bool = false, at_ms: f64 = 0, x: i32 = 0, y: i32 = 0 };
var click_tracks: [max_click_tracks]ClickTrack = @splat(.{});

fn pressKind(index: usize, button: types.Button, x: i32, y: i32) types.PointerKind {
    if (button != .left or index >= click_tracks.len) return .down;
    const now = state.monotonicMs();
    const track = &click_tracks[index];
    if (track.active and now - track.at_ms <= double_click_ms and
        @abs(x - track.x) <= double_click_distance and @abs(y - track.y) <= double_click_distance)
    {
        track.active = false;
        return .double_click;
    }
    track.* = .{ .active = true, .at_ms = now, .x = x, .y = y };
    return .down;
}

fn clearClickTrack(index: usize) void {
    if (index < click_tracks.len) click_tracks[index].active = false;
}

fn setKeyModifier(key_code: c_int, down: bool) void {
    const bit: u32 = switch (key_code) {
        2047, 2048 => types.MOD_SHIFT,
        2072, 2073 => types.MOD_CTRL,
        2045, 2046 => types.MOD_ALT,
        2076, 2077 => types.MOD_SUPER,
        else => return,
    };
    if (down) modifiers |= bit else modifiers &= ~bit;
}

// 鸿蒙键码到 Windows 虚拟键码：核心的编辑器绑定与热键表都按虚拟键码比较。
fn virtualKey(key_code: c_int) u32 {
    return switch (key_code) {
        2012 => 0x26,
        2013 => 0x28,
        2014 => 0x25,
        2015 => 0x27,
        2043 => 0xBC,
        2044 => 0xBE,
        2049 => 0x09,
        2050 => 0x20,
        2054 => 0x0D,
        2055 => 0x08,
        2056 => 0xC0,
        2057 => 0xBD,
        2058 => 0xBB,
        2059 => 0xDB,
        2060 => 0xDD,
        2061 => 0xDC,
        2062 => 0xBA,
        2063 => 0xDE,
        2064 => 0xBF,
        2068 => 0x21,
        2069 => 0x22,
        2070 => 0x1B,
        2071 => 0x2E,
        2075 => 0x91,
        2079 => 0x2C,
        2080 => 0x13,
        2081 => 0x24,
        2082 => 0x23,
        2083 => 0x2D,
        2047, 2048 => 0x10,
        2072, 2073 => 0x11,
        2045, 2046 => 0x12,
        2076, 2077 => 0x5B,
        2000...2009 => @as(u32, 0x30) + @as(u32, @intCast(key_code - 2000)),
        2017...2042 => @as(u32, 0x41) + @as(u32, @intCast(key_code - 2017)),
        2090...2101 => @as(u32, 0x70) + @as(u32, @intCast(key_code - 2090)),
        2103...2112 => @as(u32, 0x60) + @as(u32, @intCast(key_code - 2103)),
        else => 0,
    };
}

fn keyCodeOf(key_code: c_int) types.KeyCode {
    return switch (key_code) {
        2070 => .escape,
        2054 => .enter,
        2055 => .backspace,
        2071 => .delete,
        2049 => .tab,
        2014 => .left,
        2015 => .right,
        2012 => .up,
        2013 => .down,
        2017 => .a,
        2019 => .c,
        2020 => .d,
        2023 => .g,
        2028 => .l,
        2031 => .o,
        2032 => .p,
        2034 => .r,
        2035 => .s,
        2036 => .t,
        2039 => .w,
        2041 => .y,
        2042 => .z,
        2001 => .num_1,
        2002 => .num_2,
        2003 => .num_3,
        2004 => .num_4,
        2005 => .num_5,
        2006 => .num_6,
        2007 => .num_7,
        2008 => .num_8,
        2009 => .num_9,
        else => .unknown,
    };
}

// ArkUI 指针坐标（节点内与屏幕坐标）给的是 vp，核心与各窗口处理器要物理像素。
fn pxOf(vp: f32) i32 {
    return @intFromFloat(@round(vp * state.uiScale()));
}

// 指针事件所在显示屏的登记序号；找不到时退回 0。
fn displayIndex(event: ?*anyopaque) i32 {
    const display_id = OH_ArkUI_UIInputEvent_GetTargetDisplayId(event);
    if (display_id < 0) return 0;
    const target: u64 = @intCast(display_id);
    for (state.display_infos[0..state.max_session_displays], 0..) |info, i| {
        if (info.width > 0 and info.height > 0 and info.id == target) return @intCast(i);
    }
    return 0;
}

fn mouseButton(button: c_int) types.Button {
    return switch (button) {
        mouse_button_left => .left,
        mouse_button_right => .right,
        mouse_button_middle => .middle,
        else => .none,
    };
}

fn nodeEventReceiver(event: ?*anyopaque) callconv(.c) void {
    const raw = OH_ArkUI_NodeEvent_GetUserData(event) orelse return;
    const index = @intFromPtr(raw) - 1;
    const event_type = OH_ArkUI_NodeEvent_GetEventType(event);
    if (event_type == event_focus) {
        compositor.onFocus(index, true);
        return;
    }
    if (event_type == event_blur) {
        compositor.onFocus(index, false);
        return;
    }
    if (event_type == event_area_change) return;
    if (event_type == event_key_pre_ime) {
        const pre_event = OH_ArkUI_NodeEvent_GetInputEvent(event) orelse return;
        if (OH_ArkUI_UIInputEvent_GetType(pre_event) == uitype_key) dispatchKeyPreIme(index, pre_event);
        return;
    }
    if (event_type == event_click) {
        std.log.info("节点事件：NODE_ON_CLICK", .{});
        return;
    }
    const input_event = OH_ArkUI_NodeEvent_GetInputEvent(event) orelse {
        // 悬停进出的节点事件不带输入事件对象，属正常情况。
        if (event_type != event_hover) noteUnexpected(event_type, -1, 0);
        return;
    };
    const input_type = OH_ArkUI_UIInputEvent_GetType(input_event);
    noteUnexpected(event_type, input_type, OH_ArkUI_UIInputEvent_GetAction(input_event));
    switch (input_type) {
        uitype_touch => {
            // 鼠标操作会同时产生一对触摸与鼠标节点事件：触摸那套跳过，免得一次点击算两次。
            if (OH_ArkUI_UIInputEvent_GetSourceType(input_event) == source_mouse) return;
            dispatchTouch(index, input_event);
        },
        uitype_mouse => dispatchMouse(index, input_event),
        uitype_axis => dispatchAxis(index, input_event),
        uitype_key => dispatchKey(index, input_event),
        else => {},
    }
}

// 只在前 16 个未识别事件上记一行，免得事件洪泛把 hilog 冲掉。
var unexpected_logged: u32 = 0;

fn noteUnexpected(event_type: c_int, input_type: c_int, action: c_int) void {
    const expected = event_type == event_touch or event_type == event_mouse or event_type == event_hover or event_type == event_key or event_type == event_axis;
    if (expected and input_type >= 0) return;
    if (unexpected_logged >= 16) return;
    unexpected_logged += 1;
    std.log.info("节点事件 event_type={d} input_type={d} action={d}", .{ event_type, input_type, action });
}

fn dispatchTouch(index: usize, event: ?*anyopaque) void {
    const action = OH_ArkUI_UIInputEvent_GetAction(event);
    if (action == touch_cancel) {
        // 取消不走松手：核心按指针捕获丢失收尾，别的窗口按松手处理。
        clearClickTrack(index);
        compositor.onPointerCancel(
            index,
            pxOf(OH_ArkUI_PointerEvent_GetX(event)),
            pxOf(OH_ArkUI_PointerEvent_GetY(event)),
            modifiers,
        );
        return;
    }
    var phase: types.PointerKind = switch (action) {
        touch_down => .down,
        touch_move => .move,
        touch_up => .up,
        else => return,
    };
    const x = pxOf(OH_ArkUI_PointerEvent_GetX(event));
    const y = pxOf(OH_ArkUI_PointerEvent_GetY(event));
    if (phase == .down) phase = pressKind(index, .left, x, y);
    compositor.onPointer(
        index,
        displayIndex(event),
        phase,
        .left,
        x,
        y,
        pxOf(OH_ArkUI_PointerEvent_GetDisplayX(event)),
        pxOf(OH_ArkUI_PointerEvent_GetDisplayY(event)),
        pxOf(OH_ArkUI_PointerEvent_GetGlobalDisplayX(event)),
        pxOf(OH_ArkUI_PointerEvent_GetGlobalDisplayY(event)),
        modifiers,
        0,
    );
}

fn dispatchMouse(index: usize, event: ?*anyopaque) void {
    const action = OH_ArkUI_MouseEvent_GetMouseAction(event);
    if (action == mouse_cancel) {
        clearClickTrack(index);
        compositor.onPointerCancel(
            index,
            pxOf(OH_ArkUI_PointerEvent_GetX(event)),
            pxOf(OH_ArkUI_PointerEvent_GetY(event)),
            modifiers,
        );
        return;
    }
    var phase: types.PointerKind = switch (action) {
        mouse_press => .down,
        mouse_move => .move,
        mouse_release => .up,
        else => return,
    };
    const button: types.Button = if (phase == .move) .none else mouseButton(OH_ArkUI_MouseEvent_GetMouseButton(event));
    const press_x = pxOf(OH_ArkUI_PointerEvent_GetX(event));
    const press_y = pxOf(OH_ArkUI_PointerEvent_GetY(event));
    if (phase == .down) phase = pressKind(index, button, press_x, press_y);
    compositor.onPointer(
        index,
        displayIndex(event),
        phase,
        button,
        pxOf(OH_ArkUI_PointerEvent_GetX(event)),
        pxOf(OH_ArkUI_PointerEvent_GetY(event)),
        pxOf(OH_ArkUI_PointerEvent_GetDisplayX(event)),
        pxOf(OH_ArkUI_PointerEvent_GetDisplayY(event)),
        pxOf(OH_ArkUI_PointerEvent_GetGlobalDisplayX(event)),
        pxOf(OH_ArkUI_PointerEvent_GetGlobalDisplayY(event)),
        modifiers,
        0,
    );
}

fn dispatchAxis(index: usize, event: ?*anyopaque) void {
    const vertical = OH_ArkUI_AxisEvent_GetVerticalAxisValue(event);
    const horizontal = OH_ArkUI_AxisEvent_GetHorizontalAxisValue(event);
    if (vertical == 0.0 and horizontal == 0.0) return;
    // 鸿蒙的轴值与核心、另外两平台的约定相反：核心以向上滚动为正（Windows 的滚轮前滚、macOS 的 scrollingDeltaY 都为正）。
    const delta: f32 = -@as(f32, if (vertical != 0.0) @floatCast(vertical) else @floatCast(horizontal));
    compositor.onPointer(
        index,
        displayIndex(event),
        .wheel,
        .none,
        pxOf(OH_ArkUI_PointerEvent_GetX(event)),
        pxOf(OH_ArkUI_PointerEvent_GetY(event)),
        pxOf(OH_ArkUI_PointerEvent_GetDisplayX(event)),
        pxOf(OH_ArkUI_PointerEvent_GetDisplayY(event)),
        pxOf(OH_ArkUI_PointerEvent_GetGlobalDisplayX(event)),
        pxOf(OH_ArkUI_PointerEvent_GetGlobalDisplayY(event)),
        modifiers,
        delta,
    );
}

fn dispatchKey(index: usize, event: ?*anyopaque) void {
    const key_code = OH_ArkUI_KeyEvent_GetKeyCode(event);
    const down = OH_ArkUI_KeyEvent_GetType(event) == key_down;
    setKeyModifier(key_code, down);
    const event_value = types.KeyEvent{
        .key = keyCodeOf(key_code),
        .modifiers = modifiers,
        .is_down = down,
        .virtual_key = virtualKey(key_code),
    };
    if (compositor.onKey(index, &event_value)) OH_ArkUI_KeyEvent_SetConsumed(event, true);
}

fn dispatchKeyPreIme(index: usize, event: ?*anyopaque) void {
    const key_code = OH_ArkUI_KeyEvent_GetKeyCode(event);
    const down = OH_ArkUI_KeyEvent_GetType(event) == key_down;
    const unicode = OH_ArkUI_KeyEvent_GetUnicode(event);
    setKeyModifier(key_code, down);
    const event_value = types.KeyEvent{
        .key = keyCodeOf(key_code),
        .modifiers = modifiers,
        .is_down = down,
        .virtual_key = virtualKey(key_code),
    };
    const result = ime.preImeKey(&event_value, unicode);
    std.log.info("preIME virtual_key=0x{x} down={} → {s}", .{ event_value.virtual_key, down, @tagName(result) });
    switch (result) {
        .pass => return,
        .consume => OH_ArkUI_KeyEvent_SetConsumed(event, true),
        .app => {
            OH_ArkUI_KeyEvent_SetConsumed(event, true);
            _ = compositor.onKey(index, &event_value);
        },
    }
}

comptime {
    if (@sizeOf(AttributeItem) != 32) @compileError("ArkUI_AttributeItem 必须是 32 字节");
}
