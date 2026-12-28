# 项目说明

本仓库是截图工具 sniplite 的 HarmonyOS PC（2in1）移植，bundleName 为 `com.zinnober.shiying`，应用名为「拾影」。

- 核心逻辑在 `src/`（Zig：截图、贴图、长截图、录屏、设置、i18n 等跨平台代码，以及 `src/platform/ohos` 平台层）。
- 界面外壳与宿主在 `ohos/entry/src/main/ets/`（ArkTS：EntryAbility、TrayAbility、SettingsAbility、FloatAbility 与各页面），native 通过 NAPI 暴露给 ArkTS。
- 设计文档在 `docs/ohos-port-plan.md` 与 `docs/ohos-napi-contract.md`。
- 本机设备通过 hdc 连接 `127.0.0.1:36087`，Zig 与 `devecocli` 位于 `/storage/Users/currentUser/.harmonybrew/bin`；HAP 用下一条里的 hvigor 副本构建。
- 签名配置在 `ohos/.secrets/sign-config.json5`（已忽略）；鸿蒙电脑版 hvigor 7.26.18 不读该文件，本机用 `.local/hmos-clt/hvigor` 的 hvigor 副本（`hvigor-ohos-plugin` 的 `project-build-profile-loader.js` 加 `sign-config-loader.js`）把 `.secrets` 的方案并入 `app.signingConfigs`，`.local/workflows/build-hap.sh` 直接调用该副本的 `hvigorw.js`。
- 不要用 `/tmp` 保存中间产物；截图与临时脚本放 `.zig-cache/shots`，设备侧临时文件放 `/data/local/tmp`。
- 注释只保留最关键的一句话，不写长篇背景、过程叙述或复述代码逻辑。

## 常用工作流

本机脚本在 `.local/workflows/`（通过 `.git/info/exclude` 排除，不进入版本库），统一用 bash 调用：

- `bash .local/workflows/build-native.sh`：经 bridge 构建 Zig native 库。
- `bash .local/workflows/build-hap.sh`：经 bridge 构建调试 HAP，只输出错误和构建结果。
- `bash .local/workflows/install.sh`：安装已经构建好的 HAP。
- `bash .local/workflows/restart.sh`：强制停止并重新启动 `EntryAbility`，打印常驻进程。
- `bash .local/workflows/deploy.sh`：构建 native、构建 HAP、安装、重启。
- `bash .local/workflows/device.sh '命令'`：在设备侧执行 shell 命令。
- `bash .local/workflows/logs.sh [行数]`：查看最近若干行 Sniplite hilog，默认 60 行。
- `bash .local/workflows/snapshot.sh [名字]`：抓取设备屏幕到 `.zig-cache/shots/<名字>.jpeg`，输出路径。

环境变量 `SNIPLITE_HDC_TARGET` 可覆盖设备地址，`DEVICE_TIMEOUT` 可覆盖 `device.sh` 的超时。

## 平台实测结论

- 窗口显隐：`showWindow()` 单独不够；`STARTUP_HIDE` 后必须 `showAbility()`；`minimize()` 后用 `showAbility()` 能还原。`setWindowFocusable(true)` 单独不给焦点，必须配 `showAbility()`；创建贴图用 `showAbility()` 后再 `setWindowFocusable(false)` 不抢焦点，指针按下时恢复可聚焦并再次 `showAbility()`，Esc/Space/菜单正常。
- `recover()` 不覆盖最小化还原，返回 `1300001 Repeated operation`。
- `processMode: ATTACH_TO_STATUS_BAR_ITEM` + `startupVisibility: STARTUP_HIDE` 可用且同进程；关闭托盘图标不会结束已有贴图；无托盘时 `excludeFromDock`/`excludeFromRecent` 不报错且仍生效；无托盘隐藏贴图建窗后立即 `minimize()`。
- `WindowCreateParams.minimizeOnStart` 仅在目标主窗首次启动生效；目标主窗已在后台时传 `true` 不生效且不报错。
- 托盘图标未注册时不要用 `processMode: ATTACH_TO_STATUS_BAR_ITEM`/`startupVisibility`（该模式要求应用已有状态栏图标）；贴图显示用 `showAbility()`，不要用 `showWindow()` 替代。
- 状态栏 `removeFromStatusBar` 要求持有图标的应用进程已经用 `processMode: ATTACH_TO_STATUS_BAR_ITEM` + `startupVisibility` 绑定到状态栏图标；绑定后从设置窗前台调用即可移除，反复移除与重新添加都可用。没有绑定（常驻 Ability 用 `windowCreateParams` 启动）时，即使设置窗在前台也返回 `1010710004`。
- `removeFromStatusBar` 的同步版本失败时只由系统写 `JsStatusbarManager: sendMessageRequest failed` 日志，调用方拿不到结果；要用回调重载（`AsyncCallback<void>`）确认成功。启动阶段没有前台窗口时移除同样返回 `1010710004`；托盘关闭的启动流程由入口 Ability 在拉起常驻 Ability 后、自身窗口仍在前台时移除临时图标。
- 状态栏 API（`addToStatusBar`、`removeFromStatusBar`、`updateStatusBarIcon`、`updateStatusBarMenu` 等）间隔小于 20ms 返回 `1010710003`。
- 用户可见的 appdata 路径与沙箱 filesDir 指向同一目录（inode 相同、设备号不同）；经该路径 `rename` 被拒，配置写回与配置目录判定要归一为沙箱路径。
- 链接 libc 时 `posix.errno(rc)` 是 libc 语义（只把 `-1` 当失败并读 errno）；原始 syscall 的返回值要配 `linux.errno(rc)`，否则失败会被当成成功。
