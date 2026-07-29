#!/bin/bash
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
project_dir="$(cd "$script_dir/.." && pwd)"

fail() {
  echo "签名与公证失败：$1" >&2
  exit 1
}

[[ "$(uname -s)" == "Darwin" ]] || fail "只能在 macOS 上签名和公证"
[[ "$#" -eq 2 ]] || { echo "用法：$0 <应用.app> <公证后的 ZIP 输出路径>" >&2; exit 2; }

app_path="$1"
output_zip="$2"
: "${JGV_DEVELOPER_ID_APPLICATION:?缺少 JGV_DEVELOPER_ID_APPLICATION}"
: "${JGV_NOTARY_PROFILE:?缺少 JGV_NOTARY_PROFILE}"
: "${JGV_NOTARY_KEYCHAIN:?缺少 JGV_NOTARY_KEYCHAIN}"
[[ -f "$JGV_NOTARY_KEYCHAIN" ]] || fail "找不到 notarytool 临时 keychain"

[[ -d "$app_path" && -f "$app_path/Contents/Info.plist" ]] || fail "找不到有效应用：$app_path"
main_executable="$app_path/Contents/MacOS/JiGuangVisionMac"
[[ -x "$main_executable" ]] || fail "应用缺少主程序"
sparkle_framework="$app_path/Contents/Frameworks/Sparkle.framework"
sparkle_binary="$(find "$sparkle_framework/Versions" -mindepth 2 -maxdepth 2 -type f -name Sparkle -print -quit)"
[[ -n "$sparkle_binary" ]] || fail "应用缺少 Sparkle.framework 主二进制"
sparkle_version_dir="$(dirname "$sparkle_binary")"
sparkle_installer="$sparkle_version_dir/XPCServices/Installer.xpc"
sparkle_downloader="$sparkle_version_dir/XPCServices/Downloader.xpc"
sparkle_autoupdate="$sparkle_version_dir/Autoupdate"
sparkle_updater="$sparkle_version_dir/Updater.app"
for sparkle_component in \
  "$sparkle_installer" \
  "$sparkle_downloader" \
  "$sparkle_autoupdate" \
  "$sparkle_updater"; do
  [[ -e "$sparkle_component" ]] || fail "Sparkle 发行结构不完整：$sparkle_component"
done
for command_name in codesign ditto file security spctl swift xcrun; do
  command -v "$command_name" >/dev/null 2>&1 || fail "缺少命令：$command_name"
done
security find-identity -v -p codesigning \
  | grep -F -- "$JGV_DEVELOPER_ID_APPLICATION" >/dev/null \
  || fail "当前 keychain 中找不到指定的 Developer ID Application 身份"

work_dir="$(mktemp -d /tmp/jgv-notarize.XXXXXX)"
cleanup() {
  if [[ "$work_dir" == /tmp/jgv-notarize.* && -d "$work_dir" ]]; then
    rm -rf -- "$work_dir"
  fi
}
trap cleanup EXIT

xattr -cr "$app_path"

# 先签所有裸 Mach-O，再按路径深度由内向外签 bundle，最后签主应用。
# 这会覆盖 Sparkle 等 Framework 内的 XPC/App 嵌套结构，而不依赖 --deep 的隐式行为。
while IFS= read -r candidate; do
  if file "$candidate" | grep -q 'Mach-O'; then
    case "$candidate" in
      */Sparkle.framework/*)
        continue
        ;;
      "$main_executable"|*/Contents/MacOS/*|*/Sparkle.framework/Versions/*/Sparkle)
        continue
        ;;
    esac
    codesign --force \
      --sign "$JGV_DEVELOPER_ID_APPLICATION" \
      --options runtime \
      --timestamp \
      --preserve-metadata=entitlements \
      "$candidate"
  fi
done < <(find "$app_path/Contents" -type f)

while IFS=$'\t' read -r _depth bundle; do
  [[ -n "$bundle" ]] || continue
  case "$bundle" in
    "$sparkle_framework"|"$sparkle_framework"/*) continue ;;
  esac
  codesign --force \
    --sign "$JGV_DEVELOPER_ID_APPLICATION" \
    --options runtime \
    --timestamp \
    --preserve-metadata=entitlements \
    "$bundle"
done < <(
  find "$app_path/Contents" -type d \( \
    -name '*.framework' -o -name '*.xpc' -o -name '*.appex' -o \
    -name '*.app' -o -name '*.bundle' \
  \) -print \
    | awk '{ path=$0; depth=gsub("/", "/", path); print depth "\t" $0 }' \
    | sort -rn
)

# Sparkle 官方手工签名顺序：Installer、Downloader、Autoupdate、Updater、
# framework。只有 Downloader.xpc 允许保留它自己的 entitlement。
codesign --force \
  --sign "$JGV_DEVELOPER_ID_APPLICATION" \
  --options runtime --timestamp \
  "$sparkle_installer"
codesign --force \
  --sign "$JGV_DEVELOPER_ID_APPLICATION" \
  --options runtime --timestamp \
  --preserve-metadata=entitlements \
  "$sparkle_downloader"
codesign --force \
  --sign "$JGV_DEVELOPER_ID_APPLICATION" \
  --options runtime --timestamp \
  "$sparkle_autoupdate"
codesign --force \
  --sign "$JGV_DEVELOPER_ID_APPLICATION" \
  --options runtime --timestamp \
  "$sparkle_updater"
codesign --force \
  --sign "$JGV_DEVELOPER_ID_APPLICATION" \
  --options runtime --timestamp \
  "$sparkle_framework"

if codesign -d --entitlements :- "$sparkle_autoupdate" 2>/dev/null \
  | grep -q 'com.apple.application-identifier'; then
  fail "Sparkle Autoupdate 错误保留了 application-identifier entitlement"
fi

codesign --force \
  --sign "$JGV_DEVELOPER_ID_APPLICATION" \
  --options runtime \
  --timestamp \
  --preserve-metadata=entitlements \
  "$app_path"
codesign --verify --deep --strict --verbose=2 "$app_path"

signature_info="$(codesign -dv --verbose=4 "$app_path" 2>&1)"
grep -q '^Authority=Developer ID Application:' <<<"$signature_info" \
  || fail "签名结束后仍未检测到 Developer ID Application Authority"
if grep -q '^Signature=adhoc$' <<<"$signature_info"; then
  fail "签名结束后应用仍是 ad-hoc 签名"
fi

submission_zip="$work_dir/submission.zip"
submission_json="$work_dir/notary-result.json"
ditto -c -k --norsrc --keepParent "$app_path" "$submission_zip"
if ! xcrun notarytool submit "$submission_zip" \
  --keychain-profile "$JGV_NOTARY_PROFILE" \
  --keychain "$JGV_NOTARY_KEYCHAIN" \
  --wait --output-format json > "$submission_json"; then
  cat "$submission_json" >&2
  fail "Apple notarytool 提交失败"
fi

if ! swift -e '
import Foundation
let url = URL(fileURLWithPath: CommandLine.arguments[1])
let data = try Data(contentsOf: url)
guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      object["status"] as? String == "Accepted" else {
  throw NSError(domain: "JiGuangNotary", code: 1)
}
' "$submission_json"; then
  cat "$submission_json" >&2
  fail "Apple 公证结果不是 Accepted"
fi

xcrun stapler staple "$app_path"
xcrun stapler validate "$app_path"
codesign --verify --deep --strict --verbose=2 "$app_path"
spctl --assess --type execute --verbose=4 "$app_path"

final_zip="$work_dir/final.zip"
ditto -c -k --norsrc --keepParent "$app_path" "$final_zip"
mkdir -p "$(dirname "$output_zip")"
mv -f "$final_zip" "$output_zip"

"$script_dir/verify-release-artifacts.sh" \
  --signature developer-id --require-notarization "$app_path" "$output_zip"
echo "Developer ID 签名、公证、Stapling 与 Gatekeeper 验证全部通过：$output_zip"
shasum -a 256 "$output_zip"
