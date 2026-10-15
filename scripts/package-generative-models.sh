#!/bin/bash
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
project_dir="$(cd "$script_dir/.." && pwd)"
resources_dir="$project_dir/Resources"
source_root="${1:-${HOME}/Library/Application Support/JiGuang Vision Mac/models/vosr-coreml}"
output_zip="${2:-$project_dir/dist/JiGuang-VOSR-CoreML.zip}"
package_name="JiGuang-VOSR-CoreML"
temporary_dir=""
verification_failure=""
required_notices=(
  VOSR-COREML-README.md
  VOSR-COREML-MANIFEST.json
  VOSR-DINOV2-APACHE-2.0.txt
  'STABLE-DIFFUSION-2.1-OPENRAIL++-M.txt'
)
artifact_paths=()
artifact_bytes=()
artifact_sha256=()

fail() {
  echo "$1" >&2
  exit 1
}

cleanup() {
  if [[ "$temporary_dir" == /tmp/jgv-vosr-package.* && -d "$temporary_dir" ]]; then
    rm -rf -- "$temporary_dir"
  fi
}
trap cleanup EXIT

# The artifact list comes only from the manifest, which validate-project.sh
# proves identical to the sizes and hashes compiled into the Swift installer.
load_manifest() {
  local manifest="$1" count index path bytes sha256
  local path_pattern='^[A-Za-z0-9_-]+\.mlmodelc(/[A-Za-z0-9_.-]+)+$'
  local sha256_pattern='^[0-9a-f]{64}$'
  [[ -f "$manifest" ]] || fail "找不到模型清单：$manifest"
  count="$(plutil -extract artifacts raw -o - "$manifest" 2>/dev/null)" \
    || fail "无法读取模型清单：$manifest"
  [[ "$count" =~ ^[1-9][0-9]*$ ]] || fail "模型清单没有可校验的文件：$manifest"
  for (( index = 0; index < count; index++ )); do
    path="$(plutil -extract "artifacts.$index.path" raw -o - "$manifest" 2>/dev/null)" || path=""
    bytes="$(plutil -extract "artifacts.$index.bytes" raw -o - "$manifest" 2>/dev/null)" || bytes=""
    sha256="$(plutil -extract "artifacts.$index.sha256" raw -o - "$manifest" 2>/dev/null)" || sha256=""
    if [[ ! "$path" =~ $path_pattern || "/$path/" == */../* || "/$path/" == */./* ]] \
      || [[ ! "$bytes" =~ ^[0-9]+$ || ! "$sha256" =~ $sha256_pattern ]]; then
      fail "模型清单第 $(( index + 1 )) 项无效：$manifest"
    fi
    artifact_paths+=("$path")
    artifact_bytes+=("$bytes")
    artifact_sha256+=("$sha256")
  done
}

list_expected_files() {
  local index notice
  for index in "${!artifact_paths[@]}"; do
    printf '%s\t%s\t%s\n' "${artifact_paths[$index]}" "${artifact_bytes[$index]}" "${artifact_sha256[$index]}"
  done
  for notice in "${required_notices[@]}"; do
    printf '%s\t-\t-\n' "$notice"
  done
}

# Prints the first link or special file under the root, hidden names included.
first_link_or_special_file() {
  find -H "$1" -mindepth 1 \( -type l -o ! -type f ! -type d \) -print -quit
}

verify_artifacts() {
  local root="$1" index file size
  for index in "${!artifact_paths[@]}"; do
    file="$root/${artifact_paths[$index]}"
    if [[ ! -f "$file" ]]; then
      verification_failure="缺少 ${artifact_paths[$index]}"
      return 1
    fi
    size="$(stat -f %z "$file")" || size=""
    if [[ "$size" != "${artifact_bytes[$index]}" ]]; then
      verification_failure="${artifact_paths[$index]} 大小为 ${size:-未知} 字节，应为 ${artifact_bytes[$index]} 字节"
      return 1
    fi
    if [[ "$(shasum -a 256 < "$file" | awk '{print $1}')" != "${artifact_sha256[$index]}" ]]; then
      verification_failure="${artifact_paths[$index]} 的 SHA-256 不匹配"
      return 1
    fi
  done
}

verify_models() {
  local root="$1" offending
  verification_failure=""
  if ! offending="$(first_link_or_special_file "$root")"; then
    verification_failure="无法完整检查 $root"
    return 1
  fi
  if [[ -n "$offending" ]]; then
    verification_failure="包含符号链接或特殊文件：${offending#"$root"/}"
    return 1
  fi
  verify_artifacts "$root"
}

verify_bundle() {
  local root="$1" notice
  verify_models "$root" || return 1
  for notice in "${required_notices[@]}"; do
    if [[ ! -f "$root/$notice" ]]; then
      verification_failure="缺少版权或清单文件：$notice"
      return 1
    fi
  done
}

stage_file() {
  mkdir -p "$(dirname "$2")"
  cp -c "$1" "$2"
  xattr -c "$2" 2>/dev/null || true
  chmod 644 "$2"
}

load_manifest "$resources_dir/VOSR-COREML-MANIFEST.json"
if [[ "${1:-}" == "--list-expected-files" ]]; then
  list_expected_files
  exit 0
fi

[[ -d "$source_root" ]] || fail "找不到模型目录：$source_root"
source_root="$(cd -P -- "$source_root" && pwd -P)"
verify_models "$source_root" || fail "源模型校验失败：$verification_failure"

# Only the expected files are packaged, so hidden files, extra folders, or
# links next to them in the source folder never reach the ZIP.
temporary_dir="$(mktemp -d /tmp/jgv-vosr-package.XXXXXX)"
package_root="$temporary_dir/$package_name"
model_root="$package_root/models/vosr-coreml"
mkdir -p "$model_root"
for relative_path in "${artifact_paths[@]}"; do
  stage_file "$source_root/$relative_path" "$model_root/$relative_path"
done
for notice in "${required_notices[@]}"; do
  stage_file "$resources_dir/$notice" "$model_root/$notice"
done
install -m 755 "$script_dir/install-generative-models.sh" "$package_root/install-generative-models.sh"

verify_bundle "$model_root" || fail "暂存模型校验失败：$verification_failure"
mkdir -p "$(dirname "$output_zip")"
if [[ -e "$output_zip" ]]; then
  backup_zip="$output_zip.previous.$(date +%Y%m%d-%H%M%S)"
  mv "$output_zip" "$backup_zip"
  echo "旧模型包已备份到：$backup_zip"
fi
ditto -c -k --norsrc --keepParent "$package_root" "$output_zip"

expected_entries="$(
  for relative_path in "${artifact_paths[@]}" "${required_notices[@]}"; do
    echo "$package_name/models/vosr-coreml/$relative_path"
  done
  echo "$package_name/install-generative-models.sh"
)"
actual_entries="$(unzip -Z1 "$output_zip" | grep -v '/$')" || fail "无法读取刚生成的模型 ZIP：$output_zip"
[[ "$(LC_ALL=C sort <<< "$actual_entries")" == "$(LC_ALL=C sort <<< "$expected_entries")" ]] \
  || fail "模型 ZIP 中的文件与预期列表不一致：$output_zip"

verify_root="$temporary_dir/verify"
mkdir -p "$verify_root"
ditto -x -k "$output_zip" "$verify_root"
verify_bundle "$verify_root/$package_name/models/vosr-coreml" \
  || fail "ZIP 解压后二次校验失败：$verification_failure"

echo "模型包构建完成：$output_zip"
du -h "$output_zip"
shasum -a 256 "$output_zip"
