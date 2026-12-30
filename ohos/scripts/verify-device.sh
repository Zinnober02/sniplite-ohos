#!/bin/sh
#
# 鸿蒙端的完整验证：平台库、HAP、签名产物、安装、启动、hilog。
#
# 在 agent-bridge 上跑（桥端是 /bin/sh）：
#   python3 /storage/Users/currentUser/Develop/zed-ohos/.agent-bridge/bridge.py -t 600 \
#     "sh /storage/Users/currentUser/Develop/sniplite/sniplite-ohos/ohos/scripts/verify-device.sh"
#
# HAP 用本机的 hvigor 副本构建：副本把 ohos/.secrets/sign-config.json5 的签名方案并入
# build-profile.json5，不需要 devecocli 登录。
#

set -u

repo=/storage/Users/currentUser/Develop/sniplite/sniplite-ohos
project="$repo/ohos"
target=127.0.0.1:36087
bundle=com.zinnober.shiying
ability=EntryAbility
clt=${COMMAND_LINE_TOOL_PATH:-/data/service/hnp/hmos-clt.org/hmos-clt_1.0.0}
node_bin="$clt/node/bin"
hvigor="$repo/.local/hmos-clt/hvigor/bin/hvigorw.js"
export COMMAND_LINE_TOOL_PATH="$clt"
export DEVECO_SDK_HOME="$clt/sdk"
export PATH="$node_bin:/storage/Users/currentUser/.harmonybrew/bin:$PATH"

out="$project/entry/build/default/outputs/default"
signed="$out/entry-default-signed.hap"

die() {
  echo "verify: $*" >&2
  exit 1
}

step_zig() {
  echo "== 1/6 zig build ohos"
  cd "$repo" || die "无法进入 $repo"
  zig build ohos || die "zig build ohos 失败"
  ls -l "$repo/zig-out/lib/libsniplite.so" "$project/entry/libs/arm64-v8a/libsniplite.so" || die "没有 libsniplite.so"
}

step_hap() {
  echo "== 2/6 hvigor assembleHap"
  [ -f "$hvigor" ] || die "没有 hvigor 副本：$hvigor"
  cd "$project" || die "无法进入 $project"
  "$node_bin/node" "$hvigor" assembleHap --mode module -p product=default -p buildMode=debug || die "hvigor assembleHap 失败"
  ls -l "$out"/*.hap || die "输出目录里没有 HAP"
}

step_sign() {
  echo "== 3/6 签名产物"
  [ -s "$signed" ] || die "没有 $signed：核对 ohos/.secrets/sign-config.json5 与 hvigor 副本"
  ls -l "$signed"
}

step_install() {
  echo "== 4/6 hdc install"
  hdc -t "$target" install -r "$signed" || die "安装失败"
}

step_start() {
  echo "== 5/6 aa start"
  hdc -t "$target" shell "hilog -r" >/dev/null 2>&1
  hdc -t "$target" shell aa start -a "$ability" -b "$bundle" || die "启动失败"
  hdc -t "$target" shell "sleep 2"
}

step_log() {
  echo "== 6/6 hilog：Sniplite 标签的全部输出"
  hdc -t "$target" shell "hilog -x | grep Sniplite | tail -60"
  echo "-- 本应用在本应用日志域上的错误级输出 --"
  hdc -t "$target" shell "hilog -x -L E | grep 'A0D001/com.zinnober.shiying' | tail -20"
  echo "-- 致命级（FATAL 与 abort 都落在这里） --"
  hdc -t "$target" shell "hilog -x -L F | grep sniplite | tail -10"
  echo "-- 进程还在就说明没有崩（shell 里 ls /data/log 会被拒，崩溃现场用 hdc file recv 取，见 ohos-porting-notes/platform/debugging.md） --"
  hdc -t "$target" shell "ps -ef | grep com.zinnober.shiying | grep -v grep"
}

step_zig
step_hap
step_sign
step_install
step_start
step_log
echo "== 完成"
