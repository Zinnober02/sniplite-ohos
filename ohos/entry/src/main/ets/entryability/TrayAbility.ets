import { AbilityConstant, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { LOG_DOMAIN, LOG_TAG, describeError } from '../common/log';
import { forgetMainWindow, setAbilityContext, setWindowStage } from '../common/appState';
import { clearMainWindow } from '../common/windowStore';

// 常驻入口：窗口不进 Dock，从最小化开始，托盘图标与全局快捷键由这个窗口的页面维持。
export default class TrayAbility extends UIAbility {
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    try {
      this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    } catch (error) {
      hilog.error(LOG_DOMAIN, LOG_TAG, '设置颜色模式失败：%{public}s', describeError(error));
    }
    setAbilityContext(this.context);
    hilog.info(LOG_DOMAIN, LOG_TAG, 'TrayAbility onCreate');
  }

  onDestroy(): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, 'TrayAbility onDestroy');
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    setWindowStage(windowStage);
    windowStage.loadContent('pages/Index', (error) => {
      if (error.code) {
        hilog.error(LOG_DOMAIN, LOG_TAG, '主页面加载失败：%{public}s', JSON.stringify(error));
        return;
      }
      hilog.info(LOG_DOMAIN, LOG_TAG, '主页面已加载');
    });
  }

  onWindowStageDestroy(): void {
    clearMainWindow();
    forgetMainWindow();
    hilog.info(LOG_DOMAIN, LOG_TAG, 'TrayAbility onWindowStageDestroy');
  }

  onForeground(): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, 'TrayAbility onForeground');
  }

  onBackground(): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, 'TrayAbility onBackground');
  }
}
