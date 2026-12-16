# 项目说明

本仓库是截图工具 sniplite 的 HarmonyOS PC（2in1）移植，bundleName 为 `com.zinnober.shiying`，应用名为「拾影」。

- 核心逻辑在 `src/`（Zig：截图、贴图、长截图、录屏、设置、i18n 等跨平台代码，以及 `src/platform/ohos` 平台层）。
- 界面外壳与宿主在 `ohos/entry/src/main/ets/`（ArkTS：EntryAbility、TrayAbility、SettingsAbility、FloatAbility 与各页面），native 通过 NAPI 暴露给 ArkTS。
- 设计文档在 `docs/ohos-port-plan.md` 与 `docs/ohos-napi-contract.md`。
- 本机设备通过 hdc 连接 `127.0.0.1:36087`，构建工具 `devecocli` 与 Zig 位于 `/storage/Users/currentUser/.harmonybrew/bin`。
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
