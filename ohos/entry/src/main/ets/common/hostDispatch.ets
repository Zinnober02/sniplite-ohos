// host(op, json, id) 的受理处：解析请求、分派到各实现、把结果或错误经 hostResult 交回 native。
// native 在 UI 线程同步调用这里；这里立刻返回，异步工作完成后调 hostResult。

import { common, OpenLinkOptions, Want, wantConstant } from '@kit.AbilityKit';
import { fileIo as fs, fileUri } from '@kit.CoreFileKit';
import { textRecognition } from '@kit.CoreVisionKit';
import { detectBarcode, scanBarcode, scanCore } from '@kit.ScanKit';
import { UIContext, promptAction } from '@kit.ArkUI';
import { image } from '@kit.ImageKit';
import { pointer } from '@kit.InputKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import sniplite from 'libsniplite.so';
import { LOG_DOMAIN, LOG_TAG, describeError } from './log';
import {
  CancelledError,
  DialogWindowResult,
  EmptyResult,
  ErrorResult,
  FontsResult,
  HotkeyConflictRow,
  HotkeysResult,
  JsonObject,
  PickFolderResult,
  SavePathResult,
  WindowIdResult,
  boolField,
  intField,
  objectListField,
  optionalIntField,
  optionalStringField,
  parseJsonObject,
  rectField,
  stringField,
} from './protocol';
import { abilityContext, cursorUiContext, cursorUiContextFor, hasUiContext, uiContext } from './appState';
import {
  SnipWindow,
  createFloatWindow,
  createWindowFromRequest,
  destroyWindow,
  refreshSettingsTitle,
  currentSettingsAbilityContext,
  setWindowRect,
  setWindowMask,
  setWindowTopmost,
  setWindowVisible,
  setWindowTouchable,
  terminateAuxiliaryAbilities,
  windowIdField,
} from './windowStore';
import { pickFolder, savePath } from './pickers';
import { HotkeyBinding, HotkeyConflict, bindingsFromRequest, registerHotkeys } from './hotkeys';
import { ImeRect, setImeCaret } from './ime';
import { applyStatusBar, refreshTrayMenu } from './statusbar';
import {
  PASTEBOARD_PERMISSION,
  SCREEN_CAPTURE_PERMISSION,
  ensurePasteboardPermission,
  ensureRecordingPermission,
  ensureScreenCapturePermission,
  openAppPermissionPage,
  pasteboardGranted,
  requestPermissionOnSetting,
  screenCaptureGranted,
  recordingGranted,
} from './permission';

interface PermissionStatusResult {
  screen: boolean;
  pasteboard: boolean;
  recording: boolean;
}

interface PermissionGrantResult {
  granted: boolean;
}

function isNotification(op: string): boolean {
  return op === 'imeCaret' || op === 'notify' || op === 'quit' || op === 'statusBar' || op === 'cursor' || op === 'refreshTray';
}

// 核心的 types.Cursor 编号到 OHOS 指针样式（顺序与 platform/platform.zig 的 Cursor 一致）。
const CURSOR_STYLES: pointer.PointerStyle[] = [
  pointer.PointerStyle.DEFAULT,
  pointer.PointerStyle.HAND_POINTING,
  pointer.PointerStyle.TEXT_CURSOR,
  pointer.PointerStyle.HELP,
  pointer.PointerStyle.CROSS,
  pointer.PointerStyle.MOVE,
  pointer.PointerStyle.RESIZE_LEFT_RIGHT,
  pointer.PointerStyle.NORTH_WEST_SOUTH_EAST,
  pointer.PointerStyle.RESIZE_UP_DOWN,
  pointer.PointerStyle.NORTH_EAST_SOUTH_WEST,
  pointer.PointerStyle.CURSOR_CIRCLE,
  pointer.PointerStyle.CROSS,
  pointer.PointerStyle.COLOR_SUCKER,
];

// windowId 缺省时沿用设置窗或主窗口的 UIContext（设置页的旧调用不带窗口编号）。
function applyCursor(style: number, windowId?: number): void {
  if (style < 0 || style >= CURSOR_STYLES.length) {
    hilog.warn(LOG_DOMAIN, LOG_TAG, 'cursor：不支持的光标样式编号 %{public}d', style);
    return;
  }
  let context: UIContext | null;
  if (windowId === undefined) {
    context = cursorUiContext();
  } else {
    context = cursorUiContextFor(windowId);
    if (context === null) {
      hilog.warn(LOG_DOMAIN, LOG_TAG, 'cursor：窗口 %{public}d 还没有 UIContext', windowId);
      return;
    }
  }
  if (context === null) {
    return;
  }
  try {
    if (style === 0) {
      context.getCursorController().restoreDefault();
    } else {
      context.getCursorController().setCursor(CURSOR_STYLES[style]);
    }
    hilog.info(LOG_DOMAIN, LOG_TAG, 'cursor：指针样式切到 %{public}d（窗口 %{public}d）', style, windowId === undefined ? 0 : windowId);
  } catch (error) {
    hilog.error(LOG_DOMAIN, LOG_TAG, 'cursor：设置光标样式 %{public}d 失败：%{public}s', style, describeError(error));
  }
}

function answer(id: number, ok: boolean, json: string): void {
  const resolved: boolean = sniplite.hostResult(id, ok, json);
  if (!resolved) {
    hilog.error(LOG_DOMAIN, LOG_TAG, 'hostResult(id=%{public}d, ok=%{public}s) 没有等待中的请求', id, ok ? 'true' : 'false');
  }
}

// 没有附加字段的成功结果。
function emptyResult(): EmptyResult {
  const done: EmptyResult = {};
  return done;
}

function showToast(text: string, windowId?: number): void {
  let context: UIContext | null = windowId === undefined ? null : cursorUiContextFor(windowId);
  if (context === null && hasUiContext()) {
    context = uiContext();
  }
  if (context === null) {
    hilog.warn(LOG_DOMAIN, LOG_TAG, 'notify：UIContext 还没有就绪，提示只写进 hilog');
    return;
  }
  const options: promptAction.ShowToastOptions = {
    message: text,
    duration: 1500,
    showMode: promptAction.ToastShowMode.TOP_MOST,
  };
  try {
    context.getPromptAction().showToast(options);
  } catch (error) {
    hilog.error(LOG_DOMAIN, LOG_TAG, 'notify：显示提示失败：%{public}s', describeError(error));
  }
}

function requestQuit(): void {
  const context = abilityContext();
  hilog.info(LOG_DOMAIN, LOG_TAG, 'quit：结束应用');
  // 贴图窗、录屏条、长截图窗口与设置窗各在自己的 Ability 里，先结束它们再结束常驻 Ability。
  terminateAuxiliaryAbilities();
  context.terminateSelf().catch((error: Object): void => {
    hilog.error(LOG_DOMAIN, LOG_TAG, 'quit：terminateSelf 失败：%{public}s', describeError(error));
  });
}

// 通知类 op：没有请求编号，结果不回传；失败只写 hilog。
function handleNotification(op: string, json: string): void {
  const request: JsonObject = parseJsonObject(json, op);
  if (op === 'imeCaret') {
    const displayId: number = intField(request, 'displayId', op);
    const visible: boolean = boolField(request, 'visible', op);
    // 收回光标时核心给的是空矩形，不需要校验宽高。
    const rect: number[] = visible ? rectField(request, 'rect', op) : [0, 0, 0, 0];
    const windowId: number = intField(request, 'windowId', op);
    if (windowId <= 0) {
      throw new Error(`${op}.windowId: 必须是正整数`);
    }
    const caret: ImeRect = { left: rect[0], top: rect[1], right: rect[2], bottom: rect[3] };
    const accepted: boolean = setImeCaret(displayId, visible ? caret : null, windowId);
    if (!accepted) {
      hilog.warn(LOG_DOMAIN, LOG_TAG, 'imeCaret：屏幕 %{public}d（windowId=%{public}d）上没有承载输入法的页面',
        displayId, windowId);
    }
    return;
  }
  if (op === 'notify') {
    const text: string = stringField(request, 'text', op);
    const level: string = stringField(request, 'level', op);
    if (level === 'error') {
      hilog.error(LOG_DOMAIN, LOG_TAG, 'notify（error）：%{public}s', text);
    } else if (level === 'info') {
      hilog.info(LOG_DOMAIN, LOG_TAG, 'notify（info）：%{public}s', text);
    } else {
      throw new Error(`notify.level: 只能是 info 或 error，收到 ${level}`);
    }
    const windowId: number | undefined = optionalIntField(request, 'windowId', op);
    showToast(text, windowId);
    return;
  }
  if (op === 'quit') {
    requestQuit();
    return;
  }
  if (op === 'cursor') {
    const style: number = intField(request, 'style', op);
    const windowId: number | undefined = optionalIntField(request, 'windowId', op);
    if (windowId !== undefined && windowId <= 0) {
      throw new Error(op + '.windowId: 必须是正整数');
    }
    applyCursor(style, windowId);
    return;
  }
  if (op === 'refreshTray') {
    refreshTrayMenu();
    return;
  }
  if (op === 'statusBar') {
    const visible: boolean = boolField(request, 'visible', op);
    const requested: string | undefined = optionalStringField(request, 'tooltip', op);
    const tooltip: string = requested === undefined ? '' : requested;
    applyStatusBar(visible, tooltip).catch((error: Object): void => {
      hilog.error(LOG_DOMAIN, LOG_TAG, 'statusBar op 失败：%{public}s', describeError(error));
    });
    return;
  }
  throw new Error(`不认识的 op：${op}`);
}

// confirm / chooseColor：只建窗并把 surface 交给 native，界面与结果都由 native 决定。
async function createDialogWindow(role: string, request: JsonObject, what: string): Promise<SnipWindow> {
  const displayId: number = intField(request, 'displayId', what);
  const rect: number[] = rectField(request, 'rect', what);
  return createFloatWindow(role, displayId, rect, false, false, what);
}

function systemFontFamilies(): string[] {
  if (!hasUiContext()) {
    throw new Error('fonts：UIContext 还没有就绪');
  }
  const families: string[] = uiContext().getFont().getSystemFontList();
  hilog.info(LOG_DOMAIN, LOG_TAG, 'fonts：系统字体 %{public}d 个', families.length);
  return families;
}

// 异步 op 的实现：成功回结果对象，失败抛出（CancelledError 带 cancelled 标记）。
// 交给系统打开一段链接（浏览器）或一个路径（文件管理器）。
async function openWithSystem(want: Want, what: string): Promise<void> {
  const context: common.UIAbilityContext = abilityContext();
  await context.startAbility(want);
  hilog.info(LOG_DOMAIN, LOG_TAG, '%{public}s 已交给系统打开', what);
}

async function runRequest(op: string, json: string): Promise<Object> {
  const request: JsonObject = parseJsonObject(json, op);
  if (op === 'permission') {
    const action: string = stringField(request, 'action', op);
    if (action === 'status') {
      const status: PermissionStatusResult = { screen: screenCaptureGranted(), pasteboard: pasteboardGranted(), recording: recordingGranted() };
      return status;
    }
    if (action === 'request') {
      const name: string = stringField(request, 'name', op);
      const settingsContext: common.UIAbilityContext | null = currentSettingsAbilityContext();
      const context: common.UIAbilityContext = settingsContext !== null ? settingsContext : abilityContext();
      if (name === 'screen') {
        if (screenCaptureGranted()) {
          await openAppPermissionPage(context);
          const granted: PermissionGrantResult = { granted: true };
          return granted;
        }
        if (await ensureScreenCapturePermission(context)) {
          const granted: PermissionGrantResult = { granted: true };
          return granted;
        }
        const granted: PermissionGrantResult = { granted: await requestPermissionOnSetting(context, SCREEN_CAPTURE_PERMISSION) };
        return granted;
      }
      if (name === 'pasteboard') {
        if (pasteboardGranted()) {
          await openAppPermissionPage(context);
          const granted: PermissionGrantResult = { granted: true };
          return granted;
        }
        if (await ensurePasteboardPermission(context)) {
          const granted: PermissionGrantResult = { granted: true };
          return granted;
        }
        const granted: PermissionGrantResult = { granted: await requestPermissionOnSetting(context, PASTEBOARD_PERMISSION) };
        return granted;
      }
      if (name === 'recording') {
        if (recordingGranted()) {
          await openAppPermissionPage(context);
          const granted: PermissionGrantResult = { granted: true };
          return granted;
        }
        // manual_settings：requestPermissionsFromUser 不适用，走 openPermissionOnSetting 引导到系统设置页。
        const granted: PermissionGrantResult = { granted: await ensureRecordingPermission(context) };
        return granted;
      }
      throw new Error(`permission.name: 不认识的权限 ${name}`);
    }
    throw new Error(`permission.action: 不支持 ${action}`);
  }
  if (op === 'openLink') {
    const url: string = stringField(request, 'url', op);
    const want: Want = { action: 'ohos.want.action.viewData', entities: ['entity.system.browsable'], uri: url };
    await openWithSystem(want, `openLink ${url}`);
    return emptyResult();
  }
  if (op === 'openPath') {
    const path: string = stringField(request, 'path', op);
    const uri: string = fileUri.getUriFromPath(path);
    const context: common.UIAbilityContext = abilityContext();
    if (fs.statSync(path).isDirectory()) {
      // 文管定位目录走 filemanager://openDirectory，路径放在 parameters.fileUri 里。
      const options: OpenLinkOptions = { appLinkingOnly: false, parameters: { 'fileUri': uri } };
      await context.openLink('filemanager://openDirectory', options);
      hilog.info(LOG_DOMAIN, LOG_TAG, 'openPath %{public}s 已交给文件管理器定位目录', path);
    } else {
      // 文件按数据类型交系统选应用，并授予这个 URI 的读写权限。
      const flags: number = wantConstant.Flags.FLAG_AUTH_READ_URI_PERMISSION | wantConstant.Flags.FLAG_AUTH_WRITE_URI_PERMISSION;
      const want: Want = { action: 'ohos.want.action.viewData', uri: uri, flags: flags };
      await openWithSystem(want, `openPath ${path}`);
    }
    return emptyResult();
  }
  if (op === 'createWindow') {
    const created: SnipWindow = await createWindowFromRequest(request, op);
    const result: WindowIdResult = { windowId: created.windowId };
    return result;
  }
  if (op === 'destroyWindow') {
    await destroyWindow(windowIdField(request, op), op);
    return emptyResult();
  }
  if (op === 'setWindowRect') {
    const windowId: number = windowIdField(request, op);
    const rect: number[] = rectField(request, 'rect', op);
    await setWindowRect(windowId, rect, op);
    return emptyResult();
  }
  if (op === 'setWindowMask') {
    const windowId: number = windowIdField(request, op);
    const rect: number[] = rectField(request, 'rect', op);
    const thickness: number = intField(request, 'maskThickness', op);
    await setWindowMask(windowId, rect, thickness);
    return emptyResult();
  }
  if (op === 'setWindowVisible') {
    const windowId: number = windowIdField(request, op);
    const visible: boolean = boolField(request, 'visible', op);
    await setWindowVisible(windowId, visible, op);
    return emptyResult();
  }
  if (op === 'setWindowTopmost') {
    const windowId: number = windowIdField(request, op);
    const topmost: boolean = boolField(request, 'topmost', op);
    await setWindowTopmost(windowId, topmost, op);
    return emptyResult();
  }
  if (op === 'setWindowTouchable') {
    const windowId: number = windowIdField(request, op);
    const touchable: boolean = boolField(request, 'touchable', op);
    await setWindowTouchable(windowId, touchable, op);
    return emptyResult();
  }
  if (op === 'savePath') {
    const requested: string | undefined = optionalStringField(request, 'suggestedName', op);
    const hostWindow: number = intField(request, 'windowId', op);
    if (hostWindow <= 0) {
      throw new Error(`${op}.windowId: 必须是正整数`);
    }
    const result: SavePathResult = await savePath(requested === undefined ? '' : requested, hostWindow);
    return result;
  }
  if (op === 'pickFolder') {
    const requested: string | undefined = optionalStringField(request, 'initialPath', op);
    const hostWindow: number = intField(request, 'windowId', op);
    if (hostWindow <= 0) {
      throw new Error(`${op}.windowId: 必须是正整数`);
    }
    const result: PickFolderResult = await pickFolder(requested === undefined ? '' : requested, hostWindow);
    return result;
  }
  if (op === 'fonts') {
    const result: FontsResult = { families: systemFontFamilies() };
    return result;
  }
  if (op === 'hotkeys') {
    const bindings: HotkeyBinding[] = bindingsFromRequest(objectListField(request, 'bindings', op), op);
    const conflicts: HotkeyConflict[] = await registerHotkeys(bindings);
    // 配置写回后语言可能变了：设置窗开着时标题跟着换。
    try {
      await refreshSettingsTitle(op);
    } catch (error) {
      hilog.warn(LOG_DOMAIN, LOG_TAG, '刷新设置窗标题失败：%{public}s', describeError(error));
    }
    // 配置写回后语言可能变了：托盘菜单文字也跟着换。
    refreshTrayMenu();
    const rows: HotkeyConflictRow[] = [];
    for (let index = 0; index < conflicts.length; index++) {
      const conflict: HotkeyConflict = conflicts[index];
      const row: HotkeyConflictRow = { slot: conflict.slot, combo: conflict.combo, owners: conflict.owners };
      rows.push(row);
    }
    const result: HotkeysResult = { conflicts: rows };
    return result;
  }
  if (op === 'confirm') {
    const created: SnipWindow = await createDialogWindow('confirm', request, op);
    const result: DialogWindowResult = { windowId: created.windowId, surfaceId: created.surfaceId };
    return result;
  }
  if (op === 'chooseColor') {
    const created: SnipWindow = await createDialogWindow('color', request, op);
    const result: DialogWindowResult = { windowId: created.windowId, surfaceId: created.surfaceId };
    return result;
  }
  throw new Error(`unknown op: ${op}`);
}

// ocr：native 的贴图文字识别把 RGBA_8888 图像交给 Core Vision Kit，返回识别出的文本。
let ocrBusy: boolean = false;

async function runOcr(json: string): Promise<string> {
  const request: JsonObject = parseJsonObject(json, 'ocr');
  const token: number = intField(request, 'token', 'ocr');
  const width: number = intField(request, 'width', 'ocr');
  const height: number = intField(request, 'height', 'ocr');
  if (width <= 0 || height <= 0) {
    throw new Error(`ocr: 图像尺寸无效 ${width}x${height}`);
  }
  if (ocrBusy) {
    throw new Error('ocr: 上一张图片还在识别');
  }
  ocrBusy = true;
  try {
    const pixels: ArrayBuffer = sniplite.ocrPixels(token);
    const size: image.Size = { width: width, height: height };
    const options: image.InitializationOptions = {
      size: size,
      srcPixelFormat: image.PixelMapFormat.RGBA_8888,
      pixelFormat: image.PixelMapFormat.RGBA_8888,
      alphaType: image.AlphaType.PREMUL,
      editable: false,
    };
    const pixelMap: image.PixelMap = image.createPixelMapSync(pixels, options);
    try {
      const initialized: boolean = await textRecognition.init();
      if (!initialized) {
        throw new Error('ocr: textRecognition.init 返回 false');
      }
      try {
        const vision: textRecognition.VisionInfo = { pixelMap: pixelMap };
        const result: textRecognition.TextRecognitionResult = await textRecognition.recognizeText(vision);
        hilog.info(LOG_DOMAIN, LOG_TAG, 'ocr：识别出 %{public}d 个字符', result.value.length);
        return result.value;
      } finally {
        await textRecognition.release();
      }
    } finally {
      await pixelMap.release();
    }
  } finally {
    ocrBusy = false;
  }
}

// qr：把 native 交来的 RGBA_8888 图像转成 NV21，交给 Scan Kit 图片识码。
let qrBusy: boolean = false;

interface Nv21Frame {
  data: Uint8Array;
  width: number;
  height: number;
}

function rgbaToNv21(pixels: ArrayBuffer, width: number, height: number): Nv21Frame {
  const evenWidth: number = width - (width % 2);
  const evenHeight: number = height - (height % 2);
  if (evenWidth <= 0 || evenHeight <= 0) {
    throw new Error(`qr: 图像尺寸无效 ${width}x${height}`);
  }
  const rgba: Uint8Array = new Uint8Array(pixels);
  const required: number = width * height * 4;
  if (rgba.length < required) {
    throw new Error(`qr: RGBA 缓冲区长度 ${rgba.length} 小于 ${width}x${height} 所需的 ${required}`);
  }
  const frame: number = evenWidth * evenHeight;
  const nv21: Uint8Array = new Uint8Array(frame + frame / 2);
  for (let y = 0; y < evenHeight; y++) {
    for (let x = 0; x < evenWidth; x++) {
      const i: number = (y * width + x) * 4;
      const r: number = rgba[i];
      const g: number = rgba[i + 1];
      const b: number = rgba[i + 2];
      nv21[y * evenWidth + x] = Math.max(0, Math.min(255, Math.round(0.299 * r + 0.587 * g + 0.114 * b)));
      if (y % 2 === 0 && x % 2 === 0) {
        const uvIndex: number = frame + (y / 2) * evenWidth + x;
        nv21[uvIndex] = Math.max(0, Math.min(255, Math.round(0.5 * r - 0.419 * g - 0.081 * b + 128)));
        nv21[uvIndex + 1] = Math.max(0, Math.min(255, Math.round(-0.169 * r - 0.331 * g + 0.5 * b + 128)));
      }
    }
  }
  const frameResult: Nv21Frame = { data: nv21, width: evenWidth, height: evenHeight };
  return frameResult;
}

async function runQr(json: string): Promise<string> {
  const request: JsonObject = parseJsonObject(json, 'qr');
  const token: number = intField(request, 'token', 'qr');
  const width: number = intField(request, 'width', 'qr');
  const height: number = intField(request, 'height', 'qr');
  if (width <= 0 || height <= 0) {
    throw new Error(`qr: 图像尺寸无效 ${width}x${height}`);
  }
  if (qrBusy) {
    throw new Error('qr: 上一张图片还在识别');
  }
  qrBusy = true;
  try {
    const pixels: ArrayBuffer = sniplite.ocrPixels(token);
    const frame: Nv21Frame = rgbaToNv21(pixels, width, height);
    const image: detectBarcode.ByteImage = {
      byteBuffer: frame.data.buffer as ArrayBuffer,
      width: frame.width,
      height: frame.height,
      format: detectBarcode.ImageFormat.NV21,
    };
    const options: scanBarcode.ScanOptions = {
      scanTypes: [scanCore.ScanType.ALL],
      enableMultiMode: true,
    };
    const result: detectBarcode.DetectResult = await detectBarcode.decodeImage(image, options);
    if (result.scanResults.length === 0) {
      throw new Error('qr: 没有识别到二维码');
    }
    hilog.info(LOG_DOMAIN, LOG_TAG, 'qr：识别到 %{public}d 个码', result.scanResults.length);
    return result.scanResults[0].originalValue;
  } finally {
    qrBusy = false;
  }
}

// 交给 native 的 host 对象调用的入口。请求编号 0 表示发起方不需要结果（通知类 op，或
// 不关心成败的窗口操作）；正整数表示异步 op，完成或失败时用 hostResult 回复。
export function dispatchHostOp(op: string, json: string, id: number): void {
  if (isNotification(op)) {
    if (id !== 0) {
      hilog.warn(LOG_DOMAIN, LOG_TAG, '通知类 op %{public}s 收到了请求编号 %{public}d，按通知处理', op, id);
    }
    try {
      handleNotification(op, json);
    } catch (error) {
      hilog.error(LOG_DOMAIN, LOG_TAG, '通知类 op %{public}s 处理失败：%{public}s', op, describeError(error));
    }
    return;
  }
  if (op === 'ocr') {
    // 识别结果是纯文本，直接作为 hostResult 的 json 交回 native。
    runOcr(json).then((text: string): void => {
      if (id > 0) {
        answer(id, true, text);
      }
    }).catch((error: Object): void => {
      const text: string = describeError(error);
      hilog.error(LOG_DOMAIN, LOG_TAG, 'op ocr（id=%{public}d）失败：%{public}s', id, text);
      if (id > 0) {
        answer(id, false, text);
      }
    });
    return;
  }
  if (op === 'qr') {
    runQr(json).then((text: string): void => {
      if (id > 0) {
        answer(id, true, text);
      }
    }).catch((error: Object): void => {
      const text: string = describeError(error);
      hilog.error(LOG_DOMAIN, LOG_TAG, 'op qr（id=%{public}d）失败：%{public}s', id, text);
      if (id > 0) {
        answer(id, false, text);
      }
    });
    return;
  }
  runRequest(op, json).then((result: Object): void => {
    if (id > 0) {
      answer(id, true, JSON.stringify(result));
    }
  }).catch((error: Object): void => {
    const cancelled: boolean = error instanceof CancelledError;
    const text: string = describeError(error);
    hilog.error(LOG_DOMAIN, LOG_TAG, 'op %{public}s（id=%{public}d）失败：%{public}s', op, id, text);
    if (id > 0) {
      const failure: ErrorResult = cancelled ? { error: text, cancelled: true } : { error: text };
      answer(id, false, JSON.stringify(failure));
    }
  });
}
