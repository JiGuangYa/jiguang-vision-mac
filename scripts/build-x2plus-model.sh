#!/bin/bash

set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
project_root="$(cd "$script_dir/.." && pwd)"
destination="${1:-$project_root/vendor/models/realesrgan}"
expected_weight_hash='49fafd45f8fd7aa8d31ab2a22d14d91b536c34494a5cfe31eb5d89c2fa266abb'
expected_bin_hash='6fb1c4138f2fe971f981cb8e702b2e0a5d446bdf8e32cc09eea15c411f75f6d9'
expected_param_hash='536ebe27c91c4c029711b5d165fd73015c1e7637824676481f5fa3d461e1519e'

for command_name in curl ncnnoptimize perl shasum uv; do
  if ! command -v "$command_name" >/dev/null 2>&1; then
    echo >&2 "缺少模型转换工具：$command_name"
    exit 1
  fi
done

temporary_root="$(mktemp -d "${TMPDIR:-/tmp}/jgv-x2plus.XXXXXX")"
trap 'rm -rf "$temporary_root"' EXIT
weights="$temporary_root/RealESRGAN_x2plus.pth"
torchscript="$temporary_root/realesrgan-x2plus.pt"

downloaded=false
for source_url in \
  'https://github.com/xinntao/Real-ESRGAN/releases/download/v0.2.1/RealESRGAN_x2plus.pth' \
  'https://hf-mirror.com/nateraw/real-esrgan/resolve/main/RealESRGAN_x2plus.pth'; do
  if curl --fail --location --retry 3 --connect-timeout 20 --max-time 900 \
    "$source_url" --output "$weights"; then
    actual_hash="$(shasum -a 256 "$weights" | awk '{print $1}')"
    if [[ "$actual_hash" == "$expected_weight_hash" ]]; then
      downloaded=true
      break
    fi
  fi
done

if ! $downloaded; then
  echo >&2 "无法下载通过 SHA-256 校验的官方 RealESRGAN_x2plus 权重"
  exit 1
fi

uv tool run --from pnnx==20260526 python \
  "$project_root/scripts/export-x2plus-torchscript.py" \
  "$weights" "$torchscript"

(
  cd "$temporary_root"
  uv tool run --from pnnx==20260526 pnnx \
    "$torchscript" \
    'inputshape=[1,3,64,64]' \
    'inputshape2=[1,3,80,72]' \
    fp16=1
)

raw_param="$temporary_root/realesrgan_x2plus.ncnn.param"
raw_bin="$temporary_root/realesrgan_x2plus.ncnn.bin"
perl -pi -e 's/\bin0\b/data/g; s/\bout0\b/output/g' "$raw_param"

optimized_param="$temporary_root/realesrgan-x2plus.param"
optimized_bin="$temporary_root/realesrgan-x2plus.bin"
ncnnoptimize "$raw_param" "$raw_bin" "$optimized_param" "$optimized_bin" 65536

bin_hash="$(shasum -a 256 "$optimized_bin" | awk '{print $1}')"
param_hash="$(shasum -a 256 "$optimized_param" | awk '{print $1}')"
if [[ "$bin_hash" != "$expected_bin_hash" || "$param_hash" != "$expected_param_hash" ]]; then
  echo >&2 "转换结果与已验证模型不一致：bin=$bin_hash param=$param_hash"
  exit 1
fi

mkdir -p "$destination"
install -m 644 "$optimized_bin" "$destination/realesrgan-x2plus.bin"
install -m 644 "$optimized_param" "$destination/realesrgan-x2plus.param"
echo "已生成并校验原生照片 2× NCNN 模型：$destination"
