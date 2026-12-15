// 进程内唯一的宿主状态：UIAbility 上下文、窗口阶段、主窗口与页面 UI 上下文。
// EntryAbility 在生命周期回调里写入，页面与 host op 处理器只读。

import { common } from '@kit.AbilityKit';
import { window, UIContext } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LOG_DOMAIN, LOG_TAG } from './log';

let context: common.UIAbilityContext | null = null;
let stage: window.WindowStage | null = null;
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

export function setWindowStage(value: window.WindowStage): void {
  stage = value;
}

export function windowStage(): window.WindowStage {
  if (stage === null) {
    throw new Error('WindowStage 还没有就绪');
  }
  return stage;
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

// 设置窗是独立 Ability 的窗口，有它自己的 UIContext；光标样式要设到指针所在的窗口上。
let settingsUi: UIContext | null = null;

export function setSettingsUiContext(value: UIContext | null): void {
  settingsUi = value;
}

export function cursorUiContext(): UIContext | null {
  return settingsUi !== null ? settingsUi : ui;
}

// 托盘面板跑在独立的扩展进程里，动作要回到主进程再派发给核心：主进程的页面装一个 sink，
// 还没装好就先记下这个动作，等核心启动后再派发。
export type ActionSink = (command: number) => void;

let actionSink: ActionSink | null = null;
let pendingAction: number = 0;

export function setActionSink(sink: ActionSink): void {
  actionSink = sink;
  if (pendingAction !== 0) {
    const pending: number = pendingAction;
    pendingAction = 0;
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
