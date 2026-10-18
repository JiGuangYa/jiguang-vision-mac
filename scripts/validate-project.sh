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
installer_source="$project_dir/Sources/JiGuangVisionCore/GenerativeModelInstaller.swift"
install_models_script="$project_dir/scripts/install-generative-models.sh"
package_models_script="$project_dir/scripts/package-generative-models.sh"
ui_smoke_script="$project_dir/scripts/ui-smoke-test.sh"
preview_lifecycle_script="$project_dir/scripts/preview-lifecycle-test.swift"
model_install_lifecycle_script="$project_dir/scripts/model-install-lifecycle-test.swift"
accessibility_workspace_script="$project_dir/scripts/accessibility-workspace-test.swift"
generative_guidance_script="$project_dir/scripts/generative-guidance-test.swift"
workspace_state_script="$project_dir/scripts/workspace-state-test.swift"
workspace_longevity_script="$project_dir/scripts/workspace-longevity-test.swift"
preview_compositing_script="$project_dir/scripts/preview-compositing-test.sh"
workspace_media_script="$project_dir/scripts/workspace-media-test.sh"
workspace_recommendation_script="$project_dir/scripts/workspace-recommendation-test.sh"
app_icon="$project_dir/Resources/Brand/AppIcon.png"

[[ -f "$version_file" ]] || fail "缺少 VERSION"
[[ -f "$info_plist" ]] || fail "缺少 packaging/Info.plist"
[[ -f "$changelog" ]] || fail "缺少 CHANGELOG.md"
[[ -f "$appcast" ]] || fail "缺少 appcast.xml"
[[ -f "$model_manifest" ]] || fail "缺少 Resources/VOSR-COREML-MANIFEST.json"
[[ -f "$installer_source" ]] || fail "缺少 Sources/JiGuangVisionCore/GenerativeModelInstaller.swift"
[[ -f "$install_models_script" ]] || fail "缺少 scripts/install-generative-models.sh"
[[ -f "$package_models_script" ]] || fail "缺少 scripts/package-generative-models.sh"
[[ -f "$ui_smoke_script" ]] || fail "缺少 scripts/ui-smoke-test.sh"
[[ -f "$preview_lifecycle_script" ]] || fail "缺少 scripts/preview-lifecycle-test.swift"
[[ -f "$model_install_lifecycle_script" ]] || fail "缺少 scripts/model-install-lifecycle-test.swift"
[[ -f "$accessibility_workspace_script" ]] || fail "缺少 scripts/accessibility-workspace-test.swift"
[[ -f "$generative_guidance_script" ]] || fail "缺少 scripts/generative-guidance-test.swift"
[[ -f "$workspace_state_script" ]] || fail "缺少 scripts/workspace-state-test.swift"
[[ -f "$workspace_longevity_script" ]] || fail "缺少 scripts/workspace-longevity-test.swift"
[[ -f "$preview_compositing_script" ]] || fail "缺少 scripts/preview-compositing-test.sh"
[[ -f "$workspace_media_script" ]] || fail "缺少 scripts/workspace-media-test.sh"
[[ -f "$workspace_recommendation_script" ]] || fail "缺少 scripts/workspace-recommendation-test.sh"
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

# The installer only trusts the sizes and SHA-256 values compiled into
# GenerativeModelInstaller.swift; the shipped manifest must list exactly the
# same 16 artifacts so packaging, documentation, and GUI checks agree with it.
if ! swift -e '
import Foundation

struct Artifact: Hashable {
  let path: String
  let bytes: Int
  let sha256: String
}

let manifestData = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
let manifest = try JSONSerialization.jsonObject(with: manifestData) as? [String: Any] ?? [:]
let listed = (manifest["artifacts"] as? [[String: Any]] ?? []).compactMap { item -> Artifact? in
  guard let path = item["path"] as? String,
        let bytes = item["bytes"] as? Int,
        let sha256 = item["sha256"] as? String else { return nil }
  return Artifact(path: path, bytes: bytes, sha256: sha256)
}

let source = try String(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]), encoding: .utf8)
let pattern = try NSRegularExpression(
  pattern: #"Artifact\(\s*relativePath:\s*"([^"]+)",\s*bytes:\s*([0-9_]+),\s*sha256:\s*"([0-9a-f]{64})"\s*\)"#
)
let hardcoded = pattern.matches(in: source, range: NSRange(source.startIndex..., in: source)).map { match in
  func group(_ index: Int) -> String { String(source[Range(match.range(at: index), in: source)!]) }
  return Artifact(
    path: group(1),
    bytes: Int(group(2).replacingOccurrences(of: "_", with: ""))!,
    sha256: group(3)
  )
}

let missing = Set(hardcoded).subtracting(listed).map(\.path).sorted()
let unexpected = Set(listed).subtracting(hardcoded).map(\.path).sorted()
guard hardcoded.count == 16, Set(hardcoded).count == 16,
      listed.count == hardcoded.count, missing.isEmpty, unexpected.isEmpty else {
  let detail = "代码 \(hardcoded.count) 项，清单 \(listed.count) 项；清单缺少：\(missing)；清单多出或大小/哈希不同：\(unexpected)\n"
  FileHandle.standardError.write(Data(detail.utf8))
  exit(1)
}
' "$model_manifest" "$installer_source"; then
  fail "VOSR Core ML 模型清单与 GenerativeModelInstaller.swift 中硬编码的 16 项大小和 SHA-256 不一致"
fi

# The shell installer and packager must verify exactly what the Swift installer
# does: every artifact of the manifest checked above, plus its requiredNotices.
# Each script lists what it loaded, so a hard-coded copy or a broken manifest
# reader fails here instead of silently checking fewer files.
expected_bundle_files="$(
  artifact_count="$(plutil -extract artifacts raw -o - "$model_manifest")"
  for (( index = 0; index < artifact_count; index++ )); do
    printf '%s\t%s\t%s\n' \
      "$(plutil -extract "artifacts.$index.path" raw -o - "$model_manifest")" \
      "$(plutil -extract "artifacts.$index.bytes" raw -o - "$model_manifest")" \
      "$(plutil -extract "artifacts.$index.sha256" raw -o - "$model_manifest")"
  done
  awk '
    /requiredNotices = \[/ { inList = 1; next }
    inList && /\]/ { exit }
    inList { gsub(/[[:space:]",]/, ""); if (length($0)) printf "%s\t-\t-\n", $0 }
  ' "$installer_source"
)" || fail "无法从模型清单和 GenerativeModelInstaller.swift 整理预期文件列表"
grep -q $'\t-\t-$' <<< "$expected_bundle_files" \
  || fail "无法从 GenerativeModelInstaller.swift 读取 requiredNotices"
expected_bundle_files="$(LC_ALL=C sort <<< "$expected_bundle_files")"
for model_script in "$install_models_script" "$package_models_script"; do
  model_script_name="$(basename "$model_script")"
  if grep -Eq '[0-9a-fA-F]{64}' "$model_script"; then
    fail "$model_script_name 不得硬编码 SHA-256，必须读取 VOSR-COREML-MANIFEST.json"
  fi
  listed_bundle_files="$(bash "$model_script" --list-expected-files)" \
    || fail "$model_script_name 无法从模型清单列出校验文件"
  [[ "$(LC_ALL=C sort <<< "$listed_bundle_files")" == "$expected_bundle_files" ]] \
    || fail "$model_script_name 校验的文件与模型清单或安装器的 requiredNotices 不一致"
done

find "$project_dir/scripts" -type f -name '*.sh' -exec bash -n {} +

# The GPL build of FFmpeg ships with its component manifest, license texts and
# a source archive on every Release; keep the notice and the release flow in step.
notices="$project_dir/Resources/THIRD_PARTY_NOTICES.md"
[[ -s "$project_dir/Resources/REAL-ESRGAN-BSD-3-CLAUSE.txt" ]] || fail "缺少 Real-ESRGAN 权重完整许可证"
grep -Fq 'Contents/Resources/licenses/REAL-ESRGAN-BSD-3-CLAUSE.txt' "$notices" \
  || fail "THIRD_PARTY_NOTICES.md 缺少 Real-ESRGAN 权重许可证路径"
for required_text in "BUNDLED-COMPONENTS.tsv" "licenses/homebrew" "JiGuang-Vision-third-party-sources.tar.gz" "--enable-gpl --enable-version3"; do
  grep -Fq -- "$required_text" "$notices" || fail "THIRD_PARTY_NOTICES.md 缺少第三方源代码说明：$required_text"
done
for required_script in record-bundled-components.sh package-third-party-sources.sh; do
  [[ -x "$project_dir/scripts/$required_script" ]] || fail "缺少可执行脚本 scripts/$required_script"
done
grep -Fq "dist/release/JiGuang-Vision-third-party-sources.tar.gz" "$project_dir/.github/workflows/ci.yml" \
  || fail "Release 流程没有上传第三方源代码包"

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

if ! swiftc -swift-version 5 -strict-concurrency=complete -warnings-as-errors -typecheck "$preview_lifecycle_script"; then
  fail "局部预览退出回归驱动无法通过严格 typecheck"
fi
if ! swiftc -swift-version 5 -strict-concurrency=complete -warnings-as-errors -typecheck "$model_install_lifecycle_script"; then
  fail "模型安装生命周期回归驱动无法通过严格 typecheck"
fi
if ! swiftc -swift-version 5 -strict-concurrency=complete -warnings-as-errors -typecheck "$accessibility_workspace_script"; then
  fail "工作台辅助功能回归驱动无法通过严格 typecheck"
fi
if ! swiftc -swift-version 5 -strict-concurrency=complete -warnings-as-errors -typecheck "$generative_guidance_script"; then
  fail "生成式输出限制回归驱动无法通过严格 typecheck"
fi
if ! swiftc -swift-version 5 -strict-concurrency=complete -warnings-as-errors -typecheck "$workspace_state_script"; then
  fail "工作台浏览状态与紧凑布局回归驱动无法通过严格 typecheck"
fi
if ! swiftc -swift-version 5 -strict-concurrency=complete -warnings-as-errors -typecheck "$workspace_longevity_script"; then
  fail "长队列与窗口生命周期回归驱动无法通过严格 typecheck"
fi
if ! bash "$preview_compositing_script"; then
  fail "预览透明合成的实际视图像素回归失败"
fi
if ! bash "$workspace_media_script"; then
  fail "素材预览解码、缓存失效与并发回归失败"
fi
if ! bash "$workspace_recommendation_script"; then
  fail "当前素材推荐、源文件版本与分析取消回归失败"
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

echo "项目验证通过：版本/构建一致、清单有效且与安装器 16 项哈希一致、模型安装与打包脚本按清单校验、Shell 语法正确、第三方源代码说明与发布流程一致、GUI 驱动可编译、预览合成、素材缓存与推荐回归通过、Swift 包可解析"
