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

### pinCommand(windowId: number, command: number): boolean

贴图窗的菜单与快捷键命令，`windowId` 是该贴图窗的窗口编号。`command` 取：

| command | 含义 | command | 含义 |
| --- | --- | --- | --- |
| 1 | 把贴图复制到剪贴板 | 5 | 切换这张贴图的置顶 |
| 2 | 另存为（保存对话框） | 6 | 关闭这张贴图 |
| 3 | 进入编辑（覆盖窗里的编辑器） | 7 | 关闭全部贴图 |
| 4 | 恢复原始尺寸 | 20..23 | 顺时针旋转、逆时针旋转、水平翻转、垂直翻转 |

未启动、窗口编号不认识或命令编号不认识时返回 `false` 并写 hilog。旋转与翻转用核心的 `snip_core_pin_transform`，窗口按新宽高重画。

### hostResult(id: number, ok: boolean, json: string): boolean

回复一个异步 op。`id` 是 `host` 收到的那个，`json` 是 UTF-8 JSON 文本（上限 16 MB）。找到等待中的请求就回调并返回 `true`；`id` 为 0 或没有等待中的请求返回 `false`（记 ERROR）。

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
| createWindow | 异步 | `{"role":"overlay"\|"pin"\|"settings","displayId":N,"rect":[l,t,r,b],"immersive":bool,"topmost":bool}` | `{"windowId":N}` | T2 覆盖窗、T6 贴图与设置窗 |
| destroyWindow | 异步 | `{"windowId":N}` | `{}` | 同上 |
| setWindowRect | 异步 | `{"windowId":N,"rect":[l,t,r,b]}` | `{}` | T6 贴图移动与缩放 |
| setWindowVisible | 异步 | `{"windowId":N,"visible":bool}` | `{}` | T2、T6 |
| setWindowTopmost | 异步 | `{"windowId":N,"topmost":bool}` | `{}` | T6 贴图置顶 |
| savePath | 异步 | `{"suggestedName":"sniplite-2026-12-15_23.00.00.png"}` | `{"fd":N,"uri":"file://..."}` | T3 `image_save_dialog` |
| pickFolder | 异步 | `{"initialPath":"..."}` | `{"path":"/data/storage/..."}` | T3 输出目录 |
| windowList | 异步 | `{}` | `{"windows":[{"displayId":N,"windowId":N,"showing":bool,"label":"..."}]}` | 暂不使用（见下） |
| windowSnapshot | 异步 | `{"windowIds":[N,...],"useCache":bool}` | `{"images":[{"windowId":N,"width":W,"height":H,"stride":S,"path":"..."} \| null, ...]}` | 暂不使用（见下） |
| fonts | 异步 | `{}` | `{"families":["HarmonyOS Sans", ...]}` | T3 `list_fonts` |
| hotkeys | 异步 | `{"bindings":[{"slot":N,"combo":"Ctrl+Shift+A"}]}` | `{"conflicts":[{"slot":N,"combo":"...","owners":["..."]}]}` | T4、T6 |
| imeCaret | 通知 | `{"displayId":N,"rect":[l,t,r,b],"visible":bool}` | 无 | T3、T4 `ime_set_caret` |
| notify | 通知 | `{"text":"...","level":"info"\|"error"}` | 无 | T4 |
| quit | 通知 | `{}` | 无 | `request_quit` 钩子 |
| confirm | 异步 | `{"title":"...","message":"...","confirmText":"...","cancelText":"...","source":"esc"\|"right"\|"close"}` | `{"confirmed":bool}` | `confirm_exit` 钩子 |
| chooseColor | 异步 | `{"initial":"#RRGGBB"}` | `{"rgb":"#RRGGBB"}` | `choose_color` 钩子 |
| statusBar | 通知 | `{"visible":bool,"tooltip":"..."}` | 无 | T4 |

各 op 的细节：

- `createWindow`：`role=overlay` 是 `WindowType.TYPE_FLOAT` 覆盖窗，铺满 `displayId` 的屏幕，`immersive` 为真时隐藏装饰并全屏沉浸，`rect` 可省略；`role=pin` 与 `role=settings` 必须给 `rect`（物理像素，屏幕坐标），`topmost` 为真时置顶（需要 `WINDOW_TOPMOST`）。ArkTS 建窗、`showWindow` 之后回 `windowId`；那个窗口页面里的 XComponent 再经 `attachSurface` 交 surface，`kind` 与 `role` 对应。
- `destroyWindow`：窗口原本就不存在也回 ok=true。
- `savePath`：ArkTS 用文件保存 picker 建出目标文件，`fs.openSync(uri, READ_WRITE)` 后把 fd 交给 native，写的所有权与关闭都归 native。用户取消回 ok=false 加 `"cancelled":true`。
- `pickFolder`：ArkTS 用目录 picker 选目录，做 `persistPermission` 与 `activatePermission`，把 URI 换成真实路径回给 native。
- `windowSnapshot`：`path` 是应用 cacheDir 里的原始 RGBA8888 字节文件（高度 H 行，每行 `stride` 个像素、4 字节一个像素），对应窗口拿不到快照时该位置是 null。native 读完删除文件。
- `hotkeys`：ArkTS 用 `inputConsumer.on('hotkeyChange')` 注册，按下时调 `sniplite.hotkey(slot)`；冲突用 `getAllSystemHotkeys()` 判定，`conflicts` 为空表示全部注册成功。
- `windowList` 与 `windowSnapshot` 目前没有调用方。`window.getAllMainWindowInfo()`（以及 native 的 `OH_WindowManager_GetAllMainWindowInfo`）返回的字段只有 `displayId`、`windowId`、`showing`、`label`，没有窗口矩形，喂不了吸附查询。窗口识别改用 native 的 `OH_WindowManager_GetAllWindowLayoutInfoList`（`libnative_window_manager.so`，API 17+，不要求权限），它按窗口层级返回指定屏幕上的可见窗口矩形；两个 op 保留在清单里，供以后需要窗口截图的地方用。
- `pin` 与 `settings` 两种窗口的页面都要在窗口显示后按 `attachSurface(surfaceId, windowId, displayId, kind)` 交出 surface（`kind` 为 `pin` 或 `settings`），native 用它的 `surfaceId` 记下呈现目标；画面由 compositor 的 Vulkan 交换链提交（见第 8 节）。XComponent 的尺寸变化要走 `surfaceResized`，页面销毁走 `detachSurface`。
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
| attachSurface / detachSurface / surfaceResized / windowReady | `kind=pin` 与 `kind=settings` 已实现（T6：`pins.zig`、`settings_ui.zig` 记下 surfaceId）；其余 kind 显式返回 `false` 并写 hilog | T2 `compositor.zig` |
| host(op, json, id) 的调用与请求表 | 已实现（`state.callHost`、`state.resolveHostResult`） | — |
| op 的 ArkTS 侧实现（第 4 节全部） | 未实现；页面收到 op 记 ERROR 并按失败回复 | T4 |
| 平台钩子 `now_ms`、`hdr_output` | 已实现（`clock_gettime(CLOCK_MONOTONIC)`；HDR 输出关闭，返回 `false`） | — |
| 平台钩子 `snap_query_async`、`pin_*`、`quick_save`、`config_*`、`settings_show` | 已实现（T6：`snap.zig`、`pins.zig`、`config.zig`、`settings_ui.zig`） | — |
| 贴图窗与设置窗的画面呈现 | 由 compositor 的 `presentFrame` 承担，未挂上时显式失败 | T2 `compositor.zig` |
| 其余平台钩子 | 空指针，核心按空判定禁用 | 方案第 6 节与第 10 节的任务划分 |

## 8. 平台层内部接口（各任务的接缝）

下面这些不是 NAPI 导出，而是 `src/platform/ohos/` 里各文件之间的接口，由后续任务按这里接线。签名改了就同时改这一节。

| 接口 | 位置 | 由谁用 | 约定 |
| --- | --- | --- | --- |
| `state.present_frame: ?*const fn (surface_id: []const u8, pixels: []const u32, width: i32, height: i32) bool` | `state.zig` | `compositor.zig` 在 `platform.start` 挂上 `compositor.presentFrame` | 把 `width×height` 的 BGRA（实心内容，无透明区域）整帧显示到 `surface_id` 的窗口上：上传纹理并 present，成功返回 `true`。贴图窗与设置窗每帧调一次（涟漪动画期间逐帧调用）。为空时 `surface.zig` 显式失败并写一行 hilog。**不引用 `OH_NativeWindow_*`**：本机没有 `libnative_window.so`，引用它会让 `libsniplite.so` 的 NEEDED 出现它，设备上直接 dlopen 失败。 |
| `platform.registerSessionDisplay(index, {display_id, bounds, overlay_window_id})`、`platform.setSessionOverlayWindow(index, window_id)`、`platform.clearSessionDisplays()` | `platform.zig`（数据在 `state.zig`） | `capture.zig` 在 `capture_begin` 成功后按显示序号登记，覆盖窗建好或销毁时更新窗口编号，`capture_end` 清空 | `display_id` 是系统显示编号（`OH_NativeDisplayManager_CreateAllDisplays` / `GetDefaultDisplayId`），`bounds` 是屏幕在全局坐标的矩形（物理像素），`overlay_window_id` 是该屏覆盖窗的窗口编号（`createWindow` 答复里的 `windowId`）。窗口识别用它取屏幕上可见窗口矩形，贴图编辑（`pin_move_editor`）用它移动覆盖窗，贴图窗用它算初始位置。未登记时这两处显式失败并写 hilog。 |
| `platform.bindKind(kind, state.KindHandlers{pointer, key, closed})`、`platform.dispatchPointer(windowId, kind, phase, x, y, button, wheel, modifiers)`、`platform.dispatchKey(windowId, kind, event)`、`platform.dispatchClosed(windowId, kind)` | `platform.zig`（数据在 `state.zig`） | `input.zig` 拿到某个 surface 的输入事件后先调 `dispatchPointer` / `dispatchKey`，返回 `true` 表示已经消费、不要再送核心；页面销毁时调 `dispatchClosed` | `kind` 用 `attachSurface` 里的同一个字符串。`pin` 与 `settings` 的处理器由本库在 `platform.start` 里登记；`main`、`overlay` 没有登记，返回 `false`，事件照旧送核心（`snip_core_on_pointer` / `snip_core_on_key`）。坐标是窗口内物理像素。 |
| `platform.feedTick(now_ms)` | `platform.zig`（数据在 `state.zig`） | `compositor.zig` 的呈现路径与输入路径各调一次 | 驱动设置窗的点击涟漪逐帧重画；没有动画时立即返回。 |
| `state.clipboard_read_image`、`state.clipboard_read_text` | `state.zig` | `clipboard.zig` 在 `platform.start` 挂上 `clipboard.readImage` / `clipboard.readText` | `readImage() ?state.ClipboardImage`：`pixels` 为 `std.heap.c_allocator` 分配的紧排 BGRA（alpha 预乘、stride 等于 width、自上而下），`readText() ?[]u8`：UTF-8 文本。调用方（`pins.zig` 的 `pin_clipboard`）用同一个 allocator 释放。读不到或没有权限时返回 `null` 并写 hilog。 |
| `platform.pinCommand(windowId, command)` | `platform.zig` → `pins.zig` | `module.zig` 的 `pinCommand` 导出 | 命令编号见第 2 节 `pinCommand`。 |

设置窗（`settings_ui.zig`）另外用到的 op：`createWindow`（`role=settings`）、`setWindowVisible`、`pickFolder`（动作 9/10，结果里的 `path` 写进 `snip_core_set_output_dir`）、`imeCaret`（字段获得焦点时把输入法接收节点移到字段位置，失焦收起）、`notify`（动作不可用时提示）。平台侧没有对应能力的画布动作（打开链接、打开文件管理器、改配置目录、更新检查、OCR 安装）按失败处理并写 hilog。

## 9. 构建与检查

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
