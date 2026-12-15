# sniplite 鸿蒙 NAPI 边界（定稿）

状态：定稿（T1，2026-12-15）。改导出签名或 op 之前先改本文件，再改实现。

本文件规定 ArkTS 外壳与 Zig 平台库之间的全部调用：ArkTS 调 native 的导出，native 调 ArkTS 的宿主 op。方案见 `docs/ohos-port-plan.md` 第 7 节，平台钩子与鸿蒙 API 的对应见第 6 节。

## 1. 库与约定

| 项 | 值 |
| --- | --- |
| 动态库 | `zig-out/lib/libsniplite.so`；`zig build ohos` 同时把它拷到 `ohos/entry/libs/arm64-v8a/`，HAP 里位于 `libs/arm64-v8a/` |
| NAPI 模块名 | `sniplite`。模块登记放在 `.init_array`，动态链接器加载库时调 `napi_module_register` |
| ArkTS 导入 | `import sniplite from 'libsniplite.so'`，声明在 `ohos/entry/src/main/types/libsniplite/index.d.ts` |
| 实现位置 | 导出表在 `src/platform/ohos/module.zig`，行为在 `src/platform/ohos/platform.zig`，宿主调用与进程状态在 `src/platform/ohos/state.zig` |
| 日志 | hilog 域 `0xD001`，标签 `Sniplite`（`hdc shell hilog \| grep Sniplite` 看全部输出） |

约定：

- 所有导出返回 `boolean`。参数个数或类型不对就抛 JS Error（`napi_throw_error`，消息以入口名开头）；运行期失败返回 `false` 并写一行 hilog。
- 所有导出只在 UI 线程调用。native 不在别的线程调 ArkTS；别处的异步工作完成后经 `hostResult` 回到 UI 线程。
- 核心未启动时 `hotkey`、`action`、`textInput`、`hostResult` 返回 `false`，`stop` 是空操作。
- 核心没有提供的能力让对应钩子保持空指针，核心按空判定禁用该功能（方案第 6 节）。
- 需要新的导出时，先在本文件加一条，再改 `module.zig` 的导出表与 `index.d.ts`，两边必须同名同参。

## 2. 导出（ArkTS 到 native）

### start(host: Host): boolean

`host` 是对象，属性 `filesDir` 是应用沙箱 files 目录的绝对路径（`UIAbilityContext.filesDir`），方法 `host(op, json, id)` 见第 3 节。

native 用 `napi_create_reference` 持有这个对象，装好 `snip_platform_t` 后调 `snip_core_init`。成功返回 `true` 并写一行 INFO（版本与 filesDir）；已经启动过返回 `false`（记 WARN）；核心初始化失败返回 `false`（记 ERROR，host 引用已释放）。参数不是对象、`filesDir` 不是绝对路径字符串时抛 Error。

### stop(): boolean

调 `snip_core_shutdown`，删 host 引用并清空进程状态。未启动时什么都不做，总返回 `true`。

### attachSurface(surfaceId: string, windowId: number, displayId: number, kind: string): boolean

XComponent 交出它的 surface 与所在窗口。`kind` 取 `main`（EntryAbility 主窗）、`overlay`（覆盖窗）、`pin`（贴图窗）、`settings`（设置窗）。
当前（T1）没有接合成器：只在 hilog 记一行 ERROR 并返回 `false`。T2 的 `compositor.zig` 用 `OH_NativeWindow_CreateNativeWindowFromSurfaceId` 建原生窗口与交换链后替换。

### detachSurface(surfaceId: string): boolean

页面销毁时调用。没有登记过的 surfaceId 返回 `false`。当前返回 `false`（T2）。

### surfaceResized(surfaceId: string, width: number, height: number): boolean

XComponent 尺寸变化，`width`、`height` 为非负整数像素。当前返回 `false`（T2）。

### windowReady(windowId: number): boolean

ArkTS 在窗口显示之后（`showWindow` 完成、页面加载完）调用，native 记录窗口就绪后才向它提交帧。当前返回 `false`（T2）。

### hotkey(slot: number): boolean

全局快捷键按下，`slot` 取 0 到 10，含义与 `core/action.zig` 的 `HotkeySlot` 一致：

| slot | 含义 | slot | 含义 |
| --- | --- | --- | --- |
| 0 | 截图 capture | 6 | 录屏 record |
| 1 | 复制选区 copy_selection | 7 | OCR 截图 ocr |
| 2 | 快速保存 quick_save | 8 | OCR 复制 ocr_copy |
| 3 | 贴图 pin | 9 | 长截图 long_shot |
| 4 | 隐藏或显示全部贴图 toggle_pins | 10 | 保存窗口 save_window |
| 5 | 取色 color_pick | | |

未启动或越界返回 `false`（记 WARN）；否则调 `snip_core_on_hotkey(slot)` 并返回 `true`。

### action(command: number): boolean

触发核心动作（托盘菜单、其他 ArkTS 入口），`command` 取 0 到 15，编号与 `core/action.zig` 的 `Action` 一致：

| command | 含义 | command | 含义 |
| --- | --- | --- | --- |
| 0 | capture | 8 | open_settings |
| 1 | quick_capture | 9 | quit |
| 2 | pin_clipboard | 10 | copy_selection |
| 3 | toggle_pins | 11 | record_screen |
| 4 | color_pick | 12 | record_gif |
| 5 | long_capture | 13 | save_screen |
| 6 | ocr_show | 14 | save_window |
| 7 | ocr_copy | 15 | close_pins |

未启动或越界返回 `false`（记 WARN）；否则调 `snip_core_on_action` 并返回 `true`。

### textInput(text: string, composing: boolean): boolean

输入法交来的文本。`composing=true` 是预编辑（未提交）文本，核心没有这个状态，native 直接返回 `false`（不算错误，调用方可以不看返回值）；`composing=false` 送 `snip_core_on_text_input` 并返回 `true`。未启动返回 `false`。

### hostResult(id: number, ok: boolean, json: string): boolean

回复一个异步 op。`id` 是 `host` 收到的那个，`json` 是 UTF-8 JSON 文本（上限 16 MB）。找到等待中的请求就回调并返回 `true`；`id` 为 0 或没有等待中的请求返回 `false`（记 ERROR）。

### recordProbe(displayId: number, left: number, top: number, right: number, bottom: number, gif: boolean): boolean

设备验证入口，不由核心调用。用 OH_AVScreenCapture 采集物理屏 `displayId` 上的矩形 `[left, top, right, bottom)`（该屏内的物理像素，宽高至少 16）：`gif` 为真走核心 `record/gif.zig`，否则走 `libnative_media_venc.so` 的 H.264 编码与 `libnative_media_avmuxer.so` 的 MP4 封装。固定录制 5 秒后自动停止并保存到沙箱输出目录（`snip_core_output_dir(true)`，为空时 `filesDir/recordings`）。成功启动返回 `true`；核心未启动、参数非法、已有录屏会话或采集启动失败返回 `false` 并写 hilog。采集开始、输出路径与字节数写 hilog。

### longProbe(displayId: number, left: number, top: number, right: number, bottom: number): boolean

设备验证入口。用 OH_AVScreenCapture 连续抓帧送给核心 `snip_core_stitch_begin` / `snip_core_stitch_feed`，按权限状态注入滚轮（`OH_Input_InjectMouseEvent` 轴事件；没有 `CONTROL_DEVICE` 且弹窗未授权时先 `OH_Input_RequestInjection`）。不显示窗口。8 秒后自动收尾（取消 stitcher 并停采集）；核心 stitcher 先结束、连续两次滚动没有新增内容或授权被拒时也收尾。成功启动返回 `true`；核心未启动、参数非法、已有长截图会话或采集启动失败返回 `false` 并写 hilog。帧数、授权结果与拼接行数写 hilog。

## 3. 宿主对象与 host(op, json, id)

```ts
interface Host {
  filesDir: string;
  host: (op: string, json: string, id: number) => void;
}
```

- `host(op, json, id)` 由 native 在 UI 线程同步调用。ArkTS 必须立刻返回，不能 await。
- `id`：通知类 op 为 0；异步 op 为正整数。native 从 1 起分配，跳过正在等待的编号，同时最多 64 个。ArkTS 把 id 原样交回 `hostResult(id, ok, json)`。
- ok=true 时 `json` 是结果对象；ok=false 时是 `{"error":"...","cancelled":true|false}`。`cancelled` 只在用户取消（选择器、确认窗）时出现。
- `host()` 抛异常：native 记 ERROR，取消该请求，不重试。
- ArkTS 收到不认识的 op：记 ERROR；`id` 大于 0 时回 `hostResult(id, false, {"error":"unknown op"})`。
- `json` 一律是 UTF-8 JSON 对象。整数字段是普通 JSON number。坐标与尺寸是物理像素，与 `snip_display_t.bounds` 同一套坐标系，左上原点，矩形写作 `[left, top, right, bottom]`。

## 4. op 清单（native 到 ArkTS）

| op | 类别 | 请求 json | 成功结果 | 调用方 |
| --- | --- | --- | --- | --- |
| createWindow | 异步 | `{"role":"overlay"\|"pin"\|"settings"\|"record","displayId":N,"rect":[l,t,r,b],"immersive":bool,"topmost":bool}` | `{"windowId":N}` | T2 覆盖窗、T6 贴图与设置窗、T5 录屏控制条 |
| destroyWindow | 异步 | `{"windowId":N}` | `{}` | 同上 |
| setWindowRect | 异步 | `{"windowId":N,"rect":[l,t,r,b]}` | `{}` | T6 贴图移动与缩放 |
| setWindowVisible | 异步 | `{"windowId":N,"visible":bool}` | `{}` | T2、T6 |
| setWindowTopmost | 异步 | `{"windowId":N,"topmost":bool}` | `{}` | T6 贴图置顶 |
| savePath | 异步 | `{"suggestedName":"sniplite-2026-12-15_23.00.00.png"}` | `{"fd":N,"uri":"file://..."}` | T3 `image_save_dialog` |
| pickFolder | 异步 | `{"initialPath":"..."}` | `{"path":"/data/storage/..."}` | T3 输出目录 |
| windowList | 异步 | `{}` | `{"windows":[{"displayId":N,"windowId":N,"showing":bool,"label":"..."}]}` | T6 `snap.zig` |
| windowSnapshot | 异步 | `{"windowIds":[N,...],"useCache":bool}` | `{"images":[{"windowId":N,"width":W,"height":H,"stride":S,"path":"..."} \| null, ...]}` | T6 `snap.zig` |
| fonts | 异步 | `{}` | `{"families":["HarmonyOS Sans", ...]}` | T3 `list_fonts` |
| hotkeys | 异步 | `{"bindings":[{"slot":N,"combo":"Ctrl+Shift+A"}]}` | `{"conflicts":[{"slot":N,"combo":"...","owners":["..."]}]}` | T4、T6 |
| imeCaret | 通知 | `{"displayId":N,"rect":[l,t,r,b],"visible":bool}` | 无 | T3、T4 `ime_set_caret` |
| notify | 通知 | `{"text":"...","level":"info"\|"error"}` | 无 | T4 |
| quit | 通知 | `{}` | 无 | `request_quit` 钩子 |
| confirm | 异步 | `{"title":"...","message":"...","confirmText":"...","cancelText":"...","source":"esc"\|"right"\|"close"}` | `{"confirmed":bool}` | `confirm_exit` 钩子 |
| chooseColor | 异步 | `{"initial":"#RRGGBB"}` | `{"rgb":"#RRGGBB"}` | `choose_color` 钩子 |
| statusBar | 通知 | `{"visible":bool,"tooltip":"..."}` | 无 | T4 |

各 op 的细节：

- `createWindow`：`role=overlay` 是 `WindowType.TYPE_FLOAT` 覆盖窗，铺满 `displayId` 的屏幕，`immersive` 为真时隐藏装饰并全屏沉浸，`rect` 可省略；`role=pin` 与 `role=settings` 必须给 `rect`（物理像素，屏幕坐标），`topmost` 为真时置顶（需要 `WINDOW_TOPMOST`）。`role=record` 是录屏控制条窗口：`TYPE_FLOAT`、无装饰、不可缩放，`rect` 必填（该屏内的物理像素坐标，尺寸由核心 `snip_core_record_size` 给出），`immersive` 为假、`topmost` 为真。ArkTS 建窗、`showWindow` 之后回 `windowId`；那个窗口页面里的 XComponent 再经 `attachSurface` 交 surface，`kind` 与 `role` 对应（录屏控制条用 `kind="record"`）。控制条像素由 native 经 compositor 的整窗口送显提交，ArkTS 不画内容。
- `destroyWindow`：窗口原本就不存在也回 ok=true。
- `savePath`：ArkTS 用文件保存 picker 建出目标文件，`fs.openSync(uri, READ_WRITE)` 后把 fd 交给 native，写的所有权与关闭都归 native。用户取消回 ok=false 加 `"cancelled":true`。
- `pickFolder`：ArkTS 用目录 picker 选目录，做 `persistPermission` 与 `activatePermission`，把 URI 换成真实路径回给 native。
- `windowSnapshot`：`path` 是应用 cacheDir 里的原始 RGBA8888 字节文件（高度 H 行，每行 `stride` 个像素、4 字节一个像素），对应窗口拿不到快照时该位置是 null。native 读完删除文件。
- `hotkeys`：ArkTS 用 `inputConsumer.on('hotkeyChange')` 注册，按下时调 `sniplite.hotkey(slot)`；冲突用 `getAllSystemHotkeys()` 判定，`conflicts` 为空表示全部注册成功。
- `imeCaret`：ArkTS 把承载输入法的可编辑节点移到 `rect` 并把焦点交给输入法，`visible=false` 时收回焦点。
- `confirm`：用户关掉对话框算 `confirmed=false`。合并进第 6 节的两阶段流程。
- `chooseColor`：用户取消回 ok=false 加 `"cancelled":true`。

## 5. 时序

```mermaid
sequenceDiagram
    participant A as ArkTS 页面
    participant N as libsniplite.so
    A->>N: start(host)
    N->>N: napi_create_reference(host)，组装 snip_platform_t
    N->>N: snip_core_init
    N-->>A: true
    A->>N: attachSurface(surfaceId, windowId, displayId, kind)
    N-->>A: boolean
    Note over N: 钩子要异步等 ArkTS 时（例如 createWindow）
    N->>A: host(op, json, id)
    A->>A: 异步做事
    A->>N: hostResult(id, ok, json)
    N->>N: 回调请求的完成函数（UI 线程）
    A->>N: stop()
    N->>N: snip_core_shutdown，删 host 引用
```

## 6. 两个两阶段同步钩子

`confirm_exit` 与 `choose_color` 在核心里的语义是同步返回。ArkTS 的弹窗只能异步，所以平台侧分两阶段：

1. 第一次调用：立即返回 `false`（或返回未确认），同时发 `confirm`（或 `chooseColor`）op。
2. ArkTS 答复 `hostResult`：native 记下结果，重放触发来源（`snip_exit_source_t` 对应的 Esc、右键、关闭，或对应动作的 `snip_core_on_action`）。核心第二次调用钩子时返回确认结果或选中的颜色。

重放与置位都在 UI 线程完成，核心代码不需要改动。

## 7. 当前实现状态与归属

| 边界 | T1 结束时 | 后续实现位置 |
| --- | --- | --- |
| start / stop | 已实现（核心初始化、host 引用、进程状态） | — |
| hotkey / action / textInput / hostResult | 已实现（派发核心、结算请求） | — |
| attachSurface / detachSurface / surfaceResized / windowReady | 显式返回 `false` 并写 hilog | T2 `compositor.zig` |
| host(op, json, id) 的调用与请求表 | 已实现（`state.callHost`、`state.resolveHostResult`） | — |
| op 的 ArkTS 侧实现（第 4 节全部） | 未实现；页面收到 op 记 ERROR 并按失败回复 | T4 |
| 平台钩子 `now_ms`、`hdr_output` | 已实现（`clock_gettime(CLOCK_MONOTONIC)`；HDR 输出关闭，返回 `false`） | — |
| 平台钩子 `long_capture_start`、`record_start`、`record_state` | 已实现（T5：`longshot.zig`、`record_ui.zig`、`record.zig`） | — |
| 导出 `recordProbe`、`longProbe` | 已实现（T5 设备验证入口） | — |
| 其余平台钩子 | 空指针，核心按空判定禁用 | 方案第 6 节与第 10 节的任务划分 |

## 8. 构建与检查

```sh
# 平台库（产物 zig-out/lib/libsniplite.so，并拷进 ohos/entry/libs/arm64-v8a/）
zig build ohos

# 导出表与实现位置
readelf -d zig-out/lib/libsniplite.so | grep NEEDED
readelf -SW zig-out/lib/libsniplite.so | grep init_array
nm -D zig-out/lib/libsniplite.so | grep snip_core_init

# HAP（先在工程里配好 signingConfigs）
cd ohos && COMMAND_LINE_TOOL_PATH=/data/service/hnp/hmos-clt.org/hmos-clt_1.0.0 devecocli build --product default --build-mode debug
```

HAP 产物在 `ohos/entry/build/default/outputs/default/`：配了签名是 `entry-default-signed.hap`，没配签名是 `entry-default-unsigned.hap`（安装会被拒，报 9568320）。

## 9. 平台内部跨模块接口（同进程，非 NAPI）

T5 的 `longshot.zig`、`record.zig`、`record_ui.zig` 与 T2 的 `capture.zig`、`compositor.zig`、`input.zig` 之间不互相 `@import`，全部经 `src/platform/ohos/state.zig` 里的声明解耦；两边各自分支都能单独编译。

### 显示登记（capture.zig → state.zig）

`capture.zig` 在 `capture_begin` 枚举显示、填完 `snip_display_list_t` 后，按 `snip_display_t` 的下标逐项登记；`capture_end` 清空：

```zig
state.setDisplayInfo(index, .{ .id = display_id, .scale = scale_factor, .width = pixel_width, .height = pixel_height });
state.clearDisplayInfo();
```

`longshot.zig` 与 `record.zig` 用钩子收到的 `display_index` 调 `state.displayInfo(index)` 取 OH 物理屏 id 供 `OH_AVScreenCapture` 与 `SetCaptureArea` 使用；`record_ui.zig` 用 `scale` 与屏幕尺寸摆放并缩放控制条。没有登记时显式失败并写 hilog。

### 录屏控制条窗口的送显与输入（compositor.zig / input.zig ↔ record_ui.zig）

`record_ui.zig` 在建立录屏会话时登记三个回调，结束时置空：

```zig
pub const RecordPaint = *const fn (width: i32, height: i32, pixels: [*]u32) callconv(.c) bool;
pub const RecordPointer = *const fn (phase: types.PointerKind, x: i32, y: i32) callconv(.c) bool;
pub const RecordKey = *const fn (key: types.KeyCode, is_down: bool, modifiers: u32) callconv(.c) bool;
pub const RecordHandlers = struct { paint: RecordPaint, pointer: RecordPointer, key: RecordKey };
pub var record_handlers: ?RecordHandlers = null;
pub var record_refresh: ?*const fn () callconv(.c) void = null;
```

- `state.record_handlers.paint(width, height, pixels)`：`record_ui.zig` 用核心 `snip_core_record_bar` 把控制条画进 `pixels`（`width×height` 预乘 BGRA，行距 `width`）；返回 `false` 表示没有内容。`compositor.zig` 在 `attachSurface(kind="record")` 之后、收到送给控制条的输入之后以及 `state.record_refresh` 被调用之后调它，再把结果上传成纹理画满窗口并 present。
- `state.record_handlers.pointer(phase, x, y)`：`input.zig` 把 `kind="record"` 窗口的指针事件（`x/y` 为窗口内容区左上角起的物理像素，`phase` 用 `types.PointerKind.move/down/up`）交给它；返回 `true` 表示已消费，不要送核心。`record_handlers` 为空时记 WARN 丢弃。
- `state.record_handlers.key(key, is_down, modifiers)`：同一窗口的按键；Enter 在控制条未开始时触发开始，Escape 取消。返回 `true` 表示已消费。
- `state.record_refresh`：`compositor.zig` 初始化时登记「对 `kind="record"` 窗口调 `paint` 并送显」的入口；`record_ui.zig` 在状态变化或定时器 tick 需要重画时调用它。为空只记一次 WARN。
- `detachSurface(kind="record")` 只释放该窗口的交换链，不清 `state.record_handlers`（由 `record_ui.zig` 在会话结束时置空）。

### 录屏控制条窗口（shell → ArkTS）

`record_ui.zig` 建会话时调用 `createWindow`（`role="record"`），成功后 ArkTS 页面用 `attachSurface(surfaceId, windowId, displayId, "record")` 交出 surface；会话结束时调 `destroyWindow`。控制条拖动时调 `setWindowRect`。输入事件由页面里的 XComponent 回调进 `input.zig`，再按 `kind` 分流到上面的 `pointer`/`key`。保存成功后的通知用 `notify` 通知类 op，另存用 `savePath` 异步 op（native 把沙箱文件内容写进返回的 fd）。
