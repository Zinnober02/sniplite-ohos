import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import sniplite from 'libsniplite.so';

const DOMAIN = 0xD001;
const TAG = 'Sniplite';

// surface 的生命周期回调转给页面：XComponent 的控制器是一个类，页面把处理函数装进去。
class SnipSurfaceController extends XComponentController {
  onCreated: (surfaceId: string) => void = (surfaceId: string): void => {
    hilog.warn(DOMAIN, TAG, '没有接住 surface %{public}s', surfaceId);
  };
  onChanged: (surfaceId: string, width: number, height: number) => void =
    (surfaceId: string, width: number, height: number): void => {
      hilog.warn(DOMAIN, TAG, '没有接住 surface %{public}s 的尺寸 %{public}d x %{public}d', surfaceId, width, height);
    };
  onDestroyed: (surfaceId: string) => void = (surfaceId: string): void => {
    hilog.warn(DOMAIN, TAG, '没有接住 surface %{public}s 的销毁', surfaceId);
  };

  onSurfaceCreated(surfaceId: string): void {
    this.onCreated(surfaceId);
  }

  onSurfaceChanged(surfaceId: string, rect: SurfaceRect): void {
    this.onChanged(surfaceId, rect.surfaceWidth, rect.surfaceHeight);
  }

  onSurfaceDestroyed(surfaceId: string): void {
    this.onDestroyed(surfaceId);
  }
}

@Entry
@Component
struct Index {
  private controller: SnipSurfaceController = new SnipSurfaceController();
  private windowId: number = 0;
  private displayId: number = 0;
  private surfaceId: string = '';
  private coreStarted: boolean = false;

  aboutToAppear(): void {
    // 页面所在窗口的上下文；getContext 已弃用，从 UIContext 取宿主上下文。
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    // 宿主对象：op 的分发在 T4 落地，当前核心的钩子都还是空的，不会发出 op。
    // 真收到了就按失败回复，不让 native 侧的请求悬着。
    const host: sniplite.Host = {
      filesDir: context.filesDir,
      host: (op: string, json: string, id: number): void => {
        hilog.error(DOMAIN, TAG, 'host op %{public}s 尚未实现：%{public}s', op, json);
        if (id > 0) {
          const answered = sniplite.hostResult(id, false, '{"error":"host op 尚未实现"}');
          if (!answered) {
            hilog.error(DOMAIN, TAG, 'hostResult(id=%{public}d) 没有对应的请求', id);
          }
        }
      }
    };
    this.coreStarted = sniplite.start(host);
    if (this.coreStarted) {
      hilog.info(DOMAIN, TAG, 'sniplite.start 成功');
    } else {
      hilog.error(DOMAIN, TAG, 'sniplite.start 失败');
    }

    this.controller.onCreated = (surfaceId: string): void => {
      this.surfaceId = surfaceId;
      hilog.info(DOMAIN, TAG, 'surface 已创建：%{public}s', surfaceId);
      this.attach();
    };
    this.controller.onChanged = (surfaceId: string, width: number, height: number): void => {
      const resized = sniplite.surfaceResized(surfaceId, width, height);
      hilog.info(DOMAIN, TAG, 'surface %{public}d x %{public}d，surfaceResized=%{public}s', width, height, resized ? 'true' : 'false');
    };
    this.controller.onDestroyed = (surfaceId: string): void => {
      const detached = sniplite.detachSurface(surfaceId);
      hilog.info(DOMAIN, TAG, 'surface 已销毁 %{public}s，detachSurface=%{public}s', surfaceId, detached ? 'true' : 'false');
    };

    // 窗口与屏幕编号要从窗口属性里取；拿到以后再接 surface。
    window.getLastWindow(context).then((mainWindow: window.Window) => {
      const properties = mainWindow.getWindowProperties();
      this.windowId = properties.id;
      this.displayId = properties.displayId === undefined ? 0 : properties.displayId;
      hilog.info(DOMAIN, TAG, '主窗口 %{public}d 在屏幕 %{public}d 上', this.windowId, this.displayId);
      this.attach();
    }).catch((error: BusinessError) => {
      hilog.error(DOMAIN, TAG, '取窗口属性失败：%{public}d %{public}s', error.code, error.message);
    });
  }

  // surface 与窗口编号齐了才把 surface 交给 native。
  private attach(): void {
    if (!this.coreStarted || this.surfaceId === '' || this.windowId === 0) {
      return;
    }
    const attached = sniplite.attachSurface(this.surfaceId, this.windowId, this.displayId, 'main');
    hilog.info(DOMAIN, TAG, 'attachSurface(surfaceId=%{public}s windowId=%{public}d displayId=%{public}d) → %{public}s',
      this.surfaceId, this.windowId, this.displayId, attached ? 'true' : 'false');
  }

  aboutToDisappear(): void {
    if (this.coreStarted) {
      const stopped = sniplite.stop();
      this.coreStarted = !stopped;
      hilog.info(DOMAIN, TAG, 'sniplite.stop → %{public}s', stopped ? 'true' : 'false');
    }
  }

  build() {
    Column() {
      XComponent({ id: 'sniplite-surface', type: XComponentType.SURFACE, controller: this.controller })
        .width('100%')
        .height('100%')
    }
    .width('100%')
    .height('100%')
    .backgroundColor(Color.Black)
  }
}