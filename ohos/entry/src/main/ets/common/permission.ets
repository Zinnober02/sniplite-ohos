// CUSTOM_SCREEN_CAPTURE 是 normal 级、user_grant 权限：启动时先看是否已经授予，没授予就申请一次。
// 受限权限（CONTROL_DEVICE、READ_PASTEBOARD、CUSTOM_SCREEN_RECORDING）在拿到带 ACL 的 profile 之前不在 module.json5 里声明。

import { PermissionRequestResult, Permissions, abilityAccessCtrl, bundleManager, common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LOG_DOMAIN, LOG_TAG, describeError } from './log';

export const SCREEN_CAPTURE_PERMISSION: Permissions = 'ohos.permission.CUSTOM_SCREEN_CAPTURE';

// 同步查询抓屏权限是否已授予，不发申请（启动流程授权由入口 Ability 在可见窗口上完成）。
export function screenCaptureGranted(): boolean {
  try {
    const flags: number = bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION;
    const tokenId: number = bundleManager.getBundleInfoForSelfSync(flags).appInfo.accessTokenId;
    const atManager: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();
    return atManager.checkAccessTokenSync(tokenId, SCREEN_CAPTURE_PERMISSION) === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
  } catch (error) {
    hilog.warn(LOG_DOMAIN, LOG_TAG, '查权限 %{public}s 状态失败：%{public}s', SCREEN_CAPTURE_PERMISSION, describeError(error));
    return false;
  }
}

// 返回最终是否已授予。查询失败时直接申请；申请被拒只记 WARN，抓屏相关功能不可用。
export async function ensureScreenCapturePermission(context: common.UIAbilityContext): Promise<boolean> {
  const permission: Permissions = SCREEN_CAPTURE_PERMISSION;
  try {
    const flags: number = bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION;
    const tokenId: number = bundleManager.getBundleInfoForSelfSync(flags).appInfo.accessTokenId;
    const atManager: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();
    const state: abilityAccessCtrl.GrantStatus = atManager.checkAccessTokenSync(tokenId, permission);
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
