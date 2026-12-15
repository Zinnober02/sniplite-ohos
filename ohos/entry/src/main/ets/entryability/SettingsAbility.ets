import { AbilityConstant, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { LOG_DOMAIN, LOG_TAG, describeError } from '../common/log';
import { registerSettingsAbility, settingsWindowFailed, settingsWindowReady } from '../common/windowStore';

// 设置窗的宿主：独立 Ability 的主窗口在打开期间出现在 Dock（任务栏）里，关闭后消失；
// 窗口内容与其他窗口一样由 FloatWindow 页面交出节点槽位，native 自绘。
export default class SettingsAbility extends UIAbility {
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    try {
      this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    } catch (error) {
      hilog.error(LOG_DOMAIN, LOG_TAG, '设置颜色模式失败：%{public}s', describeError(error));
    }
    registerSettingsAbility(this.context);
    hilog.info(LOG_DOMAIN, LOG_TAG, 'SettingsAbility onCreate');
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    try {
      const main: window.Window = windowStage.getMainWindowSync();
      settingsWindowReady(main);
      hilog.info(LOG_DOMAIN, LOG_TAG, 'SettingsAbility 主窗口 %{public}d 已就绪', main.getWindowProperties().id);
    } catch (error) {
      const reason: string = describeError(error);
      hilog.error(LOG_DOMAIN, LOG_TAG, 'SettingsAbility 取主窗口失败：%{public}s', reason);
      settingsWindowFailed(reason);
    }
  }

  onWindowStageDestroy(): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, 'SettingsAbility onWindowStageDestroy');
  }

  onDestroy(): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, 'SettingsAbility onDestroy');
  }
}
