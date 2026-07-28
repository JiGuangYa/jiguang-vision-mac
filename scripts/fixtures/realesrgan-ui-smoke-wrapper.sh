#!/bin/bash
set -euo pipefail

wrapper_dir="$(cd "$(dirname "$0")" && pwd)"
real_tool="$wrapper_dir/realesrgan-ncnn-vulkan.real"
arguments=" $* "

if [[ "$arguments" == *"cancel-slow"* ]]; then
  ready_file="${JGV_UI_SMOKE_SLOW_READY:?}"
  release_file="${JGV_UI_SMOKE_SLOW_RELEASE:?}"
  printf 'ready' > "$ready_file"
  trap 'exit 143' TERM INT
  while [[ ! -f "$release_file" ]]; do
    sleep 0.05
  done
fi

if [[ "$arguments" == *"shutdown-stubborn"* ]]; then
  pid_file="${JGV_UI_SMOKE_STUBBORN_PID:?}"
  printf '%d' "$$" > "$pid_file"
  trap '' TERM INT
  exec /bin/sleep 60
fi

exec "$real_tool" "$@"
