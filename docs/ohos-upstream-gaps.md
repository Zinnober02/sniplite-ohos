# OHOS 与上游行为差异

对照 Windows、macOS 实现记录行为差异。权限、命名、窗口阴影、窗口边框属于平台适配，不列入本文。

## 已完成

- 多屏覆盖窗指针：使用目标显示编号和屏幕局部坐标。
- 录屏、长截图区域边框：工具条子窗，遮罩裁出外圈，透传输入。
- 长截图预览条点击穿透：设置窗口不可点击。
- 覆盖窗与贴图光标：按位置切换系统光标。
- 贴图 Ctrl/Alt+滚轮透明度、缩放/透明度/操作结果徽标。
- 长截图 Ctrl+S、录屏 Ctrl+Shift+P、长截图工具栏拖动。
- 设置页文本字段：粘贴、光标移动、选区、横向滚动。
- 另存为：PNG/JPEG 格式选择，记住上次目录。
- 剪贴板图片文件：支持 UDMF FILE_URI 图片。
- 贴图菜单：识别文字、旋转与翻转、Copy/Save 快捷键文字。
- 托盘录制菜单：暂停/继续、停止；录制状态变化时刷新。
- 长截图自动滚动使用触摸滑动注入。
- 方向键微调选区时申请输入注入授权并提示。

## 需产品决策或平台取舍

- 贴图编辑内拖动：覆盖窗为全屏模式，不能移动；当前未启用该拖动。
- 贴图窗创建后立即聚焦：上游创建即激活；OHOS 当前先不聚焦，用户点击后恢复。
- 设置页隐藏项：开机启动、HDR、录屏音频、指针、点击高亮、屏蔽应用、应用内更新等，逐项决定是否接入。

## 缺 API 或接口受限

- 不抢焦点同时接收任意键盘事件：没有公开 API；不依赖焦点的只有全局快捷键。
- 局部点击穿透：`setTouchableAreas` 仅系统应用可用，只能整窗设置 `setWindowTouchable(false)`。
- OCR 的 native 接口：Core Vision Kit 只有 ArkTS API，没有 C/NDK 接口；native 经 NAPI 调用 ArkTS。

## 超出上游

- 托盘增加长截图入口：上游托盘没有长截图项。

## API 依据

- 指针显示编号：`OH_ArkUI_UIInputEvent_GetTargetDisplayId`、`OH_ArkUI_PointerEvent_GetDisplayX/Y`
- 窗口点击穿透与焦点：`Window.setWindowTouchable`、`Window.setWindowFocusable`
- 光标：`UIContext.setCursor`
- 保存格式：`DocumentSaveOptions.fileSuffixChoices`、`DocumentViewPicker.getSelectedIndex`
- 剪贴板文件：`OH_UdmfRecord_GetFileUri`、`OH_UdsFileUri_GetFileUri`
- OCR：`@kit.CoreVisionKit` 的 `textRecognition.recognizeText`
- 全局快捷键：`inputConsumer.on('hotkeyChange')`
