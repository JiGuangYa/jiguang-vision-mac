#!/bin/bash
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
project_dir="$(cd "$script_dir/.." && pwd)"
profile="${1:-quick}"
app_path="${2:-$project_dir/dist/JiGuang Vision.app}"
report_dir="${3:-$project_dir/dist/stress-report-$profile}"

fail() {
  echo "系统压力验证失败：$1" >&2
  exit 1
}

[[ "$profile" == "quick" || "$profile" == "soak" ]] \
  || fail "profile 必须是 quick 或 soak"
[[ "$(uname -s)" == "Darwin" ]] || fail "只能在 macOS 上运行"

resources="$app_path/Contents/Resources"
cli="$resources/jgv-cli"
ffmpeg="$resources/tools/ffmpeg"
ffprobe="$resources/tools/ffprobe"
for required in "$cli" "$ffmpeg" "$ffprobe" "$resources/tools/realesrgan-ncnn-vulkan"; do
  [[ -x "$required" ]] || fail "缺少打包组件：$required"
done

case "$report_dir" in
  "$project_dir/dist/"*) ;;
  *) fail "报告目录必须位于项目 dist 目录内" ;;
esac

work_dir="$(mktemp -d /tmp/jgv-system-stress.XXXXXX)"
cleanup() {
  if [[ "${JGV_KEEP_STRESS_WORK:-0}" == "1" ]]; then
    echo "压力测试工作目录保留在：$work_dir"
  elif [[ "$work_dir" == /tmp/jgv-system-stress.* && -d "$work_dir" ]]; then
    rm -rf -- "$work_dir"
  fi
}
trap cleanup EXIT

mkdir -p "$work_dir/input/photos" "$work_dir/output" "$report_dir"
summary="$report_dir/summary.txt"
: > "$summary"

record_environment() {
  {
    echo "profile=$profile"
    echo "started_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "app_version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app_path/Contents/Info.plist")"
    echo "app_build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app_path/Contents/Info.plist")"
    echo "hardware_model=$(sysctl -n hw.model)"
    echo "memory_bytes=$(sysctl -n hw.memsize)"
    echo "cpu_count=$(sysctl -n hw.ncpu)"
    sw_vers | tr '\n' ' '
    echo
    df -k "$work_dir" | tail -1
    pmset -g therm 2>/dev/null || true
    system_profiler SPDisplaysDataType 2>/dev/null | sed -n '1,80p'
  } >> "$summary"
}

run_measured() {
  local label="$1"
  shift
  /usr/bin/time -l -o "$report_dir/$label.metrics.txt" "$@" \
    > >(tee "$report_dir/$label.stdout.log") \
    2> >(tee "$report_dir/$label.stderr.log" >&2)
}

expect_rejection() {
  local label="$1"
  local pattern="$2"
  shift 2
  if "$@" > "$report_dir/$label.stdout.log" 2> "$report_dir/$label.stderr.log"; then
    fail "$label 输入被静默接受"
  fi
  if ! grep -Eiq "$pattern" "$report_dir/$label.stdout.log" "$report_dir/$label.stderr.log"; then
    fail "$label 拒绝信息不明确"
  fi
}

record_environment
JGV_RESOURCES_DIR="$resources" "$cli" check >> "$summary"

# 真实 4K → 8K 图片推理，覆盖最大常见单图分辨率、GPU、质量闸门和原子提交。
"$ffmpeg" -hide_banner -loglevel error -y \
  -f lavfi -i 'testsrc2=size=3840x2160:rate=1' -frames:v 1 \
  "$work_dir/input/4k.png"
run_measured image-4k-to-8k env JGV_RESOURCES_DIR="$resources" \
  "$cli" image "$work_dir/input/4k.png" --scale 2 \
  --model realesrnet-x4plus --output "$work_dir/output"
image_output="$work_dir/output/4k-AI-2x.png"
[[ -f "$image_output" ]] || fail "4K 图片没有生成输出"
[[ "$("$ffprobe" -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0:s=x "$image_output")" == "7680x4320" ]] \
  || fail "4K 图片输出不是 8K"

# 用真实后端运行批量路径。soak 默认 1000 张；可用环境变量显式加大。
if [[ "$profile" == "soak" ]]; then
  photo_count="${JGV_SOAK_PHOTO_COUNT:-1000}"
  video_duration="${JGV_SOAK_VIDEO_SECONDS:-3600}"
else
  photo_count="${JGV_QUICK_PHOTO_COUNT:-8}"
  video_duration="${JGV_QUICK_VIDEO_SECONDS:-2}"
fi
[[ "$photo_count" =~ ^[1-9][0-9]*$ ]] || fail "照片数量无效：$photo_count"
[[ "$video_duration" =~ ^[1-9][0-9]*$ ]] || fail "视频秒数无效：$video_duration"

"$ffmpeg" -hide_banner -loglevel error -y \
  -f lavfi -i 'testsrc2=size=128x96:rate=1' -frames:v 1 \
  "$work_dir/input/photos/photo-0000.png"
for ((index=1; index<photo_count; index++)); do
  printf -v name 'photo-%04d.png' "$index"
  cp "$work_dir/input/photos/photo-0000.png" "$work_dir/input/photos/$name"
done
photo_inputs=("$work_dir/input/photos"/*.png)
run_measured photo-batch env JGV_RESOURCES_DIR="$resources" \
  "$cli" batch-image "${photo_inputs[@]}" -- --scale 2 \
  --model realesrnet-x4plus --output "$work_dir/output/photos"
[[ "$(find "$work_dir/output/photos" -type f -name '*-AI-2x.png' | wc -l | tr -d ' ')" == "$photo_count" ]] \
  || fail "批量照片输出数量与输入不一致"

# 1080p → 4K 视频；soak 的默认一小时会真实覆盖分段、磁盘和长时间温控。
"$ffmpeg" -hide_banner -loglevel error -y \
  -f lavfi -i "testsrc2=size=1920x1080:rate=2:duration=$video_duration" \
  -f lavfi -i "sine=frequency=440:duration=$video_duration" \
  -map 0:v:0 -map 1:a:0 -c:v libx264 -pix_fmt yuv420p -c:a aac \
  "$work_dir/input/1080p.mp4"
run_measured video-1080p-to-4k env JGV_RESOURCES_DIR="$resources" \
  "$cli" video-upscale "$work_dir/input/1080p.mp4" --scale 2 \
  --model realesr-animevideov3 --codec h264 --video-quality compact \
  --output "$work_dir/output"
video_output="$work_dir/output/1080p-AI-2x.mp4"
[[ -f "$video_output" ]] || fail "1080p 视频没有生成输出"
[[ "$("$ffprobe" -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0:s=x "$video_output")" == "3840x2160" ]] \
  || fail "视频输出不是 4K"

# HDR、10-bit 与可变帧率素材自动转换为 8-bit SDR/CFR，并说明做了什么转换；
# 选择“停止处理”的 HDR 必须在创建输出前明确拒绝，字幕则应被保留。
expect_conversion() {
  local name="$1" note="$2" input="$3" expected="$4" stem output_file
  stem="$(basename "${input%.*}")"
  output_file="$work_dir/output/$stem-AI-2x.mp4"
  env JGV_RESOURCES_DIR="$resources" "$cli" video-upscale "$input" --scale 2 \
    --model realesr-animevideov3 --output "$work_dir/output" > "$work_dir/$name.log" 2>&1 \
    || fail "$name 转换处理失败：$(tail -n 3 "$work_dir/$name.log")"
  grep -q "$note" "$work_dir/$name.log" || fail "$name 没有说明转换内容"
  local actual
  actual="$("$ffprobe" -v error -count_packets -select_streams v:0 \
    -show_entries stream=width,height,pix_fmt,color_transfer,r_frame_rate,nb_read_packets -of csv=p=0 "$output_file")"
  [[ "$actual" == "$expected" ]] || fail "$name 输出不符：$actual，应为 $expected"
  echo "转换通过：$name · $actual"
}
"$ffmpeg" -hide_banner -loglevel error -y \
  -f lavfi -i 'testsrc2=size=320x180:rate=2:duration=1' \
  -vf format=yuv420p10le,setparams=color_primaries=bt2020:color_trc=smpte2084:colorspace=bt2020nc \
  -c:v libx265 -pix_fmt yuv420p10le \
  "$work_dir/input/hdr-10bit.mp4"
expect_rejection hdr-stop 'HDR' \
  env JGV_RESOURCES_DIR="$resources" "$cli" video-upscale \
  "$work_dir/input/hdr-10bit.mp4" --scale 2 --hdr stop --output "$work_dir/output"
expect_conversion hdr-10bit 'HDR（PQ）→ SDR' "$work_dir/input/hdr-10bit.mp4" '640,360,yuv420p,bt709,2/1,2'

cat > "$work_dir/input/subtitles.srt" <<'SRT'
1
00:00:00,000 --> 00:00:00,900
JiGuang subtitle validation
SRT
"$ffmpeg" -hide_banner -loglevel error -y \
  -f lavfi -i 'testsrc2=size=320x180:rate=2:duration=1' \
  -f srt -i "$work_dir/input/subtitles.srt" \
  -map 0:v:0 -map 1:0 -c:v libx264 -pix_fmt yuv420p -c:s mov_text \
  "$work_dir/input/subtitled.mp4"
env JGV_RESOURCES_DIR="$resources" "$cli" video-upscale \
  "$work_dir/input/subtitled.mp4" --scale 2 --output "$work_dir/output" > "$work_dir/subtitles.log" 2>&1 \
  || fail "字幕保留处理失败：$(tail -n 3 "$work_dir/subtitles.log")"
subtitle_output="$work_dir/output/subtitled-AI-2x.mp4"
subtitle_count="$("$ffprobe" -v error -select_streams s -show_entries stream=index -of csv=p=0 "$subtitle_output" | wc -l | tr -d ' ')"
[[ "$subtitle_count" == "1" ]] || fail "字幕未保留：实际轨道数 $subtitle_count"
echo "字幕保留通过：轨道数=$subtitle_count"

"$ffmpeg" -hide_banner -loglevel error -y \
  -f lavfi -i 'testsrc2=size=320x180:rate=30:duration=2' \
  -vf "setpts='if(lt(N,30),N/(30*TB),(1+(N-30)/10)/TB)'" \
  -fps_mode vfr -c:v libx264 -pix_fmt yuv420p \
  "$work_dir/input/variable-frame-rate.mp4"
# MP4 容器把 3.9 秒的最后一帧标为隐藏，可见画面止于 3.8 秒：30 fps 网格上是第 0–114 帧。
expect_conversion vfr '可变帧率 → 30 fps' "$work_dir/input/variable-frame-rate.mp4" '640,360,yuv420p,bt709,30/1,115'

{
  echo "completed_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "photo_count=$photo_count"
  echo "video_duration_seconds=$video_duration"
  echo "image_output=7680x4320"
  echo "video_output=3840x2160"
  df -k "$work_dir" | tail -1
  pmset -g therm 2>/dev/null || true
} >> "$summary"

echo "系统压力验证通过：真实 4K→8K 图片、$photo_count 张批量图片、${video_duration}s 1080p→4K 视频，HDR/10-bit/VFR 自动转换，HDR 停止与字幕保留"
echo "报告：$report_dir"
