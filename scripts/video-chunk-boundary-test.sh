#!/bin/bash
# Extracts real MKV/WebM/MP4/TS fixtures chunk by chunk with the production
# FFmpeg arguments and compares every frame with an uninterrupted decode.
# Needs FFmpeg with libx264, libvpx-vp9, and libopus (Homebrew's build).
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
project_dir="$(cd "$script_dir/.." && pwd)"
test_dir="$(mktemp -d /tmp/jgv-chunk-boundary.XXXXXX)"

fail() {
  echo "分段边界测试失败：$1" >&2
  exit 1
}

cleanup() {
  if [[ "${JGV_KEEP_TEST_ARTIFACTS:-0}" == "1" ]]; then
    echo "测试产物保留在：$test_dir"
  elif [[ "$test_dir" == /tmp/jgv-chunk-boundary.* && -d "$test_dir" ]]; then
    rm -rf -- "$test_dir"
  fi
}
trap cleanup EXIT

command -v ffmpeg >/dev/null 2>&1 || fail "缺少 ffmpeg"
command -v ffprobe >/dev/null 2>&1 || fail "缺少 ffprobe"

selftest="${JGV_SELFTEST:-}"
if [[ -z "$selftest" ]]; then
  (cd "$project_dir" && swift build --product jgv-selftest >/dev/null)
  selftest="$(cd "$project_dir" && swift build --show-bin-path)/jgv-selftest"
fi
[[ -x "$selftest" ]] || fail "找不到 jgv-selftest：$selftest"

# Audio primed before the first video frame moves the container start below
# zero (AAC in Matroska: -21 ms, Opus in WebM: -7 ms), which input -ss uses.
make_fixture() {
  local output="$1" rate="$2" frames="$3"
  shift 3
  ffmpeg -hide_banner -loglevel error -y \
    -f lavfi -i "testsrc2=size=96x64:rate=$rate" \
    -f lavfi -i "sine=frequency=440:sample_rate=48000" \
    -frames:v "$frames" "$@" -shortest "$output"
}

reference_hashes() {
  local input="$1" directory="$2"
  mkdir -p "$directory"
  # Without -copyts a container start below zero shifts frames off the
  # image2 timestamp grid and FFmpeg reports harmless duplicate DTS errors.
  ffmpeg -hide_banner -loglevel error -y -copyts -i "$input" -map 0:v:0 -fps_mode passthrough \
    -compression_level 1 "$directory/%08d.png"
  (cd "$directory" && md5 -r -- *.png)
}

checked=0
check_fixture() {
  local input="$1" name
  shift
  name="$(basename "$input")"
  local reference
  reference="$(reference_hashes "$input" "$test_dir/reference")"
  local source_frames
  source_frames="$(wc -l <<<"$reference" | tr -d ' ')"
  for frames_per_chunk in "$@"; do
    local work="$test_dir/run"
    rm -rf -- "$work"
    local summary
    summary="$("$selftest" --video-chunk-fixture "$input" "$frames_per_chunk" "$work")" \
      || fail "$name 每段 $frames_per_chunk 帧提取失败"
    local extracted
    extracted="$(cd "$work/frames" && md5 -r -- *.png)"
    [[ "$extracted" == "$reference" ]] \
      || fail "$name 每段 $frames_per_chunk 帧与连续解码不一致（源 $source_frames 帧）：$summary"
    echo "通过：$name · 源 $source_frames 帧 · $summary"
    checked=$((checked + 1))
  done
  rm -rf -- "$test_dir/reference"
}

cd "$test_dir"
# The reported reproduction: 90 frames at 30 fps in chunks of 8 gave 94.
ffmpeg -hide_banner -loglevel error -y -f lavfi -i "testsrc2=size=96x64:rate=30" \
  -frames:v 90 -c:v libx264 -pix_fmt yuv420p silent-30.mkv
check_fixture silent-30.mkv 8 13 89

for rate in 24000/1001 30000/1001 30; do
  tag="${rate//\//_}"
  make_fixture "mkv-$tag.mkv" "$rate" 600 -map 0:v -map 1:a -c:v libx264 -pix_fmt yuv420p -c:a aac
  make_fixture "webm-$tag.webm" "$rate" 600 -map 0:v -map 1:a \
    -c:v libvpx-vp9 -deadline realtime -cpu-used 8 -b:v 200k -pix_fmt yuv420p -c:a libopus
  make_fixture "mp4-$tag.mp4" "$rate" 600 -map 0:v -map 1:a -c:v libx264 -pix_fmt yuv420p -c:a aac
  for container in mkv webm mp4; do
    check_fixture "$container-$tag.$container" 8 137 599 600
  done
done

# MPEG-TS seeks land on arbitrary packets; the pre-roll reaches a keyframe
# when GOPs are shorter than it, and longer GOPs must fail rather than skip.
make_fixture ts-gop15.ts 30000/1001 300 -map 0:v -map 1:a -c:v libx264 -g 15 -pix_fmt yuv420p -c:a aac
check_fixture ts-gop15.ts 8 37
make_fixture ts-gop250.ts 30000/1001 300 -map 0:v -map 1:a -c:v libx264 -g 250 -pix_fmt yuv420p -c:a aac
if long_gop_output="$("$selftest" --video-chunk-fixture ts-gop250.ts 37 "$test_dir/long-gop" 2>&1)"; then
  fail "长 GOP 的 TS 应明确失败，实际提取成功：$long_gop_output"
fi
grep -q '画面提取帧数不一致' <<<"$long_gop_output" || fail "长 GOP 的 TS 未报告帧数不一致：$long_gop_output"
echo "通过：ts-gop250.ts · 无法按帧定位时明确失败"

echo "分段边界测试通过：$checked 组按帧比对"
