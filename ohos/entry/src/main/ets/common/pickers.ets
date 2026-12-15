// 文件与目录选择器：savePath 交出 native 可写的 fd，pickFolder 交出已授权的真实路径。

import { common } from '@kit.AbilityKit';
import { fileIo as fs, fileShare, fileUri, picker } from '@kit.CoreFileKit';
import { window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LOG_DOMAIN, LOG_TAG, describeError } from './log';
import { abilityContext } from './appState';
import { dialogHostWindow } from './windowStore';
import { CancelledError, PickFolderResult, SavePathResult } from './protocol';

const FOLDER_AUTHORIZATION: string = 'SystemCapability.FileManagement.AppFileService.FolderAuthorization';

function readWriteMode(): number {
  return fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE;
}

function directoryMode(): number {
  return readWriteMode() | fileShare.OperationMode.CREATE_MODE |
    fileShare.OperationMode.DELETE_MODE | fileShare.OperationMode.RENAME_MODE;
}

// 选择器显示在发起请求的窗口里：设置窗开着就挂在设置窗上，否则用主窗口，都没有时不给窗口。
function makePicker(context: common.UIAbilityContext): picker.DocumentViewPicker {
  const own: window.Window | null = dialogHostWindow();
  if (own === null) {
    return new picker.DocumentViewPicker(context);
  }
  return new picker.DocumentViewPicker(context, own);
}

// 保存对话框只允许 suggestedName 的那个扩展名：native 按 suggestedName 的扩展名编码，
// 用户在对话框里把后缀改掉以后，编码格式与文件后缀就对不上了。
function suffixChoicesOf(suggestedName: string): string[] {
  const dot: number = suggestedName.lastIndexOf('.');
  if (dot <= 0 || dot === suggestedName.length - 1) {
    return [];
  }
  const lower: string = suggestedName.substring(dot).toLowerCase();
  if (lower === '.png') {
    return ['图片(.png)|.png'];
  }
  if (lower === '.jpg' || lower === '.jpeg') {
    return ['图片(.jpg)|.jpg'];
  }
  if (lower === '.bmp') {
    return ['图片(.bmp)|.bmp'];
  }
  if (lower === '.gif') {
    return ['图片(.gif)|.gif'];
  }
  if (lower === '.mp4') {
    return ['视频(.mp4)|.mp4'];
  }
  return [lower];
}

// savePath：用保存 picker 建出目标文件，打开成可读写的 fd 交给 native；用户取消抛 CancelledError。
export async function savePath(suggestedName: string): Promise<SavePathResult> {
  const context: common.UIAbilityContext = abilityContext();
  const options: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
  if (suggestedName.length > 0) {
    options.newFileNames = [suggestedName];
    const choices: string[] = suffixChoicesOf(suggestedName);
    if (choices.length > 0) {
      options.fileSuffixChoices = choices;
    }
  }
  let uris: string[] = [];
  try {
    uris = await makePicker(context).save(options);
  } catch (error) {
    throw new Error(`保存对话框失败：${describeError(error)}`);
  }
  if (uris.length === 0) {
    throw new CancelledError('用户取消了保存对话框');
  }
  const uri: string = uris[0];
  // 目标文件可能还没被文档提供方创建，打开时带 CREATE；写与关闭归 native。
  const file: fs.File = fs.openSync(uri, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE);
  const result: SavePathResult = { fd: file.fd, uri: uri };
  hilog.info(LOG_DOMAIN, LOG_TAG, 'savePath：%{public}s → fd=%{public}d', uri, file.fd);
  return result;
}

// 申请目录的持久化授权并立即激活；失败抛错，调用方写明原因。
async function grantFolder(uri: string): Promise<void> {
  if (!canIUse(FOLDER_AUTHORIZATION)) {
    throw new Error(`本机没有 ${FOLDER_AUTHORIZATION}，无法持久化目录授权`);
  }
  let mode: number = directoryMode();
  try {
    await fileShare.persistPermission([{ uri: uri, operationMode: mode }]);
  } catch (error) {
    hilog.warn(LOG_DOMAIN, LOG_TAG, '选定目录 %{public}s 没有拿到完整模式（%{public}s）；退回只读写', uri, describeError(error));
    mode = readWriteMode();
    try {
      await fileShare.persistPermission([{ uri: uri, operationMode: mode }]);
    } catch (retryError) {
      throw new Error(`目录授权持久化失败：${describeError(retryError)}`);
    }
  }
  try {
    await fileShare.activatePermission([{ uri: uri, operationMode: mode }]);
  } catch (error) {
    throw new Error(`目录授权激活失败：${describeError(error)}`);
  }
  hilog.info(LOG_DOMAIN, LOG_TAG, '目录授权已激活：%{public}s（mode=%{public}d）', uri, mode);
}

// pickFolder：目录选择器 → 持久化授权 → 授权 URI 换算成真实路径。
export async function pickFolder(initialPath: string): Promise<PickFolderResult> {
  const context: common.UIAbilityContext = abilityContext();
  const options: picker.DocumentSelectOptions = new picker.DocumentSelectOptions();
  options.selectMode = picker.DocumentSelectMode.FOLDER;
  options.maxSelectNumber = 1;
  options.authMode = false;
  if (initialPath.length > 0) {
    let initialUri: string = '';
    try {
      initialUri = fileUri.getUriFromPath(initialPath);
    } catch (error) {
      hilog.warn(LOG_DOMAIN, LOG_TAG, 'pickFolder：初始目录 %{public}s 不能换成 URI：%{public}s', initialPath, describeError(error));
    }
    // 初始目录用 defaultFilePathUri 给，authMode 保持 false（常规文件管理界面）：
    // authMode 为 true 时系统拉起的是文管授权界面，只会停在指定目录申请授权，无法自由浏览。
    if (initialUri.startsWith('file://docs')) {
      options.defaultFilePathUri = initialUri;
    } else if (initialUri.length > 0) {
      hilog.warn(LOG_DOMAIN, LOG_TAG, 'pickFolder：初始目录 %{public}s 不在文档挂载点下（%{public}s），选择器从默认位置打开',
        initialPath, initialUri);
    }
  }
  let uris: string[] = [];
  try {
    uris = await makePicker(context).select(options);
  } catch (error) {
    throw new Error(`目录选择器失败：${describeError(error)}`);
  }
  if (uris.length === 0) {
    throw new CancelledError('用户取消了目录选择');
  }
  const uri: string = uris[0];
  await grantFolder(uri);
  const path: string = new fileUri.FileUri(uri).path;
  if (path.length === 0) {
    throw new Error(`目录 ${uri} 换算不出真实路径`);
  }
  const result: PickFolderResult = { path: path };
  hilog.info(LOG_DOMAIN, LOG_TAG, 'pickFolder：%{public}s → %{public}s', uri, path);
  return result;
}
