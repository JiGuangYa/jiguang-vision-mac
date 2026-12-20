#!/bin/bash
# Wraps a finished, signed .app in the installer disk image people download:
# the app, an Applications link, 安装说明.rtf and the window layout from packaging/dmg/.
#
#   scripts/make-dmg.sh <App.app> <output.dmg>
#
# The app is copied unchanged, so the disk image holds exactly the build that was packaged and
# signed. Nothing here needs Finder: the window layout is the .DS_Store that scripts/dmg-layout.sh
# recorded once (packaging/dmg/DS_Store), copied in as is.
#
# DMG_WRITABLE=1 makes a read/write image without the recorded layout; dmg-layout.sh uses it.

set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
project_dir="$(cd "$script_dir/.." && pwd)"
assets_dir="$project_dir/packaging/dmg"

fail() {
  echo "make-dmg: $1" >&2
  exit 1
}

[[ $# -eq 2 ]] || { echo "usage: scripts/make-dmg.sh <App.app> <output.dmg>" >&2; exit 2; }
app_path="${1%/}"
output_path="$2"
writable="${DMG_WRITABLE:-0}"

[[ -d "$app_path" && "$app_path" == *.app ]] || fail "not an app bundle: $app_path"
[[ "$output_path" == *.dmg ]] || fail "output must end in .dmg: $output_path"
for asset in background.tiff install-guide.html dmg.conf; do
  [[ -f "$assets_dir/$asset" ]] || fail "missing packaging/dmg/$asset"
done
[[ "$writable" == 1 || -f "$assets_dir/DS_Store" ]] \
  || fail "missing packaging/dmg/DS_Store; run scripts/dmg-layout.sh once"

info() {
  /usr/libexec/PlistBuddy -c "Print :$1" "$app_path/Contents/Info.plist"
}

app_file="$(basename "$app_path")"
volume_name="${app_file%.app}"
version="$(info CFBundleShortVersionString)"
build="$(info CFBundleVersion)"
minimum_system="$(info LSMinimumSystemVersion)"
minimum_system="${minimum_system%.0}"

# PAGE_URL and REPO_URL for the install guide.
# shellcheck source=/dev/null
source "$assets_dir/dmg.conf"
[[ -n "${PAGE_URL:-}" && -n "${REPO_URL:-}" ]] || fail "packaging/dmg/dmg.conf must set PAGE_URL and REPO_URL"

codesign --verify --deep --strict "$app_path" || fail "$app_file has an invalid signature"

work_dir="$(mktemp -d "${TMPDIR:-/tmp}/make-dmg.XXXXXX")"
mount_dir=""
cleanup() {
  if [[ -n "$mount_dir" && -d "$mount_dir" ]]; then
    hdiutil detach -quiet "$mount_dir" 2>/dev/null || hdiutil detach -quiet -force "$mount_dir" 2>/dev/null || true
  fi
  rm -rf "$work_dir"
}
trap cleanup EXIT

stage="$work_dir/$volume_name"
mkdir -p "$stage/.background"
ditto "$app_path" "$stage/$app_file"
ln -s /Applications "$stage/Applications"
cp "$assets_dir/background.tiff" "$stage/.background/background.tiff"

escape_sed() {
  printf '%s' "$1" | sed -e 's/[\/&|]/\\&/g'
}
sed \
  -e "s|{{APP_NAME}}|$(escape_sed "$volume_name")|g" \
  -e "s|{{VERSION}}|$(escape_sed "$version")|g" \
  -e "s|{{BUILD}}|$(escape_sed "$build")|g" \
  -e "s|{{MIN_MACOS}}|$(escape_sed "$minimum_system")|g" \
  -e "s|{{PAGE_URL}}|$(escape_sed "$PAGE_URL")|g" \
  -e "s|{{REPO_URL}}|$(escape_sed "$REPO_URL")|g" \
  "$assets_dir/install-guide.html" > "$work_dir/install-guide.html"
! grep -q '{{' "$work_dir/install-guide.html" || fail "install-guide.html has an unknown {{placeholder}}"
textutil -convert rtf -inputencoding UTF-8 "$work_dir/install-guide.html" -output "$work_dir/guide.rtf"
# textutil fixes the text to black; without a colour, TextEdit and Quick Look follow Dark Mode.
sed -E -e '/^\{\\colortbl/d' -e '/^\{\\\*\\expandedcolortbl/d' -e 's/\\cf[0-9]+ ?//g' \
  "$work_dir/guide.rtf" > "$stage/安装说明.rtf"
! grep -qE '\\cf[0-9]|colortbl' "$stage/安装说明.rtf" || fail "安装说明.rtf still sets a text colour"

# A writable image first: creating an image from a folder leaves out .DS_Store, so the layout is
# copied onto the mounted volume before the image is compressed.
# `hdiutil create` is deprecated from macOS 27; older hosts lack `diskutil image`.
writable_image="$work_dir/writable.dmg"
if diskutil image create from --help >/dev/null 2>&1; then
  use_diskutil=1
else
  use_diskutil=0
fi
if [[ "$use_diskutil" == 1 ]]; then
  if ! create_output="$(diskutil image create from --volumeName "$volume_name" --format RAW \
      "$stage" "$writable_image" 2>&1)"; then
    echo "$create_output" >&2
    fail "diskutil could not create the disk image"
  fi
else
  hdiutil create -quiet -fs APFS -volname "$volume_name" -srcfolder "$stage" -format UDRW "$writable_image"
fi

mount_dir="$work_dir/mount"
mkdir "$mount_dir"
if [[ "$writable" != 1 ]]; then
  hdiutil attach -quiet -nobrowse -noautoopen -mountpoint "$mount_dir" "$writable_image"
  cp "$assets_dir/DS_Store" "$mount_dir/.DS_Store"
  hdiutil detach -quiet "$mount_dir"
fi

rm -f "$output_path"
if [[ "$writable" == 1 ]]; then
  mv "$writable_image" "$output_path"
elif [[ "$use_diskutil" == 1 ]]; then
  if ! create_output="$(diskutil image create from --format UDZO "$writable_image" "$output_path" 2>&1)"; then
    echo "$create_output" >&2
    fail "diskutil could not compress the disk image"
  fi
else
  hdiutil convert -quiet "$writable_image" -format UDZO -o "$output_path"
fi

# Check what a downloader will see: the same build, a valid signature, and every part of the layout.
hdiutil attach -quiet -nobrowse -noautoopen -readonly -mountpoint "$mount_dir" "$output_path"
mounted_app="$mount_dir/$app_file"
[[ -d "$mounted_app" ]] || fail "$app_file is missing from the disk image"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$mounted_app/Contents/Info.plist")" == "$build" ]] \
  || fail "the disk image holds another build than $app_file"
codesign --verify --deep --strict "$mounted_app" || fail "the app in the disk image has an invalid signature"
[[ "$(readlink "$mount_dir/Applications")" == /Applications ]] || fail "Applications link missing"
[[ -s "$mount_dir/安装说明.rtf" ]] || fail "安装说明.rtf missing"
[[ -s "$mount_dir/.background/background.tiff" ]] || fail "background missing"
[[ "$writable" == 1 || -s "$mount_dir/.DS_Store" ]] || fail "window layout missing"
hdiutil detach -quiet "$mount_dir"
mount_dir=""

echo "$output_path ($volume_name $version, build $build, $(du -h "$output_path" | cut -f1 | tr -d ' '))"
