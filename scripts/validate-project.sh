#!/bin/bash
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
project_dir="$(cd "$script_dir/.." && pwd)"

fail() {
  echo "项目验证失败：$1" >&2
  exit 1
}

if [[ "$(uname -s)" != "Darwin" ]]; then
  fail "当前验证包含 AppKit 与 macOS Info.plist 检查，必须在 macOS 运行"
fi

for command_name in git swift swiftc plutil awk xmllint sips iconutil; do
  command -v "$command_name" >/dev/null 2>&1 || fail "缺少命令：$command_name"
done
[[ -x /usr/libexec/PlistBuddy ]] || fail "缺少 /usr/libexec/PlistBuddy"

version_file="$project_dir/VERSION"
info_plist="$project_dir/packaging/Info.plist"
changelog="$project_dir/CHANGELOG.md"
appcast="$project_dir/appcast.xml"
model_manifest="$project_dir/Resources/VOSR-COREML-MANIFEST.json"
ui_smoke_script="$project_dir/scripts/ui-smoke-test.sh"
app_icon="$project_dir/Resources/Brand/AppIcon.png"

[[ -f "$version_file" ]] || fail "缺少 VERSION"
[[ -f "$info_plist" ]] || fail "缺少 packaging/Info.plist"
[[ -f "$changelog" ]] || fail "缺少 CHANGELOG.md"
[[ -f "$appcast" ]] || fail "缺少 appcast.xml"
[[ -f "$model_manifest" ]] || fail "缺少 Resources/VOSR-COREML-MANIFEST.json"
[[ -f "$ui_smoke_script" ]] || fail "缺少 scripts/ui-smoke-test.sh"
[[ -f "$app_icon" ]] || fail "缺少 Resources/Brand/AppIcon.png"

declared_version="$(tr -d '[:space:]' < "$version_file")"
[[ "$declared_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
  || fail "VERSION 不是三段式语义版本：$declared_version"

plutil -lint "$info_plist" >/dev/null
plist_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$info_plist")"
plist_build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$info_plist")"
plist_display_name="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleDisplayName' "$info_plist")"
plist_bundle_name="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleName' "$info_plist")"
plist_icon_file="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconFile' "$info_plist")"
[[ "$plist_version" == "$declared_version" ]] \
  || fail "VERSION（${declared_version}）与 Info.plist（${plist_version}）不一致"
[[ "$plist_build" =~ ^[1-9][0-9]*$ ]] \
  || fail "CFBundleVersion 必须是正整数：$plist_build"
[[ "$plist_display_name" == "JiGuang Vision" ]] || fail "CFBundleDisplayName 必须是 JiGuang Vision"
[[ "$plist_bundle_name" == "JiGuang Vision" ]] || fail "CFBundleName 必须是 JiGuang Vision"
[[ "$plist_icon_file" == "AppIcon.icns" ]] || fail "CFBundleIconFile 必须是 AppIcon.icns"

icon_width="$(sips -g pixelWidth "$app_icon" | awk '/pixelWidth:/{print $2}')"
icon_height="$(sips -g pixelHeight "$app_icon" | awk '/pixelHeight:/{print $2}')"
icon_alpha="$(sips -g hasAlpha "$app_icon" | awk '/hasAlpha:/{print $2}')"
[[ "$icon_width" == "1024" && "$icon_height" == "1024" ]] \
  || fail "AppIcon.png 必须是 1024 × 1024"
[[ "$icon_alpha" == "yes" ]] || fail "AppIcon.png 必须包含透明通道"

feed_url="$(/usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "$info_plist")"
public_update_key="$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$info_plist")"
automatic_checks="$(/usr/libexec/PlistBuddy -c 'Print :SUEnableAutomaticChecks' "$info_plist")"
send_profile="$(/usr/libexec/PlistBuddy -c 'Print :SUSendProfileInfo' "$info_plist")"
verify_before_extraction="$(/usr/libexec/PlistBuddy -c 'Print :SUVerifyUpdateBeforeExtraction' "$info_plist")"
require_signed_feed="$(/usr/libexec/PlistBuddy -c 'Print :SURequireSignedFeed' "$info_plist")"
signed_feed_expiration="$(/usr/libexec/PlistBuddy -c 'Print :SUSignedFeedFailureExpirationInterval' "$info_plist")"
[[ "$feed_url" == https://* ]] || fail "Sparkle 更新源必须使用 HTTPS"
[[ "$automatic_checks" == "true" ]] || fail "必须启用 Sparkle 自动检查更新"
[[ "$send_profile" == "false" ]] || fail "Sparkle 不得发送系统画像"
[[ "$verify_before_extraction" == "true" ]] \
  || fail "必须在解压前验证 Sparkle 更新签名"
[[ "$require_signed_feed" == "true" ]] || fail "必须强制验证 Sparkle feed 签名"
[[ "$signed_feed_expiration" == "0" ]] \
  || fail "Sparkle feed 签名失败必须 fail closed（过期时间为 0）"
if ! swift -e '
import Foundation
guard let key = Data(base64Encoded: CommandLine.arguments[1]), key.count == 32 else {
  throw NSError(domain: "ProjectValidation", code: 1)
}
' "$public_update_key"; then
  fail "SUPublicEDKey 不是 32 字节 Ed25519 公钥"
fi
xmllint --noout "$appcast"
grep -q '<!-- sparkle-signatures:' "$appcast" \
  || fail "appcast.xml 缺少 Sparkle feed 签名"

appcast_state="$(swift -e '
import Foundation

let document = try XMLDocument(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
let currentVersion = CommandLine.arguments[2]
let currentBuild = Int(CommandLine.arguments[3])!
var maximumBuild = 0
var exactCurrentEntry = false
var conflictingCurrentEntry = false
for case let item as XMLElement in try document.nodes(forXPath: "//*[local-name()=\"item\"]") {
    func childValue(_ name: String) throws -> String? {
        try item.nodes(forXPath: "./*[local-name()=\"\(name)\"]").first?.stringValue
    }
    guard let buildText = try childValue("version"), let build = Int(buildText) else { continue }
    maximumBuild = max(maximumBuild, build)
    if try childValue("shortVersionString") == currentVersion {
        if build == currentBuild {
            exactCurrentEntry = true
        } else {
            conflictingCurrentEntry = true
        }
    }
}
print("\(maximumBuild)\t\(exactCurrentEntry ? 1 : 0)\t\(conflictingCurrentEntry ? 1 : 0)")
' "$appcast" "$declared_version" "$plist_build")" \
  || fail "无法解析 appcast 版本序列"
IFS=$'\t' read -r appcast_max_build appcast_has_current appcast_conflicts <<< "$appcast_state"
[[ "$appcast_conflicts" == "0" ]] \
  || fail "appcast 中同一短版本对应了不同 CFBundleVersion"
if [[ "$appcast_has_current" == "0" && "$plist_build" -le "$appcast_max_build" ]]; then
  fail "未发布构建号 $plist_build 必须严格大于 appcast 最大构建号 $appcast_max_build"
fi

changelog_heading_count="$(grep -Fc "## [$declared_version] - " "$changelog" || true)"
[[ "$changelog_heading_count" == "1" ]] \
  || fail "CHANGELOG 必须且只能包含一个 $declared_version 发布标题"

if ! swift -e '
import Foundation

let manifestURL = URL(fileURLWithPath: CommandLine.arguments[1])
let data = try Data(contentsOf: manifestURL)
guard let manifest = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      manifest["schemaVersion"] is Int,
      manifest["packageVersion"] is String,
      let sources = manifest["sources"] as? [[String: Any]], !sources.isEmpty,
      let artifacts = manifest["artifacts"] as? [[String: Any]], !artifacts.isEmpty else {
  throw NSError(domain: "ProjectValidation", code: 1)
}
' "$model_manifest"; then
  fail "VOSR Core ML 模型清单不是有效且完整的 JSON"
fi

find "$project_dir/scripts" -type f -name '*.sh' -exec bash -n {} +

if ! awk '
  /^swift - <<.SWIFT.$/ {
    blockCount += 1
    inBlock = 1
    next
  }
  inBlock && $0 == "SWIFT" {
    endCount += 1
    inBlock = 0
    next
  }
  inBlock {
    lineCount += 1
    print
  }
  END {
    if (blockCount != 1 || endCount != 1 || inBlock || lineCount == 0) exit 42
  }
' "$ui_smoke_script" | swiftc -warnings-as-errors -typecheck -; then
  fail "GUI 冒烟测试的内嵌 Swift 提取失败或无法通过 typecheck"
fi

(
  cd "$project_dir"
  swift package dump-package >/dev/null
  git diff --check
  if git grep -nI -E '[[:blank:]]+$' -- \
    '*.swift' '*.sh' '*.md' '*.yml' '*.yaml' '*.plist' '*.json'; then
    fail "发现行尾空白"
  fi
)

echo "项目验证通过：版本/构建一致、清单有效、Shell 语法正确、GUI 驱动可编译、Swift 包可解析"
