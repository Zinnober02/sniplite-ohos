// @ts-nocheck – Template file, only used when copied into a project directory
import { appTasks } from '@ohos/hvigor-ohos-plugin';
import { Json5Reader } from '@ohos/hvigor';
import * as fs from 'fs';
import * as path from 'path';

// hvigor 7.26.18 还不读 .sign/sign-config.json5，由 hvigorfile 把该签名配置交给构建。
function signConfigOverride(): Object | undefined {
  const file = path.resolve(__dirname, '.sign/sign-config.json5');
  if (!fs.existsSync(file)) {
    return undefined;
  }
  const config = Json5Reader.getJson5Obj(file);
  const list = config.signingConfigs;
  if (!Array.isArray(list)) {
    return undefined;
  }
  const item = list.find((entry): boolean => entry.name === 'default');
  return item === undefined ? undefined : { type: item.type, material: item.material };
}

const signingConfig = signConfigOverride();

export default {
  system: appTasks /* Built-in plugin of Hvigor. It cannot be modified. */,
  plugins: [] /* Custom plugin to extend the functionality of Hvigor. */,
  config: signingConfig === undefined ? {} : { ohos: { overrides: { signingConfig } } },
};
