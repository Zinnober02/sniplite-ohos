import { hilog } from '@kit.PerformanceAnalysisKit';
import sniplite from 'libsniplite.so';
import { LOG_DOMAIN, LOG_TAG } from '../common/log';
import { TRAY_ACTIONS, TrayAction } from '../common/statusbar';

// 状态栏图标左键弹窗的操作面板：每个按钮把动作编号交给核心（sniplite.action）。
@Entry
@Component
struct StatusBarPage {
  build() {
    Column({ space: 8 }) {
      Text('SnipLite')
        .fontSize(16)
        .fontWeight(FontWeight.Bold)
        .width('100%')
      Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Start, alignItems: ItemAlign.Start }) {
        ForEach(TRAY_ACTIONS, (action: TrayAction) => {
          Button(action.title)
            .fontSize(13)
            .height(32)
            .margin(4)
            .onClick(() => {
              const dispatched: boolean = sniplite.action(action.command);
              if (dispatched) {
                hilog.info(LOG_DOMAIN, LOG_TAG, '状态栏面板 %{public}s 触发动作 %{public}d', action.code, action.command);
              } else {
                hilog.warn(LOG_DOMAIN, LOG_TAG, '状态栏面板 %{public}s 的动作 %{public}d 没有派发（核心未启动）',
                  action.code, action.command);
              }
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
