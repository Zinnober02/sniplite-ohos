/**
 * ArkTS 侧的 libsniplite.so 声明。签名与 docs/ohos-napi-contract.md 定稿一致，
 * 也与 src/platform/ohos/module.zig 的导出表一致；两边不同就是编译或运行失败。
 */

/**
 * 交给 native 的宿主对象。
 *
 * `filesDir` 是应用沙箱的 files 目录绝对路径，核心的 sniplite.ini 放在它下面。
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

/** XComponent 交出 surfaceId 与所属窗口；kind 为 main / overlay / pin / settings。 */
export const attachSurface: (surfaceId: string, windowId: number, displayId: number, kind: string) => boolean;

/** XComponent 销毁时释放 surface。 */
export const detachSurface: (surfaceId: string) => boolean;

/** XComponent 尺寸变化。 */
export const surfaceResized: (surfaceId: string, width: number, height: number) => boolean;

/** 窗口已经显示，native 可以开始向它提交帧。 */
export const windowReady: (windowId: number) => boolean;

/** 全局快捷键按下；slot 取 0..10，含义见 core/action.zig 的 HotkeySlot。 */
export const hotkey: (slot: number) => boolean;

/** 触发核心动作；command 取 0..15，含义见 core/action.zig 的 Action。 */
export const action: (command: number) => boolean;

/** 输入法文本；composing 为真表示预编辑（未提交）文本。 */
export const textInput: (text: string, composing: boolean) => boolean;

/**
 * 贴图窗的命令（贴图页面里的菜单与快捷键都走它）。command 取值：1 复制、2 另存为、
 * 3 编辑、4 恢复原始尺寸、5 切换置顶、6 关闭这张贴图、7 关闭全部贴图、
 * 20..23 顺时针旋转、逆时针旋转、水平翻转、垂直翻转。
 */
export const pinCommand: (windowId: number, command: number) => boolean;

/** 临时验证入口，验证完删除。 */
export const probe: () => boolean;

/** 回复一个异步 op；id 未知或为 0 时返回 false。 */
export const hostResult: (id: number, ok: boolean, json: string) => boolean;
