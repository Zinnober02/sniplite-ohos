import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { LOG_DOMAIN, LOG_TAG, describeError } from '../common/log';
import { floatWindowFailed, floatWindowReady } from '../common/windowStore';

// 辅助窗口（覆盖窗、贴图、录屏控制条、长截图工具栏/预览条）的宿主：multiton 启动，
// 每个窗口是一个 Ability 主窗口；启动时关掉打开动画与启动窗，显示前由建窗方配置好。
// 用主窗口配合 WINDOW_TOPMOST 权限可以保持在其他应用窗口上方。
export default class FloatAbility extends UIAbility {
  private requestId: number = 0;

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    const parameters: Record<string, Object> | undefined = want.parameters;
    const raw: Object | undefined = parameters === undefined ? undefined : parameters['snipliteWindowRequest'];
    if (typeof raw !== 'number' || !Number.isInteger(raw as number) || (raw as number) <= 0) {
      hilog.error(LOG_DOMAIN, LOG_TAG, 'FloatAbility 缺少窗口请求编号：%{public}s', JSON.stringify(parameters));
      return;
    }
    this.requestId = raw as number;
    hilog.info(LOG_DOMAIN, LOG_TAG, 'FloatAbility onCreate 请求 %{public}d', this.requestId);
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    if (this.requestId === 0) {
      return;
    }
    try {
      const main: window.Window = windowStage.getMainWindowSync();
      floatWindowReady(this.requestId, main, this.context);
      hilog.info(LOG_DOMAIN, LOG_TAG, 'FloatAbility 请求 %{public}d 主窗口 %{public}d 已就绪',
        this.requestId, main.getWindowProperties().id);
    } catch (error) {
      const reason: string = describeError(error);
      hilog.error(LOG_DOMAIN, LOG_TAG, 'FloatAbility 请求 %{public}d 取主窗口失败：%{public}s', this.requestId, reason);
      floatWindowFailed(this.requestId, reason);
    }
  }

  onWindowStageDestroy(): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, 'FloatAbility onWindowStageDestroy 请求 %{public}d', this.requestId);
  }

  onDestroy(): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, 'FloatAbility onDestroy 请求 %{public}d', this.requestId);
  }
}
