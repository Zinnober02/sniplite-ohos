// 输入法承载节点的登记表：imeCaret 通知按屏幕找到该定光标的页面。

// 光标矩形，物理像素、屏幕坐标，与 host op imeCaret 的 rect 同义。
export interface ImeRect {
  left: number;
  top: number;
  right: number;
  bottom: number;
}

export interface ImeTarget {
  windowId: number;
  displayId: number;
  kind: string;
  // rect 为 null 表示收回焦点与节点。
  setCaret: (rect: ImeRect | null) => void;
}

let targets: ImeTarget[] = [];

export function registerImeTarget(target: ImeTarget): void {
  unregisterImeTarget(target.windowId);
  targets.push(target);
}

export function unregisterImeTarget(windowId: number): void {
  const kept: ImeTarget[] = [];
  for (let index = 0; index < targets.length; index++) {
    if (targets[index].windowId !== windowId) {
      kept.push(targets[index]);
    }
  }
  targets = kept;
}

// 一个屏幕上的承载节点：优先 overlay（标注的输入发生在那），否则取窗口编号最大的那个。
function chooseTarget(displayId: number): ImeTarget | null {
  let chosen: ImeTarget | null = null;
  for (let index = 0; index < targets.length; index++) {
    const candidate: ImeTarget = targets[index];
    if (candidate.displayId !== displayId) {
      continue;
    }
    if (chosen === null) {
      chosen = candidate;
      continue;
    }
    const candidateIsOverlay: boolean = candidate.kind === 'overlay';
    const chosenIsOverlay: boolean = chosen.kind === 'overlay';
    if (candidateIsOverlay && !chosenIsOverlay) {
      chosen = candidate;
      continue;
    }
    if (candidateIsOverlay === chosenIsOverlay && candidate.windowId > chosen.windowId) {
      chosen = candidate;
    }
  }
  return chosen;
}

// 把光标交给某个屏幕上的承载节点；同一个屏幕上其余节点收回焦点。没有承载节点返回 false。
export function setImeCaret(displayId: number, rect: ImeRect | null): boolean {
  const chosen: ImeTarget | null = chooseTarget(displayId);
  if (chosen === null) {
    return false;
  }
  for (let index = 0; index < targets.length; index++) {
    const target: ImeTarget = targets[index];
    if (target.displayId === displayId && target.windowId !== chosen.windowId) {
      target.setCaret(null);
    }
  }
  chosen.setCaret(rect);
  return true;
}
