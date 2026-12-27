/**
 * ArkTS 侧的 libsniplite.so 声明。签名与 docs/ohos-napi-contract.md 定稿一致，
 * 也与 src/platform/ohos/module.zig 的导出表一致；两边不同就是编译或运行失败。
 */

import { NodeContent, UIContext } from '@kit.ArkUI';

/**
 * 交给 native 的宿主对象。
 *
 * `filesDir` 是应用沙箱的 files 目录绝对路径，核心的 拾影.ini 放在它下面。
 * `host(op, json, id)` 是 native 调用 ArkTS 的入口：id 为 0 是通知类 op，
 * 大于 0 是异步 op，ArkTS 完成后必须调 hostResult(id, ok, json) 回复。
 */
export interface Host {
  filesDir: string;
  host: (op: string, json: string, id: number) => void;
}

/** 启动核心；已经启动或核心初始化失败时返回 false 并写 hilog。 */
export const start: (host: Host) => boolean;

/** 关闭核心；未启动时是空操作。 */
export const stop: () => boolean;

/**
 * 页面交出一个 surfaceId 与所属窗口；surfaceId 由 ArkTS 起（同一窗口内唯一，形如 w<windowId>），
 * kind 为 main / overlay / pin / settings / record / long / guide / confirm / color（与 createWindow 的 role 相同）。
 * surface 本身由 native 建的节点经 SurfaceHolder 拿到，这里只登记元数据。
 */
export const attachSurface: (surfaceId: string, windowId: number, displayId: number, kind: string) => boolean;

/**
 * 把页面里的节点槽位交给 native：native 往这个 NodeContent 里挂自己建的 XComponent 节点并接收输入事件。
 * 必须在同一个 surfaceId 的 attachSurface 之后调用；成功返回 true。
 */
export const setNode: (surfaceId: string, nodeContent: NodeContent) => boolean;

/**
 * 覆盖窗页面把 UIContext 交给 native：文字标注的原生输入法客户端用它绑定到本窗口页面。
 */
export const setImeContext: (windowId: number, uiContext: UIContext) => boolean;

/** 页面销毁时释放 surface 与节点。 */
export const detachSurface: (surfaceId: string) => boolean;

/** 页面交出 surface 与节点之后、显示窗口之前调用：native 以它作为可呈现的判据。 */
export const windowReady: (windowId: number) => boolean;

/** 全局快捷键按下；slot 取 0..10，含义见 core/action.zig 的 HotkeySlot。 */
export const hotkey: (slot: number) => boolean;

/** 触发核心动作；command 取 0..15，含义见 core/action.zig 的 Action。 */
export const action: (command: number) => boolean;

/** 输入法文本；composing 为真表示预编辑（未提交）文本。 */
export const textInput: (text: string, composing: boolean) => boolean;

/**
 * 标签翻译：传入核心 i18n 原生标签表里的英文原文，返回译文（不返回 boolean）。
 * language 省略或为 0 时用核心当前语言（拾影.ini 的设置）；否则是 core/config.zig 的
 * Language 编号（1 英文、2 简中、3 繁中、4 日文、5 韩文、6 法文、7 德文、8 西班牙文）。
 * 表里没有这条英文、或者扩展进程里核心没有启动时返回英文原文。
 */
export const translate: (text: string, language?: number) => string;

/**
 * 系统语言（core/config.zig 的 Language 编号）与系统深色。
 * 核心在 language=system / theme=auto 时按这两个值解析；必须在 start 之后调用。
 */
export const setSystem: (language: number, dark: boolean) => boolean;

/**
 * 设置页「启动后立刻截图」开着时派发抓图动作并返回 true；未启动或该开关关闭返回 false。
 * 在截屏权限确认之后调用。
 */
export const startupCapture: () => boolean;

/** 打开设置窗并跳到指定页签（托盘「快捷键」用）；未启动返回 false。 */
export const openSettingsPage: (page: number) => boolean;

/** 贴图是否全部收起（托盘「显示/隐藏所有贴图」标题用）。 */
export const pinsHidden: () => boolean;

/**
 * 录制状态：0 无会话，-1 忙（含保存对话框），1 可暂停，2 可继续，3 仅可停止。
 * 托盘菜单按它在录制中追加暂停/继续与停止项。
 */
export const recordState: () => number;

/**
 * 托盘菜单的录制入口：stop 为真结束录制，否则按当前状态暂停或继续。
 * 没有进行中的录制会话或当前状态不接受该操作时返回 false 并写 hilog。
 */
export const recordCommand: (stop: boolean) => boolean;

/**
 * 取出一次 OCR 请求的图像（RGBA_8888，行距等于宽度），返回 ArrayBuffer。
 * token 来自 native 发出的 ocr op 的 json；没有等待中的图像时抛异常。
 */
export const ocrPixels: (token: number) => ArrayBuffer;

/** 回复一个异步 op；id 未知或为 0 时返回 false。 */
export const hostResult: (id: number, ok: boolean, json: string) => boolean;

/**
 * 设备验证入口：采集 displayId 上 [left, top, right, bottom) 矩形，录制固定 5 秒后
 * 保存到沙箱输出目录。gif 为真走 GIF 编码，否则走 MP4（H.264 + 封装器）。
 */
export const recordProbe: (displayId: number, left: number, top: number, right: number, bottom: number, gif: boolean) => boolean;

/**
 * 设备验证入口：采集 displayId 上 [left, top, right, bottom) 矩形，抓帧送核心拼接并
 * 按权限状态注入滚轮，8 秒后自动收尾。不显示窗口。
 */
export const longProbe: (displayId: number, left: number, top: number, right: number, bottom: number) => boolean;
