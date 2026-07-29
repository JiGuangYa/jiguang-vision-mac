#!/bin/bash
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
project_dir="$(cd "$script_dir/.." && pwd)"

fail() {
  echo "Sparkle appcast 生成失败：$1" >&2
  exit 1
}

[[ "$(uname -s)" == "Darwin" ]] || fail "只能在 macOS 上运行官方 Sparkle 工具"
[[ "$#" -ge 4 && "$#" -le 5 ]] || {
  echo "用法：$0 <公证 ZIP> <v版本标签> <GitHub API asset URL> <输出目录> [上一版 appcast.xml]" >&2
  exit 2
}

notarized_zip="$1"
release_tag="$2"
asset_url="$3"
output_dir="$4"
previous_appcast="${5:-}"
: "${SPARKLE_PRIVATE_KEY:?缺少 SPARKLE_PRIVATE_KEY}"
private_key_value="$SPARKLE_PRIVATE_KEY"
unset SPARKLE_PRIVATE_KEY
for command_name in base64 ditto find shasum swift unzip xmllint; do
  command -v "$command_name" >/dev/null 2>&1 || fail "缺少命令：$command_name"
done

declared_version="$(tr -d '[:space:]' < "$project_dir/VERSION")"
[[ "$release_tag" == "v$declared_version" ]] \
  || fail "标签 $release_tag 与 VERSION $declared_version 不一致"
[[ -f "$notarized_zip" ]] || fail "找不到公证 ZIP：$notarized_zip"
[[ "$asset_url" =~ ^https://api\.github\.com/repos/JiGuangYa/jiguang-vision-mac/releases/assets/[1-9][0-9]*$ ]] \
  || fail "asset URL 必须是当前私有仓库的 GitHub API release asset URL"

scratch_owned=0
if [[ -n "${JGV_SWIFT_SCRATCH_PATH:-}" ]]; then
  sparkle_scratch="$JGV_SWIFT_SCRATCH_PATH"
  mkdir -p "$sparkle_scratch"
else
  sparkle_scratch="$(mktemp -d /tmp/jgv-appcast-swift.XXXXXX)"
  scratch_owned=1
fi
work_dir="$(mktemp -d /tmp/jgv-appcast.XXXXXX)"
key_file="$work_dir/ed25519-private-key"

cleanup() {
  private_key_value=""
  if [[ "$work_dir" == /tmp/jgv-appcast.* && -d "$work_dir" ]]; then
    rm -rf -- "$work_dir"
  fi
  if [[ "$scratch_owned" == "1" && "$sparkle_scratch" == /tmp/jgv-appcast-swift.* && -d "$sparkle_scratch" ]]; then
    rm -rf -- "$sparkle_scratch"
  fi
}
trap cleanup EXIT

decoded_length="$(printf '%s' "$private_key_value" | base64 --decode | wc -c | tr -d ' ')"
[[ "$decoded_length" == "32" ]] || fail "SPARKLE_PRIVATE_KEY 必须是 Base64 编码的 32-byte Ed25519 seed"
printf '%s\n' "$private_key_value" > "$key_file"
chmod 600 "$key_file"
private_key_value=""
[[ "$(stat -f %Lp "$key_file")" == "600" ]] || fail "私钥临时文件权限不是 0600"

(
  cd "$project_dir"
  swift package --scratch-path "$sparkle_scratch" resolve >/dev/null
)
generate_appcast="$(find "$sparkle_scratch/artifacts" -type f -path '*/Sparkle/bin/generate_appcast' -print -quit)"
sign_update="$(find "$sparkle_scratch/artifacts" -type f -path '*/Sparkle/bin/sign_update' -print -quit)"
[[ -x "$generate_appcast" && -x "$sign_update" ]] \
  || fail "SwiftPM 解析完成后仍找不到官方 Sparkle generate_appcast/sign_update"

derived_public_key="$(swift -e '
import CryptoKit
import Foundation
let encoded = try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8)
guard let seed = Data(base64Encoded: encoded.trimmingCharacters(in: .whitespacesAndNewlines)),
      seed.count == 32 else { exit(2) }
let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
print(key.publicKey.rawRepresentation.base64EncodedString())
' "$key_file")"
plist_public_key="$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$project_dir/packaging/Info.plist")"
[[ "$derived_public_key" == "$plist_public_key" ]] \
  || fail "私钥推导出的公钥与 Info.plist SUPublicEDKey 不匹配"

if unzip -Z1 "$notarized_zip" \
  | awk '/^\// || /(^|\/)\.\.($|\/)/ { bad=1 } END { exit !bad }'; then
  fail "公证 ZIP 包含绝对路径或路径穿越项"
fi
package_root="$work_dir/package"
mkdir -p "$package_root"
ditto -x -k "$notarized_zip" "$package_root"
packaged_info="$(find "$package_root" -mindepth 3 -maxdepth 3 -path '*/Contents/Info.plist' -print -quit)"
[[ -n "$packaged_info" ]] || fail "公证 ZIP 根目录没有有效应用"
[[ "$(find "$package_root" -mindepth 1 -maxdepth 1 -type d -name '*.app' | wc -l | tr -d ' ')" == "1" ]] \
  || fail "公证 ZIP 必须只包含一个顶层应用"
[[ "$(find "$package_root" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" == "1" ]] \
  || fail "公证 ZIP 顶层不得包含应用之外的文件或目录"
plist_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$project_dir/packaging/Info.plist")"
plist_build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$project_dir/packaging/Info.plist")"
packaged_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$packaged_info")"
packaged_build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$packaged_info")"
[[ "$packaged_version" == "$declared_version" && "$packaged_version" == "$plist_version" ]] \
  || fail "公证 ZIP、VERSION 与 Info.plist 的短版本不一致"
[[ "$packaged_build" == "$plist_build" ]] \
  || fail "公证 ZIP 构建号 $packaged_build 与 Info.plist $plist_build 不一致"

previous_max_build=0
if [[ -n "$previous_appcast" && -f "$previous_appcast" ]]; then
  previous_max_build="$(swift -e '
import Foundation
let document = try XMLDocument(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
var maximumBuild = 0
for case let item as XMLElement in try document.nodes(forXPath: "//*[local-name()=\"item\"]") {
    guard let text = try item.nodes(forXPath: "./*[local-name()=\"version\"]").first?.stringValue,
          let build = Int(text) else { continue }
    maximumBuild = max(maximumBuild, build)
}
print(maximumBuild)
' "$previous_appcast")" || fail "无法读取上一版 appcast 的构建号"
fi
[[ "$plist_build" =~ ^[1-9][0-9]*$ ]] || fail "CFBundleVersion 不是正整数：$plist_build"
[[ "$previous_max_build" =~ ^[0-9]+$ ]] || fail "上一版 appcast 构建号无效"
(( plist_build > previous_max_build )) \
  || fail "新构建号 $plist_build 必须严格大于上一版 appcast 最大构建号 $previous_max_build"

archives_dir="$work_dir/archives"
mkdir -p "$archives_dir"
public_zip="$archives_dir/JiGuang-Vision-Mac.zip"
install -m 644 "$notarized_zip" "$public_zip"
if [[ -n "$previous_appcast" && -f "$previous_appcast" ]]; then
  install -m 644 "$previous_appcast" "$archives_dir/appcast.xml"
fi

archive_signature="$($sign_update --ed-key-file "$key_file" -p "$public_zip")"
[[ "$archive_signature" =~ ^[A-Za-z0-9+/]+={0,2}$ ]] \
  || fail "sign_update 没有生成有效的 EdDSA 签名"

placeholder_url="https://invalid.invalid/jgv/JiGuang-Vision-Mac.zip"
appcast_path="$archives_dir/appcast.xml"
"$generate_appcast" \
  --ed-key-file "$key_file" \
  --download-url-prefix "https://invalid.invalid/jgv/" \
  --link "https://github.com/JiGuangYa/jiguang-vision-mac/releases/tag/$release_tag" \
  --maximum-versions 3 \
  --maximum-deltas 0 \
  -o "$appcast_path" \
  "$archives_dir" >/dev/null

swift -e '
import Foundation
let path = CommandLine.arguments[1]
let placeholder = CommandLine.arguments[2]
let replacement = CommandLine.arguments[3]
let url = URL(fileURLWithPath: path)
let source = try String(contentsOf: url, encoding: .utf8)
guard source.contains(placeholder) else { throw NSError(domain: "JiGuangAppcast", code: 1) }
try source.replacingOccurrences(of: placeholder, with: replacement)
  .write(to: url, atomically: true, encoding: .utf8)
' "$appcast_path" "$placeholder_url" "$asset_url"

"$sign_update" --ed-key-file "$key_file" "$appcast_path" >/dev/null
"$sign_update" --verify --ed-key-file "$key_file" "$appcast_path" >/dev/null
xmllint --noout "$appcast_path"
grep -F "$asset_url" "$appcast_path" >/dev/null \
  || fail "appcast 没有使用私有仓库可鉴权的 API asset URL"
grep -F "$archive_signature" "$appcast_path" >/dev/null \
  || fail "appcast enclosure 签名与 sign_update 结果不一致"
if grep -F 'invalid.invalid' "$appcast_path" >/dev/null; then
  fail "appcast 仍包含占位下载地址"
fi

mkdir -p "$output_dir"
install -m 644 "$public_zip" "$output_dir/JiGuang-Vision-Mac.zip"
install -m 644 "$appcast_path" "$output_dir/appcast.xml"
echo "Sparkle appcast 已生成：私钥/公钥匹配、ZIP EdDSA 签名有效、API asset URL 可鉴权"
shasum -a 256 "$output_dir/JiGuang-Vision-Mac.zip" "$output_dir/appcast.xml"
