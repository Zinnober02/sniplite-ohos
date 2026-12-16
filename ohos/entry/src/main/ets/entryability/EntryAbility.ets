import { AbilityConstant, ConfigurationConstant, StartOptions, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { LOG_DOMAIN, LOG_TAG, describeError } from '../common/log';
import { requestAction } from '../common/appState';
import { screenCaptureGranted } from '../common/permission';
import { applyStatusBar } from '../common/statusbar';

// 托盘面板跑在独立的扩展进程里，它靠启动 EntryAbility 的 want 参数把动作编号带回主进程。
function dispatchWantAction(want: Want): void {
  const parameters: Record<string, Object> | undefined = want.parameters;
  if (parameters === undefined) {
    return;
  }
  const raw: Object | undefined = parameters['snipliteAction'];
  if (raw === undefined) {
    return;
  }
  if (typeof raw !== 'number' || !Number.isInteger(raw as number)) {
    hilog.warn(LOG_DOMAIN, LOG_TAG, 'want 参数 snipliteAction 不是整数，忽略');
    return;
  }
  const command: number = raw as number;
  hilog.info(LOG_DOMAIN, LOG_TAG, '托盘面板请求动作 %{public}d', command);
  requestAction(command);
}

// 常驻 Ability 的启动选项：主窗口不进 Dock（托盘图标是常驻入口），窗口从最小化状态开始。
// 本地 SDK 的 StartOptions 声明里没有 windowCreateParams 字段，用对象断言传下去。
const TRAY_START_OPTIONS: StartOptions = {
  windowCreateParams: { excludeFromDock: true, minimizeOnStart: true },
} as StartOptions;

const TRAY_ABILITY: string = 'TrayAbility';
const TRAY_MODULE: string = 'entry';

export default class EntryAbility extends UIAbility {
  // 托盘图标要在常驻 Ability 的窗口创建之前就绑定好（excludeFromDock 要求已绑定托盘图标）。
  private trayReady: Promise<void> = Promise.resolve();

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    try {
      this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    } catch (error) {
      hilog.error(LOG_DOMAIN, LOG_TAG, '设置颜色模式失败：%{public}s', describeError(error));
    }
    // 入口 Ability 启动完就退出，不把它的上下文写进宿主状态：常驻窗口在 TrayAbility 里，
    // 宿主后续的 startAbility 必须用那个还活着的上下文。
    hilog.info(LOG_DOMAIN, LOG_TAG, 'EntryAbility onCreate');
    dispatchWantAction(want);
    // 常驻窗口的 excludeFromDock 要求已经绑定托盘图标，所以托盘由这里添加（入口 Ability 的上下文）。
    this.trayReady = applyStatusBar(true, '拾影', this.context).catch((error: Object): void => {
      hilog.error(LOG_DOMAIN, LOG_TAG, '添加状态栏托盘失败：%{public}s', describeError(error));
    });
  }

  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, 'EntryAbility onNewWant');
    dispatchWantAction(want);
  }

  onDestroy(): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, 'EntryAbility onDestroy');
  }

  // 入口窗口只是启动壳，不装页面：窗口阶段不写进宿主状态，宿主用的常驻窗口阶段属于 TrayAbility。
  onWindowStageCreate(_windowStage: window.WindowStage): void {
    this.trayReady.then(() => {
      this.handOverToTrayAbility();
    });
  }

  // 入口 Ability 不显示窗口：把常驻窗口交给 TrayAbility，自己退出。
  private handOverToTrayAbility(): void {
    const want: Want = {
      bundleName: this.context.applicationInfo.name,
      moduleName: TRAY_MODULE,
      abilityName: TRAY_ABILITY,
    };
    // 还没有抓屏权限时让常驻主窗口可见地启动：Index 在它的可见窗口上弹权限对话框，授权后收起窗口。
    const options: StartOptions = screenCaptureGranted()
      ? TRAY_START_OPTIONS
      : { windowCreateParams: { excludeFromDock: true, minimizeOnStart: false } } as StartOptions;
    this.context.startAbility(want, options).then(() => {
      hilog.info(LOG_DOMAIN, LOG_TAG, '常驻 Ability 已启动，入口 Ability 退出');
      return this.context.terminateSelf();
    }).catch((error: Object): void => {
      hilog.error(LOG_DOMAIN, LOG_TAG, '启动常驻 Ability 失败：%{public}s', describeError(error));
    });
  }

  onWindowStageDestroy(): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, 'EntryAbility onWindowStageDestroy');
  }

  onForeground(): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, 'EntryAbility onForeground');
  }

  onBackground(): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, 'EntryAbility onBackground');
  }
}
