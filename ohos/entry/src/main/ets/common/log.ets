// 与平台库共用的日志域与标签：hilog 里按 Sniplite 过滤就是这一个应用的全部日志。

import { BusinessError } from '@kit.BasicServicesKit';

export const LOG_DOMAIN: number = 0xD001;
export const LOG_TAG: string = 'Sniplite';

// 平台异常的用户可读形态：BusinessError 带 code 与 message，普通 Error 只有 message。
export function describeError(error: Object): string {
  if (error instanceof Error) {
    const message: string = (error as Error).message;
    const code: number | undefined = (error as BusinessError).code;
    if (code === undefined) {
      return message;
    }
    return `code=${code} ${message}`;
  }
  return JSON.stringify(error);
}
