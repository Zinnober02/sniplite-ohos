#!/bin/sh
#
# 鸿蒙端的完整验证：平台库、HAP、签名、安装、启动、hilog。
#
# 在 agent-bridge 上跑（桥端是 /bin/sh）：
#   python3 /storage/Users/currentUser/Develop/zed-ohos/.agent-bridge/bridge.py -t 600 \
#     "sh /storage/Users/currentUser/Develop/sniplite/sniplite-ohos/ohos/scripts/verify-device.sh"
#
# 第 3 步要已登录的 devecocli（auth login）；未登录时脚本停在这里并打印还必须做的事，
# 第 2 步产出的 entry-default-unsigned.hap 装不上（9568320 no signature file）。
#

set -u

repo=/storage/Users/currentUser/Develop/sniplite/sniplite-ohos
project="$repo/ohos"
target=127.0.0.1:36087
bundle=com.zinnober.shiying
ability=EntryAbility
clt=${COMMAND_LINE_TOOL_PATH:-/data/service/hnp/hmos-clt.org/hmos-clt_1.0.0}
export COMMAND_LINE_TOOL_PATH="$clt"
export PATH="/storage/Users/currentUser/.harmonybrew/bin:$PATH"

out="$project/entry/build/default/outputs/default"
unsigned="$out/entry-default-unsigned.hap"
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
  echo "== 2/6 devecocli build"
  cd "$project" || die "无法进入 $project"
  devecocli build --product default --build-mode debug || die "devecocli build 失败"
  ls -l "$out"/*.hap || die "输出目录里没有 HAP"
}

# 签名：devecocli 已登录时才会产出 entry-default-signed.hap。
step_sign() {
  echo "== 3/6 签名"
  cd "$project" || die "无法进入 $project"
  if ! devecocli auth status 2>&1 | grep -q "Current user"; then
    echo "devecocli 未登录，签不了名。"
    echo "必须做的事（二选一）："
    echo "  a) devecocli auth login（浏览器里登录华为账号）后重跑本脚本；"
    echo "  b) 把 AGC 调试 profile 与证书填进 $project/build-profile.json5 的 signingConfigs。"
    return 1
  fi
  if [ ! -f "$signed" ] || [ "$unsigned" -nt "$signed" ]; then
    devecocli build --product default --build-mode debug || die "签名构建失败"
  fi
  [ -f "$signed" ] || die "没有 $signed：核对 build-profile.json5 的 signingConfigs 与 product 的 signingConfig"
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
step_sign || die "签名未就绪，安装与启动跳过"
step_install
step_start
step_log
echo "== 完成"