#!/bin/bash
set -euo pipefail

# Count actual inspector invocations, without inspecting or changing responses.
if [[ -n "${JGV_UI_SMOKE_PROBE_LOG:-}" && " $* " == *" -show_streams "* && " $* " == *"/cache-probe.mp4 "* ]]; then
  printf 'probe\n' >> "$JGV_UI_SMOKE_PROBE_LOG"
fi
exec "$(dirname "$0")/ffprobe.real" "$@"
