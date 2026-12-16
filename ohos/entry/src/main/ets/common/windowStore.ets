// 窗口的创建、登记与操作：常驻主窗口、设置窗（SettingsAbility 主窗口）、FloatAbility 主窗口（覆盖窗、贴图、
// 录屏条、长截图工具栏/预览条）与确认、取色对话框（覆盖窗的子窗）。
// 建窗只能在 ArkTS 侧完成；native 拿到的是页面 XComponent 交出的 surface。

import { AbilityConstant, common, StartOptions, Want } from '@kit.AbilityKit';
import { display, window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import sniplite from 'libsniplite.so';
import { LOG_DOMAIN, LOG_TAG, describeError } from './log';
import { abilityContext, mainWindowOrNull } from './appState';
import { label } from './i18n';
import {
  JsonObject,
  intField,
  optionalBoolField,
  optionalIntField,
  optionalRectField,
  stringField,
} from './protocol';

// 页面交出 surface 的等待上限：窗口建好而页面迟迟不出 surface 是异常，不能让 host op 一直悬着。
const SURFACE_TIMEOUT_MS: number = 8000;

export interface SnipWindow {
  windowId: number;
  displayId: number;
  role: string;
  win: window.Window;
  surfaceId: string;
}

// 建好的窗口按 windowId 登记；主窗口的角色是 main。
const windows: Map<number, SnipWindow> = new Map<number, SnipWindow>();
// 等页面交出 surface 的等待，以及先到一步的 surface（页面可能在建窗方开始等之前就交了出来）。
const surfaceWaiters: Map<number, (surfaceId: string | null) => void> = new Map<number, (surfaceId: string | null) => void>();
const earlySurfaces: Map<number, string> = new Map<number, string>();
let nameSequence: number = 0;
let mainWindowId: number = 0;

// 设置窗由独立的 SettingsAbility 承载，它的主窗口打开期间出现在 Dock（任务栏）里。
let settingsWaiter: ((win: window.Window | null) => void) | null = null;
let settingsWaitTimer: number = 0;
let settingsAbilityContext: common.UIAbilityContext | null = null;

// 常驻上层窗口由 multiton 的 FloatAbility 承载；每次建窗一个实例，请求编号对应一个主窗口。
interface FloatWaiter {
  resolve: (win: window.Window) => void;
  reject: (reason: Error) => void;
  timer: number;
}
const floatWaiters: Map<number, FloatWaiter> = new Map<number, FloatWaiter>();
const floatContexts: Map<number, common.UIAbilityContext> = new Map<number, common.UIAbilityContext>();
let nextFloatRequest: number = 0;

// 覆盖窗、贴图、录屏条、长截图都走 FloatAbility 主窗口：覆盖窗最大化并隐藏标题栏与 Dock，
// 配合 WINDOW_TOPMOST 盖在其他应用和任务栏上方。确认与取色对话框是覆盖窗的子窗。
function usesTopmostMainWindow(role: string): boolean {
  return role === 'overlay' || role === 'pin' || role === 'record' || role === 'long';
}

// 覆盖窗的窗口对象：确认/取色对话框挂在它下面，避免新建顶层窗口时系统挪动覆盖窗。
let overlayWindow: window.Window | null = null;
let overlayWindowId: number = 0;

// 常驻覆盖窗：应用启动时创建一次，抓图只显示与隐藏，不再每次启动 Ability。
let persistentOverlay: SnipWindow | null = null;
let persistentOverlayPrepare: Promise<SnipWindow> | null = null;
// 覆盖窗结束后隔一小段时间再后台准备下一张，避开贴图窗等的 Ability 启动高峰。
const OVERLAY_REPLACE_DELAY_MS: number = 200;
let overlayReplaceTimer: number = -1;
// 覆盖窗显示排在 createWindow 答复之后执行；窗口在显示前被结束时要取消这次显示。
let overlayShowTimer: number = -1;
// 覆盖窗是否正在显示，以及正在结束的覆盖窗编号；贴图窗等新 Ability 要等覆盖窗真正消失后再启动，
// 避免同一进程里新主窗口创建和全屏覆盖窗销毁同时进行时系统把它们串行拖慢。
let overlayVisible: boolean = false;
let overlayHidingId: number = 0;
let overlayHiddenWaiters: Array<() => void> = [];

function waitOverlayHidden(): Promise<void> {
  if (!overlayVisible && overlayHidingId === 0) {
    return Promise.resolve();
  }
  return new Promise<void>((resolve: () => void): void => {
    overlayHiddenWaiters.push(resolve);
  });
}

function releaseOverlayWaiters(): void {
  const waiters: Array<() => void> = overlayHiddenWaiters;
  overlayHiddenWaiters = [];
  for (let index = 0; index < waiters.length; index++) {
    waiters[index]();
  }
}

async function createHiddenOverlay(displayId: number, what: string): Promise<SnipWindow> {
  const entry: SnipWindow = await createFloatWindow('overlay', displayId, null, true, true, what, true);
  await entry.win.maximize(window.MaximizePresentation.ENTER_IMMERSIVE_DISABLE_TITLE_AND_DOCK_HOVER);
  return entry;
}

async function buildPersistentOverlay(displayId: number, what: string): Promise<SnipWindow> {
  const entry: SnipWindow = await createHiddenOverlay(displayId, what);
  persistentOverlay = entry;
  persistentOverlayPrepare = null;
  hilog.info(LOG_DOMAIN, LOG_TAG, '常驻覆盖窗 %{public}d 已准备（隐藏，状态 %{public}d）',
    entry.windowId, entry.win.getWindowStatus());
  return entry;
}

// 启动时预先建好覆盖窗；抓图请求也走这里，保证整个进程只建一次。
export function prepareOverlayWindow(displayId: number, what: string): Promise<SnipWindow> {
  if (persistentOverlay !== null) {
    return Promise.resolve(persistentOverlay);
  }
  if (persistentOverlayPrepare !== null) {
    return persistentOverlayPrepare;
  }
  persistentOverlayPrepare = buildPersistentOverlay(displayId, what).catch((error: Object): SnipWindow => {
    persistentOverlayPrepare = null;
    throw error instanceof Error ? error as Error : new Error(describeError(error));
  });
  return persistentOverlayPrepare;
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
  const entry: SnipWindow = { windowId: props.id, displayId: displayId, role: 'main', win: win, surfaceId: '' };
  windows.set(props.id, entry);
  mainWindowId = props.id;
  return entry;
}

// 文件选择器这类模态窗挂在哪个窗口：设置窗开着就挂在设置窗上；主窗口启动后一直是最小化的，
// 不能挂在它上面（选择器不会出现在前台），这时不给窗口，选择器单独打开。
// 设置窗打开期间刷新它的标题：核心配置写回后语言可能变了，标题要跟着当前语言走。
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
  await settings.win.setWindowTitle(label('sniplite Preferences'));
  hilog.info(LOG_DOMAIN, LOG_TAG, '%{public}s：设置窗 %{public}d 标题已刷新', what, settings.windowId);
}

// 文件选择器这类模态窗挂在哪个窗口：请求里给了发起窗口编号时优先挂在那个窗口上（贴图另存就是
// 从贴图窗发起的）；没有编号或那个窗口不在窗口表里时，设置窗开着就挂在设置窗上，否则挂在覆盖窗上。
// 常驻主窗口始终最小化，不能挂在它上面。
export function dialogHostWindow(requestedWindowId: number = 0): window.Window | null {
  if (requestedWindowId > 0) {
    const requested: SnipWindow | null = windowOf(requestedWindowId);
    if (requested !== null) {
      return requested.win;
    }
    hilog.warn(LOG_DOMAIN, LOG_TAG, '选择器的发起窗口 %{public}d 不在窗口表里，回退到默认宿主窗口', requestedWindowId);
  }
  let settings: window.Window | null = null;
  let overlay: window.Window | null = null;
  windows.forEach((entry: SnipWindow): void => {
    if (entry.role === 'settings') {
      settings = entry.win;
    } else if (entry.role === 'overlay') {
      overlay = entry.win;
    }
  });
  return settings !== null ? settings : overlay;
}

// EntryAbility 的窗口阶段销毁时摘掉主窗口的登记。
export function clearMainWindow(): void {
  if (mainWindowId !== 0) {
    windows.delete(mainWindowId);
    mainWindowId = 0;
  }
}

export function updateMainSurfaceId(windowId: number, surfaceId: string): void {
  const entry: SnipWindow | undefined = windows.get(windowId);
  if (entry === undefined) {
    return;
  }
  entry.surfaceId = surfaceId;
}

// 窗口消失（页面销毁或窗口被系统关掉）时把登记摘掉；主窗口也一样。
export function forgetWindow(windowId: number): void {
  if (windows.delete(windowId)) {
    hilog.info(LOG_DOMAIN, LOG_TAG, '窗口 %{public}d 从窗口表里移除', windowId);
  }
  if (windowId === overlayWindowId) {
    overlayWindow = null;
    overlayWindowId = 0;
  }
  if (windowId === overlayHidingId) {
    overlayHidingId = 0;
    releaseOverlayWaiters();
  }
  if (persistentOverlay !== null && persistentOverlay.windowId === windowId) {
    persistentOverlay = null;
  }
  surfaceWaiters.delete(windowId);
  earlySurfaces.delete(windowId);
}

// 默认屏幕：主窗口所在的那块；主窗口还没登记时用 0。
export function defaultDisplayId(): number {
  const main: window.Window | null = mainWindowOrNull();
  if (main === null) {
    return 0;
  }
  const props: window.WindowProperties = main.getWindowProperties();
  return props.displayId === undefined ? 0 : props.displayId;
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
  return new Promise<string>((resolve: (surfaceId: string) => void, reject: (reason: Error) => void) => {
    const timer: number = setTimeout(() => {
      surfaceWaiters.delete(windowId);
      reject(new Error(`窗口 ${windowId} 的页面在 ${SURFACE_TIMEOUT_MS} 毫秒内没有交出 surface`));
    }, SURFACE_TIMEOUT_MS);
    surfaceWaiters.set(windowId, (surfaceId: string | null): void => {
      clearTimeout(timer);
      if (surfaceId === null) {
        reject(new Error(`窗口 ${windowId} 的页面没有交出 surface`));
        return;
      }
      resolve(surfaceId);
    });
  });
}

// 建窗的公共流程：建出窗口、登记窗口表、摆好几何、装入页面、按角色设置外观、显示、
// 等页面交出 surface、通知 native 就绪；中途失败时把窗口、surface 等待与登记都收回。
interface WindowBuild {
  // 日志里对这类窗口的称呼，如「窗口」「设置窗」。
  kind: string;
  role: string;
  displayId: number;
  rect: number[];
  // 建出窗口本体；窗口名与窗口类型由各自的建窗接口决定。
  open: () => Promise<window.Window>;
  // 显示之前的角色专属外观设置。
  decorate?: (win: window.Window, windowId: number) => Promise<void>;
  // 摆几何之前的准备（例如调小窗口最小尺寸限制）。
  prepare?: (win: window.Window) => Promise<void>;
  // 是否按 rect 摆放窗口；全屏模式启动的覆盖窗不需要 moveWindowTo 与 resize。
  placeGeometry?: boolean;
  // 建好后保持隐藏（常驻覆盖窗启动时准备用），等真正抓图时再显示。
  keepHidden?: boolean;
  // 显示窗口的方式：FloatAbility 主窗口从最小化启动，用 restore() 还原；子窗用 showWindow()。
  show?: (win: window.Window) => Promise<void>;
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
  let windowId: number = 0;
  try {
    const created: window.Window = await build.open();
    win = created;
    const props: window.WindowProperties = created.getWindowProperties();
    windowId = props.id;
    const actualDisplay: number = props.displayId === undefined ? displayId : props.displayId;
    windows.set(windowId, { windowId: windowId, displayId: actualDisplay, role: role, win: created, surfaceId: '' });
    hilog.info(LOG_DOMAIN, LOG_TAG, '%{public}s %{public}d 已创建（role=%{public}s display=%{public}d rect=[%{public}d,%{public}d,%{public}d,%{public}d]）',
      kind, windowId, role, actualDisplay, rect[0], rect[1], rect[2], rect[3]);
    const prepare: ((win: window.Window) => Promise<void>) | undefined = build.prepare;
    if (prepare !== undefined) {
      await prepare(created);
    }
    // 建窗配置里没有几何：按 role 算出的矩形把窗口摆好、定尺寸；全屏模式启动的覆盖窗跳过这一步。
    const placeGeometry: boolean = build.placeGeometry === undefined ? true : build.placeGeometry;
    if (placeGeometry) {
      await created.moveWindowTo(rect[0], rect[1]);
      await created.resize(rect[2] - rect[0], rect[3] - rect[1]);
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
    const keepHidden: boolean = build.keepHidden === true;
    if (!keepHidden) {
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
    const entry: SnipWindow = { windowId: windowId, displayId: actualDisplay, role: role, win: created, surfaceId: surfaceId };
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
      const ability: common.UIAbilityContext | undefined = floatContexts.get(windowId);
      if (ability !== undefined) {
        floatContexts.delete(windowId);
        await ability.terminateSelf();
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
    hilog.warn(LOG_DOMAIN, LOG_TAG, 'FloatAbility 请求 %{public}d 的主窗口准备好时没有等待中的建窗请求', requestId);
    return;
  }
  floatWaiters.delete(requestId);
  clearTimeout(waiter.timer);
  floatContexts.set(win.getWindowProperties().id, context);
  waiter.resolve(win);
}

// FloatAbility 建窗失败时让等待中的请求立刻失败。
export function floatWindowFailed(requestId: number, reason: string): void {
  hilog.error(LOG_DOMAIN, LOG_TAG, 'FloatAbility 请求 %{public}d 没有交出主窗口：%{public}s', requestId, reason);
  const waiter: FloatWaiter | undefined = floatWaiters.get(requestId);
  if (waiter === undefined) {
    return;
  }
  floatWaiters.delete(requestId);
  clearTimeout(waiter.timer);
  waiter.reject(new Error(`FloatAbility 请求 ${requestId} 没有交出主窗口：${reason}`));
}

function awaitFloatWindow(requestId: number, what: string): Promise<window.Window> {
  return new Promise<window.Window>((resolve: (win: window.Window) => void, reject: (reason: Error) => void) => {
    const timer: number = setTimeout(() => {
      floatWaiters.delete(requestId);
      reject(new Error(`${what}: 等待常驻上层窗口的宿主 Ability 超时`));
    }, SURFACE_TIMEOUT_MS);
    floatWaiters.set(requestId, { resolve: resolve, reject: reject, timer: timer });
  });
}

// 常驻上层窗口的启动参数：不占 Dock，由调用方摆好几何后再显示。
interface FloatWindowCreateParams {
  excludeFromDock: boolean;
  minimizeOnStart: boolean;
  needAnimation: boolean;
}

interface FloatStartOptions {
  displayId: number;
  withAnimation?: boolean;
  hideStartWindow?: boolean;
  windowMode?: number;
  startWindowBackgroundColor?: string;
  windowCreateParams: FloatWindowCreateParams;
}

function floatStartOptions(displayId: number, role: string): StartOptions {
  const options: FloatStartOptions = {
    displayId: displayId,
    // 关掉 Ability 启动动画与启动窗，抓图时不再出现开屏动画。
    withAnimation: false,
    hideStartWindow: true,
    startWindowBackgroundColor: '#00000000',
    windowCreateParams: { excludeFromDock: true, minimizeOnStart: true, needAnimation: false },
  };
  if (role === 'overlay') {
    // 覆盖窗直接以全屏模式启动，还原时第一帧就是整屏。
    options.windowMode = AbilityConstant.WindowMode.WINDOW_MODE_FULLSCREEN;
  }
  return options as StartOptions;
}

// 退出应用前结束所有辅助 Ability：贴图/录屏条/长截图窗口与设置窗的宿主。
export function terminateAuxiliaryAbilities(): void {
  if (overlayReplaceTimer >= 0) {
    clearTimeout(overlayReplaceTimer);
    overlayReplaceTimer = -1;
  }
  if (overlayShowTimer >= 0) {
    clearTimeout(overlayShowTimer);
    overlayShowTimer = -1;
  }
  const contexts: common.UIAbilityContext[] = [];
  floatContexts.forEach((ctx: common.UIAbilityContext): void => {
    contexts.push(ctx);
  });
  floatContexts.clear();
  for (let index = 0; index < contexts.length; index++) {
    contexts[index].terminateSelf().catch((error: Object): void => {
      hilog.warn(LOG_DOMAIN, LOG_TAG, '结束常驻上层 Ability 失败：%{public}s', describeError(error));
    });
  }
  if (settingsAbilityContext !== null) {
    const settings: common.UIAbilityContext = settingsAbilityContext;
    settingsAbilityContext = null;
    settings.terminateSelf().catch((error: Object): void => {
      hilog.warn(LOG_DOMAIN, LOG_TAG, '结束设置窗宿主 Ability 失败：%{public}s', describeError(error));
    });
  }
}

// 辅助窗口：
// - 覆盖窗、贴图窗、录屏条、长截图工具栏/预览条用 FloatAbility 主窗口（multiton）；覆盖窗显示后最大化并隐藏
//   标题栏与 Dock，其他角色可以 setWindowTopmost 保持在其他应用上方；
// - 确认与取色对话框挂在覆盖窗下面做子窗，覆盖窗不存在时挂在主窗口下面。
// overlay 铺满 displayId 的屏幕；其余角色必须给 rect。
export async function createFloatWindow(role: string, displayId: number, rect: number[] | null,
  immersive: boolean, topmost: boolean, what: string, hidden: boolean = false): Promise<SnipWindow> {
  if (role.length === 0 || role === 'main') {
    throw new Error(`${what}: role 无效（${role}）`);
  }
  // 贴图窗从覆盖窗里创建：等覆盖窗真正消失后再启动它的 Ability，覆盖窗先消失、贴图窗快速出现。
  if (role === 'pin') {
    await waitOverlayHidden();
  }
  let frame: number[];
  if (role === 'overlay') {
    frame = displayBounds(displayId);
  } else if (rect === null) {
    throw new Error(`${what}: role=${role} 的窗口必须给出 rect`);
  } else {
    frame = rect;
  }
  // 抓图时复用启动时建好的常驻覆盖窗：只还原窗口，不新建 Ability。
  if (role === 'overlay' && !hidden) {
    const existing: SnipWindow = await prepareOverlayWindow(displayId, what);
    overlayVisible = true;
    hilog.info(LOG_DOMAIN, LOG_TAG, '覆盖窗请求复用常驻窗口 %{public}d（%{public}s）', existing.windowId, what);
    // 等 native 收到窗口编号并画好新一帧后再显示，避免露出上一张画面。
    if (overlayShowTimer >= 0) {
      clearTimeout(overlayShowTimer);
    }
    overlayShowTimer = setTimeout((): void => {
      overlayShowTimer = -1;
      if (persistentOverlay === null || persistentOverlay.windowId !== existing.windowId) {
        return;
      }
      existing.win.restore().then((): void => {
        hilog.info(LOG_DOMAIN, LOG_TAG, '常驻覆盖窗 %{public}d 已显示', existing.windowId);
      }).catch((error: Object): void => {
        hilog.error(LOG_DOMAIN, LOG_TAG, '显示常驻覆盖窗 %{public}d 失败：%{public}s', existing.windowId, describeError(error));
      });
    }, 0);
    return existing;
  }
  nameSequence += 1;
  if (usesTopmostMainWindow(role)) {
    const requestId: number = ++nextFloatRequest;
    return buildWindow({
      kind: '窗口',
      role: role,
      displayId: displayId,
      rect: frame,
      placeGeometry: role !== 'overlay',
      keepHidden: hidden,
      open: async (): Promise<window.Window> => {
        const ready: Promise<window.Window> = awaitFloatWindow(requestId, what);
        try {
          const want: Want = {
            bundleName: 'com.zinnober.shiying',
            moduleName: 'entry',
            abilityName: 'FloatAbility',
            parameters: { 'snipliteWindowRequest': requestId },
          };
          await abilityContext().startAbility(want, floatStartOptions(displayId, role));
        } catch (error) {
          floatWindowFailed(requestId, describeError(error));
        }
        return ready;
      },
      prepare: async (win: window.Window): Promise<void> => {
        // 主窗口默认最小 320x100 vp；贴图小窗、长截图工具栏、录屏条用强制限制降到 40 vp 起。
        const limits: window.WindowLimits = { minWidth: 1, minHeight: 1 };
        await win.setWindowLimits(limits, true);
      },
      decorate: async (win: window.Window, _windowId: number): Promise<void> => {
        // 主窗口默认带标题栏与三键；贴图、录屏条、长截图工具栏自己画，全部隐藏。
        win.setWindowDecorVisible(false);
        win.setWindowTitleButtonVisible(false, false, false);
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
      },
      // FloatAbility 主窗口以最小化状态启动。覆盖窗在还原前先最大化：
      // 还原后第一帧就是整屏，不会先露出普通窗口尺寸再放大。
      show: async (win: window.Window): Promise<void> => {
        if (role === 'overlay') {
          await win.maximize(window.MaximizePresentation.ENTER_IMMERSIVE_DISABLE_TITLE_AND_DOCK_HOVER);
        }
        await win.restore();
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
    open: (): Promise<window.Window> => host.createSubWindowWithOptions(`sniplite-${role}-${nameSequence}`, options),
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
export function settingsWindowReady(win: window.Window): void {
  const waiter: ((win: window.Window | null) => void) | null = settingsWaiter;
  if (waiter === null) {
    hilog.warn(LOG_DOMAIN, LOG_TAG, '设置窗的主窗口准备好时没有等待中的建窗请求');
    return;
  }
  settingsWaiter = null;
  clearTimeout(settingsWaitTimer);
  waiter(win);
}

// SettingsAbility 建窗失败时让等待中的建窗请求立刻失败。
export function settingsWindowFailed(reason: string): void {
  hilog.error(LOG_DOMAIN, LOG_TAG, '设置窗的宿主 Ability 没有交出主窗口：%{public}s', reason);
  const waiter: ((win: window.Window | null) => void) | null = settingsWaiter;
  if (waiter === null) {
    return;
  }
  settingsWaiter = null;
  clearTimeout(settingsWaitTimer);
  waiter(null);
}

function awaitSettingsWindow(what: string): Promise<window.Window> {
  return new Promise<window.Window>((resolve: (win: window.Window) => void, reject: (reason: Error) => void) => {
    settingsWaiter = (win: window.Window | null): void => {
      if (win === null) {
        reject(new Error(`${what}: 设置窗的宿主 Ability 没有交出主窗口`));
        return;
      }
      resolve(win);
    };
    settingsWaitTimer = setTimeout(() => {
      settingsWaiter = null;
      reject(new Error(`${what}: 等待设置窗的宿主 Ability 超时`));
    }, SURFACE_TIMEOUT_MS);
  });
}

// 设置窗是独立 Ability 的主窗口：带系统标题栏与关闭按钮，不需要 SYSTEM_FLOAT_WINDOW。
async function createSettingsWindow(displayId: number, rect: number[], what: string): Promise<SnipWindow> {
  return buildWindow({
    kind: '设置窗',
    role: 'settings',
    displayId: displayId,
    rect: rect,
    open: async (): Promise<window.Window> => {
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
      return ready;
    },
    // 标题跟着核心当前语言走；与 Windows、macOS 的设置窗一样只留关闭按钮。
    decorate: async (win: window.Window, _windowId: number): Promise<void> => {
      await win.setWindowTitle(label('sniplite Preferences'));
      win.setWindowTitleButtonVisible(false, false, true);
    },
  });
}

// createWindow op 的入口：role 任意字符串，overlay 铺满屏幕，其余角色必须带 rect。
export async function createWindowFromRequest(request: JsonObject, what: string): Promise<SnipWindow> {
  const role: string = stringField(request, 'role', what);
  const requestedDisplay: number | undefined = optionalIntField(request, 'displayId', what);
  const displayId: number = requestedDisplay === undefined ? defaultDisplayId() : requestedDisplay;
  if (displayId < 0) {
    throw new Error(`${what}.displayId: 必须是非负整数`);
  }
  const rect: number[] | undefined = optionalRectField(request, 'rect', what);
  const requestedImmersive: boolean | undefined = optionalBoolField(request, 'immersive', what);
  const immersive: boolean = requestedImmersive === undefined ? role === 'overlay' : requestedImmersive;
  const topmost: boolean = optionalBoolField(request, 'topmost', what) ?? false;
  if (role === 'settings') {
    if (rect === undefined) {
      throw new Error(`${what}: role=settings 必须给出 rect`);
    }
    return createSettingsWindow(displayId, rect, what);
  }
  return createFloatWindow(role, displayId, rect === undefined ? null : rect, immersive, topmost, what);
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
  // 常驻覆盖窗结束时先结束当前窗口（销毁转场动画为 0，窗口直接消失），
  // 下一张隐藏覆盖窗稍后在后台准备，避免和贴图窗等新 Ability 同时启动拖慢当前窗口消失。
  if (entry.role === 'overlay' && persistentOverlay !== null && persistentOverlay.windowId === windowId) {
    if (overlayShowTimer >= 0) {
      clearTimeout(overlayShowTimer);
      overlayShowTimer = -1;
    }
    persistentOverlay = null;
    overlayVisible = false;
    overlayHidingId = windowId;
    windows.delete(windowId);
    earlySurfaces.delete(windowId);
    surfaceWaiters.delete(windowId);
    const ability: common.UIAbilityContext | undefined = floatContexts.get(windowId);
    if (ability !== undefined) {
      floatContexts.delete(windowId);
      await ability.terminateSelf();
    } else {
      await entry.win.destroyWindow();
    }
    hilog.info(LOG_DOMAIN, LOG_TAG, '%{public}s：常驻覆盖窗 %{public}d 已结束', what, windowId);
    overlayReplaceTimer = setTimeout((): void => {
      overlayReplaceTimer = -1;
      prepareOverlayWindow(entry.displayId, what).then((next: SnipWindow): void => {
        hilog.info(LOG_DOMAIN, LOG_TAG, '下一张常驻覆盖窗 %{public}d 已准备', next.windowId);
      }).catch((error: Object): void => {
        hilog.error(LOG_DOMAIN, LOG_TAG, '后台准备下一张常驻覆盖窗失败：%{public}s', describeError(error));
      });
    }, OVERLAY_REPLACE_DELAY_MS);
    return;
  }
  windows.delete(windowId);
  earlySurfaces.delete(windowId);
  const ability: common.UIAbilityContext | undefined = floatContexts.get(windowId);
  if (ability !== undefined) {
    floatContexts.delete(windowId);
    await ability.terminateSelf();
    hilog.info(LOG_DOMAIN, LOG_TAG, '窗口 %{public}d（role=%{public}s）所在的 FloatAbility 已结束', windowId, entry.role);
    return;
  }
  await entry.win.destroyWindow();
  hilog.info(LOG_DOMAIN, LOG_TAG, '窗口 %{public}d（role=%{public}s）已销毁', windowId, entry.role);
}

export async function setWindowRect(windowId: number, rect: number[], what: string): Promise<void> {
  const entry: SnipWindow = requireWindow(windowId, what);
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
    if (floatContexts.has(windowId)) {
      // FloatAbility 主窗口从最小化还原要用 restore()，showWindow 在 2in1 上还原不完整。
      await entry.win.restore();
    } else {
      await entry.win.showWindow();
    }
  } else if (entry.role === 'settings') {
    // 设置窗是独立 Ability 的主窗口，收起等于关闭：结束 Ability 连主窗口一起销毁，Dock 图标随之消失。
    if (settingsAbilityContext === null) {
      throw new Error(`${what}: 设置窗的宿主 Ability 上下文还没有登记`);
    }
    await settingsAbilityContext.terminateSelf();
    hilog.info(LOG_DOMAIN, LOG_TAG, '%{public}s：窗口 %{public}d（role=settings）已关闭', what, windowId);
    return;
  } else {
    // minimize 对独立子窗与 FloatAbility 主窗口都是隐藏，showWindow 恢复。
    await entry.win.minimize();
  }
  hilog.info(LOG_DOMAIN, LOG_TAG, '%{public}s：窗口 %{public}d visible=%{public}s', what, windowId, visible ? 'true' : 'false');
}

export async function setWindowTopmost(windowId: number, topmost: boolean, what: string): Promise<void> {
  const entry: SnipWindow = requireWindow(windowId, what);
  if (entry.role === 'main') {
    await entry.win.setWindowTopmost(topmost);
    hilog.info(LOG_DOMAIN, LOG_TAG, '%{public}s：主窗口 %{public}d topmost=%{public}s', what, windowId, topmost ? 'true' : 'false');
    return;
  }
  if (floatContexts.has(windowId)) {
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
