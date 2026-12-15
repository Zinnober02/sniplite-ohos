// 窗口的创建、登记与操作：主窗口、子窗口（设置窗）与 TYPE_FLOAT 覆盖窗、贴图窗、录屏条、对话框窗。
// 建窗只能在 ArkTS 侧完成；native 拿到的是页面 XComponent 交出的 surface。

import { common, Want } from '@kit.AbilityKit';
import { display, window } from '@kit.ArkUI';
import { image } from '@kit.ImageKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import sniplite from 'libsniplite.so';
import { LOG_DOMAIN, LOG_TAG, describeError } from './log';
import { abilityContext, mainWindowOrNull } from './appState';
import { label } from './i18n';
import {
  JsonObject,
  SnapshotImage,
  WindowInfoRow,
  WindowSnapshotResult,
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

// 文件选择器这类模态窗挂在哪个窗口：设置窗开着就用设置窗，它才是用户正在操作的窗口；
// 主窗口启动后一直是最小化的，挂在它上面选择器不会出现在前台。
export function dialogHostWindow(): window.Window | null {
  let settings: window.Window | null = null;
  windows.forEach((entry: SnipWindow): void => {
    if (entry.role === 'settings') {
      settings = entry.win;
    }
  });
  if (settings !== null) {
    return settings;
  }
  return mainWindowOrNull();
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
    // 建窗配置里没有几何：按 role 算出的矩形把窗口摆好、定尺寸（overlay 是整块屏幕）。
    await created.moveWindowTo(rect[0], rect[1]);
    await created.resize(rect[2] - rect[0], rect[3] - rect[1]);
    const storage: LocalStorage = new LocalStorage();
    storage.setOrCreate('snipRole', role);
    storage.setOrCreate('snipWindowId', windowId);
    storage.setOrCreate('snipDisplayId', actualDisplay);
    await created.loadContent('pages/FloatWindow', storage);
    const decorate: ((win: window.Window, windowId: number) => Promise<void>) | undefined = build.decorate;
    if (decorate !== undefined) {
      await decorate(created, windowId);
    }
    await created.showWindow();
    const onShown: ((windowId: number) => void) | undefined = build.onShown;
    if (onShown !== undefined) {
      onShown(windowId);
    }
    const surfaceId: string = await awaitPageSurface(windowId);
    const entry: SnipWindow = { windowId: windowId, displayId: actualDisplay, role: role, win: created, surfaceId: surfaceId };
    windows.set(windowId, entry);
    const ready: boolean = sniplite.windowReady(windowId);
    hilog.info(LOG_DOMAIN, LOG_TAG, '%{public}s %{public}d（role=%{public}s display=%{public}d）已显示，surface=%{public}s，windowReady=%{public}s',
      kind, windowId, role, actualDisplay, surfaceId, ready ? 'true' : 'false');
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
      try {
        await win.destroyWindow();
      } catch (cleanup) {
        hilog.warn(LOG_DOMAIN, LOG_TAG, '回收建到一半的%s %{public}d 失败：%{public}s', kind, windowId, describeError(cleanup));
      }
    }
    throw error instanceof Error ? error as Error : new Error(describeError(error));
  }
}

// 建一个 TYPE_FLOAT 窗口：建窗、装页面、设置外观、显示、等页面交出 surface、通知 native 就绪。
// overlay 铺满 displayId 的屏幕；其余角色必须给 rect。topmost 对 TYPE_FLOAT 由窗口类型本身保证。
export async function createFloatWindow(role: string, displayId: number, rect: number[] | null,
  immersive: boolean, topmost: boolean, what: string): Promise<SnipWindow> {
  if (role.length === 0 || role === 'main') {
    throw new Error(`${what}: role 无效（${role}）`);
  }
  const context: common.UIAbilityContext = abilityContext();
  let frame: number[];
  if (role === 'overlay') {
    frame = displayBounds(displayId);
  } else if (rect === null) {
    throw new Error(`${what}: role=${role} 的窗口必须给出 rect`);
  } else {
    frame = rect;
  }
  nameSequence += 1;
  const config: window.Configuration = {
    name: `sniplite-${role}-${nameSequence}`,
    windowType: window.WindowType.TYPE_FLOAT,
    ctx: context,
    displayId: displayId,
  };
  return buildWindow({
    kind: '窗口',
    role: role,
    displayId: displayId,
    rect: frame,
    open: (): Promise<window.Window> => window.createWindow(config),
    // TYPE_FLOAT 窗口没有系统标题栏；setWindowDecorVisible 与 setWindowSystemBarEnable 对 2in1 不可用，
    // 沉浸全屏由 setWindowLayoutFullScreen 加 setImmersiveModeEnabledState 完成。
    decorate: async (win: window.Window, _windowId: number): Promise<void> => {
      if (immersive) {
        await win.setWindowLayoutFullScreen(true);
        win.setImmersiveModeEnabledState(true);
      }
    },
    onShown: (windowId: number): void => {
      if (topmost) {
        hilog.info(LOG_DOMAIN, LOG_TAG, '窗口 %{public}d（role=%{public}s）是 TYPE_FLOAT，层级在普通窗口之上，不调用 setWindowTopmost',
          windowId, role);
      }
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
        await abilityContext().startAbility(want);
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
  windows.delete(windowId);
  earlySurfaces.delete(windowId);
  await entry.win.destroyWindow();
  hilog.info(LOG_DOMAIN, LOG_TAG, '窗口 %{public}d（role=%{public}s）已销毁', windowId, entry.role);
}

export async function setWindowRect(windowId: number, rect: number[], what: string): Promise<void> {
  const entry: SnipWindow = requireWindow(windowId, what);
  const width: number = rect[2] - rect[0];
  const height: number = rect[3] - rect[1];
  await entry.win.moveWindowTo(rect[0], rect[1]);
  await entry.win.resize(width, height);
  hilog.info(LOG_DOMAIN, LOG_TAG, '%{public}s：窗口 %{public}d 移到 (%{public}d,%{public}d) 尺寸 %{public}d x %{public}d',
    what, windowId, rect[0], rect[1], width, height);
}

export async function setWindowVisible(windowId: number, visible: boolean, what: string): Promise<void> {
  const entry: SnipWindow = requireWindow(windowId, what);
  if (visible) {
    await entry.win.showWindow();
  } else if (entry.role === 'settings') {
    // 设置窗是独立 Ability 的主窗口，收起等于关闭：结束 Ability 连主窗口一起销毁，Dock 图标随之消失。
    if (settingsAbilityContext === null) {
      throw new Error(`${what}: 设置窗的宿主 Ability 上下文还没有登记`);
    }
    await settingsAbilityContext.terminateSelf();
    hilog.info(LOG_DOMAIN, LOG_TAG, '%{public}s：窗口 %{public}d（role=settings）已关闭', what, windowId);
    return;
  } else {
    // minimize 对全局浮窗是隐藏，showWindow 恢复。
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
  // setWindowTopmost 只接受主窗口（平台报 1300004）；TYPE_FLOAT 窗口本身就在普通窗口之上。
  hilog.info(LOG_DOMAIN, LOG_TAG, '%{public}s：窗口 %{public}d（role=%{public}s）是 TYPE_FLOAT，层级在普通窗口之上，按已置顶处理',
    what, windowId, entry.role);
}

// 系统里所有应用的主窗口信息（需要 CUSTOM_SCREEN_CAPTURE）。
export async function listMainWindows(): Promise<WindowInfoRow[]> {
  const infos: window.MainWindowInfo[] = await window.getAllMainWindowInfo();
  const rows: WindowInfoRow[] = [];
  for (let index = 0; index < infos.length; index++) {
    const info: window.MainWindowInfo = infos[index];
    const row: WindowInfoRow = {
      displayId: info.displayId,
      windowId: info.windowId,
      showing: info.showing,
      label: info.label,
    };
    rows.push(row);
  }
  hilog.info(LOG_DOMAIN, LOG_TAG, 'windowList：%{public}d 个主窗口', rows.length);
  return rows;
}

interface RgbaBuffer {
  buffer: ArrayBuffer;
  rowBytes: number;
}

// 把一张快照读成紧排的 RGBA8888：BGRA 互换通道，其余格式交给 createPixelMap 转换。
async function toRgba(pm: image.PixelMap, info: image.ImageInfo): Promise<RgbaBuffer> {
  const buffer: ArrayBuffer = new ArrayBuffer(pm.getPixelBytesNumber());
  await pm.readPixelsToBuffer(buffer);
  const rowBytes: number = pm.getBytesNumberPerRow();
  if (info.pixelFormat === image.PixelMapFormat.RGBA_8888) {
    const rgba: RgbaBuffer = { buffer: buffer, rowBytes: rowBytes };
    return rgba;
  }
  if (info.pixelFormat === image.PixelMapFormat.BGRA_8888) {
    const bytes: Uint8Array = new Uint8Array(buffer);
    for (let offset = 0; offset + 3 < bytes.length; offset += 4) {
      const red: number = bytes[offset];
      bytes[offset] = bytes[offset + 2];
      bytes[offset + 2] = red;
    }
    const rgba: RgbaBuffer = { buffer: buffer, rowBytes: rowBytes };
    return rgba;
  }
  const size: image.Size = { width: info.size.width, height: info.size.height };
  const options: image.InitializationOptions = {
    size: size,
    srcPixelFormat: info.pixelFormat,
    pixelFormat: image.PixelMapFormat.RGBA_8888,
    editable: true,
  };
  const converted: image.PixelMap = await image.createPixelMap(buffer, options);
  try {
    const rgbaBuffer: ArrayBuffer = new ArrayBuffer(converted.getPixelBytesNumber());
    await converted.readPixelsToBuffer(rgbaBuffer);
    const rgba: RgbaBuffer = { buffer: rgbaBuffer, rowBytes: converted.getBytesNumberPerRow() };
    return rgba;
  } finally {
    converted.release();
  }
}

// 一张主窗口快照落成 cacheDir 里的原始 RGBA8888 文件，回给 native 读后删除。
async function writeSnapshotFile(windowId: number, pm: image.PixelMap): Promise<SnapshotImage> {
  const info: image.ImageInfo = await pm.getImageInfo();
  const width: number = info.size.width;
  const height: number = info.size.height;
  let rgba: RgbaBuffer;
  try {
    rgba = await toRgba(pm, info);
  } finally {
    pm.release();
  }
  if (rgba.rowBytes % 4 !== 0) {
    throw new Error(`窗口 ${windowId} 的快照行字节数 ${rgba.rowBytes} 不是 4 的倍数`);
  }
  const path: string = `${abilityContext().cacheDir}/sniplite-window-${windowId}.raw`;
  const file: fs.File = fs.openSync(path, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
  try {
    const written: number = fs.writeSync(file.fd, rgba.buffer);
    if (written !== rgba.buffer.byteLength) {
      throw new Error(`窗口 ${windowId} 的快照只写出 ${written}/${rgba.buffer.byteLength} 字节`);
    }
  } finally {
    fs.closeSync(file);
  }
  const row: SnapshotImage = {
    windowId: windowId,
    width: width,
    height: height,
    stride: rgba.rowBytes / 4,
    path: path,
  };
  hilog.info(LOG_DOMAIN, LOG_TAG, '窗口 %{public}d 快照已写出：%{public}s（%{public}d x %{public}d stride=%{public}d）',
    windowId, path, width, height, rgba.rowBytes / 4);
  return row;
}

// 按 windowIds 的顺序回每张快照；拿不到的那一项是 null。
export async function snapshotWindows(windowIds: number[], useCache: boolean): Promise<WindowSnapshotResult> {
  const config: window.WindowSnapshotConfiguration = { useCache: useCache };
  const maps: Array<image.PixelMap | undefined> = await window.getMainWindowSnapshot(windowIds, config);
  const images: Array<SnapshotImage | null> = [];
  for (let index = 0; index < windowIds.length; index++) {
    const pm: image.PixelMap | undefined = index < maps.length ? maps[index] : undefined;
    if (pm === undefined) {
      hilog.warn(LOG_DOMAIN, LOG_TAG, 'windowSnapshot：窗口 %{public}d 拿不到快照', windowIds[index]);
      images.push(null);
      continue;
    }
    images.push(await writeSnapshotFile(windowIds[index], pm));
  }
  const result: WindowSnapshotResult = { images: images };
  return result;
}

// destroyWindow / setWindowRect / setWindowVisible / setWindowTopmost 的请求里共用的窗口编号字段。
export function windowIdField(request: JsonObject, what: string): number {
  const windowId: number = intField(request, 'windowId', what);
  if (windowId <= 0) {
    throw new Error(`${what}.windowId: 必须是正整数`);
  }
  return windowId;
}
