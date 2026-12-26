import { NodeContent } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import sniplite from 'libsniplite.so';
import { LOG_DOMAIN, LOG_TAG, describeError } from '../common/log';
import { focusPinWindow, forgetWindow, noteSurfaceAttached, noteSurfaceFailed } from '../common/windowStore';
import { setSettingsUiContext } from '../common/appState';
import { ImeCarrier } from '../common/ImeCarrier';

// 所有辅助窗口共用的页面：覆盖窗与 confirm/color 对话框（独立子窗）、贴图窗、录屏条、长截图工具栏/预览条（FloatAbility 主窗口）。
// 窗口编号、屏幕与角色由建窗方经 loadContent 的 LocalStorage 传进来；画面全部由核心自绘，
// native 往 ContentSlot 里挂自己建的 XComponent 节点。
@Entry({ useSharedStorage: true })
@Component
struct FloatWindow {
  private nodeContent: NodeContent = new NodeContent();
  private role: string = '';
  private windowId: number = 0;
  private displayId: number = 0;
  private surfaceId: string = '';
  private attached: boolean = false;

  aboutToAppear(): void {
    const storage: LocalStorage | undefined = this.getUIContext().getSharedLocalStorage();
    if (storage === undefined) {
      hilog.error(LOG_DOMAIN, LOG_TAG, '浮动窗口页面没有共享的 LocalStorage，窗口信息缺失');
      return;
    }
    const role: string | undefined = storage.get<string>('snipRole');
    const windowId: number | undefined = storage.get<number>('snipWindowId');
    const displayId: number | undefined = storage.get<number>('snipDisplayId');
    if (role === undefined || windowId === undefined || displayId === undefined) {
      hilog.error(LOG_DOMAIN, LOG_TAG, '浮动窗口页面缺少窗口信息：role=%{public}s windowId=%{public}s displayId=%{public}s',
        role === undefined ? '缺失' : role, windowId === undefined ? '缺失' : `${windowId}`,
        displayId === undefined ? '缺失' : `${displayId}`);
      return;
    }
    this.role = role;
    this.windowId = windowId;
    this.displayId = displayId;
    if (this.role === 'settings') {
      // 设置窗是独立 Ability 的窗口：光标样式设到它自己的 UIContext 上。
      setSettingsUiContext(this.getUIContext());
    }
    hilog.info(LOG_DOMAIN, LOG_TAG, '浮动窗口页面出现：窗口 %{public}d（role=%{public}s）在屏幕 %{public}d',
      this.windowId, this.role, this.displayId);
    this.attach();
  }

  // 把 surface 与节点槽位交给 native；surfaceId 由 ArkTS 起，同一窗口内唯一。
  private attach(): void {
    if (this.attached || this.windowId === 0 || this.role.length === 0) {
      return;
    }
    this.surfaceId = `w${this.windowId}`;
    let attached: boolean = false;
    try {
      attached = sniplite.attachSurface(this.surfaceId, this.windowId, this.displayId, this.role);
    } catch (error) {
      const reason: string = describeError(error);
      hilog.error(LOG_DOMAIN, LOG_TAG, '浮动窗口 %{public}d 的 attachSurface 失败：%{public}s', this.windowId, reason);
      noteSurfaceFailed(this.windowId, reason);
      return;
    }
    hilog.info(LOG_DOMAIN, LOG_TAG, 'attachSurface(role=%{public}s surface=%{public}s window=%{public}d display=%{public}d) → %{public}s',
      this.role, this.surfaceId, this.windowId, this.displayId, attached ? 'true' : 'false');
    if (!attached) {
      noteSurfaceFailed(this.windowId, 'attachSurface 返回 false');
      return;
    }
    this.attached = true;
    const bound: boolean = sniplite.setNode(this.surfaceId, this.nodeContent);
    hilog.info(LOG_DOMAIN, LOG_TAG, '浮动窗口 %{public}d setNode(surface=%{public}s) → %{public}s',
      this.windowId, this.surfaceId, bound ? 'true' : 'false');
    if (!bound) {
      noteSurfaceFailed(this.windowId, 'setNode 返回 false');
      return;
    }
    if (this.role === 'overlay') {
      const contextSet: boolean = sniplite.setImeContext(this.windowId, this.getUIContext());
      hilog.info(LOG_DOMAIN, LOG_TAG, '浮动窗口 %{public}d setImeContext → %{public}s', this.windowId, contextSet ? 'true' : 'false');
    }
    // surface 与节点都已经交给 native：结束建窗流程里等 surface 的那一步。
    noteSurfaceAttached(this.windowId, this.surfaceId);
  }

  aboutToDisappear(): void {
    if (this.role === 'settings') {
      setSettingsUiContext(null);
    }
    if (this.surfaceId.length > 0) {
      const detached: boolean = sniplite.detachSurface(this.surfaceId);
      hilog.info(LOG_DOMAIN, LOG_TAG, '浮动窗口 %{public}d detachSurface(%{public}s) → %{public}s',
        this.windowId, this.surfaceId, detached ? 'true' : 'false');
    }
    if (this.windowId !== 0) {
      hilog.info(LOG_DOMAIN, LOG_TAG, '浮动窗口 %{public}d（role=%{public}s）页面销毁', this.windowId, this.role);
      forgetWindow(this.windowId);
    }
  }

  // 窗口内容：核心的画面节点加上输入法承载节点。
  @Builder
  windowContent() {
    Column() {
      ContentSlot(this.nodeContent)
    }
    .width('100%')
    .height('100%')
    // 设置窗字段继续由 ArkTS 承载节点接输入法；覆盖窗文字标注走原生输入法客户端。
    if (this.role === 'settings') {
      ImeCarrier({ windowId: this.windowId, displayId: this.displayId, kind: this.role })
    }
    if (this.role === 'pin') {
      // 贴图窗的菜单入口：右上角小按钮；左键点击和按钮上的右键都弹出同一份原生菜单。
      Button('⋯')
        .type(ButtonType.Circle)
        .width(26)
        .height(26)
        .fontSize(14)
        .fontColor(Color.White)
        .backgroundColor('#99000000')
        .position({ right: 4, top: 4 })
        .onClick((event: ClickEvent) => {
          this.showPinMenuAt(event.windowX, event.windowY);
        })
        .onMouse((event: MouseEvent) => {
          if (event.button === MouseButton.Right && event.action === MouseAction.Press) {
            this.showPinMenuAt(event.windowX, event.windowY);
          }
        })
    }
  }

  // 按钮左键与按钮上的右键都从同一个入口显示 native 菜单。
  private showPinMenuAt(x: number, y: number): void {
    const shown: boolean = sniplite.showPinMenu(this.windowId, x, y);
    if (!shown) {
      hilog.warn(LOG_DOMAIN, LOG_TAG, '贴图窗口 %{public}d 的菜单没有打开', this.windowId);
    }
  }

  build() {
    if (this.role === 'pin') {
      Stack() {
        this.windowContent()
      }
      .width('100%')
      .height('100%')
      .backgroundColor(Color.Transparent)
      .onMouse((event: MouseEvent) => {
        if (event.action === MouseAction.Press) {
          focusPinWindow(this.windowId).catch((error: Object): void => {
            hilog.warn(LOG_DOMAIN, LOG_TAG, '贴图窗 %{public}d 恢复可聚焦失败：%{public}s',
              this.windowId, describeError(error));
          });
        }
      })
      .onTouch((event: TouchEvent) => {
        if (event.type === TouchType.Down) {
          focusPinWindow(this.windowId).catch((error: Object): void => {
            hilog.warn(LOG_DOMAIN, LOG_TAG, '贴图窗 %{public}d 恢复可聚焦失败：%{public}s',
              this.windowId, describeError(error));
          });
        }
      })
    } else {
      Stack() {
        this.windowContent()
      }
      .width('100%')
      .height('100%')
      .backgroundColor(Color.Transparent)
    }
  }
}
