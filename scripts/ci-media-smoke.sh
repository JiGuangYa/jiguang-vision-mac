#!/bin/bash
set -euo pipefail

export JGV_ISOLATED_TOOL_DISCOVERY=1
unset JGV_GENERATIVE_MODELS_DIR

script_dir="$(cd "$(dirname "$0")" && pwd)"
project_dir="$(cd "$script_dir/.." && pwd)"
app_path="${1:-$project_dir/dist/JiGuang Vision.app}"
resources="$app_path/Contents/Resources"
test_dir="$(mktemp -d /tmp/jgv-ci-media.XXXXXX)"
cli="$test_dir/jgv-cli"

fail() {
  echo "CI 媒体冒烟失败：$1" >&2
  exit 1
}

cleanup() {
  if [[ "${JGV_KEEP_TEST_ARTIFACTS:-0}" == "1" ]]; then
    echo "媒体冒烟产物保留在：$test_dir"
  elif [[ "$test_dir" == /tmp/jgv-ci-media.* && -d "$test_dir" ]]; then
    rm -rf -- "$test_dir"
  fi
}
trap cleanup EXIT

[[ "$(uname -s)" == "Darwin" ]] || fail "只能在 macOS 上运行"
[[ -x "$resources/jgv-cli" ]] || fail "应用包缺少 jgv-cli：$resources/jgv-cli"
[[ -x "$resources/tools/ffmpeg" ]] || fail "应用包缺少 FFmpeg"
[[ -x "$resources/tools/ffprobe" ]] || fail "应用包缺少 FFprobe"
install -m 755 "$resources/jgv-cli" "$cli"

fixture_resources="$test_dir/resources"
mkdir -p "$fixture_resources/tools" \
  "$fixture_resources/models/realesrgan" \
  "$fixture_resources/models/rife-v4.6" \
  "$test_dir/output"
for model_file in realesrgan-x4plus.bin realesrgan-x4plus.param \
  realesrgan-x2plus.bin realesrgan-x2plus.param \
  realesr-general-wdn-x4v3.bin realesr-general-wdn-x4v3.param; do
  : > "$fixture_resources/models/realesrgan/$model_file"
done
for model_file in flownet.bin flownet.param; do
  : > "$fixture_resources/models/rife-v4.6/$model_file"
done
ln -s "$(cd "$(dirname "$resources/tools/ffmpeg")" && pwd)/ffmpeg" "$fixture_resources/tools/ffmpeg"
ln -s "$(cd "$(dirname "$resources/tools/ffprobe")" && pwd)/ffprobe" "$fixture_resources/tools/ffprobe"

cat > "$fixture_resources/tools/realesrgan-ncnn-vulkan" <<'REAL'
#!/bin/bash
set -euo pipefail
input=""
output=""
scale="4"
verbose=0
while [[ "$#" -gt 0 ]]; do
  case "$1" in
    -i) input="$2"; shift 2 ;;
    -o) output="$2"; shift 2 ;;
    -s) scale="$2"; shift 2 ;;
    -v) verbose=1; shift ;;
    *) shift ;;
  esac
done
[[ -n "$input" && -n "$output" ]]
ffmpeg="$(cd "$(dirname "$0")" && pwd)/ffmpeg"
echo 'CI_REAL_FIXTURE deterministic backend' >&2
# Mirror upstream stderr: one percentage per tile, restarting for every image
# and never reaching 100%, then one save line per image when -v is given.
render() {
  echo '0.00%' >&2
  echo '50.00%' >&2
  "$ffmpeg" -hide_banner -loglevel error -y -i "$1" \
    -vf "scale=iw*${scale}:ih*${scale}:flags=lanczos" -frames:v 1 "$2"
  if [[ "$verbose" == "1" ]]; then
    echo "$1 -> $2 done" >&2
  fi
}
if [[ -d "$input" ]]; then
  mkdir -p "$output"
  for source in "$input"/*; do
    [[ -f "$source" ]] || continue
    render "$source" "$output/$(basename "${source%.*}").png"
  done
else
  mkdir -p "$(dirname "$output")"
  render "$input" "$output"
fi
REAL
chmod +x "$fixture_resources/tools/realesrgan-ncnn-vulkan"

cat > "$fixture_resources/tools/rife-ncnn-vulkan" <<'RIFE'
#!/bin/bash
set -euo pipefail
input=""
output=""
count=""
verbose=0
while [[ "$#" -gt 0 ]]; do
  case "$1" in
    -i) input="$2"; shift 2 ;;
    -o) output="$2"; shift 2 ;;
    -n) count="$2"; shift 2 ;;
    -v) verbose=1; shift ;;
    *) shift ;;
  esac
done
[[ -d "$input" && -n "$output" && "$count" =~ ^[1-9][0-9]*$ ]]
sources=("$input"/*.png)
[[ -f "${sources[0]}" ]]
mkdir -p "$output"
source_count="${#sources[@]}"
# Upstream numbers outputs from 00000001.png; the chunk boundary trimming
# and scene-cut replacement address frames by that numbering. Like the
# real binary, -v adds one "<frame0> <frame1> <t> -> <output> done" line
# per generated frame on stderr; it never prints percentages.
for ((index=0; index<count; index++)); do
  source_index=$((index * source_count / count))
  printf -v output_name '%08d.png' "$((index + 1))"
  cp "${sources[$source_index]}" "$output/$output_name"
  if [[ "$verbose" == "1" ]]; then
    echo "${sources[$source_index]} ${sources[$source_index]} 0.000000 -> $output/$output_name done" >&2
  fi
done
echo 'CI_RIFE_FIXTURE deterministic backend' >&2
RIFE
chmod +x "$fixture_resources/tools/rife-ncnn-vulkan"

ffmpeg="$resources/tools/ffmpeg"
ffprobe="$resources/tools/ffprobe"
"$ffmpeg" -hide_banner -loglevel error -y \
  -f lavfi -i 'testsrc2=size=32x24:rate=1' -frames:v 1 "$test_dir/input.png"

JGV_RESOURCES_DIR="$fixture_resources" "$cli" image "$test_dir/input.png" \
  --scale 2 --model realesrgan-x4plus --output "$test_dir/output" \
  | tee "$test_dir/image.log"
grep -q 'CI_REAL_FIXTURE' "$test_dir/image.log" || fail "图片管线未使用确定性 CI 后端"
grep -q 'AI 图片超分 100.0%' "$test_dir/image.log" || fail "单图保存完成后 AI 进度没有到达 100%"
image_output="$test_dir/output/input-AI-2x.png"
[[ -f "$image_output" ]] || fail "图片处理没有交付输出"
[[ "$("$ffprobe" -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0:s=x "$image_output")" == "64x48" ]] \
  || fail "图片输出尺寸不正确"
JGV_RESOURCES_DIR="$fixture_resources" "$cli" audit-image \
  "$test_dir/input.png" "$image_output" --scale 2 --engine faithful >/dev/null

# Fidelity post-processing must also work through the real staging/commit path.
JGV_RESOURCES_DIR="$fixture_resources" "$cli" image "$test_dir/input.png" \
  --scale 2 --ai-strength 0.25 --protect-text --output "$test_dir/output" > "$test_dir/fidelity.log"
rg -q '保真融合完成' "$test_dir/fidelity.log" || fail "保真融合没有执行"
[[ -f "$test_dir/output/input-Natural-2x.png" ]] || fail "保真输出未安全提交"
JGV_RESOURCES_DIR="$fixture_resources" "$cli" image "$test_dir/input.png" \
  --scale 2 --ai-strength 0 --output "$test_dir/output" > "$test_dir/interpolation.log"
if rg -q 'CI_REAL_FIXTURE' "$test_dir/interpolation.log"; then fail "0% AI 不应执行模型推理"; fi
[[ -f "$test_dir/output/input-Natural-2x-2.png" ]] || fail "0% 插值输出未安全编号"
cp "$test_dir/input.png" "$test_dir/input-neighbor.png"
JGV_RESOURCES_DIR="$fixture_resources" "$cli" batch-image "$test_dir/input.png" "$test_dir/input-neighbor.png" -- \
  --scale 2 --ai-strength 0.25 --protect-text --output "$test_dir/fidelity-batch" > "$test_dir/fidelity-batch.log"
[[ -f "$test_dir/fidelity-batch/input-Natural-2x.png" && -f "$test_dir/fidelity-batch/input-neighbor-Natural-2x.png" ]] \
  || fail "批量保真融合未提交全部素材"
# One directory run over two images with two tiles each: tile percentages
# refine the frame in flight, and only save lines advance the frame count.
batch_frame_progress="$(grep -o '[0-9.]*% · 已处理 [0-9]*/2 帧' "$test_dir/fidelity-batch.log" | tr '\n' '|')"
[[ "$batch_frame_progress" == "0.0% · 已处理 0/2 帧|25.0% · 已处理 0/2 帧|50.0% · 已处理 1/2 帧|75.0% · 已处理 1/2 帧|100.0% · 已处理 2/2 帧|" ]] \
  || fail "批量 AI 进度没有按保存完成行逐帧计数：$batch_frame_progress"
if grep -q ' done$' "$test_dir/fidelity-batch.log"; then fail "Real-ESRGAN 保存完成行不应写入处理日志"; fi
if JGV_RESOURCES_DIR="$fixture_resources" "$cli" image "$test_dir/input.png" --ai-strength nan > /dev/null 2>&1; then
  fail "未拒绝 NaN AI 强度"
fi
if JGV_RESOURCES_DIR="$fixture_resources" "$cli" interpolate "$test_dir/input.png" --ai-strength 1 > /dev/null 2>&1; then
  fail "视频不应接受照片融合选项"
fi

"$ffmpeg" -hide_banner -loglevel error -y \
  -f lavfi -i 'testsrc2=size=64x48:rate=4:duration=2' \
  -f lavfi -i 'sine=frequency=440:duration=2' \
  -map 0:v:0 -map 1:a:0 -c:v libx264 -pix_fmt yuv420p -c:a aac \
  "$test_dir/input.mp4"
JGV_RESOURCES_DIR="$fixture_resources" "$cli" interpolate "$test_dir/input.mp4" \
  --fps-factor 2 --codec h264 --video-quality compact --output "$test_dir/output" \
  | tee "$test_dir/video.log"
grep -q 'CI_RIFE_FIXTURE' "$test_dir/video.log" || fail "视频管线未使用确定性 CI 后端"
video_output="$test_dir/output/input-RIFE-2xFPS.mp4"
[[ -f "$video_output" ]] || fail "视频补帧没有交付输出"
[[ "$("$ffprobe" -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0:s=x "$video_output")" == "64x48" ]] \
  || fail "视频输出尺寸不正确"
[[ "$("$ffprobe" -v error -select_streams v:0 -show_entries stream=r_frame_rate -of default=nw=1:nk=1 "$video_output")" == "8/1" ]] \
  || fail "视频输出帧率不正确"
[[ "$("$ffprobe" -v error -select_streams a -show_entries stream=index -of csv=p=0 "$video_output" | wc -l | tr -d ' ')" == "1" ]] \
  || fail "视频输出没有保留音轨"
JGV_RESOURCES_DIR="$fixture_resources" "$cli" audit-video \
  "$test_dir/input.mp4" "$video_output" --scale 1 --expected-fps 8 --expected-frames 16 >/dev/null

# A 2x upscale with a model that always infers at 4x is resized by the
# encoder; no separate pass writes another set of PNG frames.
JGV_RESOURCES_DIR="$fixture_resources" "$cli" video-upscale "$test_dir/input.mp4" \
  --scale 2 --model realesrgan-x4plus --codec h264 --video-quality compact --output "$test_dir/upscaled" \
  > "$test_dir/video-upscale.log" || fail "2x 视频超分失败"
upscaled_output="$test_dir/upscaled/input-AI-2x.mp4"
[[ -f "$upscaled_output" ]] || fail "2x 视频超分没有交付输出"
[[ "$("$ffprobe" -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0:s=x "$upscaled_output")" == "128x96" ]] \
  || fail "2x 视频超分输出尺寸不正确"
if grep -q '生成目标倍率' "$test_dir/video-upscale.log"; then fail "2x 视频超分不应再单独写一套缩放帧"; fi
JGV_RESOURCES_DIR="$fixture_resources" "$cli" audit-video \
  "$test_dir/input.mp4" "$upscaled_output" --scale 2 --expected-fps 4 --expected-frames 8 >/dev/null

# FFmpeg reads `%` in frame-sequence paths as a pattern; the staging folders
# live inside the output directory, so its name must be escaped.
percent_output="$test_dir/50%off"
JGV_RESOURCES_DIR="$fixture_resources" "$cli" interpolate "$test_dir/input.mp4" \
  --fps-factor 2 --codec h264 --video-quality compact --output "$percent_output" \
  > "$test_dir/percent-output.log" || fail "输出目录含 % 时视频补帧失败"
[[ -f "$percent_output/input-RIFE-2xFPS.mp4" ]] || fail "输出目录含 % 时没有交付视频"

# At 1080p a 1 GB chunk budget holds 74 source frames, so 300 frames run as
# 5 chunks: a first chunk, interior chunks bounded on both sides, and a final
# chunk. Audio primed before the first video frame moves the container start
# below zero (AAC in Matroska: -21 ms, Opus in WebM: -7 ms). With these chunk
# sizes the former -ss/-t extraction dropped 4 frames of the 29.97 FPS MKV and
# duplicated 1 frame of the 30 FPS WebM (30 FPS MKV and 23.976 FPS WebM
# happen to come out exact), so every source frame must become exactly two.
multi_chunk_source_frames=300
check_multi_chunk_video() {
  local name="$1" rate="$2" expected_fps="$3"
  shift 3
  local input="$test_dir/$name"
  local stem="${name%.*}"
  "$ffmpeg" -hide_banner -loglevel error -y \
    -f lavfi -i "testsrc2=size=1920x1080:rate=$rate" \
    -f lavfi -i 'sine=frequency=440:sample_rate=48000' \
    -frames:v "$multi_chunk_source_frames" "$@" -shortest "$input"
  [[ "$("$ffprobe" -v error -count_frames -select_streams v:0 -show_entries stream=nb_read_frames -of csv=p=0 "$input")" \
    == "$multi_chunk_source_frames" ]] || fail "$name 夹具帧数不正确"
  JGV_RESOURCES_DIR="$fixture_resources" "$cli" interpolate "$input" \
    --fps-factor 2 --codec h264 --video-quality compact --chunk-gb 1 --output "$test_dir/multi-chunk" \
    > "$test_dir/$stem.log" || fail "$name 多分段补帧失败"
  local chunk_count
  chunk_count="$(grep -o '[0-9]* 个分段' "$test_dir/$stem.log" | head -n 1 | grep -o '^[0-9]*' || true)"
  [[ "$chunk_count" =~ ^[0-9]+$ && "$chunk_count" -ge 3 ]] || fail "$name 应拆成至少 3 个分段，实际为：${chunk_count:-未知}"
  local output="$test_dir/multi-chunk/$stem-RIFE-2xFPS.mp4"
  [[ -f "$output" ]] || fail "$name 多分段补帧没有交付输出"
  local output_frames
  output_frames="$("$ffprobe" -v error -count_frames -select_streams v:0 -show_entries stream=nb_read_frames -of csv=p=0 "$output")"
  [[ "$output_frames" == "$((multi_chunk_source_frames * 2))" ]] \
    || fail "$name 分 $chunk_count 段补帧后应为 $((multi_chunk_source_frames * 2)) 帧，实际为 $output_frames 帧"
  [[ "$("$ffprobe" -v error -select_streams a -show_entries stream=index -of csv=p=0 "$output" | wc -l | tr -d ' ')" == "1" ]] \
    || fail "$name 多分段输出没有保留音轨"
  JGV_RESOURCES_DIR="$fixture_resources" "$cli" audit-video "$input" "$output" \
    --scale 1 --expected-fps "$expected_fps" --expected-frames "$((multi_chunk_source_frames * 2))" >/dev/null \
    || fail "$name 多分段输出未通过视频审计"
  rm -f -- "$input" "$output"
  echo "多分段补帧通过：$name · $chunk_count 段 · $multi_chunk_source_frames → $output_frames 帧"
}
check_multi_chunk_video multi-chunk-29.97fps.mkv 30000/1001 59.94006 \
  -c:v libx264 -preset veryfast -pix_fmt yuv420p -c:a aac
check_multi_chunk_video multi-chunk-30fps.webm 30 60 \
  -c:v libvpx-vp9 -deadline realtime -cpu-used 8 -row-mt 1 -pix_fmt yuv420p -c:a libopus

# A low-frame-rate CFR source must remain valid, while duplicate presentation
# timestamps must be rejected even when stream-level rates both claim 30 FPS.
"$ffmpeg" -hide_banner -loglevel error -y \
  -f lavfi -i 'color=s=64x64:r=1:d=20' -c:v ffv1 \
  "$test_dir/cfr-1fps.mkv"
JGV_RESOURCES_DIR="$fixture_resources" "$cli" probe "$test_dir/cfr-1fps.mkv" \
  | grep -q '1.000000 fps' || fail "合法 1 FPS CFR 视频被错误拒绝"

"$ffmpeg" -hide_banner -loglevel error -y \
  -f lavfi -i 'testsrc2=size=64x48:rate=30:duration=4' \
  -vf 'setpts=floor(N/2)*2/(30*TB)' -fps_mode passthrough -c:v ffv1 \
  "$test_dir/duplicate-pts.mkv"
set +e
JGV_RESOURCES_DIR="$fixture_resources" "$cli" probe "$test_dir/duplicate-pts.mkv" \
  >"$test_dir/duplicate-pts.stdout.log" 2>"$test_dir/duplicate-pts.stderr.log"
duplicate_pts_status=$?
set -e
[[ "$duplicate_pts_status" -ne 0 ]] || fail "重复 PTS 的 VFR 视频被静默接受"
grep -Eiq '可变帧率|VFR|恒定帧率|CFR' \
  "$test_dir/duplicate-pts.stdout.log" "$test_dir/duplicate-pts.stderr.log" \
  || fail "重复 PTS 的拒绝信息不明确"

echo "CI 媒体冒烟通过：真实 FFmpeg 解码/编码、图片/RIFE 管线、尺寸/帧率/音轨/质量闸门、多分段补帧逐帧计数，以及低帧率 CFR 与重复 PTS VFR 边界均已执行"
echo "说明：推理后端由确定性夹具替代；真实 GPU 推理由 hardware-media-regression 门禁负责。"
