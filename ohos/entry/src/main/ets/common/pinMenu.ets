// 贴图窗的右键菜单项：命令编号与 pins.zig 的 command 一致，标题走核心 i18n 的原生标签表。

import { label } from './i18n';

export interface PinMenuItem {
  command: number;
  // 标签表里的英文原文；带 \t 的条目（如 Close\tEsc）在 \t 后面是快捷键提示。
  textKey: string;
}

// 编号含义与 pins.zig 的 command、Windows 与 macOS 的贴图菜单一致：1 复制、2 另存为、
// 3 编辑、5 恢复原始尺寸、6 切换默认置顶、7 切换这张贴图的置顶、8 关闭、9 关闭全部、
// 10 打开首选项、20 顺时针旋转、21 逆时针旋转、22 水平翻转、23 垂直翻转。
// 4 识别文字需要 OCR 模块，鸿蒙版没有接，按另外两平台在 OCR 不可用时的做法不显示该项。
export const PIN_MENU_ITEMS: PinMenuItem[] = [
  { command: 1, textKey: 'Copy' },
  { command: 2, textKey: 'Save as...' },
  { command: 3, textKey: 'Edit\tSpace' },
  { command: 5, textKey: 'Original size' },
  { command: 6, textKey: 'Keep pins on top by default' },
  { command: 7, textKey: 'Keep this pin on top' },
  { command: 20, textKey: 'Rotate right 90°' },
  { command: 21, textKey: 'Rotate left 90°' },
  { command: 22, textKey: 'Flip horizontally' },
  { command: 23, textKey: 'Flip vertically' },
  { command: 8, textKey: 'Close\tEsc' },
  { command: 9, textKey: 'Close All Pins' },
  { command: 10, textKey: 'Preferences' },
];

// 菜单标题：标签表里 \t 后面是快捷键提示，菜单里用两个空格隔开显示。
export function pinMenuTitle(item: PinMenuItem): string {
  const text: string = label(item.textKey);
  const tab: number = text.indexOf('\t');
  if (tab < 0) {
    return text;
  }
  return `${text.substring(0, tab)}  ${text.substring(tab + 1)}`;
}
