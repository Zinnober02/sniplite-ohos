// 全局快捷键：默认表按方案第 5 节，注册走 inputConsumer.on('hotkeyChange')，
// 启动时用 getAllSystemHotkeys 检查系统占用；槽位含义与 core/action.zig 的 HotkeySlot 一致。

import { inputConsumer } from '@kit.InputKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import sniplite from 'libsniplite.so';
import { LOG_DOMAIN, LOG_TAG, describeError } from './log';
import { JsonObject } from './protocol';
import { abilityContext } from './appState';
import { ensureRecordingPermission, recordingGranted } from './permission';

// OHOS 修饰键键码（@ohos.multimodalInput.keyCode）；inputConsumer 的 preKeys 只收 Ctrl、Shift、Alt。
const KEY_CTRL: number = 2072;
const KEY_SHIFT: number = 2047;
const KEY_ALT: number = 2045;

// 组合键相同判定按修饰键类别，不看左右：系统表里可能给的是右 Ctrl。
const MOD_CTRL: number = 1;
const MOD_SHIFT: number = 2;
const MOD_ALT: number = 4;

export interface HotkeyBinding {
  slot: number;
  combo: string;
}

export interface HotkeyConflict {
  slot: number;
  combo: string;
  owners: string[];
}

interface RegisteredBinding {
  slot: number;
  combo: string;
  options: inputConsumer.HotkeyOptions;
  callback: (event: inputConsumer.HotkeyOptions) => void;
}

interface ParsedCombo {
  preKeys: number[];
  finalKey: number;
  bareMask: number;
}

// 符号名到 OHOS 键码：键名与 core/action.zig 的 Hotkey 解析保持一致。
function keyCodeOf(name: string): number {
  const upper: string = name.toUpperCase();
  if (upper.length === 1) {
    const code: number = upper.charCodeAt(0);
    if (code >= 65 && code <= 90) {
      return 2017 + (code - 65);
    }
    if (code >= 48 && code <= 57) {
      return 2000 + (code - 48);
    }
    return 0;
  }
  if (upper.length >= 2 && upper.charAt(0) === 'F') {
    const number: number = Number(upper.substring(1));
    if (Number.isInteger(number) && number >= 1 && number <= 12) {
      return 2089 + number;
    }
    return 0;
  }
  if (upper.length === 4 && upper.startsWith('NUM')) {
    const digit: number = upper.charCodeAt(3) - 48;
    if (digit >= 0 && digit <= 9) {
      return 2103 + digit;
    }
    return 0;
  }
  switch (upper) {
    case 'PRTSC':
    case 'PRINTSCREEN':
    case 'PRINT':
    case 'SYSRQ':
      return 2079;
    case 'INSERT':
    case 'INS':
      return 2083;
    case 'DELETE':
    case 'DEL':
      return 2071;
    case 'HOME':
      return 2081;
    case 'END':
      return 2082;
    case 'PGUP':
    case 'PAGEUP':
      return 2068;
    case 'PGDN':
    case 'PAGEDOWN':
      return 2069;
    case 'PAUSE':
    case 'BREAK':
      return 2080;
    case 'SCROLLLOCK':
      return 2075;
    case 'SPACE':
      return 2050;
    case 'TAB':
      return 2049;
    case '`':
      return 2056;
    case 'UP':
      return 2012;
    case 'DOWN':
      return 2013;
    case 'LEFT':
      return 2014;
    case 'RIGHT':
      return 2015;
    case 'ESC':
    case 'ESCAPE':
      return 2070;
    case 'ENTER':
      return 2054;
    case 'BACKSPACE':
      return 2055;
    default:
      return 0;
  }
}

// 解析 "Ctrl+Shift+A" 这类组合：1 到 4 个修饰键加一个主键。
function parseCombo(combo: string): ParsedCombo | null {
  const parts: string[] = combo.split('+');
  const preKeys: number[] = [];
  let finalKey: number = 0;
  let bareMask: number = 0;
  for (let index = 0; index < parts.length; index++) {
    const token: string = parts[index].trim();
    if (token.length === 0) {
      return null;
    }
    const upper: string = token.toUpperCase();
    if (upper === 'CTRL' || upper === 'CONTROL') {
      if ((bareMask & MOD_CTRL) !== 0) {
        return null;
      }
      bareMask |= MOD_CTRL;
      preKeys.push(KEY_CTRL);
      continue;
    }
    if (upper === 'SHIFT') {
      if ((bareMask & MOD_SHIFT) !== 0) {
        return null;
      }
      bareMask |= MOD_SHIFT;
      preKeys.push(KEY_SHIFT);
      continue;
    }
    if (upper === 'ALT') {
      if ((bareMask & MOD_ALT) !== 0) {
        return null;
      }
      bareMask |= MOD_ALT;
      preKeys.push(KEY_ALT);
      continue;
    }
    if (finalKey !== 0) {
      return null;
    }
    finalKey = keyCodeOf(token);
    if (finalKey === 0) {
      return null;
    }
  }
  if (finalKey === 0 || preKeys.length === 0 || preKeys.length > 4) {
    return null;
  }
  const parsed: ParsedCombo = { preKeys: preKeys, finalKey: finalKey, bareMask: bareMask };
  return parsed;
}

// 空串、None、off 表示不绑定。
function isUnbound(combo: string): boolean {
  const trimmed: string = combo.trim();
  return trimmed.length === 0 || trimmed.toLowerCase() === 'none' || trimmed.toLowerCase() === 'off';
}

// 把系统表或已注册表里的一组键码归一成修饰键类别。
function modifierMaskOf(keys: number[]): number {
  let mask: number = 0;
  for (let index = 0; index < keys.length; index++) {
    const key: number = keys[index];
    if (key === 2072 || key === 2073) {
      mask |= MOD_CTRL;
    } else if (key === 2047 || key === 2048) {
      mask |= MOD_SHIFT;
    } else if (key === 2045 || key === 2046) {
      mask |= MOD_ALT;
    }
  }
  return mask;
}

let registered: RegisteredBinding[] = [];
// 最近一次下发的组合键表，禁用后恢复时用；禁用期间核心再发新表就换成新表。
let currentBindings: HotkeyBinding[] = [];
let suspended: boolean = false;

export function hotkeysDisabled(): boolean {
  return suspended;
}

export function unregisterAllHotkeys(): void {
  for (let index = 0; index < registered.length; index++) {
    const entry: RegisteredBinding = registered[index];
    try {
      inputConsumer.off('hotkeyChange', entry.options, entry.callback);
    } catch (error) {
      hilog.warn(LOG_DOMAIN, LOG_TAG, '注销全局快捷键 %{public}s（slot %{public}d）失败：%{public}s',
        entry.combo, entry.slot, describeError(error));
    }
  }
  registered = [];
}

// 系统快捷键表；读不到时报错信息，调用方按空表继续（注册时平台仍会报占用）。
async function systemHotkeys(): Promise<inputConsumer.HotkeyOptions[] | null> {
  try {
    return await inputConsumer.getAllSystemHotkeys();
  } catch (error) {
    hilog.warn(LOG_DOMAIN, LOG_TAG, 'getAllSystemHotkeys 失败，跳过系统冲突检查：%{public}s', describeError(error));
    return null;
  }
}

// 注册一组组合键：先注销旧的，再逐个解析、查冲突、订阅。返回值里 conflicts 为空表示全部注册成功。
// 禁用期间只记下表，等恢复后再注册。
export async function registerHotkeys(bindings: HotkeyBinding[]): Promise<HotkeyConflict[]> {
  currentBindings = bindings;
  unregisterAllHotkeys();
  if (suspended) {
    hilog.info(LOG_DOMAIN, LOG_TAG, '全局快捷键已禁用，暂不注册 %{public}d 个组合键', bindings.length);
    return [];
  }
  const system: inputConsumer.HotkeyOptions[] | null = await systemHotkeys();
  const conflicts: HotkeyConflict[] = [];
  const takenCombos: string[] = [];
  const takenSlots: number[] = [];
  for (let index = 0; index < bindings.length; index++) {
    const binding: HotkeyBinding = bindings[index];
    if (isUnbound(binding.combo)) {
      continue;
    }
    const parsed: ParsedCombo | null = parseCombo(binding.combo);
    if (parsed === null) {
      const owners: string[] = ['不支持的组合键（OHOS 全局快捷键需要 1 到 4 个 Ctrl/Shift/Alt 修饰键加一个主键）'];
      conflicts.push({ slot: binding.slot, combo: binding.combo, owners: owners });
      continue;
    }
    // 同一批里的重复组合在本地判掉。
    const signature: string = `${parsed.bareMask}/${parsed.finalKey}`;
    let duplicateOwner: number = -1;
    for (let seen = 0; seen < takenCombos.length; seen++) {
      if (takenCombos[seen] === signature) {
        duplicateOwner = takenSlots[seen];
        break;
      }
    }
    if (duplicateOwner >= 0) {
      const owners: string[] = [`sniplite 槽位 ${duplicateOwner}`];
      conflicts.push({ slot: binding.slot, combo: binding.combo, owners: owners });
      continue;
    }
    if (system !== null) {
      let systemHit: boolean = false;
      for (let sys = 0; sys < system.length; sys++) {
        const entry: inputConsumer.HotkeyOptions = system[sys];
        if (entry.finalKey === parsed.finalKey && modifierMaskOf(entry.preKeys) === parsed.bareMask) {
          systemHit = true;
          break;
        }
      }
      if (systemHit) {
        const owners: string[] = ['system'];
        conflicts.push({ slot: binding.slot, combo: binding.combo, owners: owners });
        continue;
      }
    }
    const options: inputConsumer.HotkeyOptions = {
      preKeys: parsed.preKeys,
      finalKey: parsed.finalKey,
      isRepeat: false,
    };
    const slot: number = binding.slot;
    const combo: string = binding.combo;
    const callback = (event: inputConsumer.HotkeyOptions): void => {
      if (slot === 6 && !recordingGranted()) {
        void ensureRecordingPermission(abilityContext()).then((granted: boolean): void => {
          if (granted) {
            sniplite.hotkey(slot);
          }
        });
        return;
      }
      const dispatched: boolean = sniplite.hotkey(slot);
      if (dispatched) {
        hilog.info(LOG_DOMAIN, LOG_TAG, '全局快捷键 %{public}s 触发槽位 %{public}d', combo, slot);
      } else {
        hilog.warn(LOG_DOMAIN, LOG_TAG, '全局快捷键 %{public}s 触发了槽位 %{public}d，但 sniplite.hotkey 返回 false（核心未启动或槽位越界）',
          combo, slot);
      }
    };
    try {
      inputConsumer.on('hotkeyChange', options, callback);
    } catch (error) {
      const reported: number | undefined = (error as BusinessError).code;
      const code: number = reported === undefined ? 0 : reported;
      let owner: string = `注册失败：${describeError(error)}`;
      if (code === 4200002) {
        owner = 'system';
      } else if (code === 4200003) {
        owner = 'another application';
      }
      const owners: string[] = [owner];
      conflicts.push({ slot: binding.slot, combo: binding.combo, owners: owners });
      hilog.warn(LOG_DOMAIN, LOG_TAG, '全局快捷键 %{public}s（slot %{public}d）注册失败：%{public}s',
        binding.combo, binding.slot, describeError(error));
      continue;
    }
    takenCombos.push(signature);
    takenSlots.push(slot);
    registered.push({ slot: slot, combo: combo, options: options, callback: callback });
    hilog.info(LOG_DOMAIN, LOG_TAG, '全局快捷键 %{public}s 已注册到槽位 %{public}d', combo, slot);
  }
  return conflicts;
}

// 托盘「禁用快捷键」：禁用时注销全部订阅，恢复时按最近的组合键表重新注册。
export async function setHotkeysDisabled(disabled: boolean): Promise<HotkeyConflict[]> {
  if (disabled === suspended) {
    return [];
  }
  suspended = disabled;
  if (disabled) {
    unregisterAllHotkeys();
    hilog.info(LOG_DOMAIN, LOG_TAG, '全局快捷键已禁用');
    return [];
  }
  hilog.info(LOG_DOMAIN, LOG_TAG, '全局快捷键已恢复');
  const conflicts: HotkeyConflict[] = await registerHotkeys(currentBindings);
  if (conflicts.length > 0) {
    for (let index = 0; index < conflicts.length; index++) {
      const conflict: HotkeyConflict = conflicts[index];
      hilog.warn(LOG_DOMAIN, LOG_TAG, '恢复全局快捷键 %{public}s（slot %{public}d）冲突：%{public}s',
        conflict.combo, conflict.slot, conflict.owners.join('、'));
    }
  }
  return conflicts;
}

export function bindingsFromRequest(rows: JsonObject[], what: string): HotkeyBinding[] {
  const bindings: HotkeyBinding[] = [];
  for (let index = 0; index < rows.length; index++) {
    const row: JsonObject = rows[index];
    const slotValue: Object | undefined = row['slot'];
    const comboValue: Object | undefined = row['combo'];
    if (typeof slotValue !== 'number' || !Number.isInteger(slotValue as number) || (slotValue as number) < 0) {
      throw new Error(`${what}.bindings[${index}].slot: 必须是非负整数`);
    }
    if (typeof comboValue !== 'string') {
      throw new Error(`${what}.bindings[${index}].combo: 必须是字符串`);
    }
    bindings.push({ slot: slotValue as number, combo: comboValue as string });
  }
  return bindings;
}
