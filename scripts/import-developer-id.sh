#!/bin/bash
set -euo pipefail

fail() {
  echo "Developer ID 导入失败：$1" >&2
  exit 1
}

[[ "$(uname -s)" == "Darwin" ]] || fail "只能在 macOS 上导入签名证书"
[[ "$#" -eq 1 ]] || { echo "用法：$0 <临时 keychain 路径>" >&2; exit 2; }

keychain_path="$1"
: "${JGV_DEVELOPER_ID_CERTIFICATE_BASE64:?缺少 JGV_DEVELOPER_ID_CERTIFICATE_BASE64}"
: "${JGV_DEVELOPER_ID_CERTIFICATE_PASSWORD:?缺少 JGV_DEVELOPER_ID_CERTIFICATE_PASSWORD}"
: "${JGV_DEVELOPER_ID_APPLICATION:?缺少 JGV_DEVELOPER_ID_APPLICATION}"
: "${JGV_KEYCHAIN_PASSWORD:?缺少 JGV_KEYCHAIN_PASSWORD}"

case "$keychain_path" in
  /tmp/*|"${RUNNER_TEMP:-/tmp}"/*) ;;
  *) fail "临时 keychain 必须位于 /tmp 或 RUNNER_TEMP" ;;
esac
[[ ! -e "$keychain_path" ]] || fail "目标 keychain 已存在：$keychain_path"

certificate_file="$(mktemp /tmp/jgv-developer-id.XXXXXX.p12)"
created_keychain=0
cleanup() {
  rm -f -- "$certificate_file"
  if [[ "$created_keychain" == "1" && "${import_succeeded:-0}" != "1" ]]; then
    security delete-keychain "$keychain_path" 2>/dev/null || true
  fi
}
trap cleanup EXIT

if ! printf '%s' "$JGV_DEVELOPER_ID_CERTIFICATE_BASE64" | base64 --decode > "$certificate_file"; then
  fail "证书 Base64 无法解码"
fi
[[ -s "$certificate_file" ]] || fail "解码后的证书为空"

security create-keychain -p "$JGV_KEYCHAIN_PASSWORD" "$keychain_path"
created_keychain=1
security set-keychain-settings -lut 21600 "$keychain_path"
security unlock-keychain -p "$JGV_KEYCHAIN_PASSWORD" "$keychain_path"
security import "$certificate_file" \
  -k "$keychain_path" \
  -P "$JGV_DEVELOPER_ID_CERTIFICATE_PASSWORD" \
  -T /usr/bin/codesign \
  -T /usr/bin/security >/dev/null
security set-key-partition-list \
  -S apple-tool:,apple:,codesign: \
  -s -k "$JGV_KEYCHAIN_PASSWORD" "$keychain_path" >/dev/null

existing_keychains=()
while IFS= read -r existing; do
  existing="${existing//\"/}"
  existing="${existing#${existing%%[![:space:]]*}}"
  existing="${existing%${existing##*[![:space:]]}}"
  [[ -n "$existing" && "$existing" != "$keychain_path" ]] && existing_keychains+=("$existing")
done < <(security list-keychains -d user)
security list-keychains -d user -s "$keychain_path" "${existing_keychains[@]}"

security find-identity -v -p codesigning "$keychain_path" \
  | grep -F -- "$JGV_DEVELOPER_ID_APPLICATION" >/dev/null \
  || fail "keychain 中找不到指定的 Developer ID Application 身份"

import_succeeded=1
echo "Developer ID 证书已导入临时 keychain；未打印证书或密码内容"
