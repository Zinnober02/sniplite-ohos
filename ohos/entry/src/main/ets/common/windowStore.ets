// 窗口的创建、登记与操作：常驻主窗口、设置窗（SettingsAbility 主窗口）、FloatAbility 主窗口（覆盖窗、贴图、
// 录屏条、长截图工具栏/预览条）与确认、取色对话框（覆盖窗的子窗）。
// 建窗只能在 ArkTS 侧完成；native 拿到的是页面 XComponent 交出的 surface。

import { AbilityConstant, common, contextConstant, StartOptions, Want } from '@kit.AbilityKit';
import { display, window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import sniplite from 'libsniplite.so';
import { LOG_DOMAIN, LOG_TAG, describeError } from './log';
import { abilityContext, mainWindowOrNull } from './appState';
import { label } from './i18n';
import { trayRegistered } from './statusbar';
import {
  JsonObject,
  boolField,
  intField,
  optionalIntField,
  optionalRectField,
  stringField,
} from './protocol';

// 页面交出 surface 的等待上限：窗口建好而页面迟迟不出 surface 是异常，不能让 host op 一直悬着。
const SURFACE_TIMEOUT_MS: number = 8000;
const OVERLAY_HIDE_TIMEOUT_MS: number = 3000;

export type WindowKind = 'main' | 'float' | 'sub' | 'settings';

export interface SnipWindow {
  windowId: number;
  displayId: number;
  role: string;
  kind: WindowKind;
  context: common.UIAbilityContext | null;
  win: window.Window;
  surfaceId: string;
  // 窗口在桌面上的目标矩形；隐藏贴图移到屏幕外后，显示时按它恢复。
  rect: number[];
  visible: boolean;
}

// 建好的窗口按 windowId 登记；主窗口的角色是 main。
const windows: Map<number, SnipWindow> = new Map<number, SnipWindow>();
// 等页面交出 surface 的等待，以及先到一步的 surface（页面可能在建窗方开始等之前就交了出来）。
const surfaceWaiters: Map<number, (surfaceId: string | null) => void> = new Map<number, (surfaceId: string | null) => void>();
const earlySurfaces: Map<number, string> = new Map<number, string>();
let nameSequence: number = 0;
let mainWindowId: number = 0;

// 设置窗由独立的 SettingsAbility 承载，它的主窗口打开期间出现在 Dock（任务栏）里。
interface WaitSlot<T> {
  promise: Promise<T>;
  settle: (value: T) => void;
  fail: (reason: Error) => void;
}

// 所有异步等待共用一套带超时的槽位；超时回调负责摘掉登记并回收迟到的 Ability。
function waitSlot<T>(what: string, timeoutMs: number, onTimeout: () => void): WaitSlot<T> {
  let settleFn: (value: T) => void = (): void => {};
  let failFn: (reason: Error) => void = (): void => {};
  let done: boolean = false;
  const promise: Promise<T> = new Promise<T>((resolve: (value: T) => void, reject: (reason: Error) => void): void => {
    settleFn = resolve;
    failFn = reject;
  });
  const timer: number = setTimeout((): void => {
    if (done) {
      return;
    }
    done = true;
    onTimeout();
    failFn(new Error(`${what}超时`));
  }, timeoutMs);
  return {
    promise: promise,
    settle: (value: T): void => {
      if (done) {
        return;
      }
      done = true;
      clearTimeout(timer);
      settleFn(value);
    },
    fail: (reason: Error): void => {
      if (done) {
        return;
      }
      done = true;
      clearTimeout(timer);
      failFn(reason);
    },
  };
}

interface SettingsWaiter {
  settle: (win: window.Window) => void;
  fail: (reason: Error) => void;
}
let settingsWaiter: SettingsWaiter | null = null;
let settingsAbandoned: boolean = false;
let settingsAbilityContext: common.UIAbilityContext | null = null;

// 常驻上层窗口由 multiton 的 FloatAbility 承载；每次建窗一个实例，请求编号对应一个主窗口。
interface FloatReady {
  win: window.Window;
  context: common.UIAbilityContext;
}

interface FloatWaiter {
  settle: (ready: FloatReady) => void;
  fail: (reason: Error) => void;
}
const floatWaiters: Map<number, FloatWaiter> = new Map<number, FloatWaiter>();
const abandonedFloatRequests: Set<number> = new Set<number>();
let nextFloatRequest: number = 0;

// 覆盖窗、贴图、录屏条、长截图都走 FloatAbility 主窗口：覆盖窗最大化并隐藏标题栏与 Dock，
// 配合 WINDOW_TOPMOST 盖在其他应用和任务栏上方。确认与取色对话框是覆盖窗的子窗。
function usesTopmostMainWindow(role: string): boolean {
  return role === 'overlay' || role === 'pin' || role === 'record' || role === 'long' || role === 'guide';
}

// 覆盖窗的窗口对象：确认/取色对话框挂在它下面，避免新建顶层窗口时系统挪动覆盖窗。
let overlayWindow: window.Window | null = null;
let overlayWindowId: number = 0;

// 覆盖窗正在结束的窗口编号；贴图窗等新 Ability 要等覆盖窗真正消失后再启动。
let overlayHidingId: number = 0;
let overlayHiddenWaiters: Array<() => void> = [];

function waitOverlayHidden(): Promise<void> {
  if (overlayHidingId === 0) {
    return Promise.resolve();
  }
  return new Promise<void>((resolve: () => void): void => {
    let done: boolean = false;
    const finish: () => void = (): void => {
      if (done) {
        return;
      }
      done = true;
      clearTimeout(timer);
      const index: number = overlayHiddenWaiters.indexOf(finish);
      if (index >= 0) {
        overlayHiddenWaiters.splice(index, 1);
      }
      resolve();
    };
    const timer: number = setTimeout((): void => {
      hilog.warn(LOG_DOMAIN, LOG_TAG, '等待覆盖窗隐藏超时，继续创建窗口');
      finish();
    }, OVERLAY_HIDE_TIMEOUT_MS);
    overlayHiddenWaiters.push(finish);
  });
}

function releaseOverlayWaiters(): void {
  const waiters: Array<() => void> = overlayHiddenWaiters;
  overlayHiddenWaiters = [];
  for (let index = 0; index < waiters.length; index++) {
    waiters[index]();
  }
}

export function windowOf(windowId: number): SnipWindow | null {
  const entry: SnipWindow | undefined = windows.get(windowId);
  return entry === undefined ? null : entry;
}

function requireWindow(windowId: number, what: string): SnipWindow {
  const entry: SnipWindow | null = windowOf(windowId);
  if (entry === null) {
    throw new Error(`${what}: 窗口 ${windowId} 不在本进程的窗口表里`);
  }
  return entry;
}

// 主窗口由系统建好；页面在拿到窗口属性之后把它登记进来，供 setWindowRect 等操作找到句柄。
export function registerMainWindow(win: window.Window): SnipWindow {
  const props: window.WindowProperties = win.getWindowProperties();
  const displayId: number = props.displayId === undefined ? 0 : props.displayId;
  const frame: window.Rect = props.windowRect;
  const entry: SnipWindow = {
    windowId: props.id,
    displayId: displayId,
    role: 'main',
    kind: 'main',
    context: null,
    win: win,
    surfaceId: '',
    rect: [frame.left, frame.top, frame.left + frame.width, frame.top + frame.height],
    visible: true,
  };
  windows.set(props.id, entry);
  mainWindowId = props.id;
  return entry;
}

// 设置窗打开期间刷新它的标题：核心配置写回后语言可能变了。
export async function refreshSettingsTitle(what: string): Promise<void> {
  let settings: SnipWindow | null = null;
  for (const entry of windows.values()) {
    if (entry.role === 'settings') {
      settings = entry;
    }
  }
  if (settings === null) {
    return;
  }
  await settings.win.setWindowTitle(label('拾影 Preferences'));
  hilog.info(LOG_DOMAIN, LOG_TAG, '%{public}s：设置窗 %{public}d 标题已刷新', what, settings.windowId);
}

// 文件选择器的宿主窗口：请求必须带发起窗口编号，选择器就挂在这个窗口上；
// 窗口不在表里直接报错，不做其他窗口的回退。
export function dialogHostWindow(windowId: number): window.Window {
  const entry: SnipWindow | null = windowOf(windowId);
  if (entry === null) {
    throw new Error(`选择器宿主窗口 ${windowId} 不在窗口表里`);
  }
  return entry.win;
}

// EntryAbility 的窗口阶段销毁时摘掉主窗口的登记。
export function clearMainWindow(): void {
  if (mainWindowId !== 0) {
    windows.delete(mainWindowId);
    mainWindowId = 0;
  }
}

// 窗口消失（页面销毁或窗口被系统关掉）时把登记摘掉；主窗口也一样。
export function forgetWindow(windowId: number): void {
  const entry: SnipWindow | undefined = windows.get(windowId);
  if (entry !== undefined && entry.role === 'settings') {
    settingsAbilityContext = null;
  }
  if (windows.delete(windowId)) {
    hilog.info(LOG_DOMAIN, LOG_TAG, '窗口 %{public}d 从窗口表里移除', windowId);
  }
  let overlayClosed: boolean = false;
  if (windowId === overlayWindowId) {
    overlayWindow = null;
    overlayWindowId = 0;
    overlayClosed = true;
  }
  if (windowId === overlayHidingId) {
    overlayHidingId = 0;
    releaseOverlayWaiters();
  }
  if (overlayClosed) {
    overlayHidingId = 0;
    releaseOverlayWaiters();
  }
  surfaceWaiters.delete(windowId);
  earlySurfaces.delete(windowId);
}

// 一块屏幕的物理像素边界。屏幕编号不存在时 display.getDisplayByIdSync 抛 1400003。
function displayBounds(displayId: number): number[] {
  const screen: display.Display = display.getDisplayByIdSync(displayId);
  if (screen.width <= 0 || screen.height <= 0) {
    throw new Error(`屏幕 ${displayId} 的尺寸无效：${screen.width}x${screen.height}`);
  }
  return [0, 0, screen.width, screen.height];
}

// 页面交出 surface 之后调用：接上等待中的建窗流程。
export function noteSurfaceAttached(windowId: number, surfaceId: string): void {
  const waiter: ((surfaceId: string | null) => void) | undefined = surfaceWaiters.get(windowId);
  if (waiter !== undefined) {
    surfaceWaiters.delete(windowId);
    waiter(surfaceId);
    return;
  }
  earlySurfaces.set(windowId, surfaceId);
}

// 页面没能交出 surface：让建窗方立刻失败，不必等超时。
export function noteSurfaceFailed(windowId: number, reason: string): void {
  const waiter: ((surfaceId: string | null) => void) | undefined = surfaceWaiters.get(windowId);
  if (waiter !== undefined) {
    surfaceWaiters.delete(windowId);
    waiter(null);
    return;
  }
  hilog.error(LOG_DOMAIN, LOG_TAG, '窗口 %{public}d 没有等待 surface，失败原因：%{public}s', windowId, reason);
}

function awaitPageSurface(windowId: number): Promise<string> {
  const early: string | undefined = earlySurfaces.get(windowId);
  if (early !== undefined) {
    earlySurfaces.delete(windowId);
    return Promise.resolve(early);
  }
  const slot: WaitSlot<string> = waitSlot<string>(`窗口 ${windowId} 的页面`, SURFACE_TIMEOUT_MS, (): void => {
    surfaceWaiters.delete(windowId);
  });
  surfaceWaiters.set(windowId, (surfaceId: string | null): void => {
    if (surfaceId === null) {
      slot.fail(new Error(`窗口 ${windowId} 的页面没有交出 surface`));
      return;
    }
    slot.settle(surfaceId);
  });
  return slot.promise;
}

interface OpenedWindow {
  win: window.Window;
  kind: WindowKind;
  context: common.UIAbilityContext | null;
}

// 建窗的公共流程：建出窗口、登记窗口表、摆好几何、装入页面、按角色设置外观、显示、
// 等页面交出 surface、通知 native 就绪；中途失败时把窗口、surface 等待与登记都收回。
interface WindowBuild {
  // 日志里对这类窗口的称呼，如「窗口」「设置窗」。
  kind: string;
  role: string;
  displayId: number;
  rect: number[];
  // 建出窗口本体并交出窗口类别与宿主 Ability 上下文；窗口名与窗口类型由各自的建窗接口决定。
  open: () => Promise<OpenedWindow>;
  // 显示之前的角色专属外观设置。
  decorate?: (win: window.Window, windowId: number) => Promise<void>;
  // 摆几何之前的准备（例如调小窗口最小尺寸限制）。
  prepare?: (win: window.Window) => Promise<void>;
  // 是否按 rect 摆放窗口；全屏模式启动的覆盖窗不需要 moveWindowTo 与 resize。
  placeGeometry?: boolean;
  // StartOptions 已给全几何与最小尺寸；窗口矩形不一致时再退回 prepare、moveWindowTo 与 resize。
  geometryInStartOptions?: boolean;
  // 建好后保持隐藏（隐藏贴图用），显示时由宿主 Ability 的 showAbility 拉回前台。
  keepHidden?: boolean;
  // 隐藏贴图在托盘未注册时用 minimize() 收起，等 showAbility() 显示。
  hideWithMinimize?: boolean;
  // 显示窗口的方式；FloatAbility 主窗口与子窗都用 showWindow()。
  show?: (win: window.Window) => Promise<void>;
  // 启动时隐藏的 Ability 在显示前先拉回前台。
  revealAbility?: boolean;
  // 显示之后的异步操作（例如把覆盖窗最大化到整屏）。
  afterShown?: (win: window.Window, windowId: number) => Promise<void>;
  // 显示之后的角色专属提示。
  onShown?: (windowId: number) => void;
}

async function buildWindow(build: WindowBuild): Promise<SnipWindow> {
  const kind: string = build.kind;
  const role: string = build.role;
  const displayId: number = build.displayId;
  const rect: number[] = build.rect;
  let win: window.Window | null = null;
  let context: common.UIAbilityContext | null = null;
  let windowId: number = 0;
  try {
    const opened: OpenedWindow = await build.open();
    const created: window.Window = opened.win;
    win = created;
    context = opened.context;
    const props: window.WindowProperties = created.getWindowProperties();
    windowId = props.id;
    const actualDisplay: number = props.displayId === undefined ? displayId : props.displayId;
    const keepHidden: boolean = build.keepHidden === true;
    windows.set(windowId, {
      windowId: windowId,
      displayId: actualDisplay,
      role: role,
      kind: opened.kind,
      context: opened.context,
      win: created,
      surfaceId: '',
      rect: rect,
      visible: !keepHidden,
    });
    hilog.info(LOG_DOMAIN, LOG_TAG, '%{public}s %{public}d 已创建（role=%{public}s display=%{public}d rect=[%{public}d,%{public}d,%{public}d,%{public}d]）',
      kind, windowId, role, actualDisplay, rect[0], rect[1], rect[2], rect[3]);
    const prepare: ((win: window.Window) => Promise<void>) | undefined = build.prepare;
    // 隐藏窗口放到屏幕外并取消聚焦；其余窗口优先使用 StartOptions 给出的几何，不一致时再补 IPC。
    const placeGeometry: boolean = build.placeGeometry === undefined ? true : build.placeGeometry;
    const geometryInStart: boolean = build.geometryInStartOptions === true;
    let geometryApplied: boolean = false;
    if (geometryInStart) {
      const current: window.Rect = created.getWindowProperties().windowRect;
      geometryApplied = Math.abs(current.left - rect[0]) <= 2 && Math.abs(current.top - rect[1]) <= 2 &&
        Math.abs(current.width - (rect[2] - rect[0])) <= 2 && Math.abs(current.height - (rect[3] - rect[1])) <= 2;
      if (geometryApplied) {
        hilog.info(LOG_DOMAIN, LOG_TAG, '窗口 %{public}d 使用 StartOptions 给出的几何 [%{public}d,%{public}d,%{public}d,%{public}d]',
          windowId, rect[0], rect[1], rect[2], rect[3]);
      } else {
        hilog.warn(LOG_DOMAIN, LOG_TAG, '窗口 %{public}d 的 StartOptions 几何没有生效，退回 moveWindowTo 与 resize', windowId);
      }
    }
    if (!keepHidden && placeGeometry && !geometryApplied) {
      if (prepare !== undefined) {
        await prepare(created);
      }
      await created.moveWindowTo(rect[0], rect[1]);
      await created.resize(rect[2] - rect[0], rect[3] - rect[1]);
    } else if (keepHidden && geometryInStart && !geometryApplied) {
      await created.moveWindowTo(rect[0], rect[1]);
      await created.resize(rect[2] - rect[0], rect[3] - rect[1]);
    }
    if (keepHidden && build.hideWithMinimize === true) {
      await created.minimize();
    }
    const storage: LocalStorage = new LocalStorage();
    storage.setOrCreate('snipRole', role);
    storage.setOrCreate('snipWindowId', windowId);
    storage.setOrCreate('snipDisplayId', actualDisplay);
    await created.loadContent('pages/FloatWindow', storage);
    const decorate: ((win: window.Window, windowId: number) => Promise<void>) | undefined = build.decorate;
    if (decorate !== undefined) {
      await decorate(created, windowId);
    }
    // 先让 native 收下 surface 并把首帧画好，再显示窗口：显示时第一帧已经就绪，不闪空白帧。
    const surfaceId: string = await awaitPageSurface(windowId);
    const ready: boolean = sniplite.windowReady(windowId);
    if (!keepHidden) {
      if (build.revealAbility === true && opened.context !== null) {
        await opened.context.showAbility();
        await created.setWindowFocusable(false);
        hilog.info(LOG_DOMAIN, LOG_TAG, '窗口 %{public}d 的宿主 Ability 已拉回前台', windowId);
      }
      const show: ((win: window.Window) => Promise<void>) | undefined = build.show;
      if (show !== undefined) {
        await show(created);
      } else {
        await created.showWindow();
      }
      const afterShown: ((win: window.Window, windowId: number) => Promise<void>) | undefined = build.afterShown;
      if (afterShown !== undefined) {
        await afterShown(created, windowId);
      }
      const onShown: ((windowId: number) => void) | undefined = build.onShown;
      if (onShown !== undefined) {
        onShown(windowId);
      }
    }
    const entry: SnipWindow = {
      windowId: windowId,
      displayId: actualDisplay,
      role: role,
      kind: opened.kind,
      context: opened.context,
      win: created,
      surfaceId: surfaceId,
      rect: rect,
      visible: !keepHidden,
    };
    windows.set(windowId, entry);
    if (role === 'overlay') {
      overlayWindow = created;
      overlayWindowId = windowId;
    }
    hilog.info(LOG_DOMAIN, LOG_TAG, '%{public}s %{public}d（role=%{public}s display=%{public}d）%{public}s，surface=%{public}s，windowReady=%{public}s',
      kind, windowId, role, actualDisplay, keepHidden ? '已准备（隐藏）' : '已显示', surfaceId, ready ? 'true' : 'false');
    return entry;
  } catch (error) {
    hilog.error(LOG_DOMAIN, LOG_TAG, '%{public}s创建失败（role=%{public}s display=%{public}d）：%{public}s',
      kind, role, displayId, describeError(error));
    // 建到一半的窗口收回去：不留悬挂的窗口句柄、等待与登记。
    if (windowId !== 0) {
      windows.delete(windowId);
      surfaceWaiters.delete(windowId);
      earlySurfaces.delete(windowId);
    }
    if (win !== null) {
      if (context !== null) {
        await context.terminateSelf();
      } else {
        try {
          await win.destroyWindow();
        } catch (cleanup) {
          hilog.warn(LOG_DOMAIN, LOG_TAG, '回收建到一半的%s %{public}d 失败：%{public}s', kind, windowId, describeError(cleanup));
        }
      }
    }
    throw error instanceof Error ? error as Error : new Error(describeError(error));
  }
}

// FloatAbility 的主窗口就绪时由 onWindowStageCreate 交上来。
export function floatWindowReady(requestId: number, win: window.Window, context: common.UIAbilityContext): void {
  const waiter: FloatWaiter | undefined = floatWaiters.get(requestId);
  if (waiter === undefined) {
    if (abandonedFloatRequests.delete(requestId)) {
      hilog.warn(LOG_DOMAIN, LOG_TAG, 'FloatAbility 请求 %{public}d 已超时放弃，回收迟到的主窗口', requestId);
      context.terminateSelf().catch((error: Object): void => {
        hilog.warn(LOG_DOMAIN, LOG_TAG, '回收迟到的 FloatAbility 失败：%{public}s', describeError(error));
      });
      return;
    }
    hilog.warn(LOG_DOMAIN, LOG_TAG, 'FloatAbility 请求 %{public}d 的主窗口准备好时没有等待中的建窗请求', requestId);
    return;
  }
  floatWaiters.delete(requestId);
  waiter.settle({ win: win, context: context });
}

// FloatAbility 建窗失败时让等待中的请求立刻失败。
export function floatWindowFailed(requestId: number, reason: string): void {
  hilog.error(LOG_DOMAIN, LOG_TAG, 'FloatAbility 请求 %{public}d 没有交出主窗口：%{public}s', requestId, reason);
  const waiter: FloatWaiter | undefined = floatWaiters.get(requestId);
  if (waiter === undefined) {
    abandonedFloatRequests.add(requestId);
    return;
  }
  floatWaiters.delete(requestId);
  abandonedFloatRequests.add(requestId);
  waiter.fail(new Error(`FloatAbility 请求 ${requestId} 没有交出主窗口：${reason}`));
}

function awaitFloatWindow(requestId: number, what: string): Promise<FloatReady> {
  const slot: WaitSlot<FloatReady> = waitSlot<FloatReady>(`${what}: 等待常驻上层窗口的宿主 Ability`, SURFACE_TIMEOUT_MS, (): void => {
    floatWaiters.delete(requestId);
    abandonedFloatRequests.add(requestId);
  });
  floatWaiters.set(requestId, {
    settle: (ready: FloatReady): void => slot.settle(ready),
    fail: (reason: Error): void => slot.fail(reason),
  });
  return slot.promise;
}

// 常驻上层窗口的启动参数：不占 Dock，由调用方摆好几何后再显示。
interface FloatWindowCreateParams {
  excludeFromDock: boolean;
  excludeFromRecent: boolean;
  needAnimation: boolean;
}

interface FloatStartOptions {
  displayId: number;
  withAnimation?: boolean;
  hideStartWindow?: boolean;
  windowMode?: number;
  startWindowBackgroundColor?: string;
  windowLeft?: number;
  windowTop?: number;
  windowWidth?: number;
  windowHeight?: number;
  minWindowWidth?: number;
  minWindowHeight?: number;
  processMode?: contextConstant.ProcessMode;
  startupVisibility?: contextConstant.StartupVisibility;
  windowCreateParams: FloatWindowCreateParams;
}

function floatStartOptions(displayId: number, role: string, frame: number[], startupHidden: boolean): StartOptions {
  const options: FloatStartOptions = {
    displayId: displayId,
    // 关掉 Ability 启动动画与启动窗，抓图时不再出现开屏动画。
    withAnimation: false,
    hideStartWindow: true,
    startWindowBackgroundColor: '#00000000',
    windowCreateParams: { excludeFromDock: true, excludeFromRecent: true, needAnimation: false },
  };
  if (role === 'overlay') {
    // 覆盖窗直接以全屏模式启动，第一帧就是整屏。
    options.windowMode = AbilityConstant.WindowMode.WINDOW_MODE_FULLSCREEN;
  } else {
    // 几何与最小尺寸一次交给系统，省掉建窗后的 setWindowLimits、moveWindowTo 与 resize。
    options.windowLeft = frame[0];
    options.windowTop = frame[1];
    options.windowWidth = frame[2] - frame[0];
    options.windowHeight = frame[3] - frame[1];
    options.minWindowWidth = 1;
    options.minWindowHeight = 1;
  }
  if (role === 'pin' && startupHidden) {
    options.processMode = contextConstant.ProcessMode.ATTACH_TO_STATUS_BAR_ITEM;
    options.startupVisibility = contextConstant.StartupVisibility.STARTUP_HIDE;
  }
  return options as StartOptions;
}

// 退出应用前结束所有辅助 Ability：贴图/录屏条/长截图窗口与设置窗的宿主。
export function terminateAuxiliaryAbilities(): void {
  const contexts: common.UIAbilityContext[] = [];
  for (const entry of windows.values()) {
    if ((entry.kind === 'float' || entry.kind === 'settings') && entry.context !== null) {
      contexts.push(entry.context);
    }
  }
  for (let index = 0; index < contexts.length; index++) {
    contexts[index].terminateSelf().catch((error: Object): void => {
      hilog.warn(LOG_DOMAIN, LOG_TAG, '结束常驻上层 Ability 失败：%{public}s', describeError(error));
    });
  }
  if (settingsAbilityContext !== null) {
    settingsAbilityContext = null;
  }
}

// 辅助窗口：
// - 覆盖窗、贴图窗、录屏条、长截图工具栏/预览条用 FloatAbility 主窗口（multiton）；覆盖窗显示后最大化并隐藏
//   标题栏与 Dock，其他角色可以 setWindowTopmost 保持在其他应用上方；
// - 确认与取色对话框挂在覆盖窗下面做子窗，覆盖窗不存在时挂在主窗口下面。
// overlay 铺满 displayId 的屏幕；其余角色必须给 rect。
function borderMask(width: number, height: number, thickness: number): Uint8Array {
  const mask: Uint8Array = new Uint8Array(width * height);
  const t: number = thickness > 0 ? thickness : 1;
  for (let y = 0; y < height; y++) {
    for (let x = 0; x < width; x++) {
      if (x < t || x >= width - t || y < t || y >= height - t) {
        mask[y * width + x] = 255;
      }
    }
  }
  return mask;
}

export async function setWindowMask(windowId: number, rect: number[], thickness: number): Promise<void> {
  const entry: SnipWindow | null = windowOf(windowId);
  if (entry === null) {
    throw new Error(`setWindowMask：窗口 ${windowId} 不存在`);
  }
  await setWindowRect(windowId, rect, 'setWindowMask');
  const width: number = rect[2] - rect[0];
  const height: number = rect[3] - rect[1];
  await entry.win.setWindowMaskWithAlpha(borderMask(width, height, thickness), width, height);
}

export async function createFloatWindow(role: string, displayId: number, rect: number[] | null,
  immersive: boolean, topmost: boolean, what: string, hidden: boolean = false, parentWindowId: number = 0, maskThickness: number = 0): Promise<SnipWindow> {
  if (role.length === 0 || role === 'main') {
    throw new Error(`${what}: role 无效（${role}）`);
  }
  // 贴图窗从覆盖窗里创建：等覆盖窗真正消失后再启动它的 Ability，覆盖窗先消失、贴图窗快速出现。
  if (role === 'pin') {
    await waitOverlayHidden();
  }
  if (role === 'guide') {
    const parentEntry: SnipWindow | null = windowOf(parentWindowId);
    if (parentEntry === null) {
      throw new Error(`${what}: guide 的父窗口 ${parentWindowId} 不存在`);
    }
    if (rect === null) {
      throw new Error(`${what}: role=guide 必须给出 rect`);
    }
    const frame: number[] = rect;
    const maskWidth: number = frame[2] - frame[0];
    const maskHeight: number = frame[3] - frame[1];
    const mask: Uint8Array = borderMask(maskWidth, maskHeight, maskThickness);
    const options: window.SubWindowOptions = {
      title: '',
      decorEnabled: false,
      isModal: false,
      maximizeSupported: false,
      windowRect: { left: frame[0], top: frame[1], width: frame[2] - frame[0], height: frame[3] - frame[1] },
    };
    return buildWindow({
      kind: '窗口',
      role: role,
      displayId: displayId,
      rect: frame,
      open: async (): Promise<OpenedWindow> => {
        const win: window.Window = await parentEntry.win.createSubWindowWithOptions(`sniplite-${role}-${nameSequence}`, options);
        return { win: win, kind: 'sub', context: null };
      },
      decorate: async (win: window.Window, _windowId: number): Promise<void> => {
        win.setWindowBackgroundColor('#00000000');
        await win.setWindowMaskWithAlpha(mask, maskWidth, maskHeight);
        await win.setWindowTouchable(false);
        await win.setWindowFocusable(false);
      },
      onShown: (windowId: number): void => {
        hilog.info(LOG_DOMAIN, LOG_TAG, '窗口 %{public}d（role=%{public}s）是工具条子窗', windowId, role);
      },
    });
  }
  let frame: number[];
  if (role === 'overlay') {
    frame = displayBounds(displayId);
  } else if (rect === null) {
    throw new Error(`${what}: role=${role} 的窗口必须给出 rect`);
  } else {
    frame = rect;
  }
  nameSequence += 1;
  if (usesTopmostMainWindow(role)) {
    const requestId: number = ++nextFloatRequest;
    const startupHidden: boolean = role === 'pin' && trayRegistered();
    return buildWindow({
      kind: '窗口',
      role: role,
      displayId: displayId,
      rect: frame,
      placeGeometry: role !== 'overlay',
      geometryInStartOptions: role !== 'overlay',
      revealAbility: startupHidden,
      keepHidden: hidden,
      hideWithMinimize: role === 'pin' && hidden && !startupHidden,
      open: async (): Promise<OpenedWindow> => {
        const ready: Promise<FloatReady> = awaitFloatWindow(requestId, what);
        try {
          const want: Want = {
            bundleName: 'com.zinnober.shiying',
            moduleName: 'entry',
            abilityName: 'FloatAbility',
            parameters: { 'snipliteWindowRequest': requestId },
          };
          await abilityContext().startAbility(want, floatStartOptions(displayId, role, frame, startupHidden));
        } catch (error) {
          floatWindowFailed(requestId, describeError(error));
        }
        const opened: FloatReady = await ready;
        return { win: opened.win, kind: 'float', context: opened.context };
      },
      prepare: async (win: window.Window): Promise<void> => {
        // 主窗口默认最小 320x100 vp；贴图小窗、长截图工具栏、录屏条用强制限制降到 40 vp 起。
        const limits: window.WindowLimits = { minWidth: 1, minHeight: 1 };
        await win.setWindowLimits(limits, true);
      },
      decorate: async (win: window.Window, _windowId: number): Promise<void> => {
        // 主窗口默认带标题栏与三键；贴图、录屏条、长截图工具栏自己画，全部隐藏。
        win.setWindowBackgroundColor('#00000000');
        win.setWindowDecorVisible(false);
        win.setWindowTitleButtonVisible(false, false, false);
        if (role === 'record' || role === 'long' || role === 'guide') {
          await win.setWindowShadowEnabled(false);
        }
        // 结束窗口时的转场动画设为 0，贴图等小窗关闭直接消失。
        const transition: window.TransitionAnimation = {
          config: { curve: window.WindowAnimationCurve.LINEAR, duration: 0 },
          opacity: 0,
        };
        await win.setWindowTransitionAnimation(window.WindowTransitionType.DESTROY, transition);
        if (immersive) {
          await win.setWindowLayoutFullScreen(true);
          win.setImmersiveModeEnabledState(true);
        }
        await win.setWindowTopmost(topmost);
        if (role === 'guide') {
          // 采集区域边框窗只负责画外圈：不接收点击，也不抢焦点。
          await win.setWindowTouchable(false);
          await win.setWindowFocusable(false);
        }
      },
      // 主窗口直接显示，不经过系统窗口状态切换。
      show: async (win: window.Window): Promise<void> => {
        await win.showWindow();
      },
      afterShown: async (win: window.Window, windowId: number): Promise<void> => {
        if (role === 'overlay') {
          hilog.info(LOG_DOMAIN, LOG_TAG, '覆盖窗 %{public}d 已显示（状态 %{public}d）', windowId, win.getWindowStatus());
        }
      },
      onShown: (windowId: number): void => {
        hilog.info(LOG_DOMAIN, LOG_TAG, '窗口 %{public}d（role=%{public}s）是 FloatAbility 主窗口，topmost=%{public}s',
          windowId, role, topmost ? 'true' : 'false');
      },
    });
  }
  // 确认/取色对话框挂在覆盖窗下面；覆盖窗不存在时挂在主窗口下面。
  let parent: window.Window | null;
  if ((role === 'confirm' || role === 'color') && overlayWindow !== null) {
    parent = overlayWindow;
  } else {
    parent = mainWindowOrNull();
  }
  if (parent === null) {
    throw new Error(`${what}: 主窗口还没有登记，无法创建辅助窗口`);
  }
  const host: window.Window = parent;
  const options: window.SubWindowOptions = {
    title: '',
    decorEnabled: false,
    isModal: false,
    maximizeSupported: false,
    // 建窗时就给出最终矩形，避免窗口先以默认尺寸出现再被摆放。
    windowRect: { left: frame[0], top: frame[1], width: frame[2] - frame[0], height: frame[3] - frame[1] },
  };
  return buildWindow({
    kind: '窗口',
    role: role,
    displayId: displayId,
    rect: frame,
    open: async (): Promise<OpenedWindow> => {
      const win: window.Window = await host.createSubWindowWithOptions(`sniplite-${role}-${nameSequence}`, options);
      return { win: win, kind: 'sub', context: null };
    },
    decorate: async (win: window.Window, _windowId: number): Promise<void> => {
      if (immersive) {
        await win.setWindowLayoutFullScreen(true);
        win.setImmersiveModeEnabledState(true);
      }
    },
    onShown: (windowId: number): void => {
      hilog.info(LOG_DOMAIN, LOG_TAG, '窗口 %{public}d（role=%{public}s）是子窗', windowId, role);
    },
  });
}

// SettingsAbility 在 onCreate 里登记自己的上下文：收起或关闭设置窗时用它的 terminateSelf 销毁主窗口。
export function registerSettingsAbility(context: common.UIAbilityContext): void {
  settingsAbilityContext = context;
}

// SettingsAbility 的主窗口就绪时由 onWindowStageCreate 交上来。
export function currentSettingsAbilityContext(): common.UIAbilityContext | null {
  return settingsAbilityContext;
}

export function settingsWindowReady(win: window.Window): void {
  const waiter: SettingsWaiter | null = settingsWaiter;
  if (waiter === null) {
    if (settingsAbandoned) {
      settingsAbandoned = false;
      const context: common.UIAbilityContext | null = settingsAbilityContext;
      settingsAbilityContext = null;
      hilog.warn(LOG_DOMAIN, LOG_TAG, '设置窗的宿主 Ability 已超时放弃，回收迟到的主窗口');
      if (context !== null) {
        context.terminateSelf().catch((error: Object): void => {
          hilog.warn(LOG_DOMAIN, LOG_TAG, '回收迟到的设置窗失败：%{public}s', describeError(error));
        });
      }
      return;
    }
    hilog.warn(LOG_DOMAIN, LOG_TAG, '设置窗的主窗口准备好时没有等待中的建窗请求');
    return;
  }
  settingsWaiter = null;
  settingsAbandoned = false;
  waiter.settle(win);
}

// SettingsAbility 建窗失败时让等待中的建窗请求立刻失败。
export function settingsWindowFailed(reason: string): void {
  hilog.error(LOG_DOMAIN, LOG_TAG, '设置窗的宿主 Ability 没有交出主窗口：%{public}s', reason);
  const waiter: SettingsWaiter | null = settingsWaiter;
  if (waiter === null) {
    return;
  }
  settingsWaiter = null;
  settingsAbandoned = true;
  waiter.fail(new Error(`设置窗的宿主 Ability 没有交出主窗口：${reason}`));
}

function awaitSettingsWindow(what: string): Promise<window.Window> {
  settingsAbandoned = false;
  const slot: WaitSlot<window.Window> = waitSlot<window.Window>(`${what}: 等待设置窗的宿主 Ability`, SURFACE_TIMEOUT_MS, (): void => {
    settingsWaiter = null;
    settingsAbandoned = true;
  });
  settingsWaiter = {
    settle: (win: window.Window): void => slot.settle(win),
    fail: (reason: Error): void => slot.fail(reason),
  };
  return slot.promise;
}

// 设置窗是独立 Ability 的主窗口：带系统标题栏与关闭按钮，不需要 SYSTEM_FLOAT_WINDOW。
async function createSettingsWindow(displayId: number, rect: number[], what: string): Promise<SnipWindow> {
  return buildWindow({
    kind: '设置窗',
    role: 'settings',
    displayId: displayId,
    rect: rect,
    open: async (): Promise<OpenedWindow> => {
      const ready: Promise<window.Window> = awaitSettingsWindow(what);
      try {
        const want: Want = { bundleName: 'com.zinnober.shiying', abilityName: 'SettingsAbility' };
        // 关掉设置窗的启动动画与启动窗，打开时不出现开屏。
        const options: StartOptions = {
          withAnimation: false,
          hideStartWindow: true,
          startWindowBackgroundColor: '#00000000',
        };
        await abilityContext().startAbility(want, options);
      } catch (error) {
        settingsWindowFailed(describeError(error));
      }
      const win: window.Window = await ready;
      return { win: win, kind: 'settings', context: settingsAbilityContext };
    },
    // 标题跟着核心当前语言走；与 Windows、macOS 的设置窗一样只留关闭按钮。
    decorate: async (win: window.Window, _windowId: number): Promise<void> => {
      await win.setWindowTitle(label('拾影 Preferences'));
      win.setWindowTitleButtonVisible(false, false, true);
    },
  });
}

// createWindow op 的入口：role 任意字符串，overlay 铺满屏幕，其余角色必须带 rect。
export async function createWindowFromRequest(request: JsonObject, what: string): Promise<SnipWindow> {
  const role: string = stringField(request, 'role', what);
  const displayId: number = intField(request, 'displayId', what);
  if (displayId < 0) {
    throw new Error(`${what}.displayId: 必须是非负整数`);
  }
  const rect: number[] | undefined = optionalRectField(request, 'rect', what);
  const immersive: boolean = boolField(request, 'immersive', what);
  const topmost: boolean = boolField(request, 'topmost', what);
  const visible: boolean = boolField(request, 'visible', what);
  const parentWindowId: number | undefined = optionalIntField(request, 'parentWindowId', what);
  const maskThickness: number | undefined = optionalIntField(request, 'maskThickness', what);
  if (role === 'settings') {
    if (rect === undefined) {
      throw new Error(`${what}: role=settings 必须给出 rect`);
    }
    return createSettingsWindow(displayId, rect, what);
  }
  return createFloatWindow(role, displayId, rect === undefined ? null : rect, immersive, topmost, what, !visible, parentWindowId === undefined ? 0 : parentWindowId, maskThickness === undefined ? 0 : maskThickness);
}

export async function destroyWindow(windowId: number, what: string): Promise<void> {
  const entry: SnipWindow | null = windowOf(windowId);
  if (entry === null) {
    hilog.info(LOG_DOMAIN, LOG_TAG, '%{public}s：窗口 %{public}d 不存在，按已完成处理', what, windowId);
    return;
  }
  if (entry.role === 'main') {
    throw new Error(`${what}: 窗口 ${windowId} 是主窗口，不能经 destroyWindow 销毁`);
  }
  if (entry.role === 'overlay') {
    overlayHidingId = windowId;
  }
  windows.delete(windowId);
  earlySurfaces.delete(windowId);
  if (entry.context !== null) {
    await entry.context.terminateSelf();
    hilog.info(LOG_DOMAIN, LOG_TAG, '窗口 %{public}d（role=%{public}s）所在的 Ability 已结束', windowId, entry.role);
    return;
  }
  await entry.win.destroyWindow();
  hilog.info(LOG_DOMAIN, LOG_TAG, '窗口 %{public}d（role=%{public}s）已销毁', windowId, entry.role);
}

export async function setWindowRect(windowId: number, rect: number[], what: string): Promise<void> {
  const entry: SnipWindow = requireWindow(windowId, what);
  entry.rect = rect;
  if (!entry.visible) {
    hilog.info(LOG_DOMAIN, LOG_TAG, '%{public}s：隐藏窗口 %{public}d 只记下矩形 [%{public}d,%{public}d,%{public}d,%{public}d]',
      what, windowId, rect[0], rect[1], rect[2], rect[3]);
    return;
  }
  const width: number = rect[2] - rect[0];
  const height: number = rect[3] - rect[1];
  const current: window.Rect = entry.win.getWindowProperties().windowRect;
  // 只移动时不再重复 resize，避免贴图拖动时每帧都走尺寸变更。
  if (current.width !== width || current.height !== height) {
    await entry.win.resize(width, height);
  }
  await entry.win.moveWindowTo(rect[0], rect[1]);
  hilog.info(LOG_DOMAIN, LOG_TAG, '%{public}s：窗口 %{public}d 移到 (%{public}d,%{public}d) 尺寸 %{public}d x %{public}d',
    what, windowId, rect[0], rect[1], width, height);
}

export async function setWindowVisible(windowId: number, visible: boolean, what: string): Promise<void> {
  const entry: SnipWindow = requireWindow(windowId, what);
  if (visible) {
    if (entry.kind === 'float') {
      if (entry.context !== null) {
        await entry.context.showAbility();
        await entry.win.setWindowFocusable(false);
      }
    } else {
      await entry.win.showWindow();
    }
  } else if (entry.role === 'settings') {
    // 设置窗是独立 Ability 的主窗口，收起等于关闭：结束 Ability 连主窗口一起销毁，Dock 图标随之消失。
    if (entry.context === null) {
      throw new Error(`${what}: 设置窗的宿主 Ability 上下文还没有登记`);
    }
    await entry.context.terminateSelf();
    hilog.info(LOG_DOMAIN, LOG_TAG, '%{public}s：窗口 %{public}d（role=settings）已关闭', what, windowId);
    return;
  } else {
    if (entry.kind === 'float') {
      await entry.win.minimize();
    } else {
      await entry.win.minimize();
    }
  }
  entry.visible = visible;
  hilog.info(LOG_DOMAIN, LOG_TAG, '%{public}s：窗口 %{public}d visible=%{public}s', what, windowId, visible ? 'true' : 'false');
}

export async function setWindowTouchable(windowId: number, touchable: boolean, what: string): Promise<void> {
  const entry: SnipWindow = requireWindow(windowId, what);
  if (entry.kind !== 'float') {
    throw new Error(`${what}: 只有浮动窗口可以设置点击穿透`);
  }
  await entry.win.setWindowTouchable(touchable);
  hilog.info(LOG_DOMAIN, LOG_TAG, '%{public}s：窗口 %{public}d touchable=%{public}s', what, windowId, touchable ? 'true' : 'false');
}

// 贴图窗显示时不抢焦点；用户按下指针后恢复可聚焦，让后续键盘快捷键与菜单获得键事件。
export async function focusPinWindow(windowId: number): Promise<void> {
  const entry: SnipWindow | null = windowOf(windowId);
  if (entry === null || entry.role !== 'pin' || entry.kind !== 'float' || !entry.visible) {
    return;
  }
  await entry.win.setWindowFocusable(true);
  if (entry.context !== null) {
    await entry.context.showAbility();
  }
  hilog.info(LOG_DOMAIN, LOG_TAG, '贴图窗 %{public}d 恢复可聚焦', windowId);
}

export async function setWindowTopmost(windowId: number, topmost: boolean, what: string): Promise<void> {
  const entry: SnipWindow = requireWindow(windowId, what);
  if (entry.role === 'main') {
    await entry.win.setWindowTopmost(topmost);
    hilog.info(LOG_DOMAIN, LOG_TAG, '%{public}s：主窗口 %{public}d topmost=%{public}s', what, windowId, topmost ? 'true' : 'false');
    return;
  }
  if (entry.kind === 'float') {
    // 贴图窗、录屏条、长截图工具栏与预览条是 FloatAbility 的主窗口，可以置顶。
    await entry.win.setWindowTopmost(topmost);
    hilog.info(LOG_DOMAIN, LOG_TAG, '%{public}s：窗口 %{public}d（role=%{public}s）topmost=%{public}s',
      what, windowId, entry.role, topmost ? 'true' : 'false');
    return;
  }
  // setWindowTopmost 只接受主窗口（平台报 1300004）；独立子窗没有置顶层级。
  hilog.info(LOG_DOMAIN, LOG_TAG, '%{public}s：窗口 %{public}d（role=%{public}s）是独立子窗，没有置顶层级',
    what, windowId, entry.role);
}

// destroyWindow / setWindowRect / setWindowVisible / setWindowTopmost 的请求里共用的窗口编号字段。
export function windowIdField(request: JsonObject, what: string): number {
  const windowId: number = intField(request, 'windowId', what);
  if (windowId <= 0) {
    throw new Error(`${what}.windowId: 必须是正整数`);
  }
  return windowId;
}
