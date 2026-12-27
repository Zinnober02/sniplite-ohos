// 进程内唯一的宿主状态：UIAbility 上下文、窗口阶段、主窗口与页面 UI 上下文。
// TrayAbility 与 Index 在宿主就绪时写入，页面与 host op 处理器只读。

import { common } from '@kit.AbilityKit';
import { window, UIContext } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LOG_DOMAIN, LOG_TAG } from './log';

let context: common.UIAbilityContext | null = null;
let main: window.Window | null = null;
let ui: UIContext | null = null;

export function setAbilityContext(value: common.UIAbilityContext): void {
  context = value;
}

export function hasAbilityContext(): boolean {
  return context !== null;
}

// 没有上下文是调用顺序问题，不是可恢复状态：直接抛出，调用方带原因写 hilog。
export function abilityContext(): common.UIAbilityContext {
  if (context === null) {
    throw new Error('UIAbilityContext 还没有就绪');
  }
  return context;
}

export function setMainWindow(value: window.Window): void {
  main = value;
}

export function mainWindowOrNull(): window.Window | null {
  return main;
}

export function forgetMainWindow(): void {
  main = null;
}

export function setUiContext(value: UIContext): void {
  ui = value;
}

export function hasUiContext(): boolean {
  return ui !== null;
}

export function uiContext(): UIContext {
  if (ui === null) {
    throw new Error('UIContext 还没有就绪');
  }
  return ui;
}

// 设置窗有独立的 UIContext，光标样式优先设在设置窗上。
let settingsUi: UIContext | null = null;

export function setSettingsUiContext(value: UIContext | null): void {
  settingsUi = value;
}

export function cursorUiContext(): UIContext | null {
  return settingsUi !== null ? settingsUi : ui;
}

// 每个窗口页面的 UIContext：光标样式必须设在指针所在窗口的页面上。
const windowUi: Map<number, UIContext> = new Map<number, UIContext>();

export function setWindowUiContext(windowId: number, value: UIContext): void {
  windowUi.set(windowId, value);
}

export function clearWindowUiContext(windowId: number): void {
  windowUi.delete(windowId);
}

export function cursorUiContextFor(windowId: number): UIContext | null {
  const found: UIContext | undefined = windowUi.get(windowId);
  return found === undefined ? null : found;
}

// 托盘菜单与主进程同一个 UI 线程：动作经主页面装的 sink 派发给核心，
// 核心还没启动时先记下最后一个动作，等核心启动后再派发。
export type ActionSink = (command: number) => void;

let actionSink: ActionSink | null = null;
let pendingAction: number | null = null;

export function setActionSink(sink: ActionSink): void {
  actionSink = sink;
  if (pendingAction !== null) {
    const pending: number = pendingAction;
    pendingAction = null;
    hilog.info(LOG_DOMAIN, LOG_TAG, '派发延后的托盘动作 %{public}d', pending);
    sink(pending);
  }
}

export function clearActionSink(): void {
  actionSink = null;
}

export function requestAction(command: number): void {
  if (actionSink !== null) {
    actionSink(command);
    return;
  }
  pendingAction = command;
  hilog.info(LOG_DOMAIN, LOG_TAG, '托盘动作 %{public}d 等到核心启动后派发', command);
}
