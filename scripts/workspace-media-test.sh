#!/bin/bash
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
project_dir="$(cd "$script_dir/.." && pwd)"
test_root="$(mktemp -d /tmp/jgv-workspace-media.XXXXXX)"
trap 'rm -rf "$test_root"' EXIT

# Real ImageIO/AVFoundation decoding, independent of UI automation permissions.
command -v ffmpeg >/dev/null 2>&1 || { echo "素材预览回归需要 FFmpeg 生成视频夹具" >&2; exit 1; }
xcrun swiftc -swift-version 5 -strict-concurrency=complete -warnings-as-errors -parse-as-library \
  "$project_dir/Sources/JiGuangVisionCore/CameraRAW.swift" \
  "$project_dir/Sources/JiGuangVisionCore/CameraRAWDNG.swift" \
  "$project_dir/Sources/JiGuangVisionMac/WorkspaceMediaLoader.swift" \
  "$script_dir/workspace-media-tests.swift" -o "$test_root/workspace-media-tests"
TMPDIR="$test_root" "$test_root/workspace-media-tests"
