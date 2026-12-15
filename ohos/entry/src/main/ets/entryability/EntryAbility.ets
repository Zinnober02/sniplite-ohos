import { AbilityConstant, ConfigurationConstant, PermissionRequestResult, Permissions, UIAbility, Want, abilityAccessCtrl, common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { LOG_DOMAIN, LOG_TAG, describeError } from '../common/log';
import { forgetMainWindow, requestAction, setAbilityContext, setWindowStage } from '../common/appState';
import { clearMainWindow } from '../common/windowStore';

// 抓屏相关的权限是 normal 级、user_grant：声明之后要在运行时申请。
// 受限权限（SYSTEM_FLOAT_WINDOW 等）在拿到带 ACL 的 profile 之前不在 module.json5 里声明。
const SCREEN_CAPTURE_PERMISSION: Permissions = 'ohos.permission.CUSTOM_SCREEN_CAPTURE';

// 托盘面板跑在独立的扩展进程里，它靠启动 EntryAbility 的 want 参数把动作编号带回主进程。
function dispatchWantAction(want: Want): void {
  const parameters: Record<string, Object> | undefined = want.parameters;
  if (parameters === undefined) {
    return;
  }
  const raw: Object | undefined = parameters['snipliteAction'];
  if (raw === undefined) {
    return;
  }
  if (typeof raw !== 'number' || !Number.isInteger(raw as number)) {
    hilog.warn(LOG_DOMAIN, LOG_TAG, 'want 参数 snipliteAction 不是整数，忽略');
    return;
  }
  const command: number = raw as number;
  hilog.info(LOG_DOMAIN, LOG_TAG, '托盘面板请求动作 %{public}d', command);
  requestAction(command);
}

async function requestScreenCapturePermission(context: common.UIAbilityContext): Promise<void> {
  const manager: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();
  try {
    const result: PermissionRequestResult =
      await manager.requestPermissionsFromUser(context, [SCREEN_CAPTURE_PERMISSION]);
    const authResults: number[] = result.authResults;
    const granted: number = authResults.length > 0 ? authResults[0] : -1;
    if (granted === 0) {
      hilog.info(LOG_DOMAIN, LOG_TAG, '权限 %{public}s 已授予', SCREEN_CAPTURE_PERMISSION);
    } else {
      hilog.warn(LOG_DOMAIN, LOG_TAG,
        '权限 %{public}s 未授予（authResult=%{public}d）：抓屏、窗口列表与窗口截图不可用',
        SCREEN_CAPTURE_PERMISSION, granted);
    }
  } catch (error) {
    hilog.error(LOG_DOMAIN, LOG_TAG, '申请权限 %{public}s 失败：%{public}s',
      SCREEN_CAPTURE_PERMISSION, describeError(error));
  }
}

export default class EntryAbility extends UIAbility {
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    try {
      this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    } catch (error) {
      hilog.error(LOG_DOMAIN, LOG_TAG, '设置颜色模式失败：%{public}s', describeError(error));
    }
    setAbilityContext(this.context);
    hilog.info(LOG_DOMAIN, LOG_TAG, 'EntryAbility onCreate');
    dispatchWantAction(want);
  }

  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, 'EntryAbility onNewWant');
    dispatchWantAction(want);
  }

  onDestroy(): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, 'EntryAbility onDestroy');
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    setWindowStage(windowStage);
    windowStage.loadContent('pages/Index', (error) => {
      if (error.code) {
        hilog.error(LOG_DOMAIN, LOG_TAG, '主页面加载失败：%{public}s', JSON.stringify(error));
        return;
      }
      hilog.info(LOG_DOMAIN, LOG_TAG, '主页面已加载');
      requestScreenCapturePermission(this.context);
    });
  }

  onWindowStageDestroy(): void {
    clearMainWindow();
    forgetMainWindow();
    hilog.info(LOG_DOMAIN, LOG_TAG, 'EntryAbility onWindowStageDestroy');
  }

  onForeground(): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, 'EntryAbility onForeground');
  }

  onBackground(): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, 'EntryAbility onBackground');
  }
}
