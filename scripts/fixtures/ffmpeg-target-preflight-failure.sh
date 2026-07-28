#!/bin/bash
set -euo pipefail

: "${JGV_REAL_FFMPEG:?JGV_REAL_FFMPEG is required}"
: "${JGV_FAIL_ENCODER_SIZE:?JGV_FAIL_ENCODER_SIZE is required}"

if [[ -n "${JGV_FFMPEG_CALL_LOG:-}" ]]; then
  printf '%s\n' "$*" >> "$JGV_FFMPEG_CALL_LOG"
fi

target="color=black:size=${JGV_FAIL_ENCODER_SIZE}:rate=1"
if [[ " $* " == *" $target "* && " $* " == *"_videotoolbox"* ]]; then
  printf '%s\n' "injected target-size VideoToolbox failure" >&2
  exit 93
fi

exec "$JGV_REAL_FFMPEG" "$@"
