// 承载输入法的可编辑节点：位置按 imeCaret 给的光标矩形同步，提交的文本送 snip_core_on_text_input。
// 节点只在光标可见时渲染；预编辑文本（previewText）送 composing=true，核心没有这个状态。

import { display } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import sniplite from 'libsniplite.so';
import { LOG_DOMAIN, LOG_TAG, describeError } from './log';
import { ImeRect, ImeTarget, registerImeTarget, unregisterImeTarget } from './ime';
import { SnipWindow, windowOf } from './windowStore';

@Component
export struct ImeCarrier {
  // 页面把所在窗口的编号、屏幕与角色装进来；aboutToAppear 时登记。
  windowId: number = 0;
  displayId: number = 0;
  kind: string = '';
  private focusKey: string = '';
  // 最近一次已经送进核心的已提交文本，用来算增量。
  private lastCommitted: string = '';
  @State textValue: string = '';
  @State caretX: number = 0;
  @State caretY: number = 0;
  @State caretWidth: number = 1;
  @State caretHeight: number = 1;
  @State caretVisible: boolean = false;

  aboutToAppear(): void {
    this.focusKey = `sniplite-ime-${this.windowId}`;
    const target: ImeTarget = {
      windowId: this.windowId,
      displayId: this.displayId,
      kind: this.kind,
      setCaret: (rect: ImeRect | null): void => {
        this.applyCaret(rect);
      },
    };
    registerImeTarget(target);
  }

  aboutToDisappear(): void {
    // 延时的聚焦回调看着 caretVisible，复位后不会再碰已经销毁的 UIContext。
    this.caretVisible = false;
    unregisterImeTarget(this.windowId);
  }

  // 光标矩形是屏幕坐标的物理像素，节点用窗口内的 vp 定位。
  private applyCaret(rect: ImeRect | null): void {
    if (rect === null) {
      this.caretVisible = false;
      this.textValue = '';
      this.lastCommitted = '';
      this.getUIContext().getFocusController().clearFocus();
      return;
    }
    const entry: SnipWindow | null = windowOf(this.windowId);
    if (entry === null) {
      hilog.error(LOG_DOMAIN, LOG_TAG, 'imeCaret：窗口 %{public}d 不在窗口表里，光标位置无法换算', this.windowId);
      return;
    }
    let density: number = 1;
    try {
      density = display.getDisplayByIdSync(this.displayId).densityPixels;
    } catch (error) {
      hilog.error(LOG_DOMAIN, LOG_TAG, 'imeCaret：取屏幕 %{public}d 的密度失败：%{public}s', this.displayId, describeError(error));
      return;
    }
    const origin = entry.win.getWindowProperties().windowRect;
    const left: number = rect.left - origin.left;
    const top: number = rect.top - origin.top;
    this.caretX = left / density;
    this.caretY = top / density;
    this.caretWidth = Math.max(1, (rect.right - rect.left) / density);
    this.caretHeight = Math.max(1, (rect.bottom - rect.top) / density);
    this.caretVisible = true;
    // 节点渲染出来之后才能请求焦点：下一拍再交焦点给输入法。
    setTimeout(() => {
      if (this.caretVisible) {
        this.getUIContext().getFocusController().requestFocus(this.focusKey);
      }
    }, 30);
  }

  // 输入法的文本变化：提交的新增文本送 core；预编辑文本送 composing=true（核心不处理）。
  private onImeChange(value: string, previewText?: PreviewText): void {
    let composing: string = '';
    if (previewText !== undefined && previewText !== null) {
      composing = previewText.value;
    }
    if (composing.length > 0 && previewText !== undefined && previewText !== null) {
      // 预编辑文本核心没有对应状态，native 返回 false，这里不看返回值。
      sniplite.textInput(composing, true);
    }
    let committed: string = value;
    if (composing.length > 0 && previewText !== undefined && previewText !== null) {
      committed = value.substring(0, previewText.offset) + value.substring(previewText.offset + composing.length);
    }
    if (committed.length > this.lastCommitted.length && committed.startsWith(this.lastCommitted)) {
      const added: string = committed.substring(this.lastCommitted.length);
      const delivered: boolean = sniplite.textInput(added, false);
      if (delivered) {
        hilog.info(LOG_DOMAIN, LOG_TAG, '输入法提交 %{public}d 个字符到核心', added.length);
      } else {
        hilog.warn(LOG_DOMAIN, LOG_TAG, '输入法提交的文本没有送进核心（核心未启动）：%{public}d 个字符', added.length);
      }
      // 节点只用来承载输入法，不保留历史文本。
      this.textValue = '';
      this.lastCommitted = '';
    }
  }

  build() {
    Column() {
      if (this.caretVisible) {
        TextInput({ text: this.textValue })
          .id(this.focusKey)
          .width(this.caretWidth)
          .height(this.caretHeight)
          .backgroundColor(Color.Transparent)
          .fontColor(Color.Transparent)
          .caretColor(Color.Transparent)
          .placeholderColor(Color.Transparent)
          .enablePreviewText(true)
          .onChange((value: string, previewText?: PreviewText): void => {
            this.onImeChange(value, previewText);
          })
      }
    }
    .width(this.caretWidth)
    .height(this.caretHeight)
    .position({ x: this.caretX, y: this.caretY })
  }
}
