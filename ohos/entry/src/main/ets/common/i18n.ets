// 菜单与托盘的标签文字全走核心 i18n 的原生标签表：传入表里的英文原文，取当前语言的译文。
// 核心原样返回英文的情况：标签表里没有这条英文，或者扩展进程里核心没有启动、读不到配置的语言。

import { ConfigurationConstant } from '@kit.AbilityKit';
import { i18n } from '@kit.LocalizationKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import sniplite from 'libsniplite.so';
import { LOG_DOMAIN, LOG_TAG, describeError } from './log';
import { abilityContext } from './appState';

// 核心是否已经启动。托盘图标在核心启动之前就要先注册好（常驻窗口要求已绑定托盘图标），
// 那会儿核心的语言还没定，标签按系统语言取。
let coreReady: boolean = false;

export function noteCoreStarted(): void {
  coreReady = true;
}

// 菜单与托盘标签：核心启动之后按 sniplite.ini 里的语言（自动就是系统语言），之前按系统语言。
export function label(english: string): string {
  if (!coreReady) {
    return sniplite.translate(english, systemLanguageId());
  }
  return sniplite.translate(english);
}

// 指定核心 config.Language 的编号：1 英文、2 简中、3 繁中、4 日文、5 韩文、6 法文、7 德文、8 西班牙文。
export function labelFor(language: number, english: string): string {
  return sniplite.translate(english, language);
}

// 系统深色：配置里 theme 为自动时核心按这个值判定深浅。
export function systemDark(): boolean {
  return abilityContext().config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
}

// 系统语言换成核心 config.Language 的编号。扩展进程里核心没有启动，读不到配置文件里的语言设置，
// 面板按系统语言取译文。
export function systemLanguageId(): number {
  let locale: string = '';
  try {
    locale = i18n.System.getSystemLanguage();
  } catch (error) {
    hilog.warn(LOG_DOMAIN, LOG_TAG, '取系统语言失败，按英文处理：%{public}s', describeError(error));
    return 1;
  }
  const lower: string = locale.toLowerCase();
  if (lower.startsWith('zh')) {
    const traditional: boolean = lower.indexOf('hant') >= 0 || lower.indexOf('tw') >= 0 ||
      lower.indexOf('hk') >= 0 || lower.indexOf('mo') >= 0;
    return traditional ? 3 : 2;
  }
  if (lower.startsWith('ja')) {
    return 4;
  }
  if (lower.startsWith('ko')) {
    return 5;
  }
  if (lower.startsWith('fr')) {
    return 6;
  }
  if (lower.startsWith('de')) {
    return 7;
  }
  if (lower.startsWith('es')) {
    return 8;
  }
  return 1;
}
