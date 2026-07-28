#!/bin/bash
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
project_dir="$(cd "$script_dir/.." && pwd)"
model_root="${1:-${HOME}/Library/Application Support/JiGuang Vision Mac/models/vosr-coreml}"
test_dir="$(mktemp -d /tmp/jgv-generative-regression.XXXXXX)"
started_at="$(date +%s)"

cleanup() {
  if [[ "${JGV_KEEP_TEST_ARTIFACTS:-0}" == "1" ]]; then
    echo "生成式测试产物保留在：$test_dir"
  elif [[ "$test_dir" == /tmp/jgv-generative-regression.* && -d "$test_dir" ]]; then
    rm -rf -- "$test_dir"
  fi
}
trap cleanup EXIT

fail() {
  echo "生成式回归失败：$1" >&2
  exit 1
}

[[ -d "$model_root" ]] || fail "找不到模型目录：$model_root"
cd "$project_dir"
swift build --product jgv-cli >/dev/null

ffmpeg -hide_banner -loglevel error -y \
  -f lavfi -i "testsrc2=size=128x128:rate=1" -frames:v 1 "$test_dir/input.png"

if [[ "$model_root" == "${HOME}/Library/Application Support/JiGuang Vision Mac/models/vosr-coreml" ]]; then
  .build/debug/jgv-cli check | tee "$test_dir/check.log"
  .build/debug/jgv-cli image "$test_dir/input.png" \
    --engine generative --seed 42 --color-alignment adaptive --output "$test_dir" \
    | tee "$test_dir/run.log"
else
  JGV_GENERATIVE_MODELS_DIR="$model_root" .build/debug/jgv-cli check | tee "$test_dir/check.log"
  JGV_GENERATIVE_MODELS_DIR="$model_root" .build/debug/jgv-cli image "$test_dir/input.png" \
    --engine generative --seed 42 --color-alignment adaptive --output "$test_dir" \
    | tee "$test_dir/run.log"
fi

output="$test_dir/input-GenAI-4x.png"
[[ -f "$output" ]] || fail "未生成预期 PNG"
[[ "$(find "$test_dir" -maxdepth 1 -type d -name '.jgv-image-*' | wc -l | tr -d ' ')" == "0" ]] || fail "生成式暂存目录没有清理"
[[ "$(stat -f %z "$output")" -gt 10000 ]] || fail "输出文件异常小"
dimensions="$(sips -g pixelWidth -g pixelHeight "$output" | awk '/pixelWidth/ { w=$2 } /pixelHeight/ { h=$2 } END { print w "x" h }')"
[[ "$dimensions" == "512x512" ]] || fail "输出尺寸应为 512x512，实际为 $dimensions"
sips -g format "$output" | rg -q 'png' || fail "输出不是可解码 PNG"
rg -q 'VOSR Core ML（可选）: .+vosr-coreml' "$test_dir/check.log" || fail "工具发现未找到模型包"
rg -q '质量闸门 结构' "$test_dir/run.log" || fail "生成式处理没有执行结构质量闸门"
.build/debug/jgv-cli audit-image "$test_dir/input.png" "$output" \
  --scale 4 --engine generative >/dev/null

elapsed="$(( $(date +%s) - started_at ))"
echo "生成式回归通过：原子提交/暂存清理、原生 Core ML、独立模型发现、固定 4x、PNG 解码、输出体积与生成式结构质量闸门正常（${elapsed}s）"
