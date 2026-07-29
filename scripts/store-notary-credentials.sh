#!/bin/bash
set -euo pipefail

fail() {
  echo "公证凭据存储失败：$1" >&2
  exit 1
}

[[ "$(uname -s)" == "Darwin" ]] || fail "只能在 macOS 上存储 notarytool 凭据"
[[ "$#" -eq 2 ]] || { echo "用法：$0 <临时 keychain 路径> <profile 名称>" >&2; exit 2; }

keychain_path="$1"
profile_name="$2"
: "${JGV_NOTARY_APPLE_ID:?缺少 JGV_NOTARY_APPLE_ID}"
: "${JGV_NOTARY_TEAM_ID:?缺少 JGV_NOTARY_TEAM_ID}"
: "${JGV_NOTARY_PASSWORD:?缺少 JGV_NOTARY_PASSWORD}"
[[ -f "$keychain_path" ]] || fail "找不到临时 keychain：$keychain_path"
[[ "$profile_name" =~ ^[A-Za-z0-9._-]+$ ]] || fail "profile 名称含有不安全字符"
command -v expect >/dev/null 2>&1 || fail "缺少 /usr/bin/expect"

# 通过受控伪终端回答 notarytool 的安全提示。密码不会进入 notarytool 的
# argv、日志或子进程环境；Expect 读取后立刻从其环境删除。
export JGV_NOTARY_KEYCHAIN_PATH="$keychain_path"
export JGV_NOTARY_PROFILE_NAME="$profile_name"
if ! /usr/bin/expect <<'EXPECT'
set timeout 120
log_user 0
set password $env(JGV_NOTARY_PASSWORD)
unset env(JGV_NOTARY_PASSWORD)
set appleID $env(JGV_NOTARY_APPLE_ID)
set teamID $env(JGV_NOTARY_TEAM_ID)
set keychain $env(JGV_NOTARY_KEYCHAIN_PATH)
set profile $env(JGV_NOTARY_PROFILE_NAME)
spawn xcrun notarytool store-credentials $profile --apple-id $appleID --team-id $teamID --keychain $keychain
expect {
  -re {App-specific password.*:} {
    send -- "$password\r"
    set password ""
    exp_continue
  }
  timeout { exit 124 }
  eof
}
set result [wait]
exit [lindex $result 3]
EXPECT
then
  fail "notarytool 未能验证并存储凭据"
fi

unset JGV_NOTARY_PASSWORD
echo "notarytool 凭据已写入临时 keychain profile；密码未进入命令参数或日志"
