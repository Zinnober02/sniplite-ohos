import { AbilityConstant, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { LOG_DOMAIN, LOG_TAG, describeError } from '../common/log';
import { forgetMainWindow, requestAction, setAbilityContext, setWindowStage } from '../common/appState';
import { clearMainWindow } from '../common/windowStore';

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
      // 权限申请、隐藏主窗口与启动提示由主页面按顺序完成（要先申请权限再提示）。
      hilog.info(LOG_DOMAIN, LOG_TAG, '主页面已加载');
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
