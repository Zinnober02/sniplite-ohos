// host op 的请求解析与答复成型：形状检查集中在这里，字段不对就抛出带位置的原因。

export type JsonObject = Record<string, Object>;

// ---- op 结果与通知的形状：object literal 必须有明确的接口，JSON.stringify 之后就是回给 native 的 json ----

export interface WindowIdResult {
  windowId: number;
}

export interface DialogWindowResult {
  windowId: number;
  surfaceId: string;
}

// 结果为空对象 {} 的 op：destroyWindow、setWindowRect、setWindowVisible、setWindowTopmost。
export interface EmptyResult {
}

export interface SavePathResult {
  fd: number;
  uri: string;
}

export interface PickFolderResult {
  path: string;
}

export interface WindowInfoRow {
  displayId: number;
  windowId: number;
  showing: boolean;
  label: string;
}

export interface WindowListResult {
  windows: WindowInfoRow[];
}

export interface SnapshotImage {
  windowId: number;
  width: number;
  height: number;
  stride: number;
  path: string;
}

export interface WindowSnapshotResult {
  images: Array<SnapshotImage | null>;
}

export interface FontsResult {
  families: string[];
}

export interface HotkeyConflictRow {
  slot: number;
  combo: string;
  owners: string[];
}

export interface HotkeysResult {
  conflicts: HotkeyConflictRow[];
}

export interface ErrorResult {
  error: string;
  cancelled?: boolean;
}

// 用户取消（选择器、对话框）时的异常：答复里带 cancelled: true。
export class CancelledError extends Error {
  constructor(reason: string) {
    super(reason);
  }
}

export function parseJsonObject(text: string, what: string): JsonObject {
  let parsed: Object;
  try {
    parsed = JSON.parse(text) as Object;
  } catch (error) {
    throw new Error(`${what}: 请求不是合法 JSON`);
  }
  if (typeof parsed !== 'object' || parsed === null || Array.isArray(parsed)) {
    throw new Error(`${what}: 请求必须是 JSON 对象`);
  }
  return parsed as JsonObject;
}

export function stringField(source: JsonObject, key: string, what: string): string {
  const value: Object | undefined = source[key];
  if (typeof value !== 'string') {
    throw new Error(`${what}.${key}: 必须是字符串`);
  }
  return value as string;
}

export function optionalStringField(source: JsonObject, key: string, what: string): string | undefined {
  const value: Object | undefined = source[key];
  if (value === undefined) {
    return undefined;
  }
  if (typeof value !== 'string') {
    throw new Error(`${what}.${key}: 必须是字符串`);
  }
  return value as string;
}

export function intField(source: JsonObject, key: string, what: string): number {
  const value: Object | undefined = source[key];
  if (typeof value !== 'number' || !Number.isInteger(value as number)) {
    throw new Error(`${what}.${key}: 必须是整数`);
  }
  return value as number;
}

export function optionalIntField(source: JsonObject, key: string, what: string): number | undefined {
  const value: Object | undefined = source[key];
  if (value === undefined) {
    return undefined;
  }
  return intField(source, key, what);
}

export function boolField(source: JsonObject, key: string, what: string): boolean {
  const value: Object | undefined = source[key];
  if (typeof value !== 'boolean') {
    throw new Error(`${what}.${key}: 必须是布尔值`);
  }
  return value as boolean;
}

export function optionalBoolField(source: JsonObject, key: string, what: string): boolean | undefined {
  const value: Object | undefined = source[key];
  if (value === undefined) {
    return undefined;
  }
  return boolField(source, key, what);
}

// 矩形写作 [left, top, right, bottom]，物理像素，左上原点。
export function rectField(source: JsonObject, key: string, what: string): number[] {
  const value: Object | undefined = source[key];
  if (!Array.isArray(value)) {
    throw new Error(`${what}.${key}: 必须是 [left, top, right, bottom]`);
  }
  const raw: Object[] = value as Object[];
  if (raw.length !== 4) {
    throw new Error(`${what}.${key}: 必须是 4 个数字`);
  }
  const rect: number[] = [];
  for (let index = 0; index < 4; index++) {
    if (typeof raw[index] !== 'number' || !Number.isInteger(raw[index] as number)) {
      throw new Error(`${what}.${key}[${index}]: 必须是整数`);
    }
    rect.push(raw[index] as number);
  }
  if (rect[2] <= rect[0] || rect[3] <= rect[1]) {
    throw new Error(`${what}.${key}: 右边界必须大于左边界、下边界必须大于上边界`);
  }
  return rect;
}

export function optionalRectField(source: JsonObject, key: string, what: string): number[] | undefined {
  if (source[key] === undefined) {
    return undefined;
  }
  return rectField(source, key, what);
}

export function objectListField(source: JsonObject, key: string, what: string): JsonObject[] {
  const value: Object | undefined = source[key];
  if (!Array.isArray(value)) {
    throw new Error(`${what}.${key}: 必须是数组`);
  }
  const items: Object[] = value as Object[];
  const result: JsonObject[] = [];
  for (let index = 0; index < items.length; index++) {
    if (typeof items[index] !== 'object' || items[index] === null || Array.isArray(items[index])) {
      throw new Error(`${what}.${key}[${index}]: 必须是对象`);
    }
    result.push(items[index] as JsonObject);
  }
  return result;
}

export function intListField(source: JsonObject, key: string, what: string): number[] {
  const value: Object | undefined = source[key];
  if (!Array.isArray(value)) {
    throw new Error(`${what}.${key}: 必须是整数数组`);
  }
  const items: Object[] = value as Object[];
  const result: number[] = [];
  for (let index = 0; index < items.length; index++) {
    if (typeof items[index] !== 'number' || !Number.isInteger(items[index] as number)) {
      throw new Error(`${what}.${key}[${index}]: 必须是整数`);
    }
    result.push(items[index] as number);
  }
  return result;
}
