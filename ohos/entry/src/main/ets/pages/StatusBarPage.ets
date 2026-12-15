import { common, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LOG_DOMAIN, LOG_TAG, describeError } from '../common/log';
import { TRAY_ACTIONS, TrayAction, trayActionTitleFor } from '../common/statusbar';
import { systemLanguageId } from '../common/i18n';

// 状态栏图标左键弹窗的操作菜单。它跑在独立的扩展进程里（<bundle>:statusBarView），
// 核心在主进程，所以每一项都启动主进程的 EntryAbility 并把动作编号放进 want 参数。
// 版式对齐系统右键菜单：白底、16fp 文字、40vp 行高、分组用细分隔线。
const ENTRY_ABILITY: string = 'EntryAbility';
const ENTRY_MODULE: string = 'entry';
const ITEM_HEIGHT: number = 40;
const ITEM_FONT_SIZE: number = 16;
const ITEM_TEXT_COLOR: string = '#E6000000';
const ITEM_PRESSED_BG: string = '#0C000000';
const PANEL_BG: string = '#FFFFFFFF';
const DIVIDER_COLOR: string = '#19000000';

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
  @State private pressedKey: string = '';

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

  private item(action: TrayAction): void {
    if (this.context === null) {
      hilog.error(LOG_DOMAIN, LOG_TAG, '状态栏面板 %{public}s：扩展上下文缺失，动作没有派发', action.code);
      return;
    }
    requestTrayAction(this.context, action);
  }

  build() {
    Column() {
      ForEach(TRAY_ACTIONS, (action: TrayAction, index: number) => {
        Column() {
          // 设置与退出前各有一条分隔线，和系统右键菜单的分组一致。
          if (action.code === 'open_settings' || action.code === 'quit') {
            Divider()
              .strokeWidth(1)
              .color(DIVIDER_COLOR)
              .margin({ left: 12, right: 12 })
          }
          Row() {
            Text(trayActionTitleFor(action, this.language))
              .fontSize(ITEM_FONT_SIZE)
              .fontColor(ITEM_TEXT_COLOR)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .maxLines(1)
              .width('100%')
          }
          .width('100%')
          .height(ITEM_HEIGHT)
          .padding({ left: 20, right: 20 })
          .backgroundColor(this.pressedKey === action.code ? ITEM_PRESSED_BG : Color.Transparent)
          .onTouch((event: TouchEvent) => {
            if (event.type === TouchType.Down) {
              this.pressedKey = action.code;
            } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
              this.pressedKey = '';
            }
          })
          .onClick(() => {
            this.item(action);
          })
        }
        .width('100%')
      }, (action: TrayAction) => action.code)
    }
    .width('100%')
    .height('100%')
    .padding({ top: 4, bottom: 4 })
    .backgroundColor(PANEL_BG)
    .alignItems(HorizontalAlign.Start)
  }
}
