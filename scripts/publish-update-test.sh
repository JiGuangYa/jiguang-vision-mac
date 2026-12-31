#!/bin/bash
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
root="$(mktemp -d "${TMPDIR:-/tmp}/jgv-publish-test.XXXXXX")"
trap 'rm -rf "$root"' EXIT
root="$(cd "$root" && pwd -P)"
project="$root/project"
app="$project/dist/JiGuang Vision.app"
backups="$project/dist/update-backups"
mkdir -p "$root/bin" "$root/home" "$project/scripts" "$project/Sources/JiGuangVisionCore" "$app/Contents/MacOS"
cp "$script_dir/publish-update.sh" "$script_dir/make-dmg.sh" "$project/scripts/"
cp -R "$script_dir/../packaging" "$project/"
echo 'static let publicKey = "fixture-public-key"' > "$project/Sources/JiGuangVisionCore/UpdateInstaller.swift"
cd "$project"

# Only the fixture can provide signing and network commands. Do not inherit
# release overrides, Git repository settings, hooks or signing preferences.
cat > "$root/bin/stub" <<'STUB'
#!/bin/bash
set -euo pipefail
case "${0##*/}" in
  swift)
    echo "swift $2" >> "$ROOT/calls"
    case "$2" in
      public-key) echo fixture-public-key ;;
      sign) echo fixture-signature ;;
      *) exit 2 ;;
    esac ;;
  ssh)
    while [[ "$1" == -o ]]; do shift 2; done
    echo "ssh $*" >> "$ROOT/calls"
    if [[ "$2" == *"mv -f .update.json.tmp"* && "$STATUS" == 200 ]]; then
      cmp "$ROOT/old.json" "$ROOT"/project/dist/update-backups/update-41-*.json
    fi
    if [[ "$2" == sha256sum* ]]; then
      if [[ "$2" == *.tmp* && "${BAD_DMG:-}" == 1 ]]; then
        echo bad-digest
      else
        shasum -a 256 "$ROOT/served.dmg"
      fi
    fi ;;
  scp)
    while [[ "$1" == -o ]]; do shift 2; done
    echo "scp $3" >> "$ROOT/calls"
    case "$3" in
      */.update.json.tmp) cp "$2" "$ROOT/served.json" ;;
      */.JiGuang-Vision.dmg.tmp) cp "$2" "$ROOT/served.dmg" ;;
      *.zip) cp "$2" "$ROOT/served.zip" ;;
      *) exit 2 ;;
    esac ;;
  curl)
    output="" status_request=false head_request=false
    while (( $# )); do
      case "$1" in
        -o) output="$2"; shift ;;
        -w) status_request=true; shift ;;
        -*I*) head_request=true ;;
        http://*|https://*) url="$1" ;;
      esac
      shift
    done
    echo "curl $url" >> "$ROOT/calls"
    if [[ "$head_request" == true ]]; then
      printf 'HTTP/1.1 200 OK\r\nContent-Length: %s\r\n\r\n' "$(stat -f %z "$ROOT/served.dmg")"
    elif [[ "$status_request" == true ]]; then
      if [[ "$STATUS" == 200 ]]; then cp "$ROOT/old.json" "$output"; fi
      echo "$STATUS"
    elif [[ "$url" == *.zip ]]; then
      cp "$ROOT/served.zip" "$output"
    else
      cat "$ROOT/served.json"
    fi ;;
  mktemp) /usr/bin/mktemp -d "$ROOT/publish.XXXXXX" ;;
  *) exit 2 ;;
esac
STUB
chmod +x "$root/bin/stub"
for tool in ssh scp curl swift mktemp; do
  ln -s stub "$root/bin/$tool"
done
isolated() {
  env -i HOME="$root/home" CFFIXED_USER_HOME="$root/home" TMPDIR="$root/" GIT_CONFIG_NOSYSTEM=1 \
    PATH="$root/bin:/usr/bin:/bin:/usr/sbin:/sbin" ROOT="$root" "$@"
}
isolated /bin/bash -ec '
  for tool in ssh scp curl swift; do
    [[ "$(command -v "$tool")" == "$ROOT/bin/$tool" ]] || { echo "未找到离线桩 $tool" >&2; exit 1; }
  done
'
fixture_git() {
  isolated git -C "$project" -c user.name=Fixture -c user.email=fixture@example.invalid "$@"
}
fixture_git init -q
fixture_git add scripts Sources
fixture_git commit -qm fixture
fixture_git tag v1.2.3

cp /usr/bin/true "$app/Contents/MacOS/Fixture"
plist="$app/Contents/Info.plist"
plutil -create xml1 "$plist"
plutil -insert CFBundleIdentifier -string com.example.Fixture "$plist"
plutil -insert CFBundleExecutable -string Fixture "$plist"
plutil -insert CFBundlePackageType -string APPL "$plist"
plutil -insert CFBundleVersion -string 42 "$plist"
plutil -insert CFBundleShortVersionString -string 1.2.3 "$plist"
plutil -insert LSMinimumSystemVersion -string 13.0 "$plist"
codesign --force -s - "$app"
ditto -c -k --keepParent "$app" "$project/dist/JiGuang-Vision.zip"
"$project/scripts/make-dmg.sh" "$app" "$project/dist/JiGuang-Vision.dmg" >/dev/null
printf '{ "build" : 41,\n  "notes": "保留原始排版" }\n' > "$root/old.json"

failures=0
report() {
  if [[ "$2" == 0 ]]; then
    echo "通过：$1"
  else
    echo "失败：$1（脚本退出码 ${result}，桩调用：$(awk '{print $1}' "$root/calls" | paste -sd ' ' -)）" >&2
    cat "$root/output" >&2
    failures=$((failures + 1))
  fi
}
publish() {
  local status="$1"
  shift
  : > "$root/calls"
  rm -f "$root/served.json" "$root/served.zip"
  result=0
  isolated STATUS="$status" "$@" /bin/bash "$project/scripts/publish-update.sh" > "$root/output" 2>&1 || result=$?
}
reject_before_signing() {
  local name="$1"
  shift
  publish 404 "$@"
  if [[ "$result" != 0 && ! -s "$root/calls" ]] && grep -q '更新发布失败' "$root/output"; then
    report "$name" 0
  else
    report "$name" 1
  fi
}
check_publish() {
  local name="$1" status="$2" target="$3" directory="$4" feed="$5"
  local archive="JiGuang-Vision-1.2.3-42.zip"
  shift 5
  publish "$status" "$@"
  cat > "$root/expected" <<EOF
swift public-key
curl $feed
swift sign
ssh $target mkdir -p '$directory'
scp $target:$directory/$archive
scp $target:$directory/.JiGuang-Vision.dmg.tmp
ssh $target sha256sum '$directory/.JiGuang-Vision.dmg.tmp'
scp $target:$directory/.update.json.tmp
ssh $target cd '$directory' && chmod 644 '$archive' '.JiGuang-Vision.dmg.tmp' .update.json.tmp && mv -f '.JiGuang-Vision.dmg.tmp' 'JiGuang-Vision.dmg' && mv -f .update.json.tmp update.json
curl $feed
curl ${feed%/*}/$archive
ssh $target sha256sum '$directory/JiGuang-Vision.dmg'
curl ${feed%/*}/JiGuang-Vision.dmg
EOF
  if [[ "$result" != 0 ]] || ! diff -u "$root/expected" "$root/calls"; then
    report "$name" 1
  elif [[ "$status" == 200 ]]; then
    local files=("$backups"/update-41-*.json)
    if [[ "${#files[@]}" == 1 && "${files[0]}" =~ /update-41-[0-9]{8}T[0-9]{6}Z\.json$ ]] \
       && cmp -s "$root/old.json" "${files[0]}" && grep -Fq "${files[0]}" "$root/output"; then
      report "$name" 0
    else
      report "$name" 1
    fi
  elif [[ ! -e "$backups" ]]; then report "$name" 0; else report "$name" 1; fi
}

remote=/var/www/updates/vision-test
feed=https://updates.example.invalid/vision-test/update.json
reject_before_signing "只设 UPDATE_FEED_URL" UPDATE_FEED_URL="$feed"
reject_before_signing "只设 UPDATE_REMOTE_DIR" UPDATE_REMOTE_DIR="$remote"
reject_before_signing "源目录名不一致" UPDATE_FEED_URL="$feed" UPDATE_REMOTE_DIR=/var/www/updates/other
reject_before_signing "正式目录拒绝同名测试清单" UPDATE_REMOTE_DIR=/var/www/updates/vision \
  UPDATE_FEED_URL=https://apps.jiguang.fun/updates/test/vision/update.json
reject_before_signing "正式清单拒绝同名测试目录" UPDATE_REMOTE_DIR=/var/www/updates/test/vision \
  UPDATE_FEED_URL=https://apps.jiguang.fun/updates/vision/update.json
reject_before_signing "显式空值不回落正式源" UPDATE_FEED_URL= UPDATE_REMOTE_DIR=
reject_before_signing "清单路径必须指向 update.json" UPDATE_FEED_URL="${feed%/*}/other.json" UPDATE_REMOTE_DIR="$remote"
mv "$project/dist/JiGuang-Vision.dmg" "$root/saved.dmg"
reject_before_signing "缺少磁盘映像"
other="$root/other/JiGuang Vision.app"
mkdir -p "$root/other"
ditto "$app" "$other"
plutil -replace CFBundleVersion -string 43 "$other/Contents/Info.plist"
codesign --force -s - "$other"
"$project/scripts/make-dmg.sh" "$other" "$project/dist/JiGuang-Vision.dmg" >/dev/null
reject_before_signing "磁盘映像里是另一个构建"
plutil -replace CFBundleVersion -string 42 "$other/Contents/Info.plist"
plutil -insert CFBundleDisplayName -string Changed "$other/Contents/Info.plist"
codesign --force -s - "$other"
"$project/scripts/make-dmg.sh" "$other" "$project/dist/JiGuang-Vision.dmg" >/dev/null
reject_before_signing "同构建号的磁盘映像内容与 ZIP 不同"
mv -f "$root/saved.dmg" "$project/dist/JiGuang-Vision.dmg"
check_publish "正式源首次发布，未跟踪文件不阻断" 404 root@apps.jiguang.fun \
  /var/www/updates/vision https://apps.jiguang.fun/updates/vision/update.json

fixture_git commit -q --allow-empty -m newer
reject_before_signing "标签不指向 HEAD"
fixture_git tag -fa v1.2.3 -m release >/dev/null
echo >> "$project/Sources/JiGuangVisionCore/UpdateInstaller.swift"
reject_before_signing "已跟踪文件有未暂存修改"
fixture_git add Sources
reject_before_signing "已跟踪文件有已暂存修改"
fixture_git restore --staged --worktree Sources

test_config=(UPDATE_SSH_TARGET=fixture@example.invalid UPDATE_REMOTE_DIR="$remote" UPDATE_FEED_URL="$feed")
publish 404 "${test_config[@]}" BAD_DMG=1
if [[ "$result" != 0 ]] && grep -q 'SHA-256 mismatch' "$root/output" && ! grep -q 'mv -f' "$root/calls"; then
  report "磁盘映像上传校验失败时不替换安装包和清单" 0
else
  report "磁盘映像上传校验失败时不替换安装包和清单" 1
fi
publish 500 "${test_config[@]}"
if [[ "$result" != 0 && ! -e "$backups" ]] && grep -q 'HTTP 500' "$root/output" \
   && ! grep -Eq '^(ssh|scp|swift sign)' "$root/calls"; then
  report "HTTP 500 中止发布" 0
else
  report "HTTP 500 中止发布" 1
fi
touch "$backups"
publish 200 "${test_config[@]}"
if [[ "$result" != 0 ]] && ! grep -Eq '^(ssh|scp)' "$root/calls"; then
  report "无法保存旧清单时中止上传" 0
else
  report "无法保存旧清单时中止上传" 1
fi
rm "$backups"
check_publish "测试源仅写测试目录，替换前原样备份并回读" 200 fixture@example.invalid "$remote" "$feed" "${test_config[@]}"
(( failures == 0 )) || exit 1
echo "离线更新发布测试通过"
