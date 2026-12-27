// 文件与目录选择器：savePath 交出 native 可写的 fd，pickFolder 交出已授权的真实路径。

import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { fileIo as fs, fileShare, fileUri, picker } from '@kit.CoreFileKit';
import { window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LOG_DOMAIN, LOG_TAG, describeError } from './log';
import { abilityContext } from './appState';
import { dialogHostWindow } from './windowStore';
import { CancelledError, PickFolderResult, SavePathResult } from './protocol';

const FOLDER_AUTHORIZATION: string = 'SystemCapability.FileManagement.AppFileService.FolderAuthorization';

// 持久化授权要应用自己记下 URI 与模式，应用或设备重启后逐个激活才能继续访问。
const GRANT_STORE: string = 'sniplite_grants';
const GRANT_KEY: string = 'policies';
const LAST_SAVE_DIR_KEY: string = 'last_save_dir';

interface StoredPolicy {
  uri: string;
  operationMode: number;
}

// savePath 的答复在 fd/uri 之外带上 native 需要的后缀与目录信息。
interface SavePathResultWithSuffix extends SavePathResult {
  suffixIndex: number;
  suffix: string;
  directory: string;
}

async function readLastSaveDir(context: common.UIAbilityContext): Promise<string> {
  const store = await preferences.getPreferences(context, { name: GRANT_STORE });
  return await store.get(LAST_SAVE_DIR_KEY, '') as string;
}

async function saveLastSaveDir(context: common.UIAbilityContext, directory: string): Promise<void> {
  const store = await preferences.getPreferences(context, { name: GRANT_STORE });
  await store.put(LAST_SAVE_DIR_KEY, directory);
  await store.flush();
}

async function readStoredPolicies(context: common.UIAbilityContext): Promise<StoredPolicy[]> {
  const store = await preferences.getPreferences(context, { name: GRANT_STORE });
  const raw: string = await store.get(GRANT_KEY, '[]') as string;
  if (raw.length === 0) {
    return [];
  }
  return JSON.parse(raw) as StoredPolicy[];
}

async function savePolicy(context: common.UIAbilityContext, uri: string, mode: number): Promise<void> {
  const store = await preferences.getPreferences(context, { name: GRANT_STORE });
  let list: StoredPolicy[] = [];
  try {
    list = await readStoredPolicies(context);
  } catch (error) {
    hilog.error(LOG_DOMAIN, LOG_TAG, '读取已保存的目录授权失败：%{public}s', describeError(error));
  }
  let replaced: boolean = false;
  for (const item of list) {
    if (item.uri === uri) {
      item.operationMode = mode;
      replaced = true;
    }
  }
  if (!replaced) {
    list.push({ uri: uri, operationMode: mode });
  }
  await store.put(GRANT_KEY, JSON.stringify(list));
  await store.flush();
}

// 每次启动、核心读配置之前调用：把上次持久化的目录授权激活进本次进程。
export async function activatePersistedGrants(context: common.UIAbilityContext): Promise<void> {
  if (!canIUse(FOLDER_AUTHORIZATION)) {
    hilog.warn(LOG_DOMAIN, LOG_TAG, '本机没有 %{public}s，跳过目录授权激活', FOLDER_AUTHORIZATION);
    return;
  }
  let list: StoredPolicy[] = [];
  try {
    list = await readStoredPolicies(context);
  } catch (error) {
    hilog.error(LOG_DOMAIN, LOG_TAG, '读取已保存的目录授权失败：%{public}s', describeError(error));
    return;
  }
  if (list.length === 0) {
    return;
  }
  // 逐项激活：一条失效授权不应拖累其它目录，失效项从保存的策略里移除。
  const kept: StoredPolicy[] = [];
  for (const item of list) {
    try {
      await fileShare.activatePermission([{ uri: item.uri, operationMode: item.operationMode }]);
      kept.push(item);
    } catch (error) {
      hilog.warn(LOG_DOMAIN, LOG_TAG, '目录授权无法再激活，已丢弃：%{public}s', describeError(error));
    }
  }
  if (kept.length > 0) {
    hilog.info(LOG_DOMAIN, LOG_TAG, '已激活 %{public}d 个持久化目录授权', kept.length);
  }
  if (kept.length !== list.length) {
    try {
      const store = await preferences.getPreferences(context, { name: GRANT_STORE });
      await store.put(GRANT_KEY, JSON.stringify(kept));
      await store.flush();
      hilog.info(LOG_DOMAIN, LOG_TAG, '已移除 %{public}d 条失效的目录授权', list.length - kept.length);
    } catch (error) {
      hilog.warn(LOG_DOMAIN, LOG_TAG, '保存清理后的目录授权失败：%{public}s', describeError(error));
    }
  }
}

function readWriteMode(): number {
  return fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE;
}

function directoryMode(): number {
  return readWriteMode() | fileShare.OperationMode.CREATE_MODE |
    fileShare.OperationMode.DELETE_MODE | fileShare.OperationMode.RENAME_MODE;
}

// 选择器显示在请求指定的宿主窗口里；宿主窗口必须有效，不做无窗口回退。
function makePicker(context: common.UIAbilityContext, windowId: number): picker.DocumentViewPicker {
  const own: window.Window = dialogHostWindow(windowId);
  return new picker.DocumentViewPicker(context, own);
}

// 图片另存为给出 PNG/JPEG 两个选项，其它类型保持 suggestedName 的单个后缀。
function suffixChoicesOf(suggestedName: string): string[] {
  const dot: number = suggestedName.lastIndexOf('.');
  if (dot <= 0 || dot === suggestedName.length - 1) {
    return [];
  }
  const lower: string = suggestedName.substring(dot).toLowerCase();
  if (lower === '.png' || lower === '.jpg' || lower === '.jpeg') {
    return ['图片(.png)|.png', '图片(.jpg)|.jpg'];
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

function suffixFromChoice(choice: string): string {
  const bar: number = choice.lastIndexOf('|');
  const raw: string = bar >= 0 ? choice.substring(bar + 1) : choice;
  const dot: number = raw.lastIndexOf('.');
  return (dot >= 0 ? raw.substring(dot + 1) : raw).toLowerCase();
}

function suffixFromUri(uri: string): string {
  const tail: string = uri.split('?')[0].split('#')[0];
  const slash: number = tail.lastIndexOf('/');
  const base: string = slash >= 0 ? tail.substring(slash + 1) : tail;
  const dot: number = base.lastIndexOf('.');
  return dot >= 0 ? base.substring(dot + 1).toLowerCase() : '';
}

// 把文件 URI 换算成目录路径；非文档 URI 换算失败时返回空串。
function directoryOfUri(uri: string): string {
  try {
    const path: string = new fileUri.FileUri(uri).path;
    const slash: number = path.lastIndexOf('/');
    return slash > 0 ? path.substring(0, slash) : '';
  } catch (error) {
    hilog.warn(LOG_DOMAIN, LOG_TAG, 'savePath：%{public}s 换算不出目录：%{public}s', uri, describeError(error));
    return '';
  }
}

// savePath：用保存 picker 建出目标文件，打开成可读写的 fd 交给 native；用户取消抛 CancelledError。
export async function savePath(suggestedName: string, windowId: number): Promise<SavePathResult> {
  const context: common.UIAbilityContext = abilityContext();
  const options: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
  let lastDir: string = '';
  try {
    lastDir = await readLastSaveDir(context);
  } catch (error) {
    hilog.warn(LOG_DOMAIN, LOG_TAG, 'savePath：读取上次保存目录失败：%{public}s', describeError(error));
  }
  if (lastDir.length > 0) {
    try {
      const lastUri: string = fileUri.getUriFromPath(lastDir);
      if (lastUri.startsWith('file://docs')) {
        options.defaultFilePathUri = lastUri;
      }
    } catch (error) {
      hilog.warn(LOG_DOMAIN, LOG_TAG, 'savePath：上次保存目录 %{public}s 不能换成 URI：%{public}s', lastDir, describeError(error));
    }
  }
  let choices: string[] = [];
  if (suggestedName.length > 0) {
    options.newFileNames = [suggestedName];
    choices = suffixChoicesOf(suggestedName);
    if (choices.length > 0) {
      options.fileSuffixChoices = choices;
    }
  }
  let uris: string[] = [];
  const chooser: picker.DocumentViewPicker = makePicker(context, windowId);
  try {
    uris = await chooser.save(options);
  } catch (error) {
    throw new Error(`保存对话框失败：${describeError(error)}`);
  }
  if (uris.length === 0) {
    throw new CancelledError('用户取消了保存对话框');
  }
  const uri: string = uris[0];
  const selected: number = choices.length > 0 ? chooser.getSelectedIndex() : -1;
  let suffix: string = '';
  if (selected >= 0 && selected < choices.length) {
    suffix = suffixFromChoice(choices[selected]);
  } else {
    suffix = suffixFromUri(uri);
  }
  // 目标文件可能还没被文档提供方创建，打开时带 CREATE；写与关闭归 native。
  const file: fs.File = fs.openSync(uri, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE);
  const directory: string = directoryOfUri(uri);
  if (directory.length > 0) {
    try {
      await saveLastSaveDir(context, directory);
    } catch (error) {
      hilog.warn(LOG_DOMAIN, LOG_TAG, 'savePath：记录上次保存目录失败：%{public}s', describeError(error));
    }
  }
  const result: SavePathResultWithSuffix = {
    fd: file.fd,
    uri: uri,
    suffixIndex: selected,
    suffix: suffix,
    directory: directory,
  };
  hilog.info(LOG_DOMAIN, LOG_TAG, 'savePath：%{public}s → fd=%{public}d 后缀=%{public}s 目录=%{public}s',
    uri, file.fd, suffix, directory);
  return result;
}

// 申请目录的持久化授权并立即激活，同时记下 URI 与模式供下次启动激活；失败抛错，调用方写明原因。
async function grantFolder(context: common.UIAbilityContext, uri: string): Promise<void> {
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
  await savePolicy(context, uri, mode);
  hilog.info(LOG_DOMAIN, LOG_TAG, '目录授权已激活：%{public}s（mode=%{public}d）', uri, mode);
}

// pickFolder：目录选择器 → 持久化授权 → 授权 URI 换算成真实路径。
export async function pickFolder(initialPath: string, windowId: number): Promise<PickFolderResult> {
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
    uris = await makePicker(context, windowId).select(options);
  } catch (error) {
    throw new Error(`目录选择器失败：${describeError(error)}`);
  }
  if (uris.length === 0) {
    throw new CancelledError('用户取消了目录选择');
  }
  const uri: string = uris[0];
  await grantFolder(context, uri);
  const path: string = new fileUri.FileUri(uri).path;
  if (path.length === 0) {
    throw new Error(`目录 ${uri} 换算不出真实路径`);
  }
  const result: PickFolderResult = { path: path };
  hilog.info(LOG_DOMAIN, LOG_TAG, 'pickFolder：%{public}s → %{public}s', uri, path);
  return result;
}
