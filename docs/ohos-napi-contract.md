# sniplite 鸿蒙 NAPI 边界（定稿）

状态：定稿（T1，2026-12-15）。改导出签名或 op 之前先改本文件，再改实现。

本文件规定 ArkTS 外壳与 Zig 平台库之间的全部调用：ArkTS 调 native 的导出，native 调 ArkTS 的宿主 op。方案见 `docs/ohos-port-plan.md` 第 7 节，平台钩子与鸿蒙 API 的对应见第 6 节。

## 1. 库与约定

| 项 | 值 |
| --- | --- |
| 动态库 | `zig-out/lib/libsniplite.so` 与依赖包产出的 `libnative_menu.so`；`zig build ohos` 把两者拷到 `ohos/entry/libs/arm64-v8a/`，HAP 里位于 `libs/arm64-v8a/` |
| 依赖 | `build.zig.zon` 的 `.native_menu` 指向同级仓库 `../../arkui-native-menu`；构建前该仓库需存在并带 `build.zig.zon` 与 `native_menu_wrapper` 模块 |
| NAPI 模块名 | `sniplite`。模块登记放在 `.init_array`，动态链接器加载库时调 `napi_module_register` |
| ArkTS 导入 | `import sniplite from 'libsniplite.so'`，声明在 `ohos/entry/src/main/types/libsniplite/index.d.ts` |
| 实现位置 | 导出表在 `src/platform/ohos/module.zig`，行为在 `src/platform/ohos/platform.zig`，宿主调用与进程状态在 `src/platform/ohos/state.zig` |
| 日志 | hilog 域 `0xD001`，标签 `Sniplite`（`hdc shell hilog \| grep Sniplite` 看全部输出） |

约定：

- 导出默认返回 `boolean`；`translate` 返回字符串。参数个数或类型不对就抛 JS Error（`napi_throw_error`，消息以入口名开头）；运行期失败返回 `false` 并写一行 hilog。
- 所有导出只在 UI 线程调用。native 不在别的线程调 ArkTS；别处的异步工作完成后经 `hostResult` 回到 UI 线程。
- 核心未启动时 `hotkey`、`action`、`textInput`、`hostResult` 返回 `false`，`stop` 是空操作。
- 核心没有提供的能力让对应钩子保持空指针，核心按空判定禁用该功能（方案第 6 节）。
- 需要新的导出时，先在本文件加一条，再改 `module.zig` 的导出表与 `index.d.ts`，两边必须同名同参。

## 2. 导出（ArkTS 到 native）

### start(host: Host): boolean

`host` 是对象，属性 `filesDir` 是应用沙箱 files 目录的绝对路径（`UIAbilityContext.filesDir`），方法 `host(op, json, id)` 见第 3 节。

native 用 `napi_create_reference` 持有这个对象，装好 `snip_platform_t` 后调 `snip_core_init`。成功返回 `true` 并写一行 INFO（版本与 filesDir）；已经启动过返回 `false`（记 WARN）；核心初始化失败返回 `false`（记 ERROR，host 引用已释放）。参数不是对象、`filesDir` 不是绝对路径字符串时抛 Error。ArkTS 在调用 `start` 之前先用 `pickers.activatePersistedGrants` 激活上次持久化的目录授权，核心启动时读到的配置目录（含用户选的配置目录）才可访问。

### stop(): boolean

调 `snip_core_shutdown`，删 host 引用并清空进程状态。未启动时什么都不做，总返回 `true`。

### attachSurface(surfaceId: string, windowId: number, displayId: number, kind: string): boolean

页面交出一个 surfaceId 与所属窗口。`surfaceId` 由 ArkTS 自己起（同一窗口内唯一，形如 `w<windowId>`），
`kind` 与所在窗口的 role 相同：`main`（EntryAbility 主窗）、`overlay`、`pin`、`settings`、`record`、`long`、`confirm`、`color`。
surface 本身来自 native 自己建的 XComponent 节点（不依赖 `OH_NativeWindow_CreateNativeWindowFromSurfaceId`；`libnative_window.so` 位于设备 `/system/lib64/chipset-sdk-sp`）：
页面用 `ContentSlot(NodeContent)` 交出节点槽位，native 在 `compositor.zig` 里登记 surfaceId 与窗口的对应关系，经 ArkUI NDK 的 SurfaceHolder 回调拿 surface，并接收 touch/mouse/key/focus/axis 事件。

### setNode(surfaceId: string, nodeContent: NodeContent): boolean

页面把节点槽位交给 native（必须在同一个 surfaceId 的 `attachSurface` 之后调用）。
native 往这个 `NodeContent` 里挂自己建的 XComponent 节点并登记节点事件；节点由 native 建是平台要求（ArkTS 自建节点调 `registerNodeEvent` 报 `ARKUI_ERROR_CODE_ARKTS_NODE_NOT_SUPPORTED`）。
surfaceId 没有登记过、或者节点创建失败时返回 `false` 并写 hilog。
设备实测（2026-12-15）：surface 经 ArkUI NDK 的 SurfaceHolder 取得（`libnative_window.so` 在设备 `/system/lib64/chipset-sdk-sp`，链接成功后应用可正常加载；`OH_NativeWindow_CreateNativeWindowFromSurfaceId` 在本机不可用）；ArkTS 自建节点的 `registerNodeEvent` 返回 `ARKUI_ERROR_CODE_ARKTS_NODE_NOT_SUPPORTED`，因此节点由 native 建。

### setImeContext(windowId: number, uiContext: UIContext): boolean

覆盖窗页面把 UIContext 交给 native 的原生输入法客户端（`ime.zig`），文字标注用它把系统输入法绑定到当前覆盖窗页面。设置窗字段不走这里，仍用 ArkTS 的 `ImeCarrier`。核心未启动或窗口不是覆盖窗时返回 `false`。

### detachSurface(surfaceId: string): boolean

页面销毁时调用。没有登记过的 surfaceId 返回 `false`。

### windowReady(windowId: number): boolean

ArkTS 在页面交出 surface 与节点之后、显示窗口之前调用，native 以它作为可呈现的判据；这样窗口显示时第一帧已经画好。主窗口与浮动窗口都由建窗方在页面交出 surface 后调用。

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

### translate(text: string, language?: number): string

标签翻译：传入核心 i18n 原生标签表（`src/platform/ohos/labels.tsv`）里的英文原文，返回译文。`language` 省略或为 0 时用核心当前语言（`拾影.ini` 的设置，`snip_core_translate`）；否则是 `core/config.zig` 的 `Language` 编号（1 英文、2 简中、3 繁中、4 日文、5 韩文、6 法文、7 德文、8 西班牙文，`snip_core_translate_for`）。标签表里没有这条英文时返回英文原文；核心还没启动时用传入的 `language`，没有传则返回英文原文。参数类型不对抛 Error。

### setSystem(language: number, dark: boolean): boolean

把系统语言（`core/config.zig` 的 Language 编号）与系统深色设置交给核心；核心在 `lang=auto`、`theme=auto` 时按这两个值解析。必须在 `start` 之后调用，未启动返回 `false`。平台层随后重画设置窗、确认框、取色框、录屏条、长截图工具栏、贴图窗与覆盖窗。`Index` 在 `ApplicationContext.on('environment')` 回调里调用它，系统语言或深浅色变化后再次同步，并刷新托盘菜单与设置窗标题。

### openSettingsPage(page: number): boolean

打开设置窗并切到指定页签（页签编号见 `src/ui/preferences.zig` 的页面常量，托盘「快捷键」传 6）。未启动返回 `false`。

### pinsHidden(): boolean

贴图是否全部收起（`pins.zig` 的 hidden 状态）。托盘菜单按它把「显示所有贴图 / 隐藏所有贴图」两项显示成当前可执行的那一项。

### startupCapture(): boolean

设置页「启动后立刻截图」开着时派发抓图动作并返回 `true`；未启动或该开关关闭返回 `false`。ArkTS 在截屏权限确认之后调用一次。

### recordState(): number

录制状态：`0` 没有会话，`-1` 忙（含保存对话框），`1` 可暂停，`2` 可继续，`3` 仅可停止（取值与 `snip_core_record_status` 一致）。托盘菜单按它在录制中追加暂停/继续与停止项。

### recordCommand(stop: boolean): boolean

托盘菜单的录制入口：`stop` 为真结束录制，否则按当前状态暂停或继续。没有进行中的录制会话、状态不接受该操作或参数不是布尔值时返回 `false` 并写 hilog。

### hostResult(id: number, ok: boolean, json: string): boolean

回复一个异步 op。`id` 是 `host` 收到的那个，`json` 是 UTF-8 JSON 文本（上限 16 MB）。找到等待中的请求就回调并返回 `true`；`id` 为 0 或没有等待中的请求返回 `false`（记 ERROR）。

### recordProbe(displayId: number, left: number, top: number, right: number, bottom: number, gif: boolean): boolean

设备验证入口，不由核心调用。用 OH_AVScreenCapture 采集物理屏 `displayId` 上的矩形 `[left, top, right, bottom)`（该屏内的物理像素，宽高至少 16）：`gif` 为真走核心 `record/gif.zig`，否则走 `libnative_media_venc.so` 的 H.264 编码与 `libnative_media_avmuxer.so` 的 MP4 封装。固定录制 5 秒后自动停止并保存到沙箱输出目录（`snip_core_output_dir(true)`，为空时 `filesDir/recordings`）。成功启动返回 `true`；核心未启动、参数非法、已有录屏会话或采集启动失败返回 `false` 并写 hilog。采集开始、输出路径与字节数写 hilog。

### longProbe(displayId: number, left: number, top: number, right: number, bottom: number): boolean

设备验证入口。用 OH_AVScreenCapture 连续抓帧送给核心 `snip_core_stitch_begin` / `snip_core_stitch_feed`，按权限状态注入滚轮（`OH_Input_InjectMouseEvent` 轴事件；弹窗未授权时先 `OH_Input_RequestInjection`）。不显示窗口。8 秒后自动收尾（取消 stitcher 并停采集）；核心 stitcher 先结束、连续两次滚动没有新增内容或授权被拒时也收尾。成功启动返回 `true`；核心未启动、参数非法、已有长截图会话或采集启动失败返回 `false` 并写 hilog。帧数、授权结果与拼接行数写 hilog。

## 3. 宿主对象与 host(op, json, id)

```ts
interface Host {
  filesDir: string;
  host: (op: string, json: string, id: number) => void;
}
```

- `host(op, json, id)` 由 native 在 UI 线程同步调用。ArkTS 必须立刻返回，不能 await。
- `id`：需要结果时为正整数，native 从 1 起分配，跳过正在等待的编号，同时最多 64 个，ArkTS 把 id 原样交回 `hostResult(id, ok, json)`。0 表示不要结果：通知类 op，以及不关心成败的窗口操作（例如关闭覆盖窗、录屏条拖动时改窗口矩形）；ArkTS 照常执行，失败只写 hilog。
- ok=true 时 `json` 是结果对象；ok=false 时是 `{"error":"...","cancelled":true|false}`。`cancelled` 只在用户取消（选择器、确认窗）时出现。
- `host()` 抛异常：native 记 ERROR，取消该请求，不重试。
- ArkTS 收到不认识的 op：记 ERROR；`id` 大于 0 时回 `hostResult(id, false, {"error":"unknown op: <op>"})`。
- `json` 一律是 UTF-8 JSON 对象。整数字段是普通 JSON number。坐标与尺寸是物理像素，与 `snip_display_t.bounds` 同一套坐标系，左上原点，矩形写作 `[left, top, right, bottom]`。

## 4. op 清单（native 到 ArkTS）

| op | 类别 | 请求 json | 成功结果 | 调用方 |
| --- | --- | --- | --- | --- |
| createWindow | 异步 | `{"role":"overlay"\|"pin"\|"settings"\|"record"\|"long"\|"guide"\|"confirm"\|"color"\|任意 Role,"displayId":N,"rect":[l,t,r,b],"immersive":bool,"topmost":bool,"visible":bool}`；`role="guide"` 另带 `"parentWindowId":N` 与 `"maskThickness":N` | `{"windowId":N}` | T2 覆盖窗与录屏条、T6 贴图与设置窗、长截图工具栏与预览条、录屏与长截图的采集区域边框子窗（对话框窗由 confirm / chooseColor 自建） |
| destroyWindow | 异步或通知 | `{"windowId":N}` | `{}` | 覆盖窗（抓取结束）、录屏条（id 为 0 的通知）、贴图、确认/取色窗 |
| setWindowRect | 异步或通知 | `{"windowId":N,"rect":[l,t,r,b]}` | `{}` | 贴图移动与缩放、录屏条拖动（id 为 0 的通知） |
| setWindowTouchable | 异步 | `{"windowId":N,"touchable":bool}` | `{}` | 长截图预览条与 guide 子窗设置输入透传 |
| setWindowMask | 异步 | `{"windowId":N,"rect":[l,t,r,b],"maskThickness":N}` | `{}` | guide 子窗阶段切换时更新矩形与遮罩 |
| setWindowVisible | 异步 | `{"windowId":N,"visible":bool}` | `{}` | 覆盖窗、贴图、设置窗（收起即关闭设置 Ability） |
| setWindowTopmost | 异步 | `{"windowId":N,"topmost":bool}` | `{}` | T6 贴图置顶 |
| savePath | 异步 | `{"suggestedName":"sniplite-2026-12-15_23.00.00.png","windowId":N}`（`windowId` 必填） | `{"fd":N,"uri":"file://..."}` | T3 `image_save_dialog`、贴图菜单「另存为」（`fileSuffixChoices` 只允许 suggestedName 的扩展名） |
| pickFolder | 异步 | `{"initialPath":"...","windowId":N}`（`windowId` 必填） | `{"path":"/data/storage/..."}` | 设置窗画布动作码 9（保存目录）、10（录屏目录）、11（配置目录） |
| fonts | 异步 | `{}` | `{"families":["HarmonyOS Sans", ...]}` | T3 `list_fonts`（启动时发一次，缓存后同步枚举） |
| hotkeys | 异步 | `{"bindings":[{"slot":N,"combo":"Ctrl+Shift+A"}]}` | `{"conflicts":[{"slot":N,"combo":"...","owners":["..."]}]}` | T4、T6 |
| imeCaret | 通知 | `{"displayId":N,"rect":[l,t,r,b],"visible":bool,"windowId":N}` | 无 | 设置窗字段（覆盖窗文字标注走原生输入法客户端） |
| notify | 通知 | `{"text":"...","level":"info"\|"error","windowId":N}`（`windowId` 可省略） | 无 | 设置窗、贴图、录屏条、自动保存结果、核心 `notify` 钩子 |
| quit | 通知 | `{}` | 无 | `request_quit` 钩子 |
| confirm | 异步 | `{"title":"...","message":"...","confirmText":"...","cancelText":"...","source":"esc"\|"right"\|"close","displayId":N,"rect":[l,t,r,b]}` | `{"windowId":N,"surfaceId":"..."}` | T3 `dialogs.zig`（`confirm_exit`） |
| chooseColor | 异步 | `{"initial":"#RRGGBB","displayId":N,"rect":[l,t,r,b]}` | `{"windowId":N,"surfaceId":"..."}` | T3 `dialogs.zig`（`choose_color`） |
| statusBar | 通知 | `{"visible":bool,"tooltip":"..."}` | 无 | 设置页「显示托盘图标」写回后由平台层同步（初始图标由入口 Ability 添加）；隐藏通过 `removeFromStatusBar` 回调重载真正移除图标，再次显示时重新 `addToStatusBar`；平台层把开关写入沙箱 `filesDir/show_tray` 供入口 Ability 在核心启动前读取 |
| cursor | 通知 | `{"style":N,"windowId":N}`（`windowId` 可省略） | 无 | 设置窗、覆盖窗与贴图窗按指针位置设置光标样式（编号同 `platform/platform.zig` 的 Cursor）；`windowId` 指明指针所在窗口，省略时沿用设置窗或主窗口 |
| refreshTray | 通知 | `{}` | 无 | 录屏开始、暂停/继续与结束时由平台层发出，ArkTS 按 `recordState()` 重建托盘菜单 |
| openLink | 异步 | `{"url":"https://..."}` | `{}` | T6 设置窗「项目主页」「手动检查更新」 |
| openPath | 异步 | `{"path":"/data/storage/..."}` | `{}` | T6 设置窗「打开所在文件夹」「打开配置文件」 |
| permission | 异步 | `{"action":"status"}` 或 `{"action":"request","name":"screen"\|"pasteboard"\|"recording"}` | `status`：`{"screen":bool,"pasteboard":bool,"recording":bool}`；`request`：`{"granted":bool}` | 设置窗系统权限页：状态查询与画布动作 18（screen）、19（pasteboard）、21（recording）；动作 20（输入注入）由平台层本地处理 |
| qr | 异步 | `{"token":N,"width":N,"height":N}` | 成功：识别出的文本（纯文本，原样作为 hostResult 的 json）；失败：错误文本 | 核心 `qr_recognize_async`：截图工具栏「识别二维码」（`recognition.zig` 的 `Qr`）与贴图菜单 24（`pins.zig` 的 `recognizePinQr`）；ArkTS 用 `sniplite.ocrPixels(token)` 取 RGBA_8888 图像 |

各 op 的细节：


- `destroyWindow`：窗口原本就不存在也回 ok=true；主窗口不能经它销毁（回 ok=false）。`FloatAbility` 窗口结束它所在的 Ability，子窗调用 `destroyWindow()`。
- `setWindowRect`：`moveWindowTo` 加 `resize`；`rect` 的宽高必须为正。
- `setWindowVisible`：`visible=true` 对 `FloatAbility` 主窗口调 `showAbility()` 并 `setWindowFocusable(false)`，对子窗调 `showWindow`；`false` 对 `FloatAbility` 主窗口调 `minimize()`，对子窗是 `minimize` 隐藏，对设置窗是结束 `SettingsAbility`（主窗口与 Dock 图标一起消失，下次打开重新建窗）。
- `setWindowTopmost`：主窗口（常驻主窗、`FloatAbility` 的覆盖窗、贴图窗、录屏条、长截图窗口）调 `setWindowTopmost`（需要 `WINDOW_TOPMOST`，声明的 system_grant 权限）；确认、取色子窗没有置顶层级，只写 hilog。
- `savePath`：ArkTS 用文件保存 picker 建出目标文件（`newFileNames=[suggestedName]`，并用 `fileSuffixChoices` 把可选后缀限定成 suggestedName 的那个扩展名，用户改不了后缀），`fs.openSync(uri, READ_WRITE|CREATE)` 后把 fd 交给 native，写的所有权与关闭都归 native。`windowId` 必填，是发起保存的窗口编号；ArkTS 用 `windowStore.dialogHostWindow(windowId)` 找到那个窗口并把 picker 挂上去，窗口不在窗口表里直接报错。native 侧：抓图与长截图经核心钩子保存时取最近一次收到指针或键盘输入的窗口（`state.last_input_window_id`，compositor 在指针与键盘分发时记录）；贴图另存用贴图窗编号；目录选择用设置窗编号。常驻主窗口始终最小化，不能作为宿主。用户取消回 ok=false 加 `"cancelled":true`。
- `pickFolder`：`windowId` 必填，为设置窗的窗口编号，picker 挂在设置窗上。ArkTS 用目录 picker 选目录，`authMode` 固定 `false`（常规文件管理界面，能自由浏览；为 `true` 时系统拉起的是文管授权界面，只停在指定目录申请授权），`initialPath` 能换成 `file://docs` 下的 URI 时只作为 `defaultFilePathUri` 定位初始目录，否则从默认位置打开并记 WARN。选完做 `fileShare.persistPermission`（目录完整模式 `READ|WRITE|CREATE|DELETE|RENAME`，失败退回 `READ|WRITE` 并记 WARN）与 `fileShare.activatePermission` 授权持久化，把 URI 换成真实路径回给 native。取消回 `"cancelled":true`。
- `fonts`：`UIContext.getFont().getSystemFontList()` 的字体名单。
- `hotkeys`：ArkTS 先注销上一批注册，再用 `getAllSystemHotkeys()` 查系统占用，随后逐个 `inputConsumer.on('hotkeyChange')` 订阅，按下时调 `sniplite.hotkey(slot)`。组合键形如 `Ctrl+Shift+A`（修饰键只支持 Ctrl/Shift/Alt，主键按 core/action.zig 的名字表映射到 OHOS 键码）；空串、`None`、`off` 表示不绑定并跳过。`conflicts` 为空表示全部注册成功，否则每项带 `owners`：`system`（系统占用 4200002）、`another application`（其他应用占用 4200003）、`sniplite 槽位 N`（同一批重复）、`不支持的组合键（OHOS 全局快捷键需要 1 到 4 个 Ctrl/Shift/Alt 修饰键加一个主键）`（解析不出或用了 Cmd）、`注册失败：<错误>`（订阅时抛出的其他错误）。平台层收到冲突后把槽位掩码交给 `snip_core_hotkey_errors`，设置页把失败槽位标红。启动时与每次配置写回、切换配置目录后唯一的注册入口是平台层的 `sendHotkeys()`。鸿蒙默认组合键由平台在核心初始化配置时通过 `default_hotkey` 钩子给出（抓图 Ctrl+Shift+A 槽位 0、贴图 Ctrl+Shift+V 槽位 3、隐藏/显示贴图 Ctrl+Shift+H 槽位 4、取色 Ctrl+Shift+C 槽位 5、录屏 Ctrl+Shift+R 槽位 6、长截图 Ctrl+Shift+L 槽位 9；OCR 槽位 7、8 不绑定）；配置 INI 里的用户设置覆盖这些默认值，用户把槽位设为 `None` 或保留内置组合时不会被再次改写。
- `imeCaret`：设置窗字段使用，请求里必带 `windowId` 与 `displayId`（设置窗带自己的窗口编号），ArkTS 只把光标交给这个窗口页面里的承载节点；找不到就返回失败并写 WARN。把可编辑节点按 `rect`（屏幕物理像素，换算成相对窗口的 vp）定位并交焦点；`visible=false` 时收起点与焦点。节点只在光标可见时渲染，提交的文本按增量调 `textInput(text, false)`，预编辑文本调 `textInput(text, true)`（核心返回 false，不看返回值）。覆盖窗文字标注由原生输入法客户端处理：平台 `ime_set_caret` 取覆盖窗编号，经 `OH_InputMethodController_Attach` 与 `ShowTextInput` 绑定当前焦点窗口，`TextEditorProxy` 的提交文本、预上屏结束、退格、回车与方向键回调经 UI 线程交给核心的 `snip_core_on_text_input` / `snip_core_on_key`。
- `confirm` / `chooseColor`：只建窗，不承载用户答案。ArkTS 按请求里的 `displayId` 与 `rect` 建覆盖窗的子窗（role 分别是 `confirm` 与 `color`，无装饰；覆盖窗不存在时挂在常驻主窗口下），页面 XComponent 走通常的 `attachSurface(surfaceId, windowId, displayId, role)` 与 `setNode`，成功后回 `{"windowId":N,"surfaceId":"..."}`。界面由 native 的 `dialogs.zig` 在这个 surface 上自绘；用户点击由 native 处理，native 判定后发 `destroyWindow` 关窗并自己置位、重放核心动作，不再回任何 hostResult。窗口被系统或用户直接关掉时页面 `detachSurface`，native 侧按取消处理。
- `notify`：写 hilog（`info` 记 INFO、`error` 记 ERROR）并在有 UIContext 时弹一条 1500 毫秒 toast。`windowId` 可选，指明提示显示在哪个窗口：使用该窗口页面登记的 UIContext；省略、窗口不在窗口表或该窗口还没有登记 UIContext 时改用主窗口页面的 UIContext；连主窗口 UIContext 都没有时只写 hilog。核心 `notify` 钩子（`platform.zig`）带当前覆盖窗编号（`state.activeOverlayWindow()`，没有覆盖窗时为 0，不带该字段），其余调用不带 `windowId`。
- `permission`：`{"action":"status"}` 返回三项权限的当前授予状态：`screen`（`CUSTOM_SCREEN_CAPTURE`）、`pasteboard`（`READ_PASTEBOARD`）、`recording`（`CUSTOM_SCREEN_RECORDING`），ArkTS 用 `abilityAccessCtrl.checkAccessTokenSync` 同步查询。`{"action":"request","name":...}` 必须带 `name`：`screen`、`pasteboard` 在已授予时打开系统应用详情页并回 `{"granted":true}`，未授予时先用 `requestPermissionsFromUser` 申请，仍未授予再调 `requestPermissionOnSetting`；`recording` 是 manual_settings 权限，已授予时打开系统应用详情页并回 `{"granted":true}`，未授予时调用 `ensureRecordingPermission`：先调 `abilityAccessCtrl.openPermissionOnSetting(context, RECORDING_PERMISSION)` 打开系统授权界面；返回 `GRANTED` 时直接回 `{"granted":true}`，返回 `REJECTED`（用户拒绝前往）时回 `{"granted":false}`，其他结果在 `ApplicationContext.on('applicationStateChange')` 收到应用回到前台（`onApplicationForeground`）后重新用 `checkAccessTokenSync` 查询实际状态；不使用 `requestPermissionsFromUser`。`request` 优先用当前设置窗 Ability 的上下文，设置窗不存在时用常驻 Ability 的上下文。设置窗「系统权限」页的状态刷新发 `status`，结果写入核心的 `snip_core_prefs_set_permission_status`（索引 0 为 screen、1 为 pasteboard、3 为 recording；索引 2 为输入注入，由平台层直接查询），设置窗获得焦点时（`onWindowFocus` 的 `focused=true` 分支）也会重新发 `status` 并刷新权限状态；画布动作 18 发 `screen`、19 发 `pasteboard`、20 在平台层调用 `input_inject.requestInjection`、21 发 `recording`。
- `qr`：native 把 BGRA 预乘图像转成 RGBA_8888（行距等于宽度），按 `token`（从 1 递增，同时最多保留 8 张）存入待识别图像队列；请求字段为 `token`、`width`、`height`，ArkTS 用导出 `ocrPixels(token)` 取走像素（取走后 native 释放该图像）。ArkTS 先检查 `width`、`height` 为正，把宽高裁成偶数（奇数边去掉末尾一行或一列），并检查 `ocrPixels` 返回的 RGBA 缓冲区长度不小于 `width*height*4`；检查失败时回失败（`qr: 图像尺寸无效 <宽>x<高>` 或 `qr: RGBA 缓冲区长度 <实际长度> 小于 <宽>x<高> 所需的 <字节数>`）。随后把 RGBA 转成 NV21，交给 Scan Kit 的 `detectBarcode.decodeImage`（`scanTypes=[ALL]`、`enableMultiMode=true`），成功回 `hostResult(id, true, <第一个 scanResults 的 originalValue>)`，失败回 `hostResult(id, false, <错误文本>)`；识别结果与错误文本都以纯文本原样放在 hostResult 的 json 里。同一时刻只处理一张图，上一张还在识别时新请求回失败（`qr: 上一张图片还在识别`），没有识别到码时回失败（`qr: 没有识别到二维码`）。native 的 `recognitionReply` 把 `ok && json.len>0` 判为成功并交给回调；截图与贴图的回调把文本写入剪贴板并提示 `Link copied`，剪贴板写入失败提示 `Could not copy the QR code link`。截图失败时 `Qr.qr_done` 按原因提示：繁忙为 `Previous image is still being recognized. Try again.`，没有识别到码为 `No QR code found`，其余为 `QR code recognition failed`；请求提交失败或繁忙由 `finish_qr` 提示 `Could not start QR code recognition` 或繁忙文案。贴图菜单 24 调 `snip_core_pin_qr`，识别失败由贴图徽标显示对应文案，请求没有发出时由 `recognizePinQr` 在贴图上显示 `Could not start QR code recognition` 徽标并记 ERROR；回调按贴图槽位与 generation 过滤已关闭或已换图的旧结果。
- `cursor`：`windowId` 存在时用该窗口页面登记在 `appState` 的 UIContext 设置光标；页面销毁后登记一起清掉，找不到登记写 WARN 并跳过。覆盖窗在指针移动与按键后按 `snip_core_overlay_cursor(display, x, y, &marker_width)` 的意图发送（同一窗口同样式不重复发），贴图窗按抓取角与移动区域发送移动或对角缩放光标，设置窗的旧调用不带 `windowId`。
- `refreshTray`：`statusbar.ets` 的 `refreshTrayMenu` 按当前 `recordState()` 重建菜单；录制中在基础项之后追加暂停/继续（可继续时显示「继续录屏」，否则「暂停录屏」）与「结束录屏」，点击经 `recordCommand` 交给平台层。
- `quit`：先结束所有 `FloatAbility` 实例与设置窗的宿主 Ability，再 `UIAbilityContext.terminateSelf()` 结束常驻 Ability；失败记 ERROR。
- `statusBar`：显示或移除状态栏托盘图标并更新 hover 提示。托盘图标由入口 `EntryAbility` 在启动常驻 `TrayAbility` 之前添加；`TrayAbility` 按 `processMode: ATTACH_TO_STATUS_BAR_ITEM` 与 `startupVisibility: STARTUP_HIDE` 启动（没有抓屏权限时用 `STARTUP_SHOW`），把进程绑定到状态栏图标；常驻窗口的页面 `Index` 只挂事件监听并刷新菜单，托盘关闭的启动流程由入口 Ability 在常驻 Ability 就绪后移除临时图标。图标是 rawfile 里的 24vp 白黑两张 SVG；右键菜单项的 `menuAction` 用 `abilityName: EntryAbility` 加 `notifyOnly: true` 只收 `rightMenuClick` 事件，`abilityName` 留空会让系统弹「暂无可用打开方式」；`TrayAbility` 固定为 `singleton`，`EntryAbility` 检测到常驻 Ability 已运行时调用 `sniplite.action(8)` 打开设置窗后退出，重复拉起入口不会新建常驻窗口。点击后按 `TRAY_ACTIONS`（抓图 0、贴图 2、长截图 5、录制 GIF 12、录屏 11、取色 4、隐藏/显示贴图 3、关闭全部贴图 15、设置 8、快捷键（打开设置第 6 页）、禁用/恢复快捷键）派发核心动作、直接调 `openSettingsPage` 或在 ArkTS 侧开关全局快捷键，左键只派发打开设置（8）。`TRAY_ACTIONS` 一共 11 项，录制中再追加暂停/继续与结束录屏两项（`menuCode` 为 `record_pause`、`record_stop`）；菜单末尾的「退出」由系统追加，点击后系统结束应用进程。「显示所有贴图 / 隐藏所有贴图」按 `pinsHidden()` 只显示当前可执行的那一项；切换贴图显隐后菜单立刻刷新。禁用快捷键时注销全部 `hotkeyChange` 订阅，菜单标题换成「启用快捷键」，核心再下发新表只记下不注册；恢复时按最近的组合键表重新注册。平台层的 `syncTray()` 在设置页「显示托盘图标」写回后发 `statusBar` 通知：关闭时用 `removeFromStatusBar` 回调重载真正移除图标，打开时重新 `addToStatusBar`；同时把开关写入沙箱 `filesDir/show_tray` 供入口 Ability 在核心启动前读取。标题走 `translate`：`titleKeys` 是标签表里的英文原文（`Capture`、`Pin Clipboard`、`Scrolling capture`、`Record Screen`、`Color Picker`、`Show All Pins` / `Hide All Pins`、`Close All Pins`、`Preferences`），核心启动前按系统语言取，启动后用 `updateStatusBarMenu` 按核心配置语言刷新一次。左键用空 `abilityName` 的 `quickOperation`，系统只发 `statusBarIconClick` 事件。设备不支持状态栏接入（`isStatusBarCapabilitySupported` 为假）时记 WARN 并跳过。
- `openLink`：`startAbility` 带 `ohos.want.action.viewData`、`entity.system.browsable` 与 `uri`，交给系统浏览器或默认处理应用打开链接。
- `openPath`：用 `fileUri.getUriFromPath` 把沙箱路径换成 URI。目录走 `context.openLink('filemanager://openDirectory', { appLinkingOnly: false, parameters: { fileUri: uri } })`，文件管理器会定位到该目录（包括应用沙箱目录）；文件用 `startAbility` 带 `ohos.want.action.viewData` 与 `FLAG_AUTH_READ_URI_PERMISSION | FLAG_AUTH_WRITE_URI_PERMISSION` 交系统选应用（配置文件用文本编辑器打开）。

- `pin` 与 `settings` 两种窗口的 `attachSurface` 与 `setNode` 由 T6 接住：`pins.zig`、`settings_ui.zig` 记下 surfaceId 文本，画面经 compositor 的 Vulkan 交换链提交（见第 8 节）；页面销毁走 `detachSurface`。
- 窗口识别没有独立的 host op：`window.getAllMainWindowInfo()` 与 native 的 `OH_WindowManager_GetAllMainWindowInfo` 只给 `displayId`、`windowId`、`showing`、`label`，没有窗口矩形，喂不了吸附查询。`snap.zig` 用 native 的 `OH_WindowManager_GetAllWindowLayoutInfoList`（`libnative_window_manager.so`，API 17+，不要求权限），按窗口层级取指定屏幕上的可见窗口矩形。
- 贴图窗的菜单由 `pins.zig` 在本进程内创建：右键由 native 的指针事件触发，入口使用同一份 `menu_defs`。菜单项 1 复制、2 另存为、3 编辑、4 识别文字（按 `ocr_enabled` 显示）、24 识别二维码、19 旋转与翻转子菜单（20 右转 90°、21 左转 90°、22 水平翻转、23 垂直翻转）、5 恢复原始尺寸、6 切换默认置顶、7 切换这张贴图的置顶、8 关闭、9 关闭全部、10 首选项。标题走标签表（`Copy`、`Save as...`、`Edit\tSpace`、`Recognize QR code`、`Original size`、`Keep pins on top by default`、`Keep this pin on top`、`Rotate right 90°`、`Rotate left 90°`、`Flip horizontally`、`Flip vertically`、`Close\tEsc`、`Close All Pins`、`Preferences`）。点击菜单项后按行号映射到 `menu_defs` 的 id，直接执行 `pins.command`；24 调 `snip_core_pin_qr` 经 `qr` op 识别贴图二维码，成功把文本写入剪贴板并提示 `Link copied`；识别失败由贴图徽标显示对应原因，请求没有发出时显示 `Could not start QR code recognition`。
- 启动顺序：主页面 `start(host)` 成功后注册默认热键与状态栏，交出主窗口的 surface 与节点，然后查 `CUSTOM_SCREEN_CAPTURE`：没授予就 `requestPermissionsFromUser`；权限流程结束后最小化主窗口（主窗口只是 native 渲染的宿主，常驻的是托盘与全局快捷键），并弹一条 toast（已授予：标签 `拾影 is ready: Ctrl+Shift+A to capture`；未授予：`拾影 is ready, but screen capture permission is missing`），提示文字经 `translate` 取译文。页面再次显示（用户从任务栏或托盘召回）时重新最小化。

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
    A->>N: setNode(surfaceId, nodeContent)
    N-->>A: boolean
    A->>N: windowReady(windowId)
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

`confirm_exit` 与 `choose_color` 在核心里的语义是同步返回。弹窗是 native 自绘的独立子窗（`role=confirm` / `color`），流程分两阶段：

1. 第一次调用：立即返回 `false`（或返回未确认），同时发 `confirm`（或 `chooseColor`）op，请求里带 `displayId` 与物理像素 `rect`（按默认屏密度算好的居中尺寸：confirm 440x220、color 400x340 逻辑像素）。
2. ArkTS 按 `rect` 建独立子窗并 `showWindow`，页面 XComponent 走 `attachSurface(surfaceId, windowId, displayId, "confirm"|"color")`，然后 `hostResult(id, true, {"windowId":N,"surfaceId":"..."})`。窗口名就是 kind；native 的 `dialogs.zig` 在窗口 surface 上用 OH_Drawing 画整帧（`paint`），并把该窗口的指针/按键事件交给 `dialogs.pointer` / `dialogs.key`（经统一的 `state.window_handlers`）。
3. 用户做出选择（确认/取消/取色/Apply）：native 判定后发 `destroyWindow` 关窗，置位结果，再重放触发这次钩子的核心输入（T2 的 `input.zig` 经 `platform.onPointer` / `platform.onKey` 送核心，这两个入口在调用核心前记下事件；工具栏关闭按钮在指针抬起时触发，重放时先补一个同坐标的按下）。核心第二次调用钩子时返回确认结果或选中的颜色。取消不重放：第一次调用已经返回未确认，核心保持当前状态。

重放与置位都在 UI 线程完成，核心代码不需要改动。确认框在 `source` 为 `esc` / `right` 时带"下次不再确认"复选框，取消勾选并确认后调 `snip_core_disable_exit_ask(source)`；取色框结果写回 `*rgb`（`0xRRGGBB`）。

### 保存对话框的异步结算

`image_save_dialog` 同样是同步钩子，但 `savePath` 是异步 op：第一次调用先按核心 `save_jpeg` 设置（PNG 或 JPEG）把像素编码到沙箱临时文件，发 `savePath` 后返回 `false`（核心保持会话，覆盖窗保持显示）。`hostResult` 回来后把临时文件字节拷进 ArkTS 给的 fd 并关闭；成功后重放触发输入，核心再次进入 `image_save_dialog` 时返回 `true` 结束保存流程，取消/失败不重放。长截图流程的保存由长截图宿主通过 `image.setSaveDoneHandler(fn(ok, ctx))` 接管重放（保存结束后回调里再次调用 `snip_core_stitch_finish(1, ...)`，此时 `image_save_dialog` 返回已结算的 true）；`image.saveDialogPending()` 告诉宿主 savePath 是否正在等答复。贴图菜单「另存为」直接调 `image.savePinDialog(pin.window_id, ...)`，请求 `savePath` 时带上贴图窗编号，picker 挂在贴图窗上；它不经过核心钩子记录与重放输入，保存完成后只提示结果。长截图的退出确认同样没有可重放的输入，由 `dialogs.setConfirmDoneHandler(fn(confirmed, source, ctx))` 接管：确认后回调里再调 `snip_core_stitch_can_leave(source)` 消费确认结果，取消时回调收到 false。两个 handler 只在长截图会话期间注册，普通覆盖窗会话不注册。

窗口被系统或用户关掉时按取消处理。

## 7. 当前实现状态与归属

| 边界 | 状态 | 实现位置 |
| --- | --- | --- |
| start / stop | 已实现（核心初始化、host 引用、进程状态） | — |
| hotkey / action / textInput / hostResult | 已实现（派发核心、结算请求） | — |
| attachSurface / setNode / detachSurface / windowReady | 已实现（T2 的 `compositor.zig` 经 SurfaceHolder 接 surface、建 XComponent 节点、建 Vulkan 交换链并在 commit 时呈现）；`kind=pin` 与 `kind=long` 的整帧来自 compositor 的 `paint` 回调，`kind=settings` 由 `settings_ui.zig` 经 `surface.present` → `state.present_frame`（`compositor.presentFrame`）送显 | T2、T6 |
| host(op, json, id) 的调用与请求表 | 已实现（`state.callHost`、`state.resolveHostResult`） | — |
| op 的 ArkTS 侧实现（第 4 节全部） | 已实现：`ohos/entry/src/main/ets/common/hostDispatch.ets` 分派，窗口在 `windowStore.ets`，picker 在 `pickers.ets`，快捷键在 `hotkeys.ets`，状态栏在 `statusbar.ets`，输入法节点在 `ImeCarrier.ets`，标签翻译在 `i18n.ets`（`translate` 导出） | T4 |
| 贴图窗菜单（右键与「⋯」悬浮按钮）、托盘与贴图菜单的本地化文字、启动后最小化主窗口并弹提示 | 已实现（`pages/FloatWindow.ets`、`src/platform/ohos/pins.zig`、`libnative_menu.so`、`common/statusbar.ets`、`common/i18n.ets`、`pages/Index.ets`）；`translate` 导出在 `module.zig` / `platform.zig`，标签行在 `src/platform/ohos/labels.tsv` | T4 |
| ArkTS 外壳：EntryAbility、主窗页面、浮动窗页面、状态栏托盘（DeskTopExtensionKit `statusBarManager`） | 已实现（`ohos/entry/src/main/ets/`） | T4 |
| 平台钩子 `now_ms`、`hdr_output` | 已实现（`clock_gettime(CLOCK_MONOTONIC)`；HDR 输出关闭，返回 `false`） | — |
| 文本钩子 `text_measure` / `text_rasterize` / `list_fonts` | T3：OH_Drawing typography 输出 8 位 alpha mask，`fonts` op 回填字体族缓存 | `text.zig` |
| 剪贴板钩子与读取 | T3：OH_Pasteboard + UDMF 写文本/图像（PixelMap，BGRA 预乘）；`clipboard.readImage` / `readText` 供 T6 贴剪贴板用，读取需要 `READ_PASTEBOARD`，未授权时显式失败并写 hilog | `clipboard.zig` |
| 图像保存钩子 | T3：PNG/JPEG 走 OH_ImagePackerNative（按 fd 写文件），BMP 自写 32 位；自动保存按核心命名规则落在 `filesDir`（`snip_core_set_pictures`）；`image_save_dialog` 异步见第 6 节；`image.pickFolder(recording)` 供 T6 设置页 | `image.zig` |
| 对话框钩子 `confirm_exit` / `choose_color` | T3：两阶段 + native 自绘窗，见第 6 节 | `dialogs.zig` |
| 平台钩子 `snap_query_async`、`pin_*`、`quick_save`、`config_*`、`settings_show` | 已实现（T6：`snap.zig`、`pins.zig`、`config.zig`、`settings_ui.zig`） | — |
| 贴图窗、长截图、录屏条与对话框的画面呈现 | compositor 的 `paint` 回调整帧绘制后由交换链送显（内容变化经 `refreshWindow` / `refreshKind` 标记并在下一帧重画）；设置窗只经 `present_frame` 推送整帧 | T2 `compositor.zig`、`longshot_ui.zig` |
| 其余平台钩子 | 空指针，核心按空判定禁用；按方案第 6 节与第 10 节的任务划分逐个接入 | T2、T3、T5、T6 |

## 8. 平台层内部接口（各任务的接缝）

下面这些是 `src/platform/ohos/` 里各文件之间的接口，不经 NAPI 导出。签名改了就同时改这一节。

| 接口 | 位置 | 由谁用 | 约定 |
| --- | --- | --- | --- |
| `state.present_frame: ?*const fn (surface_id: []const u8, pixels: []const u32, width: i32, height: i32) bool` | `state.zig` | `compositor.init()`（`platform.start` 里调用）挂上 `compositor.presentFrame` | 把 `width×height` 的 BGRA（实心内容，无透明区域，行距 `width`）整帧上传成该 surface 的一张纹理并 present，成功返回 `true`；surface 没 attach 或没有交换链时返回 `false` 并写 hilog。设置窗（`settings_ui.zig`）每帧调它（涟漪动画期间逐帧调用）。为空时 `surface.zig` 显式失败并写一行 hilog。不依赖从 surfaceId 建 OHNativeWindow 的路径；surface 经 SurfaceHolder 取得。 |
| `state.window_handlers`、`state.WindowHandlers{kind, pointer, key, paint, closed, resized}`、`state.registerWindowHandlers(handlers)` | `state.zig` | `compositor.zig` 的输入分发与 `paintSurface` 按 surface 的 kind 查表；`platform.start` 的 `bindKindHandlers` 登记 `pin`、`settings`、`record`、`long`、`guide`（`pins.windowHandlers()`、`settings_ui.windowHandlers()`、`record_ui.windowHandlers()`、`longshot_ui.windowHandlers()`、`guide.windowHandlers()`），`dialogs.install()` 登记 `confirm` 与 `color` | `pointer(kind, window_id, phase, x, y, button, wheel, modifiers) bool`：坐标是窗口内容区物理像素，phase 取 move/down/up，返回 `true` 表示已消费；`key(kind, window_id, event: *const snip_key_event_t) bool`：带 `virtual_key` 与 `modifiers`（设置页改键录制与贴图快捷键要用）；`paint(kind, window_id, width, height, pixels) bool`：把该窗口当前整帧写进 `pixels`（BGRA，行距 `width`），写完返回 `true`；`closed(kind, window_id)`：页面销毁；`resized(kind, window_id, surface_id, width, height)`：交换链按新尺寸重建后通知（设置窗据此更新画布尺寸）。没有登记的 kind（`main`、`overlay`）事件照旧送核心。 |
| `state.frame_tick: ?*const fn (now_ms: f64) bool`、`state.animation_active: ?*const fn () bool` | `state.zig` | `compositor.pokeTicks` 在每次输入后调用；`keepTickerAlive` 只在动画需要时启动 vsync ticker | `frame_tick` 驱动设置窗的点击涟漪并在仍需下一帧时返回 `true`；`animation_active` 报告当前是否有动画。`platform.start` 的 `bindKindHandlers()` 挂上 `settings_ui.tick` 与 `settings_ui.animationActive`。 |
| `state.display_infos: [state.max_session_displays]state.DisplayInfo{id, scale, width, height, left, top, overlay_window_id}`、`state.setDisplayInfo(index, info)`、`state.displayInfo(index)` | `state.zig` | `capture.zig` 在 `capture_begin` 枚举显示后登记，覆盖窗建好时写编号，`capture_end` 只清覆盖窗编号 | `id` 是原生物理屏编号（主屏就是 0），`width`/`height` 是物理像素尺寸，`scale` 取该屏 `density_pixels`，`left`/`top` 是屏幕原点，`overlay_window_id` 是该屏覆盖窗的窗口编号。尺寸为零表示槽位没有登记：查找失败显式报错并写 hilog。 |
| `state.clipboard_read_image`、`state.clipboard_read_text` | `state.zig` | `clipboard.zig` 在 `platform.start` 挂上 `clipboard.readImage` / `clipboard.readText` | `readImage() ?state.ClipboardImage`：`pixels` 为 `std.heap.c_allocator` 分配的紧排 BGRA（alpha 预乘、stride 等于 width、自上而下），`readText() ?[]u8`：UTF-8 文本。调用方（`pins.zig` 的 `pin_clipboard`）用同一个 allocator 释放。读不到或没有权限时返回 `null` 并写 hilog。 |
| `state.hooks: ?*const snip_platform_t`、`state.monotonicMs()` | `state.zig` | `platform.start` 在核心初始化前挂上钩子表；`pins.zig` 用钩子表做贴图复制（`clipboard_write_image`）与另存为（`image_save_dialog`） | `pins.zig` 的贴图命令不再经过核心。 |

采集区域边框（`guide.zig`）：`createWindow` 的 `role="guide"` 作为录屏条或长截图工具栏的子窗，窗口矩形是采集区域向外扩一圈边框厚度；子窗用 `setWindowMaskWithAlpha` 裁出外圈，`setWindowTouchable(false)` 与 `setWindowFocusable(false)` 让输入透传并关闭焦点；`paint` 只画外圈（录屏可调整阶段为蓝白斜纹、倒计时与准备为蓝边、录制中红边、暂停为橙黑斜纹，长截图为蓝边），内圈透明。录屏阶段切换时通过 `setWindowMask` 同时更新矩形与遮罩；会话结束时各模块调 `guide.hide()` 销毁子窗。

设置窗（`settings_ui.zig`）另外用到的 op：`createWindow`（`role=settings`）、`setWindowVisible`、`pickFolder`（画布动作 9/10/11）、`imeCaret`（字段获得焦点时把输入法承载节点移到字段位置，请求带 `windowId`）、`notify`（对话提示）、`permission`（系统权限页的状态查询与授权申请；画布动作 18 截图、19 剪贴板、21 录屏免提示，动作 20 输入注入由平台层直接查询与申请）。打开链接、打开路径、切换配置目录由平台层实现，更新检查与 OCR 安装明确提示不支持。贴图窗（`pins.zig`）用 `createWindow`（`role=pin`，`visible=false` 表示建好后隐藏）、`setWindowRect`、`setWindowVisible`、`setWindowTopmost`、`destroyWindow`、`notify`。

设置窗的路径字段文字由 `settings_ui.zig` 用钩子表里的 `text_rasterize` 画进画布；该钩子为空（`text.zig` 还没接上）时只提示一次并留空字段文字，不假装成功。

## 9. 构建与检查

```sh
# 平台库（需要同级 ../arkui-native-menu；产物 libsniplite.so 与 libnative_menu.so 都拷进 ohos/entry/libs/arm64-v8a/）
zig build ohos

# 导出表与实现位置
readelf -d zig-out/lib/libsniplite.so | grep NEEDED
readelf -SW zig-out/lib/libsniplite.so | grep init_array
nm -D zig-out/lib/libsniplite.so | grep snip_core_init

# HAP（ohos/.secrets/sign-config.json5 由 .local/hmos-clt 的 hvigor 副本读取并并入 build-profile.json5，signingConfig 指向 default）
cd ohos && DEVECO_SDK_HOME=/data/service/hnp/hmos-clt.org/hmos-clt_1.0.0/sdk \
  /data/service/hnp/hmos-clt.org/hmos-clt_1.0.0/node/bin/node \
  ../.local/hmos-clt/hvigor/bin/hvigorw.js assembleHap --mode module -p product=default -p buildMode=debug
```

HAP 产物在 `ohos/entry/build/default/outputs/default/`：配了签名是 `entry-default-signed.hap`，没配签名是 `entry-default-unsigned.hap`（安装会被拒，报 9568320）。

## 10. 平台内部跨模块接口（同进程，非 NAPI）

T5 的 `longshot.zig`、`record.zig`、`record_ui.zig` 与 T2 的 `capture.zig`、`compositor.zig`、`input.zig` 之间不互相 `@import`，全部经 `src/platform/ohos/state.zig` 里的声明解耦；两边各自分支都能单独编译。

### 显示登记（capture.zig → state.zig）

`capture.zig` 在 `capture_begin` 枚举显示、填完 `snip_display_list_t` 后，按 `snip_display_t` 的下标逐项登记；`capture_end` 只清覆盖窗编号，其余字段保留给长截图、贴图与窗口识别使用：

```zig
state.setDisplayInfo(index, .{ .id = display_id, .scale = scale_factor, .width = pixel_width, .height = pixel_height, .left = left, .top = top });
// capture_end: for (&state.display_infos) |*info| info.overlay_window_id = 0;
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
