import { AbilityConstant, common, Configuration, ConfigurationConstant, EnvironmentCallback } from '@kit.AbilityKit';
import { NodeContent, window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import sniplite from 'libsniplite.so';
import { LOG_DOMAIN, LOG_TAG, describeError } from '../common/log';
import {
  clearActionSink,
  clearWindowUiContext,
  forgetMainWindow,
  hasUiContext,
  mainWindowOrNull,
  setAbilityContext,
  setActionSink,
  setMainWindow,
  setUiContext,
  setWindowUiContext,
  uiContext,
} from '../common/appState';
import { label, noteCoreStarted, systemDark, systemLanguageId } from '../common/i18n';
import { ensurePasteboardPermission, ensureRecordingPermission, ensureScreenCapturePermission, pasteboardGranted, recordingGranted, screenCaptureGranted } from '../common/permission';
import { dispatchHostOp } from '../common/hostDispatch';
import { unregisterAllHotkeys } from '../common/hotkeys';
import { activatePersistedGrants } from '../common/pickers';
import { applyStatusBar, refreshTrayMenu, wireTrayListeners } from '../common/statusbar';
import {
  SnipWindow,
  clearMainWindow,
  forgetWindow,
  refreshSettingsTitle,
  registerMainWindow,
} from '../common/windowStore';

// 系统语言与深浅色切换后同步给核心，并刷新托盘菜单与设置窗标题。
class SystemEnvironmentCallback extends EnvironmentCallback {
  onConfigurationUpdated(config: Configuration): void {
    const language: number = systemLanguageId();
    const dark: boolean = config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    sniplite.setSystem(language, dark);
    refreshTrayMenu();
    refreshSettingsTitle('系统环境变化').catch((error: Object): void => {
      hilog.warn(LOG_DOMAIN, LOG_TAG, '刷新设置窗标题失败：%{public}s', describeError(error));
    });
    hilog.info(LOG_DOMAIN, LOG_TAG, '系统环境变化：语言 %{public}d，系统深色 %{public}s',
      language, dark ? 'true' : 'false');
  }

  onMemoryLevel(_level: AbilityConstant.MemoryLevel): void {}
}

// 主窗口的最小启动壳：起核心、装 host op 受理处、交出节点槽位、注册全局快捷键与状态栏托盘。
// 界面全部由核心自绘：native 往 ContentSlot 里挂自己建的 XComponent 节点并接收输入事件。
// 启动完成后隐藏主窗口（只在托盘与快捷键里常驻），用一条 toast 告诉用户怎么开始截图。
const STARTUP_TOAST_KEY: string = '拾影 is ready: Ctrl+Shift+A to capture';
const STARTUP_DENIED_TOAST_KEY: string = '拾影 is ready, but screen capture permission is missing';
const STARTUP_TOAST_DURATION_MS: number = 3000;
@Entry
@Component
struct Index {
  // 交给 native 的节点槽位：native 在自己的节点上收 touch/mouse/key/focus/axis 事件。
  private nodeContent: NodeContent = new NodeContent();
  private windowId: number = 0;
  private displayId: number = 0;
  private surfaceId: string = '';
  private attached: boolean = false;
  private coreStarted: boolean = false;
  private startupDone: boolean = false;
  private appContext: common.ApplicationContext | null = null;
  private environmentId: number = -1;

  aboutToAppear(): void {
    // 页面所在窗口的上下文；getContext 已弃用，从 UIContext 取宿主上下文。
    const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    setAbilityContext(context);
    setUiContext(this.getUIContext());
    // 监听系统语言与深浅色变化，交给核心并刷新界面。
    this.appContext = context.getApplicationContext();
    this.environmentId = this.appContext.on('environment', new SystemEnvironmentCallback());
    // 宿主对象：native 调 host(op, json, id)，受理处立刻返回，异步结果经 hostResult 交回。
    const host: sniplite.Host = {
      filesDir: context.filesDir,
      host: (op: string, json: string, id: number): void => {
        dispatchHostOp(op, json, id);
      },
    };
    // 持久化目录授权要先激活，核心启动时才读得到上次选定的配置目录。
    const grantsReady: Promise<void> = activatePersistedGrants(context).then((): void => {}).catch((error: Object): void => {
      hilog.error(LOG_DOMAIN, LOG_TAG, '激活持久化目录授权失败：%{public}s', describeError(error));
    });
    // 窗口与屏幕编号来自窗口属性；拿到以后再交 surface 与节点槽位。
    const windowReady: Promise<void> = window.getLastWindow(context).then((mainWindow: window.Window): void => {
      const entry: SnipWindow = registerMainWindow(mainWindow);
      setMainWindow(mainWindow);
      this.windowId = entry.windowId;
      this.displayId = entry.displayId;
      setWindowUiContext(this.windowId, this.getUIContext());
      hilog.info(LOG_DOMAIN, LOG_TAG, '主窗口 %{public}d 在屏幕 %{public}d 上', this.windowId, this.displayId);
    }).catch((error: Object): void => {
      hilog.error(LOG_DOMAIN, LOG_TAG, '取主窗口失败：%{public}s', describeError(error));
    });
    // 核心启动要在授权激活之后，窗口就绪后再交付节点与收尾；启动后立刻截图依赖核心已经启动。
    Promise.all([grantsReady, windowReady]).then((): Promise<void> => {
      this.startCore(context, host);
      this.attach();
      return this.finishStartup(context);
    }).catch((error: Object): void => {
      hilog.error(LOG_DOMAIN, LOG_TAG, '启动流程失败：%{public}s', describeError(error));
    });
  }

  // 启动核心：装 host op 受理处、语言与主题、托盘监听、动作派发、全局快捷键。
  private startCore(context: common.UIAbilityContext, host: sniplite.Host): void {
    this.coreStarted = sniplite.start(host);
    if (!this.coreStarted) {
      hilog.error(LOG_DOMAIN, LOG_TAG, 'sniplite.start 失败：核心没有初始化');
      return;
    }
    hilog.info(LOG_DOMAIN, LOG_TAG, 'sniplite.start 成功');
    // 核心的自动语言与自动主题取系统语言与系统深色，其它平台在进程启动时一样设置。
    sniplite.setSystem(systemLanguageId(), systemDark());
    noteCoreStarted();
    // 托盘菜单、状态栏面板交来的动作都在核心启动之后才派发。
    setActionSink((command: number): void => {
      if ((command === 11 || command === 12) && !recordingGranted()) {
        void ensureRecordingPermission(context).then((granted: boolean): void => {
          if (granted) {
            this.dispatchAction(command);
          }
        });
        return;
      }
      this.dispatchAction(command);
    });
    // 托盘图标由入口 Ability 在常驻窗口创建前添加；这里挂上事件监听并刷新菜单文字。
    wireTrayListeners();
    refreshTrayMenu();
  }

  private dispatchAction(command: number): void {
    const dispatched: boolean = sniplite.action(command);
    if (dispatched) {
      hilog.info(LOG_DOMAIN, LOG_TAG, '托盘动作 %{public}d 已派发给核心', command);
    } else {
      hilog.warn(LOG_DOMAIN, LOG_TAG, '托盘动作 %{public}d 没有派发（核心未启动或动作越界）', command);
    }
  }

  // 启动顺序：抓屏权限还没授予时，入口 Ability 让常驻主窗口可见地启动，这里在可见窗口上申请权限；
  // 已经有权限就直接收起主窗口。最后给一条启动提示。
  private async finishStartup(context: common.UIAbilityContext): Promise<void> {
    let captureGranted: boolean = screenCaptureGranted();
    if (!captureGranted) {
      captureGranted = await ensureScreenCapturePermission(context);
      hilog.info(LOG_DOMAIN, LOG_TAG, '启动时抓屏权限结果：%{public}s', captureGranted ? '已授予' : '未授予');
    }
    let clipboardGranted: boolean = pasteboardGranted();
    if (!clipboardGranted) {
      clipboardGranted = await ensurePasteboardPermission(context);
      hilog.info(LOG_DOMAIN, LOG_TAG, '启动时剪贴板读取权限结果：%{public}s', clipboardGranted ? '已授予' : '未授予');
    }
    this.hideMainWindow();
    this.startupDone = true;
    if (captureGranted && sniplite.startupCapture()) {
      hilog.info(LOG_DOMAIN, LOG_TAG, '设置页：启动后立刻截图已派发');
    }
    this.showStartupToast(captureGranted);
  }

  // 页面再次显示（从任务栏或托盘恢复主窗口）时重新最小化。
  onPageShow(): void {
    if (this.coreStarted && this.startupDone) {
      this.hideMainWindow();
    }
  }

  // 主窗口只是 native 渲染的宿主：启动后收起来，常驻的是托盘图标与全局快捷键。
  private hideMainWindow(): void {
    const main: window.Window | null = mainWindowOrNull();
    if (main === null) {
      hilog.error(LOG_DOMAIN, LOG_TAG, '最小化主窗口：主窗口还没有登记');
      return;
    }
    main.minimize().then(() => {
      hilog.info(LOG_DOMAIN, LOG_TAG, '主窗口已最小化，托盘与全局快捷键继续工作');
    }).catch((error: Object): void => {
      hilog.error(LOG_DOMAIN, LOG_TAG, '最小化主窗口失败：%{public}s', describeError(error));
    });
  }

  private showStartupToast(captureGranted: boolean): void {
    if (!hasUiContext()) {
      hilog.warn(LOG_DOMAIN, LOG_TAG, '启动提示：UIContext 还没有就绪，只写 hilog');
      return;
    }
    const message: string = label(captureGranted ? STARTUP_TOAST_KEY : STARTUP_DENIED_TOAST_KEY);
    try {
      uiContext().getPromptAction().showToast({ message: message, duration: STARTUP_TOAST_DURATION_MS });
      hilog.info(LOG_DOMAIN, LOG_TAG, '启动提示：%{public}s', message);
    } catch (error) {
      hilog.error(LOG_DOMAIN, LOG_TAG, '启动提示显示失败：%{public}s', describeError(error));
    }
  }

  // 窗口编号就绪后把 surface 与节点槽位交给 native。surfaceId 由 ArkTS 起，同一窗口内唯一。
  private attach(): void {
    if (!this.coreStarted || this.attached || this.windowId === 0) {
      return;
    }
    this.surfaceId = `w${this.windowId}`;
    const attached: boolean = sniplite.attachSurface(this.surfaceId, this.windowId, this.displayId, 'main');
    hilog.info(LOG_DOMAIN, LOG_TAG, 'attachSurface(main surface=%{public}s window=%{public}d display=%{public}d) → %{public}s',
      this.surfaceId, this.windowId, this.displayId, attached ? 'true' : 'false');
    if (!attached) {
      hilog.error(LOG_DOMAIN, LOG_TAG, '主窗口的 surface 没有登记成功，节点不交给 native');
      return;
    }
    this.attached = true;
    const bound: boolean = sniplite.setNode(this.surfaceId, this.nodeContent);
    hilog.info(LOG_DOMAIN, LOG_TAG, '主窗口 setNode(surface=%{public}s) → %{public}s',
      this.surfaceId, bound ? 'true' : 'false');
    const ready: boolean = sniplite.windowReady(this.windowId);
    hilog.info(LOG_DOMAIN, LOG_TAG, '主窗口 windowReady(%{public}d) → %{public}s', this.windowId, ready ? 'true' : 'false');
  }

  aboutToDisappear(): void {
    if (this.appContext !== null && this.environmentId >= 0) {
      this.appContext.off('environment', this.environmentId).catch((error: Object): void => {
        hilog.warn(LOG_DOMAIN, LOG_TAG, '注销系统环境监听失败：%{public}s', describeError(error));
      });
      this.environmentId = -1;
    }
    clearActionSink();
    unregisterAllHotkeys();
    applyStatusBar(false, '').catch((error: Object): void => {
      hilog.error(LOG_DOMAIN, LOG_TAG, '移除状态栏托盘失败：%{public}s', describeError(error));
    });
    if (this.surfaceId.length > 0) {
      const detached: boolean = sniplite.detachSurface(this.surfaceId);
      hilog.info(LOG_DOMAIN, LOG_TAG, '主窗口 detachSurface(%{public}s) → %{public}s',
        this.surfaceId, detached ? 'true' : 'false');
    }
    if (this.coreStarted) {
      const stopped: boolean = sniplite.stop();
      this.coreStarted = !stopped;
      hilog.info(LOG_DOMAIN, LOG_TAG, 'sniplite.stop → %{public}s', stopped ? 'true' : 'false');
    }
    if (this.windowId !== 0) {
      clearWindowUiContext(this.windowId);
      forgetWindow(this.windowId);
    }
    clearMainWindow();
    forgetMainWindow();
  }

  build() {
    Column() {
      ContentSlot(this.nodeContent)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(Color.Black)
  }
}
