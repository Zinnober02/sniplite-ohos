import { AbilityConstant, ConfigurationConstant, contextConstant, StartOptions, UIAbility, Want } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { LOG_DOMAIN, LOG_TAG, describeError } from '../common/log';
import { screenCaptureGranted } from '../common/permission';
import { applyStatusBar } from '../common/statusbar';
import { hasAbilityContext } from '../common/appState';
import sniplite from 'libsniplite.so';

// 常驻 Ability 的启动选项：进程绑定到状态栏图标，启动后窗口不显示，Dock 也不出现图标。
const TRAY_START_OPTIONS: StartOptions = {
  processMode: contextConstant.ProcessMode.ATTACH_TO_STATUS_BAR_ITEM,
  startupVisibility: contextConstant.StartupVisibility.STARTUP_HIDE,
};

// 没有状态栏图标时不能绑定图标，常驻窗口按原来的方式从最小化开始。
const TRAY_HIDDEN_OPTIONS: StartOptions = {
  windowCreateParams: { excludeFromDock: true, minimizeOnStart: true },
} as StartOptions;

// 托盘开关在沙箱 filesDir 里的镜像文件，由平台层在同步托盘状态时写入。
const TRAY_STATE_FILE: string = 'show_tray';

const TRAY_ABILITY: string = 'TrayAbility';
const TRAY_MODULE: string = 'entry';

// 入口 Ability 在核心启动之前读取托盘开关的镜像文件；文件不存在时按显示处理。
function trayWanted(filesDir: string): boolean {
  const path: string = `${filesDir}/${TRAY_STATE_FILE}`;
  if (!fs.accessSync(path)) {
    return true;
  }
  return fs.readTextSync(path).trim() !== '0';
}

export default class EntryAbility extends UIAbility {
  // 托盘图标要在常驻 Ability 启动之前添加：常驻 Ability 要绑定到状态栏图标才能按隐藏方式启动。
  private trayReady: Promise<void> = Promise.resolve();
  // 常驻 Ability 已经在运行时，入口 Ability 被再次拉起只退出，不重复启动常驻窗口。
  private duplicateLaunch: boolean = false;
  // 设置页的「显示托盘图标」上次保存的值。
  private trayWanted: boolean = true;
  // 这次启动是否注册好了状态栏图标；注册后常驻 Ability 才能绑定到图标启动。
  private trayAdded: boolean = false;

  onCreate(_want: Want, launchParam: AbilityConstant.LaunchParam): void {
    if (hasAbilityContext()) {
      this.duplicateLaunch = true;
      // 再次从桌面图标启动时打开设置页：托盘图标隐藏后，这是进入设置的入口。
      const opened: boolean = sniplite.action(8);
      hilog.info(LOG_DOMAIN, LOG_TAG, '常驻 Ability 已运行，打开设置页：%{public}s', opened ? '已派发' : '核心未启动');
      this.context.terminateSelf().catch((error: Object): void => {
        hilog.warn(LOG_DOMAIN, LOG_TAG, '结束重复的入口 Ability 失败：%{public}s', describeError(error));
      });
      return;
    }
    try {
      this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    } catch (error) {
      hilog.error(LOG_DOMAIN, LOG_TAG, '设置颜色模式失败：%{public}s', describeError(error));
    }
    // 入口 Ability 启动完就退出，不把它的上下文写进宿主状态：常驻窗口在 TrayAbility 里，
    // 宿主后续的 startAbility 必须用那个还活着的上下文。
    hilog.info(LOG_DOMAIN, LOG_TAG, 'EntryAbility onCreate');
    // 状态栏图标先添加：常驻 Ability 必须绑定到图标才能按隐藏方式启动，托盘关闭时稍后移除。
    this.trayWanted = trayWanted(this.context.filesDir);
    this.trayReady = applyStatusBar(true, '拾影', this.context).then((added: boolean): void => {
      this.trayAdded = added;
    }).catch((error: Object): void => {
      hilog.error(LOG_DOMAIN, LOG_TAG, '添加状态栏托盘失败：%{public}s', describeError(error));
    });
  }

  onNewWant(_want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, 'EntryAbility onNewWant');
  }

  onDestroy(): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, 'EntryAbility onDestroy');
  }

  // 入口窗口只是启动壳，不装页面：窗口阶段不写进宿主状态，宿主用的常驻窗口阶段属于 TrayAbility。
  onWindowStageCreate(_windowStage: window.WindowStage): void {
    if (this.duplicateLaunch) {
      return;
    }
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
    this.context.startAbility(want, this.trayStartOptions()).then(async (): Promise<void> => {
      if (!this.trayWanted && this.trayAdded) {
        // 等常驻 Ability 就绪，绑定建立之后由入口 Ability 的前台窗口移除图标。
        await this.waitForTrayContext();
        hilog.info(LOG_DOMAIN, LOG_TAG, '托盘图标设为不显示，启动后移除');
        try {
          await applyStatusBar(false, '', this.context);
        } catch (error) {
          hilog.error(LOG_DOMAIN, LOG_TAG, '启动时移除状态栏托盘失败：%{public}s', describeError(error));
        }
      }
      hilog.info(LOG_DOMAIN, LOG_TAG, '常驻 Ability 已启动，入口 Ability 退出');
      return this.context.terminateSelf();
    }).catch((error: Object): void => {
      hilog.error(LOG_DOMAIN, LOG_TAG, '启动常驻 Ability 失败：%{public}s', describeError(error));
    });
  }

  // 等常驻 Ability 的 onCreate 把上下文写进宿主状态：上下文就绪后图标与进程的绑定已经建立。
  private async waitForTrayContext(): Promise<void> {
    let waited: number = 0;
    while (!hasAbilityContext() && waited < 1000) {
      await new Promise<void>((resolve: () => void): void => {
        setTimeout((): void => {
          resolve();
        }, 10);
      });
      waited += 10;
    }
    if (!hasAbilityContext()) {
      hilog.warn(LOG_DOMAIN, LOG_TAG, '常驻 Ability 的上下文 1 秒内没有就绪');
    }
  }

  // 常驻 Ability 的启动选项：有抓屏权限时隐藏启动；没有权限时可见地启动，在它的窗口上申请权限。
  private trayStartOptions(): StartOptions {
    if (!screenCaptureGranted()) {
      const visible: StartOptions = {
        windowCreateParams: { excludeFromDock: true, minimizeOnStart: false },
      } as StartOptions;
      if (!this.trayAdded) {
        return visible;
      }
      visible.processMode = contextConstant.ProcessMode.ATTACH_TO_STATUS_BAR_ITEM;
      visible.startupVisibility = contextConstant.StartupVisibility.STARTUP_SHOW;
      return visible;
    }
    return this.trayAdded ? TRAY_START_OPTIONS : TRAY_HIDDEN_OPTIONS;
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
