<div align="center">

<img src="pics/icon.png" width="96" alt="拾影 icon">

# 拾影

**sniplite 的 HarmonyOS PC（2in1）移植版**

截图、标注、贴图、长截图、录屏与取色工具。

[![HarmonyOS](https://img.shields.io/badge/HarmonyOS-PC%20%2F%202in1-1677e5?style=flat-square)](https://github.com/Zinnober02/sniplite-ohos) [![License](https://img.shields.io/badge/license-MIT-3b82f6?style=flat-square)](LICENSE)

</div>

## 项目说明

拾影是开源截图工具 [sniplite](https://github.com/MrTangLuyao/sniplite) 的 HarmonyOS PC（2in1）移植版本，面向 aarch64 设备，使用 HarmonyOS API 26.0.1。

本仓库是独立维护的移植仓库，核心逻辑来自上游 sniplite，本仓库维护 OHOS 平台层、ArkTS 外壳、构建配置、签名接入和发布配置。

上游项目：[MrTangLuyao/sniplite](https://github.com/MrTangLuyao/sniplite)

## 功能

- 全屏截图、区域截图、窗口吸附
- 标注：矩形、椭圆、箭头、画笔、马赛克、文字、序号、聚光灯、放大镜、取色
- 贴图：剪贴板图片文件、拖动、缩放、透明度、置顶、旋转与翻转、识别文字
- 二维码识别：普通截图工具栏识别选区二维码，贴图右键菜单识别贴图二维码，结果复制到剪贴板
- 长截图：自动滚动、预览、Ctrl+S 保存
- 录屏与 GIF：区域选择、开始、暂停、继续、停止，结束直接保存到设置目录
- 设置页、全局快捷键、状态栏托盘与托盘录制菜单
- 文字识别通过系统 Core Vision Kit 提供

## 已知差异

与上游 Windows、macOS 实现的差异记录在 [docs/ohos-upstream-gaps.md](docs/ohos-upstream-gaps.md)。当前主要包括：

- HDR 输出、录屏音频、鼠标指针与点击高亮尚未接入
- 窗口识别只提供整窗矩形
- 贴图编辑内拖动暂未启用
- 开机启动、屏蔽应用、全屏时让出快捷键、应用内更新未接入
- OCR 使用系统能力，不提供安装与卸载

## 目录结构

- `src/`：Zig 核心与 `src/platform/ohos/` 平台实现
- `ohos/`：HarmonyOS HAP 工程与 ArkTS 外壳
- `include/`、`scripts/`：核心头文件与构建辅助
- `docs/ohos-port-plan.md`：移植方案、窗口策略与构建说明
- `docs/ohos-napi-contract.md`：native 与 ArkTS 的 NAPI 和 host op 约定
- `docs/ohos-upstream-gaps.md`：与上游的行为差异

## 构建

需要：

- HarmonyOS SDK 26.0.1 与 DevEco/hvigor 构建环境
- Zig 0.17.1
- 同级仓库 `../arkui-native-menu`（`build.zig.zon` 的原生菜单依赖）

构建 native 库：

```sh
zig build ohos
```

签名配置放在 `ohos/.secrets/sign-config.json5`。仓库不包含签名证书、keystore、密码。

鸿蒙电脑版 hvigor 7.26.18 不读取 `sign-config.json5`；本机签名依赖 `.local/hmos-clt/hvigor` 的 hvigor 副本，副本的 `sign-config-loader.js` 把 `ohos/.secrets/sign-config.json5` 的方案并入 `build-profile.json5`。在当前机器上用脚本构建：

```sh
bash .local/workflows/build-hap.sh   # 调试 HAP
bash .local/workflows/build-app.sh   # 发布 .app
```

也可以直接调用 hvigor 副本构建调试 HAP：

```sh
cd ohos
export PATH=/data/service/hnp/hmos-clt.org/hmos-clt_1.0.0/node/bin:$PATH
DEVECO_SDK_HOME=/data/service/hnp/hmos-clt.org/hmos-clt_1.0.0/sdk \
  /data/service/hnp/hmos-clt.org/hmos-clt_1.0.0/node/bin/node \
  ../.local/hmos-clt/hvigor/bin/hvigorw.js assembleHap --mode module -p product=default -p buildMode=debug
```

发布 `.app` 用同一个副本执行 `assembleApp --mode project -p product=release -p buildMode=release`。完整的构建环境、签名说明与验收流程见 [docs/ohos-port-plan.md](docs/ohos-port-plan.md) 第 5、8 节。

安装与启动：

```sh
hdc install -r ohos/entry/build/default/outputs/default/entry-default-signed.hap
hdc shell aa start -a EntryAbility -b com.zinnober.shiying
```

## 文档

- [移植方案与构建说明](docs/ohos-port-plan.md)
- [NAPI 与 host op 约定](docs/ohos-napi-contract.md)
- [与上游的行为差异](docs/ohos-upstream-gaps.md)
- 上游 Windows、macOS 说明保留在 [docs/README.zh-CN.md](docs/README.zh-CN.md) 等文件

## 许可证

MIT，见 [LICENSE](LICENSE)。本项目基于 sniplite，保留上游版权与许可证说明。
