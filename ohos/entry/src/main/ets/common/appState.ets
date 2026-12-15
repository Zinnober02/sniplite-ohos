// 进程内唯一的宿主状态：UIAbility 上下文、窗口阶段、主窗口与页面 UI 上下文。
// EntryAbility 在生命周期回调里写入，页面与 host op 处理器只读。

import { common } from '@kit.AbilityKit';
import { window, UIContext } from '@kit.ArkUI';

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
