#!/bin/bash
set -euo pipefail

# Development and CI entry point for installing the VOSR Core ML bundle.
#
# It deliberately does not hand off to a jgv-cli it finds on disk: an installed
# app or a stale .build binary may predate the archive hardening in
# GenerativeModelInstaller.swift, and nothing the binary reports reveals that.
# CI and the copy shipped inside the model ZIP have no CLI at all. This script
# therefore applies the Swift installer's checks itself, with the same limits.
# What a shell cannot do is parse the ZIP's raw records before extraction,
# exchange directories with RENAME_SWAP, or flush with F_FULLFSYNC; for that,
# use `jgv-cli install-generative-models`.

script_dir="$(cd "$(dirname "$0")" && pwd)"
project_dir="$(cd "$script_dir/.." && pwd)"
source_path="${1:-}"
temporary_dir=""
staging_dir=""
extraction_pid=""
verification_failure=""

# Limits shared with GenerativeModelInstaller.swift. The extraction budget is
# the largest one the Swift installer can grant an archive.
maximum_archive_entries=4096
maximum_extracted_entries=$(( 2 * maximum_archive_entries ))
maximum_extracted_bytes=$(( 1000000000 + maximum_archive_entries * 4096 + 1048576 ))
installation_margin_bytes=256000000
backup_prefix="vosr-coreml.previous."
required_notices=(
  VOSR-COREML-README.md
  VOSR-COREML-MANIFEST.json
  VOSR-DINOV2-APACHE-2.0.txt
  'STABLE-DIFFUSION-2.1-OPENRAIL++-M.txt'
)
artifact_paths=()
artifact_bytes=()
artifact_sha256=()

usage() {
  echo "用法：$0 <JiGuang-VOSR-CoreML.zip 或模型目录>" >&2
  echo "      $0 --list-expected-files    列出安装时校验并复制的文件" >&2
  exit 2
}

fail() {
  echo "$1" >&2
  exit 1
}

cleanup() {
  if [[ -n "$extraction_pid" ]]; then
    kill -KILL "$extraction_pid" 2>/dev/null || true
    wait "$extraction_pid" 2>/dev/null || true
  fi
  if [[ -n "$temporary_dir" && "$temporary_dir" == /tmp/jgv-vosr-install.* && -d "$temporary_dir" ]]; then
    rm -rf -- "$temporary_dir"
  fi
  if [[ -n "$staging_dir" && "$staging_dir" == *'/.vosr-coreml-stage.'* && -d "$staging_dir" ]]; then
    rm -rf -- "$staging_dir"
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
# find uses lstat like the Swift installer's fts walk, and -H follows only a
# link given as the root itself, as FTS_COMFOLLOW does.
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

# The model files of a source bundle; its notices may still come from
# Resources.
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

# A complete bundle, as GenerativeModelInstaller.validateBundle defines it.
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

# Same rules as GenerativeModelInstaller.firstUnsafeArchivePath: backslashes
# count as separators, and absolute paths, `..` components, or a colon in the
# first component are refused. The listing is read to the end so unzip's exit
# status, not a pipe closed early, decides whether the archive is readable.
inspect_archive_listing() {
  local archive="$1" verdict
  verdict="$(unzip -Z1 "$archive" | awk -v limit="$maximum_archive_entries" '
    {
      count += 1
      path = $0
      gsub(/\\/, "/", path)
      parts = split(path, component, "/")
      bad = substr(path, 1, 1) == "/" || component[1] ~ /:/
      for (index_ = 1; index_ <= parts; index_++) if (component[index_] == "..") bad = 1
      if (bad && unsafe == "") unsafe = $0
    }
    END {
      if (unsafe != "") print "unsafe\t" unsafe
      else if (count > limit) print "count\t" count
      else print "ok\t" count
    }')" || fail "无法读取模型 ZIP 目录，文件可能已损坏：$archive"
  case "$verdict" in
    unsafe$'\t'*) fail "模型 ZIP 包含不安全路径，已拒绝：${verdict#*$'\t'}" ;;
    count$'\t'*) fail "模型 ZIP 条目过多（${verdict#*$'\t'} 个，上限 $maximum_archive_entries 个），已拒绝。" ;;
  esac
}

# Returns 1 when the tree breaks the extraction budget and 2 when it cannot be
# measured, which only the final check after ditto exits treats as fatal.
# Regular files are charged their logical size, as in the Swift installer.
extraction_within_budget() {
  local root="$1" entries written status=0
  entries="$(find "$root" -mindepth 1 2>/dev/null | head -n "$(( maximum_extracted_entries + 1 ))" | wc -l | tr -d ' ')" || true
  [[ "$entries" =~ ^[0-9]+$ ]] || return 2
  (( entries <= maximum_extracted_entries )) || return 1
  written="$(find "$root" -type f -exec stat -f %z {} + | awk '{ total += $1 } END { printf "%.0f\n", total }')" || status=2
  [[ "$written" =~ ^[0-9]+$ ]] || return 2
  (( written <= maximum_extracted_bytes )) || return 1
  return "$status"
}

# ditto inflates deflate streams past their declared size, so its output is
# measured while it runs and it is killed as soon as the budget is broken. The
# overrun is about one poll of write throughput, which the space margin covers.
extract_archive() {
  local archive="$1" destination="$2" status=0 measured
  local budget_message="模型 ZIP 解压出的内容超过 $(( maximum_extracted_bytes / 1000000 )) MB 或 $maximum_extracted_entries 个条目，已终止解压并拒绝安装。"
  ditto -x -k "$archive" "$destination" &
  extraction_pid=$!
  while kill -0 "$extraction_pid" 2>/dev/null; do
    measured=0
    extraction_within_budget "$destination" 2>/dev/null || measured=$?
    if (( measured == 1 )); then
      kill -KILL "$extraction_pid" 2>/dev/null || true
      wait "$extraction_pid" 2>/dev/null || true
      extraction_pid=""
      fail "$budget_message"
    fi
    sleep 0.05
  done
  wait "$extraction_pid" || status=$?
  extraction_pid=""
  (( status == 0 )) || fail "模型 ZIP 解压失败（ditto 退出码 $status）。"
  measured=0
  extraction_within_budget "$destination" || measured=$?
  case "$measured" in
    0) ;;
    1) fail "$budget_message" ;;
    *) fail "无法测量解压后的模型目录：$destination" ;;
  esac
}

# df leaves out purgeable space, so this can be stricter than the app.
require_free_space() {
  local directory="$1" required="$2" available_kib
  available_kib="$(df -k -P "$directory" 2>/dev/null | awk 'NR == 2 { print $4 }')" || available_kib=""
  if [[ ! "$available_kib" =~ ^[0-9]+$ ]]; then
    echo "警告：无法读取 $directory 所在卷的剩余空间，跳过空间检查。" >&2
    return 0
  fi
  if (( available_kib * 1024 < required )); then
    fail "磁盘空间不足：需要 $(( required / 1000000 )) MB，$directory 所在卷只剩 $(( available_kib * 1024 / 1000000 )) MB（不含可清除空间）。"
  fi
}

# As in ensureSpaceForExtraction: on a shared volume the extracted archive and
# the installed copy must fit at the same time.
ensure_space_for_extraction() {
  if [[ "$(stat -f %d "$temporary_dir")" == "$(stat -f %d "$model_parent")" ]]; then
    require_free_space "$model_parent" $(( maximum_extracted_bytes + installation_bytes ))
  else
    require_free_space "$temporary_dir" $(( maximum_extracted_bytes + installation_margin_bytes ))
    require_free_space "$model_parent" "$installation_bytes"
  fi
}

# Takes the Swift installer's destination lock (flock on the same file, without
# waiting) so backups are never pruned and the bundle never replaced while the
# app or jgv-cli is installing. Older macOS has no lockf(1); there the script
# runs unlocked, as it always did.
lock_destination() {
  local lock_file="$model_parent/.jgv-vosr-install.lock" status=0
  [[ -x /usr/bin/lockf ]] || return 0
  [[ ! -L "$lock_file" ]] || fail "模型安装锁是符号链接，已拒绝：$lock_file"
  ( umask 077 && : >> "$lock_file" ) || fail "无法创建模型安装锁：$lock_file"
  exec 9< "$lock_file"
  /usr/bin/lockf -s -t 0 9 || status=$?
  case "$status" in
    0) ;;
    75) fail "另一个模型安装正在进行，请等待其完成后重试。" ;;
    *) fail "无法锁定模型安装目录（lockf 退出码 $status）：$lock_file" ;;
  esac
}

# Recognizes the same names as GenerativeModelInstaller.backupTimestamp:
# `<epoch seconds>-<UUID>` from the Swift installer, or local `YYYYMMDD-HHMMSS`
# from this script. Anything else is never touched.
backup_timestamp() {
  local suffix="${1#"$backup_prefix"}" timestamp
  local epoch_pattern='^([0-9]{1,18})-[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$'
  local local_time_pattern='^([0-9]{8})-([0-9]{6})$'
  if [[ "$suffix" =~ $epoch_pattern ]]; then
    echo "${BASH_REMATCH[1]}"
  elif [[ "$suffix" =~ $local_time_pattern ]]; then
    timestamp="$(date -j -f %Y%m%d%H%M%S "${BASH_REMATCH[1]}${BASH_REMATCH[2]}" +%s 2>/dev/null)" || return 1
    # date -j normalizes impossible dates; the Swift parser rejects them.
    [[ "$(date -r "$timestamp" +%Y%m%d-%H%M%S)" == "$suffix" ]] || return 1
    echo "$timestamp"
  else
    return 1
  fi
}

# After verification keep the new backup (or the newest by timestamp), plus
# backups needed by the selected source, bundle entry or installed model.
prune_backups() {
  local preserved="$1" candidate name timestamp index removed=0
  local kept="" kept_timestamp=-1 kept_name=""
  local selected="$source_path" resolved resolved_target ancestor link seen
  local -a backups=() timestamps=() protected=() pending=()
  for candidate in "$model_parent/$backup_prefix"*; do
    [[ -d "$candidate" && ! -L "$candidate" ]] || continue
    name="${candidate##*/}"
    timestamp="$(backup_timestamp "$name")" || continue
    backups+=("$candidate")
    timestamps+=("$timestamp")
  done
  (( ${#backups[@]} > 1 )) || return 0
  [[ "$selected" == /* ]] || selected="$PWD/$selected"
  resolved="$(realpath "$selected" 2>/dev/null)" || return 0
  resolved_target="$(realpath "$target" 2>/dev/null)" || return 0
  # An intermediate link may itself be stored in another backup.
  pending=("$selected" "$resolved" "$bundle_entry" "$bundle_root" "$target" "$resolved_target")
  # Replacing a symlink moves the link itself to the backup name.
  if [[ -n "$preserved" ]]; then pending+=("$preserved"); fi
  for (( index = 0; index < ${#pending[@]}; index++ )); do
    ancestor="${pending[$index]}"
    while [[ -n "$ancestor" && "$ancestor" != / ]]; do
      for (( seen = 0; seen < ${#protected[@]}; seen++ )); do
        [[ "${protected[$seen]}" == "$ancestor" ]] && break 2
      done
      [[ -e "$ancestor" ]] || return 0
      protected+=("$ancestor")
      if [[ -L "$ancestor" ]]; then
        link="$(readlink "$ancestor")" || return 0
        [[ "$link" == /* ]] || link="${ancestor%/*}/$link"
        pending+=("$link")
      fi
      ancestor="${ancestor%/*}"
    done
  done
  for index in "${!backups[@]}"; do
    name="${backups[$index]##*/}"
    if [[ "${backups[$index]}" == "$preserved" ]]; then
      kept="$preserved"
      break
    fi
    if (( timestamps[index] > kept_timestamp )) \
      || { (( timestamps[index] == kept_timestamp )) && [[ "$name" > "$kept_name" ]]; }; then
      kept="${backups[$index]}"
      kept_timestamp="${timestamps[$index]}"
      kept_name="$name"
    fi
  done
  for candidate in "${backups[@]}"; do
    [[ "$candidate" != "$kept" ]] || continue
    for ancestor in "${protected[@]}"; do
      [[ "$candidate" -ef "$ancestor" ]] && continue 2
    done
    if rm -rf -- "$candidate" 2>/dev/null; then
      echo "已清理旧模型备份：$candidate"
      removed=1
    fi
  done
  (( removed == 0 )) || flush_file_system
}

next_backup_path() {
  local path="$model_parent/$backup_prefix$(date +%Y%m%d-%H%M%S)"
  while [[ -e "$path" || -L "$path" ]]; do
    sleep 1
    path="$model_parent/$backup_prefix$(date +%Y%m%d-%H%M%S)"
  done
  echo "$path"
}

# Clones on APFS (cp -c falls back to a byte copy elsewhere), then drops the
# quarantine and other extended attributes a clone keeps and fixes the mode.
# Sources were already walked for links and special files, and the staged copy
# is walked and hashed again before it is installed.
stage_file() {
  mkdir -p "$(dirname "$2")"
  cp -c "$1" "$2"
  xattr -c "$2" 2>/dev/null || true
  chmod 644 "$2"
}

# sync(2) is the only flush a shell can request. Unlike F_FULLFSYNC it does not
# make the drive empty its write cache.
flush_file_system() {
  /bin/sync
}

report_tool_status() {
  if [[ -x "/Applications/JiGuang Vision.app/Contents/Resources/jgv-cli" ]]; then
    "/Applications/JiGuang Vision.app/Contents/Resources/jgv-cli" check
  elif [[ -x "$project_dir/.build/debug/jgv-cli" ]]; then
    "$project_dir/.build/debug/jgv-cli" check
  fi
}

[[ -n "$source_path" ]] || usage

# A checkout keeps the manifest and notices in Resources/. The copy of this
# script inside an extracted model package uses the ones packaged beside it,
# which are exactly as trustworthy as the script itself.
if [[ -f "$project_dir/Resources/VOSR-COREML-MANIFEST.json" ]]; then
  resources_dir="$project_dir/Resources"
else
  resources_dir="$script_dir/models/vosr-coreml"
fi
load_manifest "$resources_dir/VOSR-COREML-MANIFEST.json"

if [[ "$source_path" == "--list-expected-files" ]]; then
  list_expected_files
  exit 0
fi
[[ -e "$source_path" ]] || fail "找不到模型包：$source_path"

expected_bytes=0
for bytes in "${artifact_bytes[@]}"; do
  expected_bytes=$(( expected_bytes + bytes ))
done
installation_bytes=$(( expected_bytes + installation_margin_bytes ))

model_parent="${HOME}/Library/Application Support/JiGuang Vision Mac/models"
target="$model_parent/vosr-coreml"
mkdir -p "$model_parent"
lock_destination

if [[ -f "$source_path" ]]; then
  case "$source_path" in
    *.[zZ][iI][pP]) ;;
    *) fail "只支持 ZIP 或已解压模型目录：$source_path" ;;
  esac
  inspect_archive_listing "$source_path"
  temporary_dir="$(mktemp -d /tmp/jgv-vosr-install.XXXXXX)"
  ensure_space_for_extraction
  extract_archive "$source_path" "$temporary_dir"
  offending="$(first_link_or_special_file "$temporary_dir")" \
    || fail "无法完整检查解压后的模型目录。"
  [[ -z "$offending" ]] \
    || fail "模型 ZIP 包含符号链接或特殊文件，已拒绝：${offending#"$temporary_dir"/}"
  source_root="$temporary_dir"
elif [[ -d "$source_path" ]]; then
  source_root="$(cd -P -- "$source_path" && pwd -P)"
else
  fail "只支持 ZIP 或已解压模型目录：$source_path"
fi

bundle_entry=""
bundle_root=""
for candidate in \
  "$source_root" \
  "$source_root/models/vosr-coreml" \
  "$source_root/JiGuang-VOSR-CoreML/models/vosr-coreml" \
  "$source_root/SnowLeopard-VOSR-CoreML/models/vosr-coreml"; do
  if [[ -d "$candidate/VOSRSD2Encoder.mlmodelc" ]]; then
    bundle_entry="$candidate"
    bundle_root="$(cd -P -- "$candidate" && pwd -P)"
    break
  fi
done

[[ -n "$bundle_root" ]] || fail "模型包中缺少 VOSR Core ML 目录。"
verify_models "$bundle_root" || fail "模型校验失败，未安装：$verification_failure"

if [[ -d "$target" ]] && verify_bundle "$target"; then
  prune_backups ""
  echo "VOSR Core ML 模型已完整安装，无需替换：$target"
  report_tool_status
  exit 0
fi
if [[ -d "$target" && "$bundle_root" == "$(cd -P -- "$target" && pwd -P)" ]]; then
  fail "所选目录就是已安装的模型目录，但它不完整（$verification_failure），请改用模型 ZIP 重新安装。"
fi

require_free_space "$model_parent" "$installation_bytes"
staging_dir="$(mktemp -d "$model_parent/.vosr-coreml-stage.XXXXXX")"
chmod 755 "$staging_dir"
for relative_path in "${artifact_paths[@]}"; do
  stage_file "$bundle_root/$relative_path" "$staging_dir/$relative_path"
done
for notice in "${required_notices[@]}"; do
  if [[ -f "$bundle_root/$notice" ]]; then
    stage_file "$bundle_root/$notice" "$staging_dir/$notice"
  elif [[ -f "$resources_dir/$notice" ]]; then
    stage_file "$resources_dir/$notice" "$staging_dir/$notice"
  else
    fail "缺少版权或清单文件：$notice"
  fi
done
verify_bundle "$staging_dir" || fail "安装前二次校验失败：$verification_failure"
flush_file_system

backup=""
if [[ -e "$target" || -L "$target" ]]; then
  backup="$(next_backup_path)"
  mv "$target" "$backup"
  echo "旧模型已备份到：$backup"
fi
[[ ! -e "$target" && ! -L "$target" ]] || fail "安装期间目标目录被重新创建，已停止：$target"
if ! mv "$staging_dir" "$target"; then
  [[ -z "$backup" ]] || mv "$backup" "$target" || true
  fail "无法将暂存目录移动到：$target"
fi
staging_dir=""
flush_file_system
verify_bundle "$target" || fail "安装后校验失败（$verification_failure）：$target"
prune_backups "$backup"

echo "VOSR Core ML 模型已安装：$target"
du -sh "$target"
report_tool_status
