#!/bin/sh
#
# 解出签名 profile 的 JSON，打印包名、类型、设备与受限 ACL 名单。
#   sh ohos/scripts/profile-acls.sh <profile.p7b>
#
# 受限权限必须出现在 acls.allowed-acls 里才能声明进 module.json5，否则安装报 9568289。
#

set -u

if [ $# -lt 1 ]; then
  echo "用法: sh profile-acls.sh <profile.p7b>" >&2
  exit 2
fi

profile=$1
json=$(openssl smime -verify -inform DER -in "$profile" -noverify -out - 2>/dev/null) || {
  echo "openssl 解析失败：$profile" >&2
  exit 1
}

printf '%s' "$json" | python3 -c '
import json
import sys

profile = json.load(sys.stdin)
bundle = profile.get("bundle-info", {})
print("bundle-name:", bundle.get("bundle-name"))
print("type:", profile.get("type"))
print("device-ids:", profile.get("debug-info", {}).get("device-ids"))
print("allowed-acls:", profile.get("acls", {}).get("allowed-acls"))
print("restricted-permissions:", profile.get("permissions", {}).get("restricted-permissions"))
'