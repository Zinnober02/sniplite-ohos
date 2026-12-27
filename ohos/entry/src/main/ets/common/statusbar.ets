// 状态栏托盘：DeskTopExtensionKit 的 statusBarManager 接入图标、右键菜单与 hover 提示。
// statusBar op 是通知类 op：native 要显示或隐藏图标、换 hover 提示时调用它。

import { common } from '@kit.AbilityKit';
import { statusBarManager } from '@kit.DeskTopExtensionKit';
import { image } from '@kit.ImageKit';
import { BusinessError, emitter } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import sniplite from 'libsniplite.so';
import { LOG_DOMAIN, LOG_TAG, describeError } from './log';
import { abilityContext, hasAbilityContext, requestAction } from './appState';
import { label } from './i18n';
import { hotkeysDisabled, setHotkeysDisabled } from './hotkeys';

// 左键弹窗与右键菜单共用的一组动作；command 与 core/action.zig 的 Action 编号一致。
// 标题走核心 i18n 的原生标签表：titleKeys 是表里的英文原文，两个键表示二选一的动作（显示/隐藏）。
export interface TrayAction {
  code: string;
  titleKeys: string[];
  command: number;
  // 有的条目要直接打开设置的指定页签（「快捷键」），不走核心动作派发。
  page?: number;
  // 禁用/恢复全局快捷键的开关，标题随当前状态在 titleKeys 两项之间切换。
  toggleHotkeys?: boolean;
  // 显示/隐藏全部贴图的开关，标题按贴图当前是否收起取一项。
  togglePins?: boolean;
}

export const TRAY_ACTIONS: TrayAction[] = [
  { code: 'capture', titleKeys: ['Capture'], command: 0 },
  { code: 'pin_clipboard', titleKeys: ['Pin Clipboard'], command: 2 },
  { code: 'long_capture', titleKeys: ['Scrolling capture'], command: 5 },
  { code: 'record_gif', titleKeys: ['Record GIF'], command: 12 },
  { code: 'record_screen', titleKeys: ['Record Screen'], command: 11 },
  { code: 'color_pick', titleKeys: ['Color Picker'], command: 4 },
  { code: 'toggle_pins', titleKeys: ['Show All Pins', 'Hide All Pins'], command: 3, togglePins: true },
  { code: 'close_pins', titleKeys: ['Close All Pins'], command: 15 },
  { code: 'open_settings', titleKeys: ['Preferences'], command: 8 },
  { code: 'shortcuts', titleKeys: ['Keyboard Shortcuts'], command: 8, page: 6 },
  { code: 'toggle_hotkeys', titleKeys: ['Disable Hotkeys', 'Enable Hotkeys'], command: -1, toggleHotkeys: true },
];

// 菜单标题：按核心当前语言（拾影.ini 的设置）；开关项按当前状态取一项。
export function trayActionTitle(action: TrayAction): string {
  if (action.toggleHotkeys === true) {
    return label(hotkeysDisabled() ? action.titleKeys[1] : action.titleKeys[0]);
  }
  if (action.togglePins === true) {
    return label(sniplite.pinsHidden() ? action.titleKeys[0] : action.titleKeys[1]);
  }
  const parts: string[] = [];
  for (let index = 0; index < action.titleKeys.length; index++) {
    parts.push(label(action.titleKeys[index]));
  }
  return parts.join(' / ');
}

// 托盘菜单动作等系统菜单收起再处理：菜单是独立系统窗口，立刻抓屏会把菜单冻进画面。
const TRAY_MENU_SETTLE_MS: number = 100;

const TRAY_TITLE: string = '拾影';

// 录制中追加到托盘菜单的项：menuCode 由 rightMenuClick 交回，不走 TRAY_ACTIONS。
const RECORD_PAUSE_CODE: string = 'record_pause';
const RECORD_STOP_CODE: string = 'record_stop';
// 与核心的 snip_core_record_status 取值一致：2 可继续，3 仅可停止。
const RECORD_CAN_RESUME: number = 2;
const RECORD_STOP_ONLY: number = 3;

let trayAdded: boolean = false;
let lastTooltip: string = '';

// 托盘图标当前是否真的注册在状态栏上；贴图的隐藏启动绑定状态栏图标，注册前不能用。
export function trayRegistered(): boolean {
  return trayAdded;
}
let menuListener: ((eventData: emitter.EventData) => void) | null = null;

function actionOfMenuCode(code: string): TrayAction | null {
  for (let index = 0; index < TRAY_ACTIONS.length; index++) {
    if (TRAY_ACTIONS[index].code === code) {
      return TRAY_ACTIONS[index];
    }
  }
  return null;
}

function performTrayAction(action: TrayAction, code: string): void {
  if (action.toggleHotkeys === true) {
    const next: boolean = !hotkeysDisabled();
    setHotkeysDisabled(next).then(() => {
      refreshTrayMenu();
    }).catch((error: Object) => {
      hilog.error(LOG_DOMAIN, LOG_TAG, '状态栏菜单切换全局快捷键失败：%{public}s', describeError(error));
    });
    return;
  }
  if (action.page !== undefined) {
    if (sniplite.openSettingsPage(action.page)) {
      hilog.info(LOG_DOMAIN, LOG_TAG, '状态栏菜单 %{public}s 打开设置页签 %{public}d', code, action.page);
    } else {
      hilog.warn(LOG_DOMAIN, LOG_TAG, '状态栏菜单 %{public}s：核心未启动，无法打开设置页签 %{public}d', code, action.page);
    }
    return;
  }
  hilog.info(LOG_DOMAIN, LOG_TAG, '状态栏菜单 %{public}s 触发动作 %{public}d', code, action.command);
  requestAction(action.command);
  if (action.togglePins === true) {
    refreshTrayMenu();
  }
}

// 右键菜单点了某一项：menuCode 对回动作编号，等菜单收起后派发给核心。
function onRightMenuClick(eventData: emitter.EventData): void {
  const data: Record<string, Object> | undefined = eventData.data as Record<string, Object> | undefined;
  if (data === undefined) {
    hilog.error(LOG_DOMAIN, LOG_TAG, '状态栏右键菜单事件没有 data');
    return;
  }
  const raw: Object | undefined = data['menuCode'];
  if (typeof raw !== 'string') {
    hilog.error(LOG_DOMAIN, LOG_TAG, '状态栏右键菜单事件没有 menuCode');
    return;
  }
  const code: string = raw as string;
  if (code === RECORD_PAUSE_CODE || code === RECORD_STOP_CODE) {
    const stop: boolean = code === RECORD_STOP_CODE;
    hilog.info(LOG_DOMAIN, LOG_TAG, '状态栏菜单 %{public}s 延迟 %{public}dms 处理（等菜单收起）', code, TRAY_MENU_SETTLE_MS);
    setTimeout((): void => {
      performRecordCommand(stop);
    }, TRAY_MENU_SETTLE_MS);
    return;
  }
  const action: TrayAction | null = actionOfMenuCode(code);
  if (action === null) {
    hilog.error(LOG_DOMAIN, LOG_TAG, '状态栏右键菜单出现不认识的项：%{public}s', code);
    return;
  }
  hilog.info(LOG_DOMAIN, LOG_TAG, '状态栏菜单 %{public}s 延迟 %{public}dms 处理（等菜单收起）', code, TRAY_MENU_SETTLE_MS);
  setTimeout((): void => {
    performTrayAction(action, code);
  }, TRAY_MENU_SETTLE_MS);
}

// 两张 24vp 图标：深色壁纸用白图标、浅色壁纸用黑图标。
async function loadIcons(context: common.UIAbilityContext): Promise<statusBarManager.StatusBarIcon> {
  const whiteData: Uint8Array = context.resourceManager.getRawFileContentSync('sniplite_statusbar_white.svg');
  const blackData: Uint8Array = context.resourceManager.getRawFileContentSync('sniplite_statusbar_black.svg');
  const whiteSource: image.ImageSource = image.createImageSource(whiteData.buffer);
  const blackSource: image.ImageSource = image.createImageSource(blackData.buffer);
  try {
    const white: image.PixelMap = await whiteSource.createPixelMap();
    const black: image.PixelMap = await blackSource.createPixelMap();
    return { white: white, black: black };
  } finally {
    await whiteSource.release();
    await blackSource.release();
  }
}

// 菜单项：只在应用内触发事件（notifyOnly）；系统仍会启动这个 Ability，入口指向立即退出的 TrayMenuAbility。
function trayMenuItem(code: string, title: string): statusBarManager.StatusBarMenuItem {
  const menuAction: statusBarManager.StatusBarMenuAction = {
    abilityName: 'TrayMenuAbility',
    moduleName: 'entry',
    notifyOnly: true,
  };
  const item: statusBarManager.StatusBarMenuItem = {
    title: title,
    menuCode: code,
    menuAction: menuAction,
  };
  return item;
}

// 托盘录制命令：暂停/继续按当前状态走，停止结束录制；失败时按当前状态重建菜单。
function performRecordCommand(stop: boolean): void {
  const sent: boolean = sniplite.recordCommand(stop);
  if (!sent) {
    hilog.warn(LOG_DOMAIN, LOG_TAG, '状态栏菜单录制命令（stop=%{public}s）没有执行', stop ? 'true' : 'false');
    refreshTrayMenu();
    return;
  }
  hilog.info(LOG_DOMAIN, LOG_TAG, '状态栏菜单录制命令已派发（stop=%{public}s）', stop ? 'true' : 'false');
}

// 右键菜单：基础项之后，录制中追加暂停/继续与停止。
function menuGroups(): statusBarManager.StatusBarGroupMenu[] {
  const items: statusBarManager.StatusBarMenuItem[] = [];
  for (let index = 0; index < TRAY_ACTIONS.length; index++) {
    const action: TrayAction = TRAY_ACTIONS[index];
    items.push(trayMenuItem(action.code, trayActionTitle(action)));
  }
  const recordState: number = sniplite.recordState();
  if (recordState > 0) {
    if (recordState !== RECORD_STOP_ONLY) {
      const pauseKey: string = recordState === RECORD_CAN_RESUME ? 'Resume Recording' : 'Pause Recording';
      items.push(trayMenuItem(RECORD_PAUSE_CODE, label(pauseKey)));
    }
    items.push(trayMenuItem(RECORD_STOP_CODE, label('Stop Recording')));
  }
  const groups: statusBarManager.StatusBarGroupMenu[] = [items];
  return groups;
}

// 常驻 Ability 的页面挂上托盘事件监听（点击与右键菜单）。
// 托盘图标由入口 Ability 在常驻窗口创建之前添加；没有添加图标时（例如设备不支持状态栏接入）
// 不调用状态栏接口，避免启动流程被异常中断。
export function wireTrayListeners(): void {
  if (!trayAdded) {
    hilog.warn(LOG_DOMAIN, LOG_TAG, '托盘图标未添加，跳过事件监听注册');
    return;
  }
  ensureMenuListener();
  ensureIconClickListener();
}

// 核心启动、语言确定之后刷新一次右键菜单：菜单文字在 addToStatusBar 时就写进去了，
// 那时核心还没启动，标签是按系统语言取的，可能与 拾影.ini 里的语言设置不同。
export function refreshTrayMenu(): void {
  if (!trayAdded) {
    return;
  }
  const groups: statusBarManager.StatusBarGroupMenu[] = menuGroups();
  statusBarManager.updateStatusBarMenu(abilityContext(), groups);
  const titles: string[] = [];
  for (let index = 0; index < groups.length; index++) {
    for (let item = 0; item < groups[index].length; item++) {
      titles.push(groups[index][item].title);
    }
  }
  hilog.info(LOG_DOMAIN, LOG_TAG, '状态栏右键菜单已刷新：%{public}s', titles.join(' / '));
}

function ensureMenuListener(): void {
  if (menuListener !== null) {
    return;
  }
  const listener = (eventData: emitter.EventData): void => {
    onRightMenuClick(eventData);
  };
  menuListener = listener;
  statusBarManager.on('rightMenuClick', listener);
}

// 托盘图标左键：打开设置页（与 PixPin 一样，左键是设置入口）。
// 设置窗由核心的 settings_ui 自绘，动作编号取 core/action.zig 的 open_settings。
const OPEN_SETTINGS_ACTION: number = 8;

function onIconClick(): void {
  hilog.info(LOG_DOMAIN, LOG_TAG, '托盘图标左键：请求打开设置页');
  requestAction(OPEN_SETTINGS_ACTION);
}

let iconClickListener: ((eventData: emitter.EventData) => void) | null = null;

function ensureIconClickListener(): void {
  if (iconClickListener !== null) {
    return;
  }
  const listener = (eventData: emitter.EventData): void => {
    hilog.info(LOG_DOMAIN, LOG_TAG, '托盘图标左键事件：%{public}s', JSON.stringify(eventData.data));
    onIconClick();
  };
  iconClickListener = listener;
  statusBarManager.on('statusBarIconClick', listener);
}

function updateTooltip(context: common.UIAbilityContext, tooltip: string): void {
  if (tooltip.length === 0 || tooltip === lastTooltip) {
    return;
  }
  lastTooltip = tooltip;
  statusBarManager.updateStatusBarHoverTips(context, tooltip).catch((error: Object) => {
    hilog.warn(LOG_DOMAIN, LOG_TAG, '状态栏更新 hover 提示失败：%{public}s', describeError(error));
  });
}

// 添加状态栏图标、移除图标或更新 hover 提示，返回调用后图标是否注册在状态栏上。设备不支持状态栏接入时写日志并跳过。
// context 可以由入口 Ability 传入：托盘图标要在常驻窗口创建之前绑定，那时宿主上下文还没就绪。
export async function applyStatusBar(visible: boolean, tooltip: string, contextOverride?: common.UIAbilityContext): Promise<boolean> {
  let context: common.UIAbilityContext;
  if (contextOverride !== undefined) {
    context = contextOverride;
  } else if (hasAbilityContext()) {
    context = abilityContext();
  } else {
    throw new Error('状态栏：UIAbilityContext 还没有就绪');
  }
  if (!visible) {
    if (!trayAdded) {
      hilog.info(LOG_DOMAIN, LOG_TAG, '状态栏图标本来就没有添加，无需移除');
      return false;
    }
    // 同步版本在失败时只写系统日志，这里用回调版本拿到 1010710004 等失败结果。
    await new Promise<void>((resolve: () => void, reject: (reason: Error) => void): void => {
      statusBarManager.removeFromStatusBar(context, (error: BusinessError): void => {
        if (error !== undefined && error !== null) {
          reject(new Error(`removeFromStatusBar 失败：${error.code} ${error.message}`));
          return;
        }
        resolve();
      });
    });
    trayAdded = false;
    lastTooltip = '';
    hilog.info(LOG_DOMAIN, LOG_TAG, '状态栏图标已移除');
    return false;
  }
  if (trayAdded) {
    updateTooltip(context, tooltip);
    return true;
  }
  let supported: boolean = false;
  try {
    supported = await statusBarManager.isStatusBarCapabilitySupported(context);
  } catch (error) {
    throw new Error(`状态栏能力检查失败：${describeError(error)}`);
  }
  if (!supported) {
    hilog.warn(LOG_DOMAIN, LOG_TAG, '设备当前不支持状态栏图标接入，跳过托盘注册');
    return false;
  }
  const icons: statusBarManager.StatusBarIcon = await loadIcons(context);
  // 左键只发 statusBarIconClick 事件，由主进程请求打开设置页。
  const operation: statusBarManager.QuickOperation = {
    abilityName: '',
    moduleName: '',
    title: '',
    height: 1,
  };
  const item: statusBarManager.StatusBarItem = {
    icons: icons,
    quickOperation: operation,
    statusBarGroupMenu: menuGroups(),
    hoverTips: tooltip.length > 0 ? tooltip : TRAY_TITLE,
  };
  try {
    statusBarManager.addToStatusBar(context, item);
  } catch (error) {
    throw new Error(`addToStatusBar 失败：${describeError(error)}`);
  }
  ensureMenuListener();
  ensureIconClickListener();
  trayAdded = true;
  lastTooltip = tooltip;
  hilog.info(LOG_DOMAIN, LOG_TAG, '状态栏图标已添加');
  updateTooltip(context, tooltip);
  return true;
}
