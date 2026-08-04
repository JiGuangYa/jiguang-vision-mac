#!/bin/bash
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
project_dir="$(cd "$script_dir/.." && pwd)"
source_png="${1:-$project_dir/Resources/Brand/AppIcon.png}"
output_icns="${2:-$project_dir/Resources/Brand/AppIcon.icns}"

fail() {
  echo "应用图标生成失败：$1" >&2
  exit 1
}

[[ "$(uname -s)" == "Darwin" ]] || fail "只能在 macOS 上生成 ICNS"
for command_name in sips iconutil awk; do
  command -v "$command_name" >/dev/null 2>&1 || fail "缺少命令：$command_name"
done
[[ -f "$source_png" ]] || fail "找不到源图：$source_png"

width="$(sips -g pixelWidth "$source_png" | awk '/pixelWidth:/{print $2}')"
height="$(sips -g pixelHeight "$source_png" | awk '/pixelHeight:/{print $2}')"
alpha="$(sips -g hasAlpha "$source_png" | awk '/hasAlpha:/{print $2}')"
[[ "$width" == "1024" && "$height" == "1024" ]] || fail "源图必须是 1024 × 1024"
[[ "$alpha" == "yes" ]] || fail "源图必须包含透明通道"

work_dir="$(mktemp -d /tmp/jgv-app-icon.XXXXXX)"
iconset="$work_dir/AppIcon.iconset"
cleanup() {
  if [[ "$work_dir" == /tmp/jgv-app-icon.* && -d "$work_dir" ]]; then
    find "$work_dir" -depth -delete
  fi
}
trap cleanup EXIT
mkdir -p "$iconset" "$(dirname "$output_icns")"

create_icon() {
  local size="$1"
  local filename="$2"
  sips -z "$size" "$size" "$source_png" --out "$iconset/$filename" >/dev/null
}

create_icon 16 icon_16x16.png
create_icon 32 icon_16x16@2x.png
create_icon 32 icon_32x32.png
create_icon 64 icon_32x32@2x.png
create_icon 128 icon_128x128.png
create_icon 256 icon_128x128@2x.png
create_icon 256 icon_256x256.png
create_icon 512 icon_256x256@2x.png
create_icon 512 icon_512x512.png
create_icon 1024 icon_512x512@2x.png

iconutil -c icns "$iconset" -o "$output_icns"
[[ -s "$output_icns" ]] || fail "ICNS 输出为空"
echo "应用图标已生成：$output_icns"
