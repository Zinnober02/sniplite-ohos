// 状态栏托盘：DeskTopExtensionKit 的 statusBarManager 接入图标、右键菜单与 hover 提示。
// statusBar op 是通知类 op：native 要显示或隐藏图标、换 hover 提示时调用它。

import { common } from '@kit.AbilityKit';
import { statusBarManager } from '@kit.DeskTopExtensionKit';
import { image } from '@kit.ImageKit';
import { emitter } from '@kit.BasicServicesKit';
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
  { code: 'quit', titleKeys: ['Quit'], command: 9 },
];

// 菜单标题：按核心当前语言（sniplite.ini 的设置）；开关项按当前状态取一项。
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

// 从托盘菜单触发的抓屏类动作等菜单收起再派发：菜单是系统窗口，立刻抓屏会把菜单冻进画面。
const TRAY_MENU_SETTLE_MS: number = 200;

function waitsForMenuClose(command: number): boolean {
  return command === 0 || command === 4 || command === 5 || command === 11 || command === 12;
}

const TRAY_TITLE: string = '拾影';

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
  if (waitsForMenuClose(action.command)) {
    hilog.info(LOG_DOMAIN, LOG_TAG, '状态栏菜单 %{public}s 延迟 %{public}dms 派发动作 %{public}d（等菜单收起）',
      code, TRAY_MENU_SETTLE_MS, action.command);
    setTimeout((): void => {
      requestAction(action.command);
    }, TRAY_MENU_SETTLE_MS);
    return;
  }
  hilog.info(LOG_DOMAIN, LOG_TAG, '状态栏菜单 %{public}s 触发动作 %{public}d', code, action.command);
  requestAction(action.command);
  if (action.togglePins === true) {
    refreshTrayMenu();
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
    // 只收 rightMenuClick 事件，不拉起任何 Ability：传空串时系统不会启动应用入口，
    // 否则点「退出」后系统会把 EntryAbility 拉起，常驻 Ability 又被重新启动。
    const menuAction: statusBarManager.StatusBarMenuAction = {
      abilityName: '',
      notifyOnly: true,
    };
    const item: statusBarManager.StatusBarMenuItem = {
      title: trayActionTitle(action),
      menuCode: action.code,
      menuAction: menuAction,
    };
    items.push(item);
  }
  const groups: statusBarManager.StatusBarGroupMenu[] = [items];
  return groups;
}

// 托盘图标由入口 Ability 添加（要在常驻窗口创建之前绑定好），因此常驻 Ability 的页面里
// trayAdded 是各自模块的状态：这里由页面告诉本模块图标已经在。
export function noteTrayPresent(): void {
  trayAdded = true;
}

// 常驻 Ability 的页面挂上托盘事件监听（点击与右键菜单），并刷新一次菜单文字。
export function wireTrayListeners(): void {
  ensureMenuListener();
  ensureIconClickListener();
}

// 核心启动、语言确定之后刷新一次右键菜单：菜单文字在 addToStatusBar 时就写进去了，
// 那时核心还没启动，标签是按系统语言取的，可能与 sniplite.ini 里的语言设置不同。
export function refreshTrayMenu(): void {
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

// 添加或移除状态栏图标；已经添加过时只更新提示。设备不支持状态栏接入时写日志并跳过。
// context 可以由入口 Ability 传入：托盘图标要在常驻窗口创建之前绑定，那时宿主上下文还没就绪。
export async function applyStatusBar(visible: boolean, tooltip: string, contextOverride?: common.UIAbilityContext): Promise<void> {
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
  // 左键不开自定义弹窗：abilityName 传空串，系统只发 statusBarIconClick 事件，由主进程打开主窗口。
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
}