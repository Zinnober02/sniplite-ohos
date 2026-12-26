// CUSTOM_SCREEN_CAPTURE 是 normal 级、user_grant 权限：启动时先看是否已经授予，没授予就申请一次。
// READ_PASTEBOARD 由 ACL 调试 profile 放行并在 module.json5 声明；其他受限权限在拿到 ACL 之前不声明。

import { PermissionRequestResult, Permissions, Want, abilityAccessCtrl, bundleManager, common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LOG_DOMAIN, LOG_TAG, describeError } from './log';

export const SCREEN_CAPTURE_PERMISSION: Permissions = 'ohos.permission.CUSTOM_SCREEN_CAPTURE';
export const PASTEBOARD_PERMISSION: Permissions = 'ohos.permission.READ_PASTEBOARD';

function queryGrant(permission: Permissions): abilityAccessCtrl.GrantStatus {
  const flags: number = bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION;
  const tokenId: number = bundleManager.getBundleInfoForSelfSync(flags).appInfo.accessTokenId;
  const atManager: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();
  return atManager.checkAccessTokenSync(tokenId, permission);
}

// 同步查询抓屏权限是否已授予，不发申请（启动流程授权由入口 Ability 在可见窗口上完成）。
export function screenCaptureGranted(): boolean {
  try {
    return queryGrant(SCREEN_CAPTURE_PERMISSION) === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
  } catch (error) {
    hilog.warn(LOG_DOMAIN, LOG_TAG, '查权限 %{public}s 状态失败：%{public}s', SCREEN_CAPTURE_PERMISSION, describeError(error));
    return false;
  }
}

// 同步查询剪贴板读取权限是否已授予。
export function pasteboardGranted(): boolean {
  try {
    return queryGrant(PASTEBOARD_PERMISSION) === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
  } catch (error) {
    hilog.warn(LOG_DOMAIN, LOG_TAG, '查权限 %{public}s 状态失败：%{public}s', PASTEBOARD_PERMISSION, describeError(error));
    return false;
  }
}

// 剪贴板读取是 user_grant 权限：未授予时申请一次，被拒只记 WARN，贴剪贴板不可用。
export async function ensurePasteboardPermission(context: common.UIAbilityContext): Promise<boolean> {
  const permission: Permissions = PASTEBOARD_PERMISSION;
  try {
    if (queryGrant(permission) === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED) {
      hilog.info(LOG_DOMAIN, LOG_TAG, '权限 %{public}s 已经授予', permission);
      return true;
    }
    hilog.info(LOG_DOMAIN, LOG_TAG, '权限 %{public}s 还没有授予，向用户申请', permission);
  } catch (error) {
    hilog.warn(LOG_DOMAIN, LOG_TAG, '查权限 %{public}s 状态失败，直接申请：%{public}s', permission, describeError(error));
  }
  try {
    const atManager: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();
    const result: PermissionRequestResult = await atManager.requestPermissionsFromUser(context, [permission]);
    const granted: number = result.authResults.length > 0 ? result.authResults[0] : -1;
    if (granted === 0) {
      hilog.info(LOG_DOMAIN, LOG_TAG, '权限 %{public}s 已授予', permission);
      return true;
    }
    hilog.warn(LOG_DOMAIN, LOG_TAG, '权限 %{public}s 未授予（authResult=%{public}d）：贴剪贴板不可用', permission, granted);
    return false;
  } catch (error) {
    hilog.error(LOG_DOMAIN, LOG_TAG, '申请权限 %{public}s 失败：%{public}s', permission, describeError(error));
    return false;
  }
}

// user_grant 权限被拒后，用系统权限设置对话框再次引导用户授权。
export async function requestPermissionOnSetting(context: common.UIAbilityContext, permission: Permissions): Promise<boolean> {
  const atManager: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();
  const statuses: abilityAccessCtrl.GrantStatus[] = await atManager.requestPermissionOnSetting(context, [permission]);
  return statuses.length > 0 && statuses[0] === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
}

// 打开系统设置里的应用详情页；系统设置不支持按单个 user_grant 权限直达。
export async function openAppPermissionPage(context: common.UIAbilityContext): Promise<void> {
  const want: Want = {
    bundleName: 'com.huawei.hmos.settings',
    abilityName: 'com.huawei.hmos.settings.MainAbility',
    uri: 'application_info_entry',
    parameters: { pushParams: 'com.zinnober.shiying' },
  };
  await context.startAbility(want);
}

// 返回最终是否已授予。查询失败时直接申请；申请被拒只记 WARN，抓屏相关功能不可用。
export async function ensureScreenCapturePermission(context: common.UIAbilityContext): Promise<boolean> {
  const permission: Permissions = SCREEN_CAPTURE_PERMISSION;
  try {
    const state: abilityAccessCtrl.GrantStatus = queryGrant(permission);
    if (state === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED) {
      hilog.info(LOG_DOMAIN, LOG_TAG, '权限 %{public}s 已经授予', permission);
      return true;
    }
    hilog.info(LOG_DOMAIN, LOG_TAG, '权限 %{public}s 还没有授予，向用户申请', permission);
  } catch (error) {
    hilog.warn(LOG_DOMAIN, LOG_TAG, '查权限 %{public}s 状态失败，直接申请：%{public}s', permission, describeError(error));
  }
  try {
    const atManager: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();
    const result: PermissionRequestResult = await atManager.requestPermissionsFromUser(context, [permission]);
    const authResults: number[] = result.authResults;
    const granted: number = authResults.length > 0 ? authResults[0] : -1;
    if (granted === 0) {
      hilog.info(LOG_DOMAIN, LOG_TAG, '权限 %{public}s 已授予', permission);
      return true;
    }
    hilog.warn(LOG_DOMAIN, LOG_TAG,
      '权限 %{public}s 未授予（authResult=%{public}d）：抓屏、窗口列表与窗口截图不可用',
      permission, granted);
    return false;
  } catch (error) {
    hilog.error(LOG_DOMAIN, LOG_TAG, '申请权限 %{public}s 失败：%{public}s', permission, describeError(error));
    return false;
  }
}
