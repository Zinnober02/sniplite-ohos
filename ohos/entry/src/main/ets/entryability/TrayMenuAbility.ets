import { UIAbility } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LOG_DOMAIN, LOG_TAG, describeError } from '../common/log';

// 状态栏菜单项会由系统启动菜单 Ability；这里立即退出，实际动作由 rightMenuClick 派发。
export default class TrayMenuAbility extends UIAbility {
  onCreate(): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, 'TrayMenuAbility onCreate');
    this.context.terminateSelf().catch((error: Object): void => {
      hilog.warn(LOG_DOMAIN, LOG_TAG, '结束托盘菜单 Ability 失败：%{public}s', describeError(error));
    });
  }
}
