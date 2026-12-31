#!/bin/bash
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
project_dir="$(cd "$script_dir/.." && pwd)"
app_name="JiGuang Vision.app"
app_path="$project_dir/dist/$app_name"
zip_path="$project_dir/dist/JiGuang-Vision.zip"
dmg_path="$project_dir/dist/JiGuang-Vision.dmg"
# apps.jiguang.fun's download button links this fixed name; nginx serves it uncached.
installer_name="JiGuang-Vision.dmg"
notes_file="${1:-}"
ssh_target="${UPDATE_SSH_TARGET:-root@apps.jiguang.fun}"
# A dropped connection must fail within about a minute instead of hanging the release.
ssh() { command ssh -o ConnectTimeout=20 -o ServerAliveInterval=15 -o ServerAliveCountMax=4 "$@"; }
scp() { command scp -o ConnectTimeout=20 -o ServerAliveInterval=15 -o ServerAliveCountMax=4 "$@"; }
production_dir=/var/www/updates/vision
production_feed=https://apps.jiguang.fun/updates/vision/update.json
remote_dir="${UPDATE_REMOTE_DIR-$production_dir}"
feed_url="${UPDATE_FEED_URL-$production_feed}"
config_source="$project_dir/Sources/JiGuangVisionCore/UpdateInstaller.swift"

fail() {
  echo "更新发布失败：$1" >&2
  exit 1
}
trap 'fail "命令执行失败（第 $LINENO 行）"' ERR
[[ "$#" -le 1 ]] || fail "用法：scripts/publish-update.sh [release-notes.txt]"
[[ "${UPDATE_REMOTE_DIR+x}" == "${UPDATE_FEED_URL+x}" ]] \
  || fail "UPDATE_REMOTE_DIR 和 UPDATE_FEED_URL 必须同时设置或同时省略"
remote_dir="${remote_dir%/}"
[[ "$remote_dir" =~ ^/[a-zA-Z0-9_./-]+$ ]] || fail "远程目录必须是只含字母、数字、点、下划线、连字符和斜杠的绝对路径"
[[ "$feed_url" =~ ^https?://[^/?#[:space:]]+/[^?#[:space:]]+/update\.json$ ]] \
  || fail "UPDATE_FEED_URL 必须指向更新目录下的 update.json"
if [[ "$remote_dir" == "$production_dir" || "$feed_url" == "$production_feed" ]]; then
  [[ "$remote_dir" == "$production_dir" && "$feed_url" == "$production_feed" ]] \
    || fail "正式发布目录和正式更新清单必须配对使用"
fi
feed_dir="${feed_url%/update.json}"
directory_name="${remote_dir##*/}"
[[ -n "$directory_name" && "$directory_name" != . && "$directory_name" != .. && "$directory_name" == "${feed_dir##*/}" ]] \
  || fail "UPDATE_REMOTE_DIR 的目录名必须与 UPDATE_FEED_URL 中 update.json 的上一级目录名一致"
[[ -d "$app_path" && -f "$zip_path" && -f "$dmg_path" ]] || fail "请先运行 scripts/build-app.sh"
[[ -z "$notes_file" || -f "$notes_file" ]] || fail "找不到更新说明：$notes_file"

work_dir="$(mktemp -d /tmp/jgv-publish-update.XXXXXX)"
trap 'hdiutil detach -quiet "$work_dir/dmg" 2>/dev/null || true; rm -rf "$work_dir"' EXIT
info_value() { /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist"; }
version="$(info_value "$app_path" CFBundleShortVersionString)"
build="$(info_value "$app_path" CFBundleVersion)"
minimum_system="$(info_value "$app_path" LSMinimumSystemVersion)"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$build" =~ ^[1-9][0-9]*$ ]] || fail "应用版本或构建号无效"
archive_name="JiGuang-Vision-$version-$build.zip"

# Verify the actual archive before reading the signing key or contacting the server.
ditto -x -k "$zip_path" "$work_dir/unpacked"
[[ "$(find "$work_dir/unpacked" -mindepth 1 -maxdepth 1 -type d -name '*.app' | wc -l | tr -d ' ')" == 1 ]] \
  || fail "ZIP 必须包含一个顶层应用"
[[ "$(info_value "$work_dir/unpacked/$app_name" CFBundleVersion)" == "$build" \
   && "$(info_value "$work_dir/unpacked/$app_name" CFBundleShortVersionString)" == "$version" ]] \
  || fail "ZIP 与 dist 应用的版本或构建号不一致，请重新打包"
codesign --verify --deep --strict "$work_dir/unpacked/$app_name"
# The installer disk image holds the same build, with an intact signature.
mkdir "$work_dir/dmg"
hdiutil attach -quiet -nobrowse -noautoopen -readonly -mountpoint "$work_dir/dmg" "$dmg_path" \
  || fail "无法挂载 dist/$installer_name"
[[ -d "$work_dir/dmg/$app_name" \
   && "$(info_value "$work_dir/dmg/$app_name" CFBundleVersion)" == "$build" \
   && "$(info_value "$work_dir/dmg/$app_name" CFBundleShortVersionString)" == "$version" ]] \
  || fail "磁盘映像与 dist 应用的版本或构建号不一致，请重新打包"
codesign --verify --deep --strict "$work_dir/dmg/$app_name"
diff -qr "$work_dir/unpacked/$app_name" "$work_dir/dmg/$app_name" || fail "磁盘映像与 ZIP 里的应用不同，请重新打包"
hdiutil detach -quiet "$work_dir/dmg"
tag_commit="$(git -C "$project_dir" rev-parse -q --verify "refs/tags/v${version}^{commit}")" \
  || fail "缺少 v$version 标签，请先为发行版打标签"
[[ "$tag_commit" == "$(git -C "$project_dir" rev-parse --verify HEAD)" ]] \
  || fail "v$version 标签未指向 HEAD"
git -C "$project_dir" diff --quiet && git -C "$project_dir" diff --cached --quiet \
  || fail "已跟踪文件有未提交的修改，请先提交或还原"
embedded_key="$(sed -n 's/.*static let publicKey = "\([^"]*\)".*/\1/p' "$config_source")"
signing_key="$(swift "$script_dir/update-signing.swift" public-key)"
[[ -n "$embedded_key" && "$embedded_key" == "$signing_key" ]] \
  || fail "钥匙串公钥与 UpdateConfiguration.publicKey 不一致"

# Only a missing manifest means build zero. Connection and server errors abort.
status="$(curl -sS --max-time 20 -o "$work_dir/published.json" -w '%{http_code}' "$feed_url")" \
  || fail "无法读取服务器上的更新清单"
case "$status" in
  404) published_build=0 ;;
  200) published_build="$(plutil -extract build raw -o - "$work_dir/published.json")" ;;
  *) fail "服务器返回 HTTP ${status}，无法确认已发布构建号" ;;
esac
[[ "$published_build" =~ ^(0|[1-9][0-9]*)$ ]] || fail "服务器上的构建号无效"
(( build > published_build )) || fail "构建 $build 必须大于已发布构建 $published_build"

if [[ "$status" == 200 ]]; then
  backup_dir="$project_dir/dist/update-backups"
  mkdir -p "$backup_dir"
  backup="$backup_dir/update-$published_build-$(date -u +%Y%m%dT%H%M%SZ).json"
  ( set -C; cat "$work_dir/published.json" > "$backup" ) || fail "无法备份旧清单：$backup"
  echo "已备份旧清单：$backup"
fi

signature="$(swift "$script_dir/update-signing.swift" sign "$zip_path")"
manifest="$work_dir/update.json"
plutil -create xml1 "$manifest"
plutil -insert version -string "$version" "$manifest"
plutil -insert build -integer "$build" "$manifest"
plutil -insert minimumSystemVersion -string "$minimum_system" "$manifest"
plutil -insert archive -string "$archive_name" "$manifest"
plutil -insert length -integer "$(stat -f %z "$zip_path")" "$manifest"
plutil -insert signature -string "$signature" "$manifest"
if [[ -n "$notes_file" ]]; then
  plutil -insert notes -string "$(cat "$notes_file")" "$manifest"
fi
plutil -convert json -r "$manifest"

ssh "$ssh_target" "mkdir -p '$remote_dir'"
scp -q "$zip_path" "$ssh_target:$remote_dir/$archive_name"
# An interrupted installer upload must leave the old feed in place. The same
# build cannot be published twice, so check the staged image before either rename.
local_digest="$(shasum -a 256 "$dmg_path" | awk '{print $1}')"
scp -q "$dmg_path" "$ssh_target:$remote_dir/.$installer_name.tmp"
staged_digest="$(ssh "$ssh_target" "sha256sum '$remote_dir/.$installer_name.tmp'" | awk '{print $1}')"
[[ "$staged_digest" == "$local_digest" ]] || fail "SHA-256 mismatch for $installer_name"
scp -q "$manifest" "$ssh_target:$remote_dir/.update.json.tmp"
ssh "$ssh_target" "cd '$remote_dir' && chmod 644 '$archive_name' '.$installer_name.tmp' .update.json.tmp && mv -f '.$installer_name.tmp' '$installer_name' && mv -f .update.json.tmp update.json"

served_build="$(curl -fsS --max-time 20 "$feed_url" | plutil -extract build raw -o - -)"
archive_url="${feed_url%/*}/$archive_name"
curl -fsS --max-time 300 "$archive_url" -o "$work_dir/served.zip"
[[ "$served_build" == "$build" ]] && cmp -s "$zip_path" "$work_dir/served.zip" \
  || fail "服务器返回的构建号或 ZIP 内容不一致"

installer_url="${feed_url%/*}/$installer_name"
served_digest="$(ssh "$ssh_target" "sha256sum '$remote_dir/$installer_name'" | awk '{print $1}')"
served_length="$(curl -fsSI --max-time 20 "$installer_url" | tr -d '\r' | awk 'tolower($1) == "content-length:" {print $2}')"
[[ "$served_digest" == "$local_digest" \
   && "$served_length" == "$(stat -f %z "$dmg_path")" ]] \
  || fail "服务器上的安装磁盘映像与本地不一致"
echo "已发布 JiGuang Vision ${version}（构建 ${build}）："
echo "  $feed_url"
echo "  $archive_url"
echo "  $installer_url"
