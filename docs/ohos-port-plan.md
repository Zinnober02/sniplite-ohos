# sniplite 鸿蒙移植方案（固定版）

状态：固定版，2026-12-15。实现以本文件为准，变更需在评审中写明原因。

## 1. 目标

把 MrTangLuyao/sniplite 2.0.0 移植为 HarmonyOS PC / 2in1 应用（targetSdk 26.0.1，aarch64），保留现有功能与交互：全屏冻结选图、标注编辑（形状、文字、马赛克、聚光灯、放大镜、取色）、贴图、长截图、录屏、设置页、状态栏托盘、全局快捷键。OCR 本轮不做，`ocr_recognize_async` 传 null，核心据此把 OCR 判为不可用。

## 2. 形态与架构

```
ArkTS 最小外壳（无界面逻辑）
  EntryAbility（启动壳）、TrayAbility（常驻窗口）、SettingsAbility（设置窗）、FloatAbility（贴图、录屏条、长截图窗口）/ XComponent 页面 / 权限申请 / 窗口创建 / 全局快捷键 / 文件选择器 / 状态栏托盘 / IME 承载
        | N-API（C ABI，Zig 侧直接导出，没有 C/C++ 胶水）
Zig NAPI 模块 libsniplite.so
  src/platform/ohos/*.zig（实现 snip_platform_t 全部钩子）+ 静态链接 libsniplite_core.a
        |
sniplite Zig 核心（原样复用：session、ui、editor、graphics、record、config、i18n）
```

- 界面：核心自绘，保留 25 个语义层。native 用 ArkUI NDK 自建 XComponent 节点（ArkTS 提供 NodeContent + ContentSlot，经 `setNode(surfaceId, nodeContent)` 句柄交给 native；SurfaceHolder 的 created/changed/destroyed 回调给出 OHNativeWindow 与尺寸；SurfaceHolder 路线已在设备上验证，不依赖 `OH_NativeWindow_CreateNativeWindowFromSurfaceId`），其上用 Vulkan（libvulkan.so，VK_OHOS_surface）呈现图层；`layer_upload_dirty` 用 staging 上传；`layer_bind_texture` 调用写 WARN 并忽略参数。
- 所有窗口（overlay、pin、settings、record）的画面统一由 compositor 的 Vulkan 交换链送显（不依赖从 surfaceId 建 OHNativeWindow 的路径）；整帧像素经 state.presentFrame 函数指针交给 compositor 上传与 present，由 T2 在 platform.start 挂上，未挂上时显式失败并写 hilog。
- 原生库：Zig 直接写 NDK 的 extern 声明并链接系统 .so，NAPI 导出（napi_module_register 走 .init_array）同样由 Zig 实现。
- 参考实现（只参考做法，不复制代码）：`~/Develop/zed-ohos/zed/crates/zed_ohos/src/napi*`、`~/Develop/zed-ohos/zed/crates/gpui_ohos/src/ohos/*`、`~/Develop/zed-ohos/inkstone`（HAP 工程、签名配置）。平台事实见 `~/Develop/ohos-porting-notes/`。

## 3. 目录

- 仓库：`/storage/Users/currentUser/Develop/sniplite/sniplite-ohos`（基线提交 77d4be2）
- 新增 `src/platform/ohos/`：平台后端与 NAPI 模块（Zig）
- 新增 `ohos/`：HAP 工程（AppScope、entry、oh-package、签名配置）
- 修改 `build.zig`：新增 `.ohos` 目标（Zig 0.17.1 把鸿蒙编码为 os=linux + abi=ohos，判定写成 `os_tag == .linux and abi == .ohos`）；`scripts/labels.zig` 支持新标签表 `src/platform/ohos/labels.tsv`
- 修改 `src/capture/pages.zig`：`.ohos` 并入 mmap 分支
- 核心只增加 `default_hotkey` 钩子供平台给出默认快捷键，其余核心语义不改

## 4. 应用标识

| 项 | 值 |
| --- | --- |
| 应用名 | 拾影 |
| bundleName | `com.zinnober.shiying` |
| 模块 | `entry`，type entry，deviceTypes 仅 `2in1` |
| 版本 | versionName 0.3.0，versionCode 3000003 |
| 别名 | `libsniplite.so`（oh-package 本地依赖） |
| 配置目录 | 默认应用沙箱 `filesDir`，配置文件 `拾影.ini`；设置页可改到用户选的目录（经目录 picker 并持久化授权），选择记在沙箱 `filesDir/configdir` 里。选中的目录与沙箱 `filesDir` 指向同一目录（inode 相同，经用户可见 appdata 路径选中）时按默认目录处理并清掉标记，避免经文件访问层改名被拒 |

## 5. 权限与平台决策（已核对本机 SDK 26.0.1.130 与官方文档）

| 权限 | 用途 | 级别 / 授权 |
| --- | --- | --- |
| `ohos.permission.CUSTOM_SCREEN_CAPTURE` | 抓屏（`screenshot.capture` / `OH_NativeDisplayManager_CaptureScreenPixelmap`） | normal，user_grant |
| `ohos.permission.READ_PASTEBOARD` | 读剪贴板（贴剪贴板、F3 贴图） | system_basic，user_grant，受限 ACL；PC/2in1 所有应用可申请，首次默认允许 |
| `ohos.permission.CUSTOM_SCREEN_RECORDING` | 可选的录屏免隐私提示权限：用户在系统设置授权后生效；未授权不影响录屏，只会在每次录屏时弹出系统隐私提示 | system_basic，manual_settings，PC/2in1；设置窗「系统权限」页提供「录屏免提示」入口（画布动作 21），状态查询与授权申请都经 `permission` op，申请经 `abilityAccessCtrl.openPermissionOnSetting` 引导到系统设置页，应用回到前台后重新查询授权状态 |
| `ohos.permission.FILE_ACCESS_PERSIST` | 目录 picker 的持久化权限 | normal，system_grant（module.json5 已声明） |
| `ohos.permission.WINDOW_TOPMOST` | 主窗置顶（辅助） | normal，system_grant，PC/2in1 |

受限 ACL 调试 profile 为 `shiying-debug-acl2`（证书 `shiying-debug-acl`，证书 ID 2107402056959554176，profile ID 2116833588799401792），`allowed-acls` 包含 `ohos.permission.READ_PASTEBOARD`、`ohos.permission.CUSTOM_SCREEN_RECORDING`；release profile 为 `shiying-release3`（profile ID 2116830956512931648）；签名配置写在 `ohos/.secrets/sign-config.json5`（已忽略），`default` 方案指向 `~/.ohos/config/shiying-debug-acl.cer` 与 `shiying-debug-acl2.p7b`；`build-profile.json5` 只保留产品的 `signingConfig: "default"`，不保留旧位置的 `signingConfigs`。鸿蒙电脑版 hvigor 7.26.18 不读取 `sign-config.json5`，本机用 `.local/hmos-clt/hvigor` 的 hvigor 副本：`hvigor-ohos-plugin` 的 `project-build-profile-loader.js` 调用 `sign-config-loader.js`，把 `ohos/.secrets/sign-config.json5` 的 `signingConfigs` 按名称并入 `build-profile.json5` 的方案，同名方案以 `ohos/.secrets` 为准；`.local/workflows/build-hap.sh` 直接调用该副本的 `hvigorw.js`，构建产出签名包。`ohos/scripts/profile-acls.sh` 打印 profile 里的 `allowed-acls` 与 `restricted-permissions` 供人工核对。`module.json5` 声明了 `CUSTOM_SCREEN_CAPTURE`、`READ_PASTEBOARD`、`WINDOW_TOPMOST`、`FILE_ACCESS_PERSIST`、`CUSTOM_SCREEN_RECORDING`，其中 `READ_PASTEBOARD` 启动时申请一次；`CUSTOM_SCREEN_RECORDING` 的 ACL 申请已批准，release profile `shiying-release3` 已包含该权限；该权限可选，在系统设置授权后生效，未授权时录屏能力本身可用，只会在每次录屏时弹出系统隐私提示。设置窗「系统权限」页列出「录屏免提示」一行（`perm_recording`，状态索引 3），`refreshPermissions()` 发 `permission` op 的 `status` 查询并把 `recording` 结果写入 `snip_core_prefs_set_permission_status(3, ...)`；该行按钮对应画布动作 21（`act_permission_recording`），发 `permission` op 的 `request` + `name=recording`：已授权时打开系统应用详情页并返回已授权；未授权时调用 `ensureRecordingPermission`，经 `abilityAccessCtrl.openPermissionOnSetting` 打开系统授权界面（manual_settings 权限不使用 `requestPermissionsFromUser`），返回 `GRANTED` 时为已授权，`REJECTED` 时为未授权，其他结果等应用回到前台（`applicationStateChange` 的 `onApplicationForeground`）后重新查询实际授权状态；优先使用当前设置窗 Ability 的上下文，设置窗不存在时使用常驻 Ability 的上下文。托盘与状态栏动作 11、12 与全局快捷键槽位 6 直接派发录屏，不因该权限未授予而拦截。`ohos.permission.SYSTEM_FLOAT_WINDOW` 不申请：它只批给 2in1 设备上的多人视频通话与屏幕共享场景，辅助窗口改用 `FloatAbility` 主窗口与子窗承载。

### 窗口策略

- 覆盖窗：`FloatAbility`（`launchType: multiton`）的主窗口，每次抓图按需创建一个实例。启动选项设 `withAnimation: false`、`hideStartWindow: true`、`startWindowBackgroundColor: '#00000000'`、`windowMode: AbilityConstant.WindowMode.WINDOW_MODE_FULLSCREEN`、`windowCreateParams: { excludeFromDock: true, excludeFromRecent: true, needAnimation: false }`，不播放 Ability 打开动画与启动窗；全屏模式下跳过 `moveWindowTo` 与 `resize`。装好页面、收下 surface 并调用 `windowReady` 后用 `showWindow()` 显示，不经过最小化还原；窗口背景透明，显示后第一帧直接画整屏；不显示标题栏与 Dock（悬停热区也不显示），配合 `setWindowTopmost(true)`（`WINDOW_TOPMOST`）盖在其他应用与任务栏上方；`setWindowDecorVisible(false)` 与 `setWindowTitleButtonVisible(false, false, false)` 去掉系统标题栏与三键。抓屏读像素在行距紧凑时直接把 `OH_PixelmapNative_ReadPixels` 读进冻结帧缓冲，省掉临时缓冲与整屏拷贝。抓图结束时 `destroyWindow` 结束当前覆盖窗的 `FloatAbility`；销毁转场动画长度为 0，窗口直接消失。从覆盖窗里创建贴图窗时，贴图窗的 `FloatAbility` 等覆盖窗页面销毁后再启动，避免同一进程里新主窗口创建与全屏覆盖窗销毁同时进行时被系统串行拖慢。托盘菜单所有动作等待 100 毫秒让系统菜单收起（60 毫秒会把系统菜单淡出时的残影带进画面）。键盘与指针事件都能收到；不会因为新建对话框而移动位置。
- 确认与取色对话框：覆盖窗的子窗（`Window.createSubWindowWithOptions`，`decorEnabled: false`，`isModal: false`，`windowRect` 给定最终矩形）；覆盖窗不存在时挂在常驻主窗口下。对话框只做覆盖窗的子窗，新建时不会触发系统挪动覆盖窗。
- 设置窗：独立 `SettingsAbility` 的主窗口（带系统标题栏与关闭按钮，打开期间在 Dock 有图标，与 Windows 的偏好设置窗口一致；关闭或收起时结束 Ability）。启动选项设 `withAnimation: false`、`hideStartWindow: true`、`startWindowBackgroundColor: '#00000000'`，`module.json5` 里启动窗图标用 1x1 空白图标 `start_blank`、启动窗背景用透明色 `start_window_transparent`，打开时不显示大图标开屏；应用入口 `EntryAbility` 与常驻 `TrayAbility` 的启动窗也用同一套空白图标与透明背景，应用开屏不显示大图标。
- 采集区域边框：录屏与长截图各建一个 `role="guide"` 的子窗，父窗口是录屏条或长截图工具栏；子窗用 `setWindowMaskWithAlpha` 裁出外圈，`setWindowTouchable(false)` 与 `setWindowFocusable(false)` 让输入透传并关闭焦点，native 的 `guide.zig` 只画外圈；阶段切换时同时更新子窗矩形与遮罩，会话结束时销毁。
- 贴图窗、录屏条、长截图工具栏与预览条：`FloatAbility` 的主窗口，每个窗口一个实例；启动选项同样关掉打开动画与启动窗（`withAnimation: false`、`hideStartWindow: true`、`startWindowBackgroundColor: '#00000000'`、`windowCreateParams: { excludeFromDock: true, excludeFromRecent: true, needAnimation: false }`），`module.json5` 里启动窗图标用 1x1 空白图标 `start_blank`、启动窗背景用透明色 `start_window_transparent`，普通建窗直接显示（`showWindow()`）；贴图窗在托盘图标已注册时用 `processMode: ATTACH_TO_STATUS_BAR_ITEM` 与 `startupVisibility: STARTUP_HIDE` 以隐藏状态启动，再用宿主上下文的 `showAbility()` 拉回前台并立即 `setWindowFocusable(false)`，不抢之前窗口的焦点，用户点击贴图后仍能正常交互与打开菜单；托盘图标未注册时不带这两个参数，按普通窗口启动；`visible=false` 的隐藏贴图同样以 `STARTUP_HIDE` 启动并跳过显示，显示时 `showAbility()` 后同样取消可聚焦；用户按下指针时恢复可聚焦并再次 `showAbility()`，之后的 Esc、Space 与菜单键事件正常；已显示贴图收起用 `minimize()`，再次显示用 `showAbility()` 后取消可聚焦；托盘未注册时隐藏贴图建窗后立即 `minimize()` 收起，显示时同样用 `showAbility()`；启动选项带 `windowLeft/Top/Width/Height`（px）与 `minWindowWidth/Height`（vp，1），窗口矩形与目标不一致时退回 `setWindowLimits`、`moveWindowTo` 与 `resize`；创建时调用 `setWindowTransitionAnimation(WindowTransitionType.DESTROY, { config: { curve: LINEAR, duration: 0 }, opacity: 0 })`，关闭窗口的销毁转场长度为 0，贴图等小窗关闭直接消失；用 `setWindowTopmost`（`WINDOW_TOPMOST`）保持在其他应用窗口上方，`setWindowDecorVisible(false)` 与 `setWindowTitleButtonVisible(false, false, false)` 去掉系统标题栏与三键，启动选项的 `minWindowWidth/Height` 把最小尺寸降到 1 vp，以容纳贴图小窗、录屏条与长截图工具栏（工具栏 73 像素高被抬到 76 像素）。贴图页「保持置顶」通过 `setWindowTopmost` 切换。贴图窗的指针事件（拖动、角上缩放、滚轮缩放）用桌面坐标计算位移与锚点；`setWindowRect` 只在尺寸变化时调用 `resize`，只移动时仅 `moveWindowTo`，避免拖动时重复改尺寸。
- 所有窗口先让 native 收下 surface 并画好首帧，再显示窗口，显示时第一帧已经就绪。
- 窗口创建只能在 ArkTS 侧（NDK `window_manager` 没有建窗接口）；ArkTS 交 NodeContent，native 用 ArkUI NDK 建 XComponent 节点并从 SurfaceHolder 拿 OHNativeWindow；节点事件（touch/mouse/key/focus/axis）在 native 节点上注册。
- 退出时先结束各辅助 Ability 的窗口宿主，再结束常驻 Ability。

### 状态栏托盘

- 图标由入口 Ability 在常驻 Ability 启动前添加（`addToStatusBar`）；常驻 `TrayAbility` 用 `processMode: ATTACH_TO_STATUS_BAR_ITEM` 与 `startupVisibility: STARTUP_HIDE` 启动，把进程绑定到状态栏图标；没有抓屏权限时用 `STARTUP_SHOW` 可见启动，在它的窗口上申请权限。左键只发 `statusBarIconClick`，经核心动作 8 打开设置窗；右键菜单项用 `notifyOnly`，点击经 `rightMenuClick` 回核心；菜单动作等待 100 毫秒让系统菜单收起。
- 设置页「显示托盘图标」关闭时调用 `removeFromStatusBar(context, callback)` 真正移除图标，回调确认成功后才更新状态；打开时重新 `addToStatusBar` 并挂上菜单与点击监听。没有进程绑定到图标时，该接口即使在设置窗前台也返回 1010710004；绑定后反复移除与添加都正常，图标不占位。
- 托盘关闭时启动：平台层在 `syncTray` 里把开关写入沙箱 `filesDir/show_tray` 镜像文件，入口 Ability 在核心启动前读取它。关闭时入口 Ability 仍先添加图标，让常驻 Ability 能绑定图标启动，紧接着在入口窗口仍在前台时移除图标再退出；设备不支持状态栏接入时不绑定图标，常驻 Ability 按最小化窗口启动。托盘关闭时仍可经核心动作 8 进入设置；再次从桌面图标启动时，入口 Ability 发现常驻 Ability 已运行便调用 `sniplite.action(8)` 打开设置窗。

### 系统语言与深浅色

`Index` 在 `aboutToAppear` 里通过 `ApplicationContext.on('environment', callback)` 监听系统环境变化；收到 `onConfigurationUpdated` 后用 `System.getSystemLanguage()` 换算核心语言编号，再调 `sniplite.setSystem(language, dark)` 把新的系统语言与系统深色交给核心，同时刷新托盘菜单与设置窗标题。平台的 `setSystem` 收到这两个值后通知核心 `snip_core_set_system`，并重画设置窗、确认框、取色框、录屏条、长截图工具栏、贴图窗与覆盖窗，让 `language=system` 与 `theme=auto` 立即生效。配置写回时 ArkTS 侧也刷新托盘菜单文字（`hotkeys` 处理里调用 `refreshTrayMenu()`）。

### 开机启动

鸿蒙的 `autoStartupManager` 只能查询（`getAutoStartupStatusForSelf`、`isAutoStartupSupported`，API 21/26），没有公开的设置接口；开机启动由系统「应用启动管理」控制。设置页常规页不显示「登录时启动」这一行（`include_autostart` 在 ohos 为假），其余平台保留。

### 设置页在鸿蒙上的差异

以下选项在鸿蒙没有对应的平台实现，设置页不显示，其余平台照常显示（`src/ui/views/preferences.zig` 顶部的 `is_ohos` 与 `include_*` 字段）：

| 选项 | 原因 |
| --- | --- |
| 常规页「登录时启动」 | 系统 `autoStartupManager` 只开放查询接口 |
| 文字识别页 | 本轮没有接 OCR 模块 |
| 截图页「HDR 输出」 | 公开整屏截图接口（`screenshot.capture`、`OH_NativeDisplayManager_CaptureScreenPixelmap`）只返回 SDR PixelMap，没有 HDR 参数；HDR 截屏选项只在系统接口里；本机按 SDR 输出 8 位结果 |
| 截图页「自动识别」 | 吸附按指针所在窗口的整窗矩形（`OH_WindowManager_GetAllWindowLayoutInfoList`）；没有控件级数据，设置页不显示筛选模式 |
| 录屏页「音频」「显示录制区域边框」「捕获鼠标指针」「高亮鼠标点击」 | 鸿蒙录屏只写视频轨，区域边框、指针与点击高亮尚未接入；`snip_core_prefs_set_click_support(false)` |
| 快捷键页「全屏时让出全局快捷键」「屏蔽应用」 | 前台应用信息需要 `ohos.permission.RUNNING_STATE_OBSERVER`（不在 AGC ACL 可申请列表里），公开接口只覆盖本应用 |
| 更新页「检查更新」「立即更新」「自动检查更新」 | 鸿蒙版由应用市场更新，只保留「手动下载」打开项目发布页 |

### 全局快捷键（组合键）

`inputConsumer.on('hotkeyChange')`，`preKeys` 为 1 到 4 个修饰键，无权限要求，2in1 从 API 14 支持。启动时用 `getAllSystemHotkeys()` 检查冲突，冲突槽位经 `snip_core_hotkey_errors` 交给设置页标红并允许改键。平台层通过核心的 `default_hotkey` 钩子在初始化默认配置时给出下表组合键，INI 里的用户设置覆盖默认值；OCR 槽位设为不绑定，`quick_save` 保留核心默认 Shift+F1。托盘右键菜单有「禁用快捷键」开关：注销全部订阅后菜单标题换成「启用快捷键」，点击恢复后按当前组合键表重新注册。「显示/隐藏所有贴图」按 `pinsHidden()` 只显示当前可执行的一项。

| 动作 | 默认组合键 |
| --- | --- |
| 截图 | Ctrl+Shift+A |
| 贴图（剪贴板） | Ctrl+Shift+V |
| 长截图 | Ctrl+Shift+L |
| 录屏 | Ctrl+Shift+R |
| 取色器 | Ctrl+Shift+C |
| 隐藏/显示全部贴图 | Ctrl+Shift+H |

窗内按键（Enter、Esc、Ctrl+S、Ctrl+T 等）不注册全局，由 native 节点事件送入核心。核心的 `snip_core_hotkey`、`snip_core_override_hotkeys` 继续使用。

### 输入

- 鼠标 press/release/move/cancel、键盘、焦点与滚轮：native 在 ArkUI NDK 自建节点上注册节点事件（`NODE_ON_TOUCH`、`NODE_ON_MOUSE`、`NODE_ON_KEY`、`NODE_ON_FOCUS`、`NODE_ON_AXIS`），转换成 `snip_pointer_event_t` 与 `snip_key_event_t` 送核心。
- 文本标注：ArkTS 侧一个可编辑节点承载输入法，提交文本经 NAPI 送 `snip_core_on_text_input`；窗口位置按 `ime_set_caret` 的 `imeCaret`（带宿主窗口编号）同步。

### 同步钩子的两阶段实现

`confirm_exit` 与 `choose_color` 在核心里的语义是同步返回。ArkTS 弹窗只能是异步的，所以平台侧实现为两阶段：首次调用立即返回 false，同时经 ArkTS 发起确认弹窗（或颜色选择）；用户确认后平台置位并重放触发来源（Esc / 右键 / 关闭 / 对应动作的 `snip_core_on_action`），核心第二次调用时返回 true。核心的确认流程保持原样。

## 6. 平台钩子到鸿蒙 API 的映射

| 钩子 | 实现 |
| --- | --- |
| `now_ms` | `clock_gettime(CLOCK_MONOTONIC)` |
| `capture_begin` / `capture_map_cpu` / `capture_end` | `OH_NativeDisplayManager_CreateAllDisplays`（或 `CreatePrimaryDisplay`）+ 每屏 `OH_NativeDisplayManager_CaptureScreenPixelmap`，PixelMap 读成 BGRA；屏幕几何取 `OH_NativeDisplayManager_GetDisplayPosition`、`GetDefaultDisplay*` 等；`CUSTOM_SCREEN_CAPTURE` |
| `capture_read`、`picker_sample` | 从本次冻结帧的 BGRA 直接读（不采实时屏幕） |
| `snap_query_async` | native `OH_WindowManager_GetAllWindowLayoutInfoList`（`libnative_window_manager.so`，API 17+）取可见窗口矩形，回调核心的 trampoline |
| `layer_get` / `layer_bind_texture` / `layer_set_solid` / `layer_upload_dirty` / `layer_set_box` / `layer_commit` | Vulkan：每屏一个 OHNativeWindow surface，25 个语义层各一张纹理/quad，脏矩形走 staging，commit 提交并 present |
| `text_measure` / `text_rasterize` | `OH_Drawing` typography（`libnative_drawing.so`），输出 8 位 alpha mask |
| `list_fonts` | ArkTS `font.getSystemFontList()` 经 NAPI 回填 |
| `ime_set_caret` | ArkTS 可编辑节点定位 |
| `clipboard_write_image` / `clipboard_write_text` | `OH_Pasteboard`（`libpasteboard.so`）；写不需要权限，读要 `READ_PASTEBOARD` |
| `image_save_file` | PNG/JPEG 用 `OH_ImagePackerNative`（`libimage_packer.so`），BMP 由 Zig 写 |
| `image_save_dialog` | ArkTS 文件保存 picker（`picker.DocumentViewPicker`，挂在发起保存的窗口上），返回 URI 后 native 写 |
| `pin_create` / `pin_toggle_all` / `pin_close_all` / `pin_clipboard` / `quick_save` | ArkTS 创建/管理 `FloatAbility` 贴图窗（置顶可切换）；native 渲染；移动用窗口 API；覆盖窗全屏不能移动，因此不提供 `pin_move_editor`，贴图编辑时的拖动由核心按空钩子禁用 |
| `long_capture_start` | `OH_AVScreenCapture` 连续帧 + `OH_Input_InjectMouseEvent` 轴事件滚轮（用 `OH_Input_RequestInjection` 弹窗授权），拼接用核心 `stitcher.zig` |
| `record_start` | `OH_AVScreenCapture`（`SetCaptureArea`）+ `libnative_media_venc.so` + `libnative_media_avmuxer.so` 写 MP4；GIF 用核心 `gif.zig`；录屏条由核心 `record_bar.zig` 自绘 |
| `choose_color` | 两阶段，见第 5 节；颜色选择用 ArkTS 系统取色或自绘面板 |
| `confirm_exit` | 两阶段，见第 5 节 |
| `settings_show` | ArkTS 拉起 `SettingsAbility`，它的主窗口作为设置窗，核心 `preferences.zig` 自绘 |
| `config_path` / `config_read` / `config_replace` | 当前配置目录（默认沙箱目录，可切到用户目录）+ `拾影.ini`，写入用临时文件改名 |
| `request_quit` | ArkTS `terminateSelf` |
| `tooltip_timer`、`save_panel`、`nudge_cursor`、`record_state` | 定时器置位（由 tick 驱动）、保存选择器（抓图与长截图以最近输入窗口为宿主，贴图另存以贴图窗为宿主）、指针移动注入、录屏状态 |
| `hdr_output` | 返回 false：公开整屏截图接口只有 SDR PixelMap，核心按 SDR 保存与复制 8 位结果 |
| `ocr_recognize_async` / `ocr_show_result` / `ocr_panel` | null（本轮不做） |
| `snip_platform_t` 未列出的项 | 暂传 null，核心按空判定禁用 |

## 7. NAPI 边界

- ArkTS → native：`import sniplite from 'libsniplite.so'`。导出清单与签名以 `docs/ohos-napi-contract.md` 第 2 节为准：`start(host)`、`stop()`、`attachSurface(surfaceId, windowId, displayId, kind)`、`setNode(surfaceId, nodeContent)`、`detachSurface(surfaceId)`、`windowReady(windowId)`、`hotkey(slot)`、`action(command)`、`textInput(text, composing)`、`translate(text, language?)`、`setSystem(language, dark)`、`openSettingsPage(page)`、`pinsHidden()`、`startupCapture()`、`recordState()`、`recordCommand(stop)`、`hostResult(id, ok, json)`、`recordProbe(...)`、`longProbe(...)`。
- native → ArkTS：`start(host)` 传入 ArkTS 对象（napi_ref）；native 调 `host(op, json, id)`，需要结果的 op 带正整数 id，ArkTS 完成后调 `hostResult`，id 为 0 表示不要结果（通知或不关心成败的窗口操作）。op 清单以 `docs/ohos-napi-contract.md` 第 4 节为准。
- 所有 native → ArkTS 调用只在 UI 线程进行（核心只在 UI 线程被调用）；跨线程的异步操作完成后用 `hostResult` 回到 UI 线程。
- 平台库链接清单（Zig `linkSystemLibrary`）：`ace_napi.z`、`ace_ndk.z`、`hilog_ndk.z`、`native_window`、`native_window_manager`、`native_vsync`、`native_display_manager`、`native_drawing`、`native_buffer`、`pixelmap`、`image_packer`、`pasteboard`、`ohinput`、`native_avscreen_capture`、`native_media_venc`、`native_media_avmuxer`、`native_media_core`、`native_media_codecbase`、`udmf`、`vulkan`。

## 8. 构建、安装与验收（全部走 agent-bridge）

桥：`/storage/Users/currentUser/Develop/zed-ohos/.agent-bridge/bridge.py`，TCP 127.0.0.1:36100，HiShell 域，14 核。

```sh
PY=/storage/Users/currentUser/.harmonybrew/bin/python3
$PY /storage/Users/currentUser/Develop/zed-ohos/.agent-bridge/bridge.py hello
$PY /storage/Users/currentUser/Develop/zed-ohos/.agent-bridge/bridge.py -t 600 "cd /storage/Users/currentUser/Develop/sniplite/sniplite-ohos && export PATH=/storage/Users/currentUser/.harmonybrew/bin:\$PATH && zig build ohos"
```

桥端是 `/bin/sh -c`，没有 bash；`rm` 是坏壳，删除用 `mv` 或 `python3 -c "import os; os.rename(...)"`；`ok` 只表示没超时，`rc` 才是命令退出码；单条响应超过 4MB 会截断，抓日志分页。沙箱内的构建只用于快速类型检查，安装、设备命令与长构建一律走桥。

| 动作 | 命令（经桥） |
| --- | --- |
| 核心 + 平台库 | `zig build ohos`（产物 `zig-out/lib/libsniplite.so`） |
| HAP | `bash .local/workflows/build-hap.sh`（用 `.local/hmos-clt/hvigor` 副本的 `hvigorw.js` 执行 `assembleHap --mode module -p product=default -p buildMode=debug`，签名方案由副本的 `sign-config-loader.js` 从 `ohos/.secrets/sign-config.json5` 并入） |
| 安装 | `hdc install -r <hap>` |
| 启动 | `hdc shell aa start -a EntryAbility -b com.zinnober.shiying` |
| 截图验收 | `hdc shell snapshot_display -f /data/local/tmp/x.png` + `hdc file recv`，再用像素脚本核对 |

## 9. 验收标准

- `zig build ohos` 零错误，`libsniplite.so` 导出全部 NAPI 符号，装进 HAP 后可被 ArkTS import。
- HAP 安装、启动成功，无崩溃日志（`hdc shell hilog` 检查）。
- Ctrl+Shift+A 打开覆盖窗并显示冻结屏幕；框选、画图形、加文字（中文输入法）、Enter 复制、Ctrl+S 保存；Esc 退出并出确认。
- Ctrl+Shift+V 贴剪贴板图像/文字，贴图窗可移动、缩放、Ctrl+Shift+H 隐藏显示。
- Ctrl+Shift+L 长截图自动滚动并拼接；Ctrl+Shift+R 录屏产出 MP4；Ctrl+Shift+C 取色。
- 设置页可打开、改键、写回 `拾影.ini` 并在重启后生效。
- 状态栏托盘可打开设置；菜单末尾的「退出」由系统追加，点击后应用进程结束；右键菜单项不拉起入口 Ability。
- 以上每个流程都有 `snapshot_display` 截图与脚本核对结果（不靠肉眼判断）。

## 10. 工作分解（共享任务板）

| 任务 | 范围 | 写作用域 |
| --- | --- | --- |
| T1 脚手架 | build.zig `.ohos` 分支、`src/platform/ohos/module.zig`/`platform.zig`/`state.zig`、NAPI 边界、HAP 骨架与签名、桥构建脚本、`docs/ohos-napi-contract.md` | `build.zig`、`src/platform/ohos/{module,platform,state}.zig`、`ohos/**`、`docs/**` |
| T2 抓屏与合成 | `capture.zig`、`compositor.zig`（Vulkan）、`input.zig` | `src/platform/ohos/{capture,compositor,input}.zig` |
| T3 文本、剪贴板、图像、对话框 | `text.zig`、`clipboard.zig`、`image.zig`、`dialogs.zig` + 对应 ArkTS host op | `src/platform/ohos/{text,clipboard,image,dialogs}.zig`、`ohos/entry/src/main/ets/common/host*.ets`（文本/剪贴板/图像/对话框部分） |
| T4 外壳与窗口 | ArkTS 窗口创建、权限、快捷键、状态栏、IME、host op 实现 | `ohos/entry/src/main/ets/**` |
| T5 长截图与录屏 | `longshot.zig`、`longshot_ui.zig`、`record.zig` | `src/platform/ohos/{longshot,longshot_ui,record}.zig` |
| T6 贴图与窗口识别 | `pins.zig`、`snap.zig`、配置 | `src/platform/ohos/{pins,snap,config}.zig` |
| T7 评审 | 静态评审 + 桥端构建 + 设备验收 | 只读 |

## 11. 约定

- 代码标识符保持英文原名；注释用中文。
- 不写 C 或 C++ 胶水文件；平台层与 NAPI 只在 Zig 里实现。
- 不使用模拟、占位、假装成功的代码；失败直接返回错误或崩溃，不静默忽略。
- 提交用绝对路径 git，身份用 `-c user.name=Mercury -c user.email=zinnober@foxmail.com`，增量提交，禁止 `--no-verify`，不 push。
- 中间产物写工作目录下被 gitignore 的目录，不写 `/tmp`。
- 评审者只读；实现者按任务写作用域改文件，跨范围改动先在任务里报告。
