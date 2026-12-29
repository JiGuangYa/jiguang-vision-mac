#!/bin/bash
set -euo pipefail

wrapper_dir="$(cd "$(dirname "$0")" && pwd)"
real_tool="$wrapper_dir/realesrgan-ncnn-vulkan.real"
arguments=" $* "
owner_pid="$PPID"

wait_for_smoke_gate() {
  (( SECONDS < 180 )) || exit 124
  kill -0 "$owner_pid" 2>/dev/null || exit 143
  sleep 0.05
}

if [[ -n "${JGV_UI_SMOKE_NCNN_LOG:-}" ]]; then
  [[ "${JGV_DISABLE_COREML_UPSCALE:-}" == "1" ]] || {
    printf 'unexpected\n' >> "$JGV_UI_SMOKE_NCNN_LOG"
    exit 1
  }
  printf 'ncnn\n' >> "$JGV_UI_SMOKE_NCNN_LOG"
fi

if [[ -n "${JGV_UI_SMOKE_PREVIEW_DIRECTORY:-}" ]]; then
  for argument in "$@"; do
    if [[ "$argument" =~ ^(.*/jgv-(engine-)?preview-[^/]+)(/|$) ]]; then
      printf '%s' "${BASH_REMATCH[1]}" > "$JGV_UI_SMOKE_PREVIEW_DIRECTORY"
      break
    fi
  done
fi

if [[ -n "${JGV_UI_SMOKE_PREVIEW_RELEASE:-}" && ( "$arguments" == *"/jgv-preview-"* || "$arguments" == *"/jgv-engine-preview-"* ) ]]; then
  printf 'ready' > "${JGV_UI_SMOKE_PREVIEW_READY:?}"
  trap 'exit 143' TERM INT
  while [[ ! -f "$JGV_UI_SMOKE_PREVIEW_RELEASE" ]]; do
    wait_for_smoke_gate
  done
fi

if [[ -n "${JGV_UI_SMOKE_PREVIEW_STUBBORN_PID:-}" && "$arguments" == *"/jgv-preview-"* ]]; then
  printf '%d' "$$" > "$JGV_UI_SMOKE_PREVIEW_STUBBORN_PID"
  trap '' TERM INT
  exec /bin/sleep 60
fi

if [[ -n "${JGV_UI_SMOKE_PREVIEW_STUBBORN_PID:-}" && "$arguments" == *"/jgv-engine-preview-"* ]]; then
  printf '%d' "$$" > "$JGV_UI_SMOKE_PREVIEW_STUBBORN_PID"
  trap '' TERM INT
  exec /bin/sleep 60
fi

if [[ "$arguments" == *"cancel-slow"* ]]; then
  ready_file="${JGV_UI_SMOKE_SLOW_READY:?}"
  release_file="${JGV_UI_SMOKE_SLOW_RELEASE:?}"
  printf 'ready' > "$ready_file"
  trap 'exit 143' TERM INT
  while [[ ! -f "$release_file" ]]; do
    wait_for_smoke_gate
  done
fi

if [[ "$arguments" == *"shutdown-stubborn"* ]]; then
  pid_file="${JGV_UI_SMOKE_STUBBORN_PID:?}"
  printf '%d' "$$" > "$pid_file"
  trap '' TERM INT
  exec -a "jgv-stubborn-${JGV_UI_SMOKE_TOKEN:?}" /bin/sleep 60
fi

if [[ -n "${JGV_UI_SMOKE_COMPLETION_GATE:-}" && -f "$JGV_UI_SMOKE_COMPLETION_GATE" ]]; then
  printf 'ready' > "${JGV_UI_SMOKE_COMPLETION_GATE}.ready"
  trap 'exit 143' TERM INT
  while [[ -f "$JGV_UI_SMOKE_COMPLETION_GATE" ]]; do
    wait_for_smoke_gate
  done
fi

exec "$real_tool" "$@"
