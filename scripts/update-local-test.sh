#!/bin/bash
set -euo pipefail

# Invoke under the same external GPU lock as ui-smoke-test.sh. No live feed,
# signing identity or installed application is used.
script_dir="$(cd "$(dirname "$0")" && pwd)"
project_dir="$(cd "$script_dir/.." && pwd)"
binary="${1:-$project_dir/.build/release/JiGuangVisionMac}"
if [[ -d "$binary" ]]; then
  binary="$binary/Contents/MacOS/JiGuangVisionMac"
fi
[[ -x "$binary" ]] || { echo "找不到更新验收程序：$binary" >&2; exit 2; }
exec python3 "$script_dir/fixtures/update-loopback.py" "$binary" </dev/null
