import { common, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LOG_DOMAIN, LOG_TAG, describeError } from '../common/log';
import { TRAY_ACTIONS, TrayAction, trayActionTitleFor } from '../common/statusbar';
import { systemLanguageId } from '../common/i18n';

// 状态栏图标左键弹窗的操作面板。它跑在独立的扩展进程里（<bundle>:statusBarView），
// 核心在主进程，所以每个按钮启动主进程的 EntryAbility 并把动作编号放进 want 参数。
const ENTRY_ABILITY: string = 'EntryAbility';
const ENTRY_MODULE: string = 'entry';

function requestTrayAction(context: common.UIExtensionContext, action: TrayAction): void {
  const parameters: Record<string, Object> = {};
  parameters['snipliteAction'] = action.command;
  const want: Want = {
    bundleName: context.applicationInfo.name,
    moduleName: ENTRY_MODULE,
    abilityName: ENTRY_ABILITY,
    parameters: parameters,
  };
  context.startAbility(want).then(() => {
    hilog.info(LOG_DOMAIN, LOG_TAG, '状态栏面板 %{public}s：已请求主进程执行动作 %{public}d',
      action.code, action.command);
  }).catch((error: Object): void => {
    hilog.error(LOG_DOMAIN, LOG_TAG, '状态栏面板 %{public}s：启动主进程失败：%{public}s',
      action.code, describeError(error));
  });
}

@Entry({ useSharedStorage: true })
@Component
struct StatusBarPage {
  private context: common.UIExtensionContext | null = null;
  // 扩展进程里核心没有启动，标签按系统语言取核心 i18n 的译文。
  private language: number = 1;

  aboutToAppear(): void {
    this.language = systemLanguageId();
    const storage: LocalStorage | undefined = this.getUIContext().getSharedLocalStorage();
    if (storage === undefined) {
      hilog.error(LOG_DOMAIN, LOG_TAG, '状态栏面板没有共享的 LocalStorage，动作无法派发');
      return;
    }
    const stored: common.UIExtensionContext | undefined =
      storage.get<common.UIExtensionContext>('statusBarContext');
    if (stored === undefined) {
      hilog.error(LOG_DOMAIN, LOG_TAG, '状态栏面板没有拿到扩展上下文，动作无法派发');
      return;
    }
    this.context = stored;
    hilog.info(LOG_DOMAIN, LOG_TAG, '状态栏面板上下文就绪：%{public}s', stored.applicationInfo.name);
  }

  build() {
    Column({ space: 8 }) {
      Text('拾影')
        .fontSize(16)
        .fontWeight(FontWeight.Bold)
        .width('100%')
      Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Start, alignItems: ItemAlign.Start }) {
        ForEach(TRAY_ACTIONS, (action: TrayAction) => {
          Button(trayActionTitleFor(action, this.language))
            .fontSize(13)
            .height(32)
            .margin(4)
            .onClick(() => {
              if (this.context === null) {
                hilog.error(LOG_DOMAIN, LOG_TAG, '状态栏面板 %{public}s：扩展上下文缺失，动作没有派发', action.code);
                return;
              }
              requestTrayAction(this.context, action);
            })
        }, (action: TrayAction) => action.code)
      }
      .width('100%')
    }
    .width('100%')
    .height('100%')
    .padding(12)
    .backgroundColor('#FFF5F5F5')
    .alignItems(HorizontalAlign.Start)
  }
}
