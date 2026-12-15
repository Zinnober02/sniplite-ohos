import { UIExtensionContentSession, Want } from '@kit.AbilityKit';
import { StatusBarViewExtensionAbility } from '@kit.DeskTopExtensionKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LOG_DOMAIN, LOG_TAG } from '../common/log';

// 状态栏图标左键弹窗的宿主：系统在点击托盘图标时起这个扩展 Ability，页面是操作面板。
export default class StatusBarViewAbility extends StatusBarViewExtensionAbility {
  onCreate(): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, '状态栏面板扩展创建');
  }

  onSessionCreate(want: Want, session: UIExtensionContentSession): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, '状态栏面板会话创建，加载页面');
    // 扩展页面拿不到 UIAbilityContext（getHostContext 返回空），要把扩展上下文经 LocalStorage 传进去。
    const storage: LocalStorage = new LocalStorage();
    storage.setOrCreate('statusBarContext', this.context);
    session.loadContent('pages/StatusBarPage', storage);
  }

  onForeground(): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, '状态栏面板到前台');
  }

  onBackground(): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, '状态栏面板到后台');
  }

  onSessionDestroy(session: UIExtensionContentSession): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, '状态栏面板会话销毁');
  }

  onDestroy(): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, '状态栏面板扩展销毁');
  }
}
