#!/bin/bash
set -euo pipefail

export JGV_ISOLATED_TOOL_DISCOVERY=1
unset JGV_GENERATIVE_MODELS_DIR

script_dir="$(cd "$(dirname "$0")" && pwd)"
project_dir="$(cd "$script_dir/.." && pwd)"
test_dir="$(mktemp -d /tmp/jgv-regression.XXXXXX)"
started_at="$(date +%s)"
build_scratch_owned=0
if [[ -n "${JGV_SWIFT_SCRATCH_PATH:-}" ]]; then
  build_scratch="$JGV_SWIFT_SCRATCH_PATH"
  mkdir -p "$build_scratch"
else
  build_scratch="$(mktemp -d /tmp/jgv-regression-build.XXXXXX)"
  build_scratch_owned=1
fi
cli="$build_scratch/debug/jgv-cli"
selftest="$build_scratch/debug/jgv-selftest"

cleanup() {
  if [[ "${JGV_KEEP_TEST_ARTIFACTS:-0}" == "1" ]]; then
    echo "测试产物保留在：$test_dir"
  else
    rm -rf "$test_dir"
  fi
  if [[ "$build_scratch_owned" == "1" ]]; then
    rm -rf "$build_scratch"
  fi
}
trap cleanup EXIT

fail() {
  echo "回归测试失败：$1" >&2
  exit 1
}

assert_equal() {
  local actual="$1"
  local expected="$2"
  local label="$3"
  [[ "$actual" == "$expected" ]] || fail "${label}（预期 ${expected}，实际 ${actual}）"
}

build_product() {
  local product="$1"
  if swift build --scratch-path "$build_scratch" --product "$product" >/dev/null; then
    return 0
  fi
  echo "首次构建受文件提供器影响，重试 ${product}…" >&2
  swift build --scratch-path "$build_scratch" --product "$product" >/dev/null
}

cd "$project_dir"
build_product jgv-cli
build_product jgv-selftest
"$selftest" >/dev/null
packaged_app="$project_dir/dist/JiGuang Vision.app"
# Isolated discovery skips dist. Keep the packaged tools ahead of vendor for non-fixture runs.
packaged_resources="$packaged_app/Contents/Resources"
export JGV_RESOURCES_DIR="${JGV_RESOURCES_DIR:-$packaged_resources}"
packaged_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$packaged_app/Contents/Info.plist")"
assert_equal "$("$packaged_app/Contents/Resources/jgv-cli" version)" "JiGuang Vision $packaged_version" "包内 CLI 版本与应用一致"
assert_equal "$("$cli" version)" "JiGuang Vision 开发版" "裸 CLI 使用开发版标识"

ffmpeg -hide_banner -loglevel error -y \
  -f lavfi -i "testsrc2=size=24x20:rate=1" -frames:v 1 "$test_dir/input.png"
"$cli" image "$test_dir/input.png" \
  --scale 2 --model realesrgan-x4plus --tta --output "$test_dir" >/dev/null

image_size="$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0:s=x "$test_dir/input-AI-2x.png")"
assert_equal "$image_size" "48x40" "图片 2x 尺寸"
"$cli" image "$test_dir/input.png" \
  --scale 2 --model realesrgan-x4plus --tta --output "$test_dir" >/dev/null
[[ -f "$test_dir/input-AI-2x-2.png" ]] || fail "同名输出没有安全编号"
assert_equal "$(find "$test_dir" -maxdepth 1 -type d -name '.jgv-image-*' | wc -l | tr -d ' ')" "0" "成功后清理图片暂存目录"

ffmpeg -hide_banner -loglevel error -y \
  -f lavfi -i "testsrc2=size=24x20:rate=1" -frames:v 1 "$test_dir/fidelity-input.png"
"$cli" image "$test_dir/fidelity-input.png" \
  --scale 2 --model realesrnet-x4plus --output "$test_dir" >/dev/null
fidelity_size="$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0:s=x "$test_dir/fidelity-input-AI-2x.png")"
assert_equal "$fidelity_size" "48x40" "照片保真模型 2x 尺寸"
"$cli" audit-image "$test_dir/fidelity-input.png" "$test_dir/fidelity-input-AI-2x.png" \
  --scale 2 --engine faithful >/dev/null

# 照片快速的原生 2×、轻量 4×，以及 x2plus 奇数分块的 alpha。
for scale in 2 4; do
  fast_output="$test_dir/fast-photo-$scale"
  "$cli" image "$test_dir/input.png" --scale "$scale" --model photo-fast --output "$fast_output" >/dev/null
  assert_equal "$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0:s=x "$fast_output/input-AI-${scale}x.png")" \
    "$((24 * scale))x$((20 * scale))" "照片快速 ${scale}x 尺寸"
done
ffmpeg -hide_banner -loglevel error -y \
  -f lavfi -i "testsrc=size=65x63:rate=1,format=rgba,colorchannelmixer=aa=0.5" \
  -frames:v 1 "$test_dir/fast-odd.png"
for variant in plain tta; do
  tta_args=()
  [[ "$variant" != tta ]] || tta_args=(--tta)
  "$cli" image "$test_dir/fast-odd.png" --tile 64 --scale 2 --model photo-fast \
    ${tta_args[@]+"${tta_args[@]}"} --output "$test_dir/fast-odd-$variant" >/dev/null
  odd_output="$test_dir/fast-odd-$variant/fast-odd-AI-2x.png"
  assert_equal "$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0:s=x "$odd_output")" \
    "130x126" "照片快速奇数透明图片 $variant 尺寸"
  # Ignore the existing two-pixel engine border artifact; interior alpha must
  # preserve the fixture's 128 within ±8 in both plain and TTA runs.
  alpha_range="$(ffmpeg -hide_banner -loglevel error -i "$odd_output" \
    -vf 'alphaextract,crop=iw-4:ih-4:2:2' -f rawvideo -pix_fmt gray - \
    | od -An -tu1 -v | awk 'BEGIN { min=255; max=0 } { for (i=1; i<=NF; i++) { if ($i<min) min=$i; if ($i>max) max=$i } } END { print min, max }')"
  read -r alpha_min alpha_max <<< "$alpha_range"
  [[ "$alpha_min" -ge 120 && "$alpha_min" -le 136 && "$alpha_max" -ge 120 && "$alpha_max" -le 136 ]] \
    || fail "照片快速奇数图片 $variant 内部 alpha 超出 128±8（最小 ${alpha_min}，最大 ${alpha_max}）"
done

# 适配显示器：先裁切、按图选择倍率、精确缩放与透明度。
ffmpeg -hide_banner -loglevel error -y -f lavfi -i "testsrc2=size=960x600:rate=1" \
  -frames:v 1 "$test_dir/display-small.png"
for fit in fill fit; do
  "$cli" image "$test_dir/display-small.png" --fit-display 1920x1080 --display-fit "$fit" \
    --model photo-fast --output "$test_dir/display-$fit" >"$test_dir/display-$fit.log" 2>&1
  suffix="1920x1080"
  expected="1920x1080"
  if [[ "$fit" == fit ]]; then suffix="fit1920x1080"; expected="1728x1080"; fi
  assert_equal "$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0:s=x \
    "$test_dir/display-$fit/display-small-AI-$suffix.png")" "$expected" "显示器 $fit 输出尺寸"
  rg -q '推理倍率 2x' "$test_dir/display-$fit.log" || fail "显示器 $fit 没有选择 2 倍推理"
done
ffmpeg -hide_banner -loglevel error -y -f lavfi -i "testsrc2=size=4000x3000:rate=1" \
  -frames:v 1 "$test_dir/display-large.png"
"$cli" image "$test_dir/display-large.png" --fit-display 1920x1080 \
  --output "$test_dir/display-skip" >"$test_dir/display-skip.log" 2>&1
rg -q '未使用 AI 放大' "$test_dir/display-skip.log" || fail "大图没有跳过 AI"
if rg -q 'queueC=|推理倍率|AI 图片超分' "$test_dir/display-skip.log"; then fail "大图仍调用了引擎"; fi
assert_equal "$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0:s=x \
  "$test_dir/display-skip/display-large-AI-1920x1080.png")" "1920x1080" "跳过 AI 的精确尺寸"
ffmpeg -hide_banner -loglevel error -y -f lavfi \
  -i "testsrc=size=960x600:rate=1,format=rgba,colorchannelmixer=aa=0.5" -frames:v 1 "$test_dir/display-alpha.png"
"$cli" image "$test_dir/display-alpha.png" --fit-display 1920x1080 --display-fit fit --format png \
  --model photo-fast --output "$test_dir/display-alpha" >"$test_dir/display-alpha.log" 2>&1
alpha_output="$test_dir/display-alpha/display-alpha-AI-fit1920x1080.png"
assert_equal "$(ffprobe -v error -select_streams v:0 -show_entries stream=pix_fmt -of csv=p=0 "$alpha_output")" \
  "rgba" "显示器缩放 PNG 像素格式保留 rgba"
alpha_range="$(ffmpeg -hide_banner -loglevel error -i "$alpha_output" \
  -vf 'alphaextract,crop=iw-8:ih-8:4:4' -f rawvideo -pix_fmt gray - \
  | od -An -tu1 -v | awk 'BEGIN { min=255; max=0 } { for (i=1; i<=NF; i++) { if ($i<min) min=$i; if ($i>max) max=$i } } END { print min, max }')"
read -r alpha_min alpha_max <<< "$alpha_range"
[[ "$alpha_min" -ge 120 && "$alpha_max" -le 136 ]] || fail "显示器输出未保持半透明 alpha"
ffmpeg -hide_banner -loglevel error -y -f lavfi -i "testsrc2=size=1920x1200:rate=1" \
  -frames:v 1 "$test_dir/display-medium.png"
"$cli" batch-image "$test_dir/display-small.png" "$test_dir/display-medium.png" "$test_dir/display-large.png" -- \
  --fit-display 4k --model photo-fast --output "$test_dir/display-batch" >"$test_dir/display-batch.log" 2>&1
rg -q '批量汇总：尝试 3，成功 3，失败 0' "$test_dir/display-batch.log" || fail "显示器批量未全部成功"
expected_order="$(printf '输出：%s/display-batch/display-%s-AI-3840x2160.png\n' "$test_dir" small "$test_dir" medium "$test_dir" large)"
assert_equal "$(rg '^输出：' "$test_dir/display-batch.log")" "$expected_order" "不同尺寸的显示器批处理保持输入顺序"
for name in small medium large; do
  assert_equal "$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0:s=x \
    "$test_dir/display-batch/display-$name-AI-3840x2160.png")" "3840x2160" "显示器批量 $name 尺寸"
done

# 批量中间项损坏时必须继续完成后续文件，并用退出码 2 表示“部分成功”。
ffmpeg -hide_banner -loglevel error -y \
  -f lavfi -i "testsrc2=size=28x20:rate=1" -frames:v 1 "$test_dir/batch-a.png"
printf 'not a png' > "$test_dir/batch-broken.png"
ffmpeg -hide_banner -loglevel error -y \
  -f lavfi -i "smptebars=size=28x20:rate=1" -frames:v 1 "$test_dir/batch-c.png"
mkdir -p "$test_dir/batch-output"
set +e
"$cli" batch-image \
  "$test_dir/batch-a.png" "$test_dir/batch-broken.png" "$test_dir/batch-c.png" -- \
  --scale 2 --model realesrgan-x4plus --output "$test_dir/batch-output" \
  >"$test_dir/batch-partial.log" 2>&1
batch_partial_status=$?
set -e
assert_equal "$batch_partial_status" "2" "批量部分成功退出码"
assert_equal "$(find "$test_dir/batch-output" -type f -name '*-AI-2x.png' | wc -l | tr -d ' ')" "2" "批量失败隔离后的成功输出数"
[[ -f "$test_dir/batch-output/batch-a-AI-2x.png" ]] || fail "批量首项没有完成"
[[ -f "$test_dir/batch-output/batch-c-AI-2x.png" ]] || fail "批量中间失败后未继续末项"
[[ ! -e "$test_dir/batch-output/batch-broken-AI-2x.png" ]] || fail "批量失败项留下了无效输出"
rg -q "批量汇总：尝试 3，成功 2，失败 1" "$test_dir/batch-partial.log" || fail "批量部分成功汇总不正确"
rg -q "batch-broken.png" "$test_dir/batch-partial.log" || fail "批量失败明细缺少文件名"
batch_engine_initializations="$(rg -c '\[[0-9]+ .+\].*queueC=|Core ML · (realesr|span-)' "$test_dir/batch-partial.log" || true)"
assert_equal "$batch_engine_initializations" "1" "批量图片共用一次目录推理"
rg -q "批量生成目标倍率.*合并处理 2 张" "$test_dir/batch-partial.log" || fail "批量图片没有合并目标倍率缩放"
rg -q "批量解码验收.*逐文件检查 2 张" "$test_dir/batch-partial.log" || fail "批量图片没有逐文件检查完整性"
assert_equal "$(find "$test_dir/batch-output" -maxdepth 1 -type d -name '.jgv-image-batch-*' | wc -l | tr -d ' ')" "0" "批量部分成功后清理暂存目录"

# 未指定统一输出目录时，相邻同源目录图片仍应按目录复用模型；
# 目录之间和目录内的失败都不能打乱输入顺序或阻断后续组。
mkdir -p "$test_dir/multi-folder-a" "$test_dir/multi-folder-b"
ln "$test_dir/batch-a.png" "$test_dir/multi-folder-a/a-1.png"
ln "$test_dir/batch-broken.png" "$test_dir/multi-folder-a/a-broken.png"
ln "$test_dir/batch-c.png" "$test_dir/multi-folder-a/a-2.png"
ln "$test_dir/batch-a.png" "$test_dir/multi-folder-b/b-1.png"
ln "$test_dir/batch-c.png" "$test_dir/multi-folder-b/b-2.png"
set +e
"$cli" batch-image \
  "$test_dir/multi-folder-a/a-1.png" \
  "$test_dir/multi-folder-a/a-broken.png" \
  "$test_dir/multi-folder-a/a-2.png" \
  "$test_dir/multi-folder-b/b-1.png" \
  "$test_dir/multi-folder-b/b-2.png" -- \
  --scale 3 --model realesrgan-x4plus-anime \
  >"$test_dir/multi-folder.log" 2>&1
multi_folder_status=$?
set -e
assert_equal "$multi_folder_status" "2" "跨文件夹部分成功退出码"
assert_equal \
  "$(find "$test_dir/multi-folder-a/JiGuang Vision Output" "$test_dir/multi-folder-b/JiGuang Vision Output" -type f -name '*-AI-3x.png' | wc -l | tr -d ' ')" \
  "4" \
  "跨文件夹分组失败隔离后的成功输出数"
assert_equal \
  "$(rg -c '\[[0-9]+ .+\].*queueC=|Core ML · (realesr|span-)' "$test_dir/multi-folder.log" || true)" \
  "2" \
  "跨文件夹图片每个相邻目录组只启动一次推理"
rg -q '批量图片分组 1/2.*3 张' "$test_dir/multi-folder.log" \
  || fail "跨文件夹首组没有保持三个输入"
rg -q '批量图片分组 2/2.*2 张' "$test_dir/multi-folder.log" \
  || fail "跨文件夹第二组没有保持两个输入"
rg -o '^\[[0-9]+%' "$test_dir/multi-folder.log" | tr -d '[%' \
  | awk 'NR > 1 && $1 < previous { exit 1 } { previous = $1 }' \
  || fail "跨文件夹批量进度发生倒退"
assert_equal \
  "$(find "$test_dir/multi-folder-a/JiGuang Vision Output" "$test_dir/multi-folder-b/JiGuang Vision Output" -maxdepth 1 -type d -name '.jgv-image-batch-*' | wc -l | tr -d ' ')" \
  "0" \
  "跨文件夹批量完成后清理全部暂存目录"

# 合并缩放失败时逐文件重试，普通 PNG 解码验收无需再次启动 FFmpeg。
tool_check="$($cli check)"
actual_ffmpeg="$(awk -F ': ' '$1 == "FFmpeg" { print $2 }' <<<"$tool_check")"
actual_realesrgan="$(awk -F ': ' '$1 == "Real-ESRGAN" { print $2 }' <<<"$tool_check")"
actual_realesrgan_models="$(awk -F ': ' '$1 == "Real-ESRGAN 模型" { print $2 }' <<<"$tool_check")"
actual_coreml_models="$(awk -F ': ' '$1 == "Core ML 超分" { print $2 }' <<<"$tool_check")"
[[ -x "$actual_ffmpeg" && -x "$actual_realesrgan" ]] || fail "无法建立批量子进程回退夹具"
link_upscale_models() {
  if [[ -d "$actual_coreml_models" ]]; then
    ln -s "$actual_coreml_models" "$1/models/coreml"
  else
    [[ -d "$actual_realesrgan_models" ]] || fail "缺少超分模型"
    ln -s "$actual_realesrgan_models" "$1/models/realesrgan"
  fi
}
# Fake engines below only check the paths. No bundled ncnn weights are needed.
make_fake_model() {
  mkdir -p "$1/models/realesrgan"
  touch "$1/models/realesrgan/realesrgan-x4plus".{param,bin}
}
fallback_resources="$test_dir/fallback-resources"
mkdir -p "$fallback_resources/tools" "$fallback_resources/models" "$test_dir/batch-fallback-output"
ln -s "$actual_realesrgan" "$fallback_resources/tools/realesrgan-ncnn-vulkan"
link_upscale_models "$fallback_resources"
printf '%s\n' \
  '#!/bin/bash' \
  'input_count=0' \
  'for argument in "$@"; do' \
  '  if [[ "$argument" == "-i" ]]; then input_count=$((input_count + 1)); fi' \
  'done' \
  'if [[ "$*" == *"-f null"* ]]; then touch "$(dirname "$0")/external-decode"; exit 70; fi' \
  'if [[ "$input_count" -gt 1 ]]; then' \
  '  echo "forced multi-input failure" >&2' \
  '  exit 69' \
  'fi' \
  "exec '$actual_ffmpeg' \"\$@\"" \
  > "$fallback_resources/tools/ffmpeg"
chmod +x "$fallback_resources/tools/ffmpeg"
JGV_RESOURCES_DIR="$fallback_resources" "$cli" batch-image \
  "$test_dir/batch-a.png" "$test_dir/batch-c.png" -- \
  --scale 2 --model realesrgan-x4plus --output "$test_dir/batch-fallback-output" \
  >"$test_dir/batch-fallback.log" 2>&1
assert_equal "$(find "$test_dir/batch-fallback-output" -type f -name '*-AI-2x.png' | wc -l | tr -d ' ')" "2" "合并子进程失败后逐文件回退输出数"
rg -q "合并处理失败，正在逐文件定位并隔离问题" "$test_dir/batch-fallback.log" || fail "批量缩放失败没有回退逐文件处理"
[[ ! -e "$fallback_resources/tools/external-decode" ]] || fail "普通 PNG 额外调用了 FFmpeg 完整解码"

# 批量缩放成功但其中一个暂存输出损坏时，逐文件验收只淘汰坏文件。
decode_resources="$test_dir/decode-fallback-resources"
mkdir -p "$decode_resources/tools" "$decode_resources/models" "$test_dir/batch-decode-fallback-output"
ln -s "$actual_realesrgan" "$decode_resources/tools/realesrgan-ncnn-vulkan"
link_upscale_models "$decode_resources"
printf '%s\n' \
  '#!/bin/bash' \
  'input_count=0' \
  'has_scale=0' \
  'for argument in "$@"; do' \
  '  if [[ "$argument" == "-i" ]]; then input_count=$((input_count + 1)); fi' \
  '  if [[ "$argument" == scale=* ]]; then has_scale=1; fi' \
  'done' \
  "'$actual_ffmpeg' \"\$@\" || exit \$?" \
  'if [[ "$input_count" -gt 1 && "$has_scale" == "1" ]]; then' \
  '  previous=""' \
  '  for argument in "$@"; do' \
  '    if [[ "$argument" == *.png && "$previous" != "-i" ]]; then' \
  '      output="$argument"' \
  '      size=$(/usr/bin/stat -f %z "$output")' \
  '      /bin/dd if="$output" of="$output.truncated" bs=1 count=$((size / 2)) status=none' \
  '      /bin/mv "$output.truncated" "$output"' \
  '      break' \
  '    fi' \
  '    previous="$argument"' \
  '  done' \
  'fi' \
  > "$decode_resources/tools/ffmpeg"
chmod +x "$decode_resources/tools/ffmpeg"
set +e
JGV_RESOURCES_DIR="$decode_resources" "$cli" batch-image \
  "$test_dir/batch-a.png" "$test_dir/batch-c.png" -- \
  --scale 2 --model realesrgan-x4plus --output "$test_dir/batch-decode-fallback-output" \
  >"$test_dir/batch-decode-fallback.log" 2>&1
batch_decode_fallback_status=$?
set -e
assert_equal "$batch_decode_fallback_status" "2" "损坏暂存输出的部分成功退出码"
assert_equal "$(find "$test_dir/batch-decode-fallback-output" -type f -name '*-AI-2x.png' | wc -l | tr -d ' ')" "1" "损坏暂存输出只淘汰对应文件"
[[ ! -e "$test_dir/batch-decode-fallback-output/batch-a-AI-2x.png" ]] || fail "损坏暂存输出被错误交付"
[[ -f "$test_dir/batch-decode-fallback-output/batch-c-AI-2x.png" ]] || fail "正常暂存输出没有通过独立验收"
rg -q "PNG 数据不完整或已损坏" "$test_dir/batch-decode-fallback.log" || fail "损坏的暂存 PNG 没有被完整性检查拦截"

# 超过单组上限时必须稳定分组，进度不能因进入下一组而倒退。推理本身按
# “最多 32 张且不超过 96 MP”分组（32 + 1），因此组内缩放与解码各只需一批。
mkdir -p "$test_dir/batch-chunk-input" "$test_dir/batch-chunk-output"
for index in $(seq -w 0 32); do
  ln "$test_dir/batch-a.png" "$test_dir/batch-chunk-input/image-$index.png"
done
"$cli" batch-image "$test_dir"/batch-chunk-input/*.png -- \
  --scale 2 --model realesrgan-x4plus --output "$test_dir/batch-chunk-output" \
  >"$test_dir/batch-chunk.log" 2>&1
assert_equal "$(find "$test_dir/batch-chunk-output" -type f -name '*-AI-2x.png' | wc -l | tr -d ' ')" "33" "批量图片跨组输出数"
assert_equal "$(rg -c '批量图片分组 [12]/2 同一输出目录复用一次模型' "$test_dir/batch-chunk.log")" "2" "同一输出目录按 32 张上限分为两个推理组"
rg -q '批量图片分组 1/2 同一输出目录复用一次模型 · 32 张' "$test_dir/batch-chunk.log" \
  || fail "第一个推理组应包含 32 张"
assert_equal "$(rg -c '批量生成目标倍率 第 .*合并处理' "$test_dir/batch-chunk.log")" "1" "32 张推理组内目标倍率缩放一批完成"
assert_equal "$(rg -c '批量解码验收 逐文件检查' "$test_dir/batch-chunk.log")" "1" "32 张推理组内完整解码一批完成"
rg -o '^\[[0-9]+%' "$test_dir/batch-chunk.log" | tr -d '[%' \
  | awk 'NR > 1 && $1 < previous { exit 1 } { previous = $1 }' \
  || fail "批量图片跨组进度发生倒退"

# 小于 32 张的大图也必须按 96 MP 推理像素预算拆组（每张 16 MP：6 + 1），
# 避免一次推理并暂存全部输出。剩下的单张走单图路径，假引擎因此也要支持单文件模式。
pixel_resources="$test_dir/pixel-budget-resources"
mkdir -p "$pixel_resources/tools" "$pixel_resources/models" \
  "$test_dir/pixel-budget-input" "$test_dir/pixel-budget-output"
ln -s "$actual_ffmpeg" "$pixel_resources/tools/ffmpeg"
make_fake_model "$pixel_resources"
ffmpeg -hide_banner -loglevel error -y \
  -f lavfi -i "testsrc2=size=1000x1000:rate=1" -frames:v 1 "$test_dir/pixel-budget-source.png"
ffmpeg -hide_banner -loglevel error -y \
  -i "$test_dir/pixel-budget-source.png" -vf "scale=iw*4:ih*4:flags=lanczos" \
  -frames:v 1 "$test_dir/pixel-budget-template.png"
for index in 0 1 2 3 4 5 6; do
  ln "$test_dir/pixel-budget-source.png" "$test_dir/pixel-budget-input/image-$index.png"
done
printf '%s\n' \
  '#!/bin/bash' \
  'set -euo pipefail' \
  'input_dir=""' \
  'output_dir=""' \
  'while [[ $# -gt 0 ]]; do' \
  '  case "$1" in' \
  '    -i) input_dir="$2"; shift 2 ;;' \
  '    -o) output_dir="$2"; shift 2 ;;' \
  '    *) shift ;;' \
  '  esac' \
  'done' \
  'if [[ ! -d "$input_dir" ]]; then' \
  "  ln '$test_dir/pixel-budget-template.png' \"\$output_dir\"" \
  '  echo "100.00%"' \
  '  exit 0' \
  'fi' \
  'for input in "$input_dir"/*; do' \
  '  name="$(basename "${input%.*}")"' \
  "  ln '$test_dir/pixel-budget-template.png' \"\$output_dir/\$name.png\"" \
  '  echo "100.00%"' \
  'done' \
  > "$pixel_resources/tools/realesrgan-ncnn-vulkan"
chmod +x "$pixel_resources/tools/realesrgan-ncnn-vulkan"
JGV_RESOURCES_DIR="$pixel_resources" "$cli" batch-image \
  "$test_dir"/pixel-budget-input/*.png -- \
  --scale 4 --model realesrgan-x4plus --output "$test_dir/pixel-budget-output" \
  >"$test_dir/pixel-budget.log" 2>&1
assert_equal "$(find "$test_dir/pixel-budget-output" -type f -name '*-AI-4x.png' | wc -l | tr -d ' ')" "7" "像素预算批量输出数"
rg -q '批量图片分组 1/2 同一输出目录复用一次模型 · 6 张' "$test_dir/pixel-budget.log" \
  && rg -q '批量图片分组 2/2 同一输出目录复用一次模型 · 1 张' "$test_dir/pixel-budget.log" \
  || fail "96 MP 推理预算没有把 7 张 16 MP 图片拆为 6 + 1"
assert_equal "$(rg -c '批量解码验收 逐文件检查' "$test_dir/pixel-budget.log")" "1" "96 MP 推理组内完整解码一批完成"
rg -q "并行结构质量闸门.*最多 4 路 / 96 MP · 2 波 · 共 6 张 · 保持原顺序提交" "$test_dir/pixel-budget.log" \
  || fail "批量图片没有启用有界并行结构审计"

# 并行审计中的质量失败必须只淘汰对应文件，并按原输入顺序提交正常项。
quality_resources="$test_dir/parallel-quality-resources"
mkdir -p "$quality_resources/tools" "$quality_resources/models" "$test_dir/parallel-quality-output"
ln -s "$actual_ffmpeg" "$quality_resources/tools/ffmpeg"
make_fake_model "$quality_resources"
ffmpeg -hide_banner -loglevel error -y \
  -f lavfi -i "color=c=black:size=112x80" -frames:v 1 "$test_dir/parallel-quality-blank.png"
ffmpeg -hide_banner -loglevel error -y \
  -i "$test_dir/batch-c.png" -vf "scale=iw*4:ih*4:flags=lanczos" \
  -frames:v 1 "$test_dir/parallel-quality-valid.png"
printf '%s\n' \
  '#!/bin/bash' \
  'set -euo pipefail' \
  'input_dir=""' \
  'output_dir=""' \
  'while [[ $# -gt 0 ]]; do' \
  '  case "$1" in' \
  '    -i) input_dir="$2"; shift 2 ;;' \
  '    -o) output_dir="$2"; shift 2 ;;' \
  '    *) shift ;;' \
  '  esac' \
  'done' \
  'for input in "$input_dir"/*; do' \
  '  name="$(basename "${input%.*}")"' \
  '  if [[ "$name" == "00000000" ]]; then' \
  "    template='$test_dir/parallel-quality-blank.png'" \
  '  else' \
  "    template='$test_dir/parallel-quality-valid.png'" \
  '  fi' \
  '  ln "$template" "$output_dir/$name.png"' \
  '  echo "100.00%"' \
  'done' \
  > "$quality_resources/tools/realesrgan-ncnn-vulkan"
chmod +x "$quality_resources/tools/realesrgan-ncnn-vulkan"
set +e
JGV_RESOURCES_DIR="$quality_resources" "$cli" batch-image \
  "$test_dir/batch-a.png" "$test_dir/batch-c.png" -- \
  --scale 4 --model realesrgan-x4plus --output "$test_dir/parallel-quality-output" \
  >"$test_dir/parallel-quality.log" 2>&1
parallel_quality_status=$?
set -e
assert_equal "$parallel_quality_status" "2" "并行质量闸门部分成功退出码"
assert_equal "$(find "$test_dir/parallel-quality-output" -type f -name '*-AI-4x.png' | wc -l | tr -d ' ')" "1" "并行质量闸门坏图隔离输出数"
[[ ! -e "$test_dir/parallel-quality-output/batch-a-AI-4x.png" ]] || fail "并行审计错误交付了空白输出"
[[ -f "$test_dir/parallel-quality-output/batch-c-AI-4x.png" ]] || fail "并行审计没有交付正常输出"
rg -q "并行结构质量闸门.*最多 2 路" "$test_dir/parallel-quality.log" || fail "双图质量审计没有并行执行"
rg -q "纯色或空白" "$test_dir/parallel-quality.log" || fail "并行质量失败缺少明确原因"

# 全部输入都损坏时必须返回普通失败码 1，且不能生成伪成功文件。
printf 'broken one' > "$test_dir/batch-broken-1.png"
printf 'broken two' > "$test_dir/batch-broken-2.png"
mkdir -p "$test_dir/batch-all-failed-output"
set +e
"$cli" batch-image \
  "$test_dir/batch-broken-1.png" "$test_dir/batch-broken-2.png" -- \
  --scale 2 --model realesrgan-x4plus --output "$test_dir/batch-all-failed-output" \
  >"$test_dir/batch-all-failed.log" 2>&1
batch_all_failed_status=$?
set -e
assert_equal "$batch_all_failed_status" "1" "批量全部失败退出码"
assert_equal "$(find "$test_dir/batch-all-failed-output" -type f | wc -l | tr -d ' ')" "0" "批量全部失败不产生输出"
rg -q "批量汇总：尝试 2，成功 0，失败 2" "$test_dir/batch-all-failed.log" || fail "批量全部失败汇总不正确"
if rg -q '\[[0-9]+ .+\].*queueC=|Core ML · (realesr|span-)' "$test_dir/batch-all-failed.log"; then
  fail "批量全部失败时不应启动 AI 推理引擎"
fi
assert_equal "$(find "$test_dir/batch-all-failed-output" -maxdepth 1 -type d -name '.jgv-image-batch-*' | wc -l | tr -d ' ')" "0" "批量全部失败后清理暂存目录"

ffmpeg -hide_banner -loglevel error -y \
  -f lavfi -i "color=c=black:size=48x40" -frames:v 1 "$test_dir/qa-blank.png"
ffmpeg -hide_banner -loglevel error -y \
  -f lavfi -i "color=c=black@0.0:size=48x40,format=rgba" -frames:v 1 "$test_dir/qa-transparent.png"
ffmpeg -hide_banner -loglevel error -y \
  -loop 1 -i "$test_dir/fidelity-input.png" -vf "tile=2x2" -frames:v 1 "$test_dir/qa-grid.png"
ffmpeg -hide_banner -loglevel error -y \
  -i "$test_dir/fidelity-input-AI-2x.png" -vf "hflip,vflip" -frames:v 1 "$test_dir/qa-rotated.png"
for fixture in blank transparent grid rotated; do
  if "$cli" audit-image \
    "$test_dir/fidelity-input.png" "$test_dir/qa-$fixture.png" \
    --scale 2 --engine faithful >"$test_dir/qa-$fixture.log" 2>&1; then
    fail "图片质量闸门没有拒绝 $fixture 坏图"
  fi
done
rg -q "纯色或空白" "$test_dir/qa-blank.log" || fail "空白图片审计没有返回明确原因"
rg -q "完全透明" "$test_dir/qa-transparent.log" || fail "透明图片审计没有返回明确原因"
rg -q "重复网格" "$test_dir/qa-grid.log" || fail "网格图片审计没有返回明确原因"
rg -q "结构不一致" "$test_dir/qa-rotated.log" || fail "错位图片审计没有返回明确原因"

"$cli" compare "$test_dir/input.png" --output "$test_dir/preview" >/dev/null
preview_source="$(find "$test_dir/preview" -type f -name 'preview-source.png' -print -quit)"
preview_count="$(find "$test_dir/preview" -type f -name 'preview-*.png' ! -name 'preview-source.png' | wc -l | tr -d ' ')"
assert_equal "$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0:s=x "$preview_source")" "320x320" "智能预览裁切尺寸"
assert_equal "$preview_count" "2" "智能预览双模型输出数量"
while IFS= read -r preview_output; do
  assert_equal "$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0:s=x "$preview_output")" "1280x1280" "智能预览 4x 尺寸"
done < <(find "$test_dir/preview" -type f -name 'preview-*.png' ! -name 'preview-source.png')

ffmpeg -hide_banner -loglevel error -y \
  -f lavfi -i "testsrc2=size=64x48:rate=4:duration=1" \
  -f lavfi -i "sine=frequency=440:duration=1" \
  -f lavfi -i "sine=frequency=880:duration=1" \
  -map 0:v:0 -map 1:a:0 -map 2:a:0 -shortest \
  -metadata title="JGV Regression Source" \
  -metadata:s:a:0 language=eng -metadata:s:a:1 language=zho \
  -c:v libx264 -pix_fmt yuv420p -c:a aac "$test_dir/input.mp4"

"$cli" video-upscale "$test_dir/input.mp4" --scale 2 --model photo-fast \
  --codec h264 --video-quality compact --output "$test_dir/fast-video" >/dev/null
assert_equal "$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0:s=x "$test_dir/fast-video/input-AI-2x.mp4")" \
  "128x96" "照片快速视频 2x 尺寸"
"$cli" audit-video "$test_dir/input.mp4" "$test_dir/fast-video/input-AI-2x.mp4" \
  --scale 2 --expected-fps 4 --expected-frames 4 >/dev/null

"$cli" enhance "$test_dir/input.mp4" \
  --scale 2 --fps-factor 2 --model realesrgan-x4plus \
  --codec hevc --video-quality high --output "$test_dir" >"$test_dir/enhance.log"

cleanup_line="$(rg -n '分段 1/1 临时帧已释放' "$test_dir/enhance.log" | head -1 | cut -d: -f1)"
reuse_line="$(rg -n '准备视频成品 单分段直接复用，跳过无损合并' "$test_dir/enhance.log" | head -1 | cut -d: -f1)"
[[ -n "$cleanup_line" && -n "$reuse_line" && "$cleanup_line" -lt "$reuse_line" ]] \
  || fail "单分段视频没有在释放临时帧后直接复用编码段"
rg -q '提取画面 · 分段 1/1 已处理 .* · 100%' "$test_dir/enhance.log" \
  || fail "FFmpeg 提取阶段没有报告结构化时长进度"
rg -q '编码视频 · 分段 1/1 已处理 [0-9]+/[0-9]+ 帧 · 100%' "$test_dir/enhance.log" \
  || fail "FFmpeg 编码阶段没有报告结构化帧进度"
if rg -q '合并视频分段' "$test_dir/enhance.log"; then
  fail "单分段视频仍启动了冗余合并"
fi
rg -q '合并原始音轨 已处理 .* · 100%' "$test_dir/enhance.log" \
  || fail "FFmpeg 音轨合并阶段没有报告结构化时长进度"

video_json="$(ffprobe -v error -show_streams -show_format -of json "$test_dir/input-AI-2x-RIFE-2xFPS.mp4")"
assert_equal "$(jq -r '.streams[] | select(.codec_type == "video") | .codec_name' <<<"$video_json")" "hevc" "HEVC 编码"
assert_equal "$(jq -r '.streams[] | select(.codec_type == "video") | "\(.width)x\(.height)"' <<<"$video_json")" "128x96" "视频 2x 尺寸"
assert_equal "$(jq -r '.streams[] | select(.codec_type == "video") | .avg_frame_rate' <<<"$video_json")" "8/1" "视频 2x 帧率"
assert_equal "$(jq '[.streams[] | select(.codec_type == "audio")] | length' <<<"$video_json")" "2" "全部音轨保留"
assert_equal "$(jq -r '[.streams[] | select(.codec_type == "audio") | .codec_name] | join(",")' <<<"$video_json")" "aac,aac" "兼容 AAC 音轨原样保留"
assert_equal "$(jq -r '[.streams[] | select(.codec_type == "audio") | .tags.language] | join(",")' <<<"$video_json")" "eng,zho" "音轨语言标签保留"
assert_equal "$(jq -r '.format.tags.title' <<<"$video_json")" "JGV Regression Source" "媒体标题保留"

# 正常路径只做目标尺寸硬件预检；若目标失败，才补做 720p 诊断并回退 CPU。
encoder_failure_resources="$test_dir/encoder-failure-resources"
encoder_failure_output="$test_dir/encoder-failure-output"
mkdir -p "$encoder_failure_resources/tools" "$encoder_failure_output"
ln -s "$project_dir/scripts/fixtures/ffmpeg-target-preflight-failure.sh" "$encoder_failure_resources/tools/ffmpeg"
ln -s "$packaged_resources/tools/ffprobe" "$encoder_failure_resources/tools/ffprobe"
ln -s "$packaged_resources/tools/realesrgan-ncnn-vulkan" "$encoder_failure_resources/tools/realesrgan-ncnn-vulkan"
ln -s "$packaged_resources/tools/rife-ncnn-vulkan" "$encoder_failure_resources/tools/rife-ncnn-vulkan"
ln -s "$packaged_resources/models" "$encoder_failure_resources/models"
env \
  JGV_RESOURCES_DIR="$encoder_failure_resources" \
  JGV_REAL_FFMPEG="$packaged_resources/tools/ffmpeg" \
  JGV_FAIL_ENCODER_SIZE="64x48" \
  JGV_FFMPEG_CALL_LOG="$test_dir/encoder-failure-calls.log" \
  "$cli" interpolate "$test_dir/input.mp4" \
    --fps-factor 2 --codec h264 --video-quality compact --output "$encoder_failure_output" \
    >"$test_dir/encoder-failure.log"
# Encoder help probes come first; only the preflight encodes are counted.
assert_equal \
  "$(rg 'color=black' "$test_dir/encoder-failure-calls.log" | sed -n '1p' | rg -o 'size=[0-9]+x[0-9]+|h264_videotoolbox' | paste -s -d ',' -)" \
  "size=64x48,h264_videotoolbox" \
  "硬件编码先检查目标尺寸"
assert_equal \
  "$(rg 'color=black' "$test_dir/encoder-failure-calls.log" | sed -n '2p' | rg -o 'size=[0-9]+x[0-9]+|h264_videotoolbox' | paste -s -d ',' -)" \
  "size=1280x720,h264_videotoolbox" \
  "目标失败后执行 720p 诊断"
assert_equal \
  "$(rg 'color=black' "$test_dir/encoder-failure-calls.log" | sed -n '3p' | rg -o 'size=[0-9]+x[0-9]+|libx264' | paste -s -d ',' -)" \
  "size=64x48,libx264" \
  "诊断后回退 CPU 目标预检"
rg -q '1280×720 诊断通过，仅目标尺寸不可用' "$test_dir/encoder-failure.log" \
  || fail "目标尺寸失败后没有保留 720p 可用诊断"
rg -q '已选择 CPU · H.264' "$test_dir/encoder-failure.log" \
  || fail "目标尺寸硬件失败后没有选择 CPU 编码"
assert_equal \
  "$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name -of default=nw=1:nk=1 "$encoder_failure_output/input-RIFE-2xFPS.mp4")" \
  "h264" \
  "编码回退输出可正常验收"

# FFmpeg 生成的可删除视频中间帧使用快速无损 PNG；最终图片输出不受该策略影响。
png_compression_output="$test_dir/png-compression-output"
mkdir -p "$png_compression_output"
env \
  JGV_DISABLE_COREML_VIDEO_STREAM=1 \
  JGV_RESOURCES_DIR="$encoder_failure_resources" \
  JGV_REAL_FFMPEG="$packaged_resources/tools/ffmpeg" \
  JGV_FAIL_ENCODER_SIZE="1x1" \
  JGV_FFMPEG_CALL_LOG="$test_dir/png-compression-calls.log" \
  "$cli" video-upscale "$test_dir/input.mp4" \
    --scale 2 --model realesrgan-x4plus --codec h264 --video-quality compact \
    --output "$png_compression_output" >/dev/null
rg -q -- '-fps_mode passthrough -compression_level 1 .*source/%08d\.png' \
  "$test_dir/png-compression-calls.log" \
  || fail "视频画面提取没有使用快速无损 PNG"
# 仅超分时由编码器直接缩放到目标倍率并转为 Rec.709，不再写一套缩放中间帧。
if rg -q -- 'resized/%08d\.png' "$test_dir/png-compression-calls.log"; then
  fail "仅超分的视频不应再写目标倍率中间帧"
fi
rg -q -- '-vf scale=iw\*2/4:ih\*2/4:flags=lanczos,format=gbrp,scale=trunc\(iw/2\)\*2:trunc\(ih/2\)\*2:out_color_matrix=bt709:out_range=tv,format=yuv420p,setparams=range=tv:color_primaries=bt709:color_trc=bt709:colorspace=bt709 ' \
  "$test_dir/png-compression-calls.log" \
  || fail "仅超分的视频没有在编码时缩放到目标倍率"
# 补帧前 RIFE 需要目标尺寸的帧，这一缩放仍写快速无损 PNG。
enhance_compression_output="$test_dir/enhance-compression-output"
mkdir -p "$enhance_compression_output"
env \
  JGV_RESOURCES_DIR="$encoder_failure_resources" \
  JGV_REAL_FFMPEG="$packaged_resources/tools/ffmpeg" \
  JGV_FAIL_ENCODER_SIZE="1x1" \
  JGV_FFMPEG_CALL_LOG="$test_dir/enhance-compression-calls.log" \
  "$cli" enhance "$test_dir/input.mp4" \
    --scale 2 --model realesrgan-x4plus --fps-factor 2 --codec h264 --video-quality compact \
    --output "$enhance_compression_output" >/dev/null
rg -q -- '-vf scale=iw\*2/4:ih\*2/4:flags=lanczos -compression_level 1 .*resized/%08d\.png' \
  "$test_dir/enhance-compression-calls.log" \
  || fail "视频目标倍率缩放没有使用快速无损 PNG"
assert_equal \
  "$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0:s=x "$png_compression_output/input-AI-2x.mp4")" \
  "128x96" \
  "快速中间 PNG 后的视频输出尺寸"

# 默认 Core ML 直连仍应在编码时从原生 4x 缩放到 2x，两个进程之间不写图片。
stream_output="$test_dir/video-stream-output"
stream_calls="$test_dir/video-stream-calls.log"
mkdir -p "$stream_output"
env \
  JGV_RESOURCES_DIR="$encoder_failure_resources" \
  JGV_REAL_FFMPEG="$packaged_resources/tools/ffmpeg" \
  JGV_FAIL_ENCODER_SIZE="1x1" \
  JGV_FFMPEG_CALL_LOG="$stream_calls" \
  "$cli" video-upscale "$test_dir/input.mp4" \
    --scale 2 --model realesrgan-x4plus --codec h264 --video-quality compact \
    --output "$stream_output" >"$test_dir/video-stream.log"
rg -q 'Core ML 直连' "$test_dir/video-stream.log" || fail "视频超分没有默认使用 Core ML 直连"
rg -q -- 'format=rgba .* -f rawvideo pipe:1$' "$stream_calls" || fail "没有通过管道提取原始画面"
rg -q -- '-f rawvideo -pixel_format rgb0 -video_size 256x192 .* -i pipe:0 .*scale=iw\*2/4:ih\*2/4:flags=lanczos,format=gbrp,.*out_color_matrix=bt709:out_range=tv' \
  "$stream_calls" || fail "没有直接编码并缩放 Core ML 原生倍率画面"
if rg -q -- '/(source|upscaled|resized)/.*\.png' "$stream_calls"; then fail "视频直连仍在读写图片序列"; fi
assert_equal \
  "$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0:s=x "$stream_output/input-AI-2x.mp4")" \
  "128x96" \
  "Core ML 视频直连编码缩放尺寸"

# 76 秒、8 FPS 会超过 600 帧上限并拆成两个分段；分段和音轨必须一次封装为成品。
ffmpeg -hide_banner -loglevel error -y \
  -f lavfi -i "testsrc2=size=64x48:rate=8:duration=76" \
  -f lavfi -i "sine=frequency=660:duration=76" \
  -f lavfi -i "sine=frequency=880:duration=76" \
  -map 0:v:0 -map 1:a:0 -map 2:a:0 -shortest \
  -metadata title="JGV Multi Segment" \
  -metadata:s:a:0 language=eng -metadata:s:a:1 language=zho \
  -c:v libx264 -pix_fmt yuv420p -c:a:0 aac -c:a:1 pcm_s16le "$test_dir/multi-segment.mkv"
"$cli" interpolate "$test_dir/multi-segment.mkv" \
  --fps-factor 2 --codec h264 --video-quality compact --output "$test_dir" \
  >"$test_dir/multi-segment.log"
rg -q '编码视频 · 分段 2/2' "$test_dir/multi-segment.log" \
  || fail "长视频没有生成第二个编码分段"
assert_equal \
  "$(rg -c 'RIFE 分段连续性 保留相邻帧上下文' "$test_dir/multi-segment.log")" \
  "2" \
  "两个 RIFE 分段都启用边界上下文"
rg -q '合并分段与原始音轨 已处理 .* · 100%' "$test_dir/multi-segment.log" \
  || fail "多分段视频没有一次完成分段与音轨封装"
rg -q '1 条兼容音轨原样保留，1 条转换为 AAC' "$test_dir/multi-segment.log" \
  || fail "多分段视频没有逐条规划混合音轨"
multi_segment_json="$(ffprobe -v error -show_streams -show_format -of json "$test_dir/multi-segment-RIFE-2xFPS.mp4")"
assert_equal \
  "$(jq -r '.streams[] | select(.codec_type == "video") | .nb_frames' <<<"$multi_segment_json")" \
  "1216" \
  "多分段视频合并帧数"
mkdir -p "$test_dir/multi-segment-boundary"
ffmpeg -hide_banner -loglevel error -i "$test_dir/multi-segment-RIFE-2xFPS.mp4" \
  -vf "select='eq(n,1198)+eq(n,1199)'" -fps_mode passthrough \
  "$test_dir/multi-segment-boundary/%02d.png"
boundary_ssim="$(
  ffmpeg -hide_banner \
    -i "$test_dir/multi-segment-boundary/01.png" \
    -i "$test_dir/multi-segment-boundary/02.png" \
    -lavfi ssim -f null - 2>&1 \
    | rg -o 'All:[0-9.]+' | tail -1 | cut -d: -f2
)"
awk -v value="$boundary_ssim" 'BEGIN { exit !(value < 0.995) }' \
  || fail "RIFE 分段切点仍包含末帧填充停顿（SSIM ${boundary_ssim}）"
assert_equal "$(jq -r '[.streams[] | select(.codec_type == "audio")] | length' <<<"$multi_segment_json")" "2" "多分段音轨数量"
assert_equal "$(jq -r '[.streams[] | select(.codec_type == "audio") | .codec_name] | join(",")' <<<"$multi_segment_json")" "aac,aac" "多分段音轨无损复制与按需转码"
assert_equal "$(jq -r '[.streams[] | select(.codec_type == "audio") | .tags.language] | join(",")' <<<"$multi_segment_json")" "eng,zho" "多分段音轨语言保留"
assert_equal "$(jq -r '.format.tags.title' <<<"$multi_segment_json")" "JGV Multi Segment" "多分段媒体标题保留"

"$cli" interpolate "$test_dir/input.mp4" \
  --fps-factor 2 --codec h264 --video-quality compact --strip-metadata --output "$test_dir" >/dev/null
assert_equal "$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name -of default=nw=1:nk=1 "$test_dir/input-RIFE-2xFPS.mp4")" "h264" "H.264 编码"

ffmpeg -hide_banner -loglevel error -y \
  -f lavfi -i "testsrc2=size=64x48:rate=4:duration=2" \
  -itsoffset 0.5 -f lavfi -i "sine=frequency=660:duration=1.5" \
  -map 0:v:0 -map 1:a:0 -c:v libx264 -pix_fmt yuv420p -c:a aac "$test_dir/delayed-audio.mp4"
"$cli" interpolate "$test_dir/delayed-audio.mp4" \
  --fps-factor 2 --codec h264 --output "$test_dir" >/dev/null
input_audio_start="$(ffprobe -v error -select_streams a:0 -show_entries stream=start_time -of default=nw=1:nk=1 "$test_dir/delayed-audio.mp4")"
output_audio_start="$(ffprobe -v error -select_streams a:0 -show_entries stream=start_time -of default=nw=1:nk=1 "$test_dir/delayed-audio-RIFE-2xFPS.mp4")"
awk -v input="$input_audio_start" -v output="$output_audio_start" 'BEGIN { d=input-output; if (d<0) d=-d; exit !(d<=0.25) }' \
  || fail "原片音轨起点偏移没有保留"

ffmpeg -hide_banner -loglevel error -y \
  -f lavfi -i "testsrc2=size=64x48:rate=4:duration=2" \
  -f lavfi -i "sine=frequency=523:duration=1.5" \
  -map 0:v:0 -map 1:a:0 -c:v libx264 -pix_fmt yuv420p -c:a aac "$test_dir/copy-audio.mp4"
"$cli" interpolate "$test_dir/copy-audio.mp4" \
  --fps-factor 2 --codec h264 --output "$test_dir" >/dev/null
copy_input_hash="$(ffmpeg -v error -i "$test_dir/copy-audio.mp4" -map 0:a:0 -c copy -f hash -hash sha256 -)"
copy_output_hash="$(ffmpeg -v error -i "$test_dir/copy-audio-RIFE-2xFPS.mp4" -map 0:a:0 -c copy -f hash -hash sha256 -)"
assert_equal "$copy_output_hash" "$copy_input_hash" "兼容 AAC 音轨比特流无损复制"

ffmpeg -hide_banner -loglevel error -y \
  -f lavfi -i "testsrc2=size=64x48:rate=4:duration=2" \
  -f lavfi -i "sine=frequency=330:duration=1.5" \
  -f lavfi -i "sine=frequency=990:duration=1.25" \
  -map 0:v:0 -map 1:a:0 -map 2:a:0 \
  -c:v libx264 -pix_fmt yuv420p -c:a:0 aac -c:a:1 flac "$test_dir/mixed-audio.mkv"
"$cli" interpolate "$test_dir/mixed-audio.mkv" \
  --fps-factor 2 --codec h264 --video-quality high --output "$test_dir" >/dev/null
mixed_output="$test_dir/mixed-audio-RIFE-2xFPS.mp4"
mixed_codecs="$(ffprobe -v error -select_streams a -show_entries stream=codec_name -of csv=p=0 "$mixed_output" | paste -sd ',' -)"
assert_equal "$mixed_codecs" "aac,aac" "仅将 FLAC 音轨转换为 AAC"
mixed_input_aac_hash="$(ffmpeg -v error -i "$test_dir/mixed-audio.mkv" -map 0:a:0 -c copy -f hash -hash sha256 -)"
mixed_output_aac_hash="$(ffmpeg -v error -i "$mixed_output" -map 0:a:0 -c copy -f hash -hash sha256 -)"
assert_equal "$mixed_output_aac_hash" "$mixed_input_aac_hash" "混合音轨中的 AAC 仍为比特流复制"

ffmpeg -hide_banner -loglevel error -y \
  -f lavfi -i "testsrc2=size=64x48:rate=8:duration=4" \
  -f lavfi -i "sine=frequency=440:duration=4" \
  -map 0:v:0 -map 1:a:0 -c:v libx264 -pix_fmt yuv420p -c:a aac "$test_dir/qa-source.mp4"
ffmpeg -hide_banner -loglevel error -y \
  -f lavfi -i "color=c=blue:size=64x48:rate=8:duration=4" \
  -f lavfi -i "sine=frequency=440:duration=4" \
  -map 0:v:0 -map 1:a:0 -c:v libx264 -pix_fmt yuv420p -c:a aac "$test_dir/qa-frozen.mp4"
ffmpeg -hide_banner -loglevel error -y \
  -f lavfi -i "color=c=black:size=64x48:rate=8:duration=4" \
  -f lavfi -i "sine=frequency=440:duration=4" \
  -map 0:v:0 -map 1:a:0 -vf "drawbox=color=white:t=fill:enable='mod(n,2)'" \
  -c:v libx264 -pix_fmt yuv420p -c:a aac "$test_dir/qa-alternating.mp4"
ffmpeg -hide_banner -loglevel error -y \
  -f lavfi -i "testsrc2=size=64x48:rate=8:duration=4" \
  -f lavfi -i "sine=frequency=440:duration=2" \
  -map 0:v:0 -map 1:a:0 -c:v libx264 -pix_fmt yuv420p -c:a aac "$test_dir/qa-audio-short.mp4"

"$cli" audit-video "$test_dir/qa-source.mp4" "$test_dir/qa-source.mp4" \
  --scale 1 --expected-fps 8 --expected-frames 32 >/dev/null
if "$cli" audit-video "$test_dir/qa-source.mp4" "$test_dir/qa-frozen.mp4" \
  --scale 1 --expected-fps 8 --expected-frames 32 >"$test_dir/freeze-audit.log" 2>&1; then
  fail "新增长冻结没有被拒绝"
fi
rg -q "新增长冻结" "$test_dir/freeze-audit.log" || fail "冻结审计没有返回明确原因"
if "$cli" audit-video "$test_dir/qa-source.mp4" "$test_dir/qa-alternating.mp4" \
  --scale 1 --expected-fps 8 --expected-frames 32 >"$test_dir/alternating-audit.log" 2>&1; then
  fail "交替黑帧没有被拒绝"
fi
rg -q "交替黑帧" "$test_dir/alternating-audit.log" || fail "交替黑帧审计没有返回明确原因"
if "$cli" audit-video "$test_dir/qa-source.mp4" "$test_dir/qa-audio-short.mp4" \
  --scale 1 --expected-fps 8 --expected-frames 32 >"$test_dir/audio-audit.log" 2>&1; then
  fail "音轨时长漂移没有被拒绝"
fi
rg -q "时长漂移" "$test_dir/audio-audit.log" || fail "音轨审计没有返回明确原因"

if "$cli" image "$test_dir/input.png" --scale 5 --output "$test_dir" >/dev/null 2>&1; then
  fail "无效倍率没有被拒绝"
fi

elapsed="$(( $(date +%s) - started_at ))"
echo "回归测试通过：版本查询、恢复启动闸门/基线/增量日志/尾行修复/完整坏行归档/清理失败保全/暂存失败路径/暂时读取失败、原子输出/同名编号/暂存清理、后台文件发现过滤、批量模型单次加载/跨文件夹相邻目录组复用/数量与像素预算分组/合并缩放与解码/逐文件回退隔离/并行质量审计/全部失败、目标优先编码预检/720p 失败诊断/CPU 回退、600 帧空间自适应分段/RIFE 边界连续性/单分段直接复用/多分段合并/临时帧即时释放、FFmpeg 结构化进度、图片空白/透明/网格/结构错位质量闸门、EXIF 方向规则、自动推荐、智能局部对比、冻结/交替黑帧/音画漂移审计、兼容音轨无损复制、混合音轨按需转码、延迟音轨、照片增强/保真、补帧、双音轨、元数据、HEVC/H.264、参数校验（${elapsed}s）"
