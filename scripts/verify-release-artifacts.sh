#!/bin/bash
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
project_dir="$(cd "$script_dir/.." && pwd)"
expected_signature="ad-hoc"
require_notarization=0
minimum_sdk=""

usage() {
  cat >&2 <<'EOF'
用法：verify-release-artifacts.sh [--signature ad-hoc|developer-id] [--minimum-sdk 版本] [--require-notarization] <应用.app> <应用.zip>
EOF
  exit 2
}

fail() {
  echo "发行产物验证失败：$1" >&2
  exit 1
}

while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --signature)
      [[ "$#" -ge 2 ]] || usage
      expected_signature="$2"
      shift 2
      ;;
    --require-notarization)
      require_notarization=1
      shift
      ;;
    --minimum-sdk)
      [[ "$#" -ge 2 ]] || usage
      minimum_sdk="$2"
      shift 2
      ;;
    --help|-h)
      usage
      ;;
    --*)
      usage
      ;;
    *)
      break
      ;;
  esac
done

[[ "$expected_signature" == "ad-hoc" || "$expected_signature" == "developer-id" ]] || usage
[[ "$#" -eq 2 ]] || usage

source_app="$1"
source_zip="$2"
app_name="$(basename "$source_app")"
declared_version="$(tr -d '[:space:]' < "$project_dir/VERSION")"

[[ "$(uname -s)" == "Darwin" ]] || fail "只能在 macOS 上验证应用签名"
for command_name in codesign ditto file otool unzip xcrun; do
  command -v "$command_name" >/dev/null 2>&1 || fail "缺少命令：$command_name"
done
[[ -d "$source_app" ]] || fail "找不到应用：$source_app"
[[ -f "$source_zip" ]] || fail "找不到 ZIP：$source_zip"
[[ -f "$source_app/Contents/Info.plist" ]] || fail "应用缺少 Info.plist"

if unzip -Z1 "$source_zip" | awk '/^\// || /(^|\/)\.\.($|\/)/ { bad=1 } END { exit !bad }'; then
  fail "ZIP 包含绝对路径或路径穿越项"
fi

work_dir="$(mktemp -d /tmp/jgv-release-verify.XXXXXX)"
cleanup() {
  if [[ "$work_dir" == /tmp/jgv-release-verify.* && -d "$work_dir" ]]; then
    rm -rf -- "$work_dir"
  fi
}
trap cleanup EXIT

loose_app="$work_dir/loose/$app_name"
zip_root="$work_dir/zip"
mkdir -p "$(dirname "$loose_app")" "$zip_root"
ditto --noextattr "$source_app" "$loose_app"
ditto -x -k "$source_zip" "$zip_root"
zip_app="$zip_root/$app_name"
[[ -d "$zip_app" ]] || fail "ZIP 根目录没有且仅没有预期应用：$app_name"
[[ "$(find "$zip_root" -mindepth 1 -maxdepth 1 -type d -name '*.app' | wc -l | tr -d ' ')" == "1" ]] \
  || fail "ZIP 必须只包含一个顶层应用"
[[ "$(find "$zip_root" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" == "1" ]] \
  || fail "ZIP 顶层不得包含应用之外的文件或目录"
xattr -cr "$loose_app" "$zip_app"

verify_app() {
  local app="$1"
  local label="$2"
  local plist_version plist_display_name plist_icon_file signature_info candidate_signature feed_url public_key sparkle_version
  local verify_before_extraction require_signed_feed signed_feed_expiration
  local executable build_details platform sdk_version

  plist_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")"
  [[ "$plist_version" == "$declared_version" ]] \
    || fail "${label} 版本为 ${plist_version}，与 VERSION $declared_version 不一致"
  plist_display_name="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleDisplayName' "$app/Contents/Info.plist")"
  plist_icon_file="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconFile' "$app/Contents/Info.plist")"
  [[ "$plist_display_name" == "JiGuang Vision" ]] || fail "$label 的产品名称不正确：$plist_display_name"
  [[ "$plist_icon_file" == "AppIcon.icns" ]] || fail "$label 的图标声明不正确：$plist_icon_file"
  [[ -f "$app/Contents/Resources/AppIcon.icns" ]] || fail "$label 缺少 AppIcon.icns"
  [[ -f "$app/Contents/Resources/AppIcon.png" ]] || fail "$label 缺少标题栏品牌图标"
  feed_url="$(/usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "$app/Contents/Info.plist")"
  [[ "$feed_url" == "https://raw.githubusercontent.com/JiGuangYa/jiguang-vision-mac/main/appcast.xml" ]] \
    || fail "$label 的私有仓库更新源不正确：$feed_url"
  public_key="$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$app/Contents/Info.plist")"
  [[ "$(printf '%s' "$public_key" | base64 --decode | wc -c | tr -d ' ')" == "32" ]] \
    || fail "$label 的 SUPublicEDKey 不是 32-byte Ed25519 公钥"
  verify_before_extraction="$(/usr/libexec/PlistBuddy -c 'Print :SUVerifyUpdateBeforeExtraction' "$app/Contents/Info.plist")"
  require_signed_feed="$(/usr/libexec/PlistBuddy -c 'Print :SURequireSignedFeed' "$app/Contents/Info.plist")"
  signed_feed_expiration="$(/usr/libexec/PlistBuddy -c 'Print :SUSignedFeedFailureExpirationInterval' "$app/Contents/Info.plist")"
  [[ "$verify_before_extraction" == "true" ]] \
    || fail "$label 未启用解压前更新签名验证"
  [[ "$require_signed_feed" == "true" ]] || fail "$label 未强制验证签名 feed"
  [[ "$signed_feed_expiration" == "0" ]] \
    || fail "$label 的签名 feed 失败策略不是 fail closed"
  [[ -f "$app/Contents/Frameworks/Sparkle.framework/Resources/Info.plist" ]] \
    || fail "$label 缺少 Sparkle.framework Info.plist"
  sparkle_version="$(
    /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' \
      "$app/Contents/Frameworks/Sparkle.framework/Resources/Info.plist"
  )"
  [[ "$sparkle_version" == "2.9.2" ]] || fail "$label 嵌入的 Sparkle 版本不是 2.9.2：$sparkle_version"
  codesign --verify --deep --strict --verbose=2 "$app"
  signature_info="$(codesign -dv --verbose=4 "$app" 2>&1)"
  if [[ "$expected_signature" == "ad-hoc" ]]; then
    grep -q '^Signature=adhoc$' <<<"$signature_info" \
      || fail "$label 不是明确的 ad-hoc 签名"
  else
    grep -q '^Authority=Developer ID Application:' <<<"$signature_info" \
      || fail "$label 未使用 Developer ID Application 签名"
    if grep -q '^TeamIdentifier=not set$' <<<"$signature_info"; then
      fail "$label 的 Developer ID 签名缺少 TeamIdentifier"
    fi
  fi

  while IFS= read -r candidate; do
    if file "$candidate" | grep -q 'Mach-O'; then
      codesign --verify --strict --verbose=2 "$candidate"
      candidate_signature="$(codesign -dv --verbose=4 "$candidate" 2>&1)"
      if [[ "$expected_signature" == "ad-hoc" ]]; then
        grep -q '^Signature=adhoc$' <<<"$candidate_signature" \
          || fail "$label 的嵌套 Mach-O 不是 ad-hoc 签名：$candidate"
      else
        grep -q '^Authority=Developer ID Application:' <<<"$candidate_signature" \
          || fail "$label 的嵌套 Mach-O 未使用 Developer ID：$candidate"
        if grep -q '^Signature=adhoc$' <<<"$candidate_signature"; then
          fail "$label 的嵌套 Mach-O 仍是 ad-hoc 签名：$candidate"
        fi
      fi
      while IFS= read -r dependency; do
        case "$dependency" in
          /System/Library/*|/usr/lib/*|@rpath/*|@loader_path/*|@executable_path/*) ;;
          *) fail "${label} 包含未打包的动态库依赖：${dependency}（${candidate}）" ;;
        esac
      done < <(otool -L "$candidate" | awk '/^\t/{print $1}' | sort -u)
    fi
  done < <(find "$app/Contents" -type f)

  [[ -x "$app/Contents/Resources/jgv-cli" ]] || fail "$label 缺少 jgv-cli"
  [[ -x "$app/Contents/Resources/tools/ffmpeg" ]] || fail "$label 缺少 FFmpeg"
  [[ -x "$app/Contents/Resources/tools/ffprobe" ]] || fail "$label 缺少 FFprobe"
  [[ -x "$app/Contents/Resources/tools/realesrgan-ncnn-vulkan" ]] || fail "$label 缺少 Real-ESRGAN"
  [[ -x "$app/Contents/Resources/tools/rife-ncnn-vulkan" ]] || fail "$label 缺少 RIFE"
  [[ -f "$app/Contents/Resources/licenses/SPARKLE-LICENSE.txt" ]] || fail "$label 缺少 Sparkle 完整许可证"

  [[ -f "$app/Contents/Resources/licenses/REAL-ESRGAN-BSD-3-CLAUSE.txt" ]] || fail "$label 缺少 Real-ESRGAN 权重完整许可证"
  cmp -s "$project_dir/Resources/REAL-ESRGAN-BSD-3-CLAUSE.txt" "$app/Contents/Resources/licenses/REAL-ESRGAN-BSD-3-CLAUSE.txt" \
    || fail "$label 的 Real-ESRGAN 权重许可证与原文不一致"

  # Every bundled FFmpeg binary and Homebrew library must be listed with its
  # formula, and every listed formula must ship its license texts.
  components="$app/Contents/Resources/licenses/BUNDLED-COMPONENTS.tsv"
  [[ -f "$components" ]] || fail "$label 缺少打包组件清单 BUNDLED-COMPONENTS.tsv"
  while IFS= read -r bundled; do
    awk -F'\t' -v file="$bundled" 'NR > 1 && $1 == file { found = 1 } END { exit !found }' "$components" \
      || fail "$label 的组件清单未列出：$bundled"
  done < <(
    printf 'Contents/Resources/tools/ffmpeg\nContents/Resources/tools/ffprobe\n'
    find "$app/Contents/Frameworks" -maxdepth 1 -type f -name '*.dylib' | sed "s#^$app/##"
  )
  while IFS= read -r formula; do
    [[ -n "$(ls -A "$app/Contents/Resources/licenses/homebrew/$formula" 2>/dev/null)" ]] \
      || fail "$label 缺少 $formula 的许可证文件"
  done < <(awk -F'\t' 'NR > 1 { print $2 }' "$components" | sort -u)

  if [[ -n "$minimum_sdk" ]]; then
    for executable in \
      "$app/Contents/MacOS/JiGuangVisionMac" \
      "$app/Contents/Resources/jgv-cli"; do
      build_details="$(xcrun vtool -show-build "$executable")"
      platform="$(awk '$1 == "platform" { print $2; exit }' <<<"$build_details")"
      sdk_version="$(awk '$1 == "sdk" { print $2; exit }' <<<"$build_details")"
      [[ "$platform" == "MACOS" ]] \
        || fail "${label} 的 Mach-O 平台不是 MACOS：$executable"
      awk -v actual="$sdk_version" -v required="$minimum_sdk" \
        'BEGIN { exit !((actual + 0) >= (required + 0)) }' \
        || fail "${label} 的 SDK ${sdk_version} 低于要求 ${minimum_sdk}：$executable"
    done
  fi

  env PATH="/usr/bin:/bin" "$app/Contents/Resources/tools/ffmpeg" -version >/dev/null
  env PATH="/usr/bin:/bin" "$app/Contents/Resources/tools/ffprobe" -version >/dev/null
  env PATH="/usr/bin:/bin" "$app/Contents/Resources/jgv-cli" check >/dev/null

  if [[ "$require_notarization" == "1" ]]; then
    xcrun stapler validate "$app"
    spctl --assess --type execute --verbose=4 "$app"
  fi
}

verify_app "$loose_app" "松散应用"
verify_app "$zip_app" "ZIP 内应用"
diff -qr --no-dereference "$loose_app" "$zip_app" >/dev/null \
  || fail "松散应用与 ZIP 内应用内容不一致"
"$script_dir/verify-app-runtime.sh" "$zip_app"

echo "发行产物验证通过：版本、ZIP 安全路径、内容一致性、$expected_signature 签名、嵌套 Mach-O、动态库与隔离 PATH"
if [[ "$require_notarization" == "1" ]]; then
  echo "公证验证通过：Stapler ticket 与 Gatekeeper 评估均有效"
fi
