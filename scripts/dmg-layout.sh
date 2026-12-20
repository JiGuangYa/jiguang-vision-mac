#!/bin/bash
# Records the installer window that scripts/make-dmg.sh puts in every disk image:
# renders packaging/dmg/background.tiff and writes packaging/dmg/DS_Store from
# packaging/dmg/layout.json.
#
#   scripts/dmg-layout.sh <App.app>
#
# Run it only when the app's name, the background or layout.json change, then commit both files.
# Only Finder can make the reference to the background picture that the window uses, so this
# mounts a scratch image and has Finder set the picture once; scripts/dmg-ds-store.py then
# writes the window itself (size, hidden bars, icon positions), independent of this Mac's Finder
# settings. It needs a logged-in session, and the first run asks for permission to control
# Finder (System Settings → Privacy & Security → Automation).

set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
project_dir="$(cd "$script_dir/.." && pwd)"
assets_dir="$project_dir/packaging/dmg"

fail() {
  echo "dmg-layout: $1" >&2
  exit 1
}

[[ $# -eq 1 ]] || { echo "usage: scripts/dmg-layout.sh <App.app>" >&2; exit 2; }
app_path="${1%/}"
[[ -d "$app_path" && "$app_path" == *.app ]] || fail "not an app bundle: $app_path"
app_file="$(basename "$app_path")"
volume_name="${app_file%.app}"
[[ ! -e "/Volumes/$volume_name" ]] || fail "eject the disk “$volume_name” first"
[[ -f "$assets_dir/layout.json" ]] || fail "missing packaging/dmg/layout.json"

work_dir="$(mktemp -d "${TMPDIR:-/tmp}/dmg-layout.XXXXXX")"
mounted=""
cleanup() {
  [[ -z "$mounted" ]] || hdiutil detach -quiet "$mounted" 2>/dev/null || hdiutil detach -quiet -force "$mounted" 2>/dev/null || true
  rm -rf "$work_dir"
}
trap cleanup EXIT

swift "$script_dir/dmg-background.swift" "$assets_dir/layout.json" "$volume_name" "$work_dir/background.png" 1
swift "$script_dir/dmg-background.swift" "$assets_dir/layout.json" "$volume_name" "$work_dir/background@2x.png" 2
tiffutil -cathidpicheck "$work_dir/background.png" "$work_dir/background@2x.png" \
  -out "$assets_dir/background.tiff" 2>/dev/null

DMG_WRITABLE=1 "$script_dir/make-dmg.sh" "$app_path" "$work_dir/layout.dmg" >/dev/null
hdiutil attach -quiet -noautoopen "$work_dir/layout.dmg"
mounted="/Volumes/$volume_name"
[[ -d "$mounted" ]] || fail "the scratch image did not mount at $mounted"

osascript <<EOF
tell application "Finder"
  tell disk "$volume_name"
    open
    set current view of container window to icon view
    set viewOptions to the icon view options of container window
    set background picture of viewOptions to file ".background:background.tiff"
    close
    open
    update without registering applications
    delay 2
    close
  end tell
end tell
EOF

for _ in $(seq 1 30); do
  [[ -s "$mounted/.DS_Store" ]] && break
  sleep 1
done
sync
[[ -s "$mounted/.DS_Store" ]] || fail "Finder did not record the background picture"
cp "$mounted/.DS_Store" "$work_dir/finder.DS_Store"
hdiutil detach -quiet "$mounted"
mounted=""

python3 -I "$script_dir/dmg-ds-store.py" write "$work_dir/finder.DS_Store" "$assets_dir/DS_Store" \
  "$assets_dir/layout.json" "$app_path"

echo "Recorded the window layout for “$volume_name”:"
echo "  $assets_dir/background.tiff"
echo "  $assets_dir/DS_Store"
