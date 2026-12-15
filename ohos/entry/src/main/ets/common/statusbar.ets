// 状态栏托盘：DeskTopExtensionKit 的 statusBarManager 接入图标、右键菜单与 hover 提示。
// statusBar op 是通知类 op：native 要显示或隐藏图标、换 hover 提示时调用它。

import { common } from '@kit.AbilityKit';
import { statusBarManager } from '@kit.DeskTopExtensionKit';
import { image } from '@kit.ImageKit';
import { emitter } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import sniplite from 'libsniplite.so';
import { LOG_DOMAIN, LOG_TAG, describeError } from './log';
import { abilityContext, hasAbilityContext } from './appState';

// 左键弹窗与右键菜单共用的一组动作；command 与 core/action.zig 的 Action 编号一致。
export interface TrayAction {
  code: string;
  title: string;
  command: number;
}

export const TRAY_ACTIONS: TrayAction[] = [
  { code: 'capture', title: '截图', command: 0 },
  { code: 'pin_clipboard', title: '贴图', command: 2 },
  { code: 'long_capture', title: '长截图', command: 5 },
  { code: 'record_screen', title: '录屏', command: 11 },
  { code: 'color_pick', title: '取色', command: 4 },
  { code: 'toggle_pins', title: '隐藏/显示贴图', command: 3 },
  { code: 'close_pins', title: '关闭全部贴图', command: 15 },
  { code: 'open_settings', title: '设置', command: 8 },
];

const TRAY_TITLE: string = 'SnipLite';
const QUICK_OPERATION_HEIGHT_VP: number = 320;
const STATUS_BAR_VIEW_ABILITY: string = 'StatusBarViewAbility';
const ENTRY_ABILITY: string = 'EntryAbility';
const MODULE_NAME: string = 'entry';

let trayAdded: boolean = false;
let lastTooltip: string = '';
let menuListener: ((eventData: emitter.EventData) => void) | null = null;

function actionOfMenuCode(code: string): TrayAction | null {
  for (let index = 0; index < TRAY_ACTIONS.length; index++) {
    if (TRAY_ACTIONS[index].code === code) {
      return TRAY_ACTIONS[index];
    }
  }
  return null;
}

// 右键菜单点了某一项：menuCode 对回动作编号，派发给核心。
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
  const action: TrayAction | null = actionOfMenuCode(code);
  if (action === null) {
    hilog.error(LOG_DOMAIN, LOG_TAG, '状态栏右键菜单出现不认识的项：%{public}s', code);
    return;
  }
  const dispatched: boolean = sniplite.action(action.command);
  if (dispatched) {
    hilog.info(LOG_DOMAIN, LOG_TAG, '状态栏菜单 %{public}s 触发动作 %{public}d', code, action.command);
  } else {
    hilog.warn(LOG_DOMAIN, LOG_TAG, '状态栏菜单 %{public}s 的动作 %{public}d 没有派发（核心未启动）', code, action.command);
  }
}

// 两张 24vp 图标：深色壁纸用白图标、浅色壁纸用黑图标。
async function loadIcons(context: common.UIAbilityContext): Promise<statusBarManager.StatusBarIcon> {
  const whiteData: Uint8Array = context.resourceManager.getRawFileContentSync('sniplite_statusbar_white.svg');
  const blackData: Uint8Array = context.resourceManager.getRawFileContentSync('sniplite_statusbar_black.svg');
  const whiteSource: image.ImageSource = image.createImageSource(whiteData.buffer);
  const blackSource: image.ImageSource = image.createImageSource(blackData.buffer);
  const white: image.PixelMap = await whiteSource.createPixelMap();
  const black: image.PixelMap = await blackSource.createPixelMap();
  const icons: statusBarManager.StatusBarIcon = { white: white, black: black };
  return icons;
}

// 右键菜单：每项只在应用内触发事件（notifyOnly），由 on('rightMenuClick') 接回 sniplite.action。
function menuGroups(): statusBarManager.StatusBarGroupMenu[] {
  const items: statusBarManager.StatusBarMenuItem[] = [];
  for (let index = 0; index < TRAY_ACTIONS.length; index++) {
    const action: TrayAction = TRAY_ACTIONS[index];
    const menuAction: statusBarManager.StatusBarMenuAction = {
      abilityName: ENTRY_ABILITY,
      notifyOnly: true,
    };
    const item: statusBarManager.StatusBarMenuItem = {
      title: action.title,
      menuCode: action.code,
      menuAction: menuAction,
    };
    items.push(item);
  }
  const groups: statusBarManager.StatusBarGroupMenu[] = [items];
  return groups;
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

function updateTooltip(context: common.UIAbilityContext, tooltip: string): void {
  if (tooltip.length === 0 || tooltip === lastTooltip) {
    return;
  }
  lastTooltip = tooltip;
  statusBarManager.updateStatusBarHoverTips(context, tooltip).catch((error: Object) => {
    hilog.warn(LOG_DOMAIN, LOG_TAG, '状态栏更新 hover 提示失败：%{public}s', describeError(error));
  });
}

// 添加或移除状态栏图标；已经添加过时只更新提示。设备不支持状态栏接入时写日志并跳过。
export async function applyStatusBar(visible: boolean, tooltip: string): Promise<void> {
  if (!hasAbilityContext()) {
    throw new Error('状态栏：UIAbilityContext 还没有就绪');
  }
  const context: common.UIAbilityContext = abilityContext();
  if (!visible) {
    if (!trayAdded) {
      hilog.info(LOG_DOMAIN, LOG_TAG, '状态栏图标本来就没有添加，无需移除');
      return;
    }
    statusBarManager.removeFromStatusBar(context);
    trayAdded = false;
    lastTooltip = '';
    hilog.info(LOG_DOMAIN, LOG_TAG, '状态栏图标已移除');
    return;
  }
  if (trayAdded) {
    updateTooltip(context, tooltip);
    return;
  }
  let supported: boolean = false;
  try {
    supported = await statusBarManager.isStatusBarCapabilitySupported(context);
  } catch (error) {
    throw new Error(`状态栏能力检查失败：${describeError(error)}`);
  }
  if (!supported) {
    hilog.warn(LOG_DOMAIN, LOG_TAG, '设备当前不支持状态栏图标接入，跳过托盘注册');
    return;
  }
  const icons: statusBarManager.StatusBarIcon = await loadIcons(context);
  const operation: statusBarManager.QuickOperation = {
    abilityName: STATUS_BAR_VIEW_ABILITY,
    moduleName: MODULE_NAME,
    title: TRAY_TITLE,
    height: QUICK_OPERATION_HEIGHT_VP,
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
  trayAdded = true;
  lastTooltip = tooltip;
  hilog.info(LOG_DOMAIN, LOG_TAG, '状态栏图标已添加');
  updateTooltip(context, tooltip);
}
