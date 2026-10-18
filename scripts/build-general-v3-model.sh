#!/bin/bash

set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
project_root="$(cd "$script_dir/.." && pwd)"
destination="${1:-$project_root/vendor/models/realesrgan}"
expected_weight_hash='1641f8c4464b9f097c9fdda5589273713f67cf59f3d909e0bd688f0cee269dca'
expected_bin_hash='e1a48f579154b22e556a0e0d328c6525cac4e9887f964ec72eb9c8a821ea1231'
expected_param_hash='a75bce9a2cab3629e2d75da7b65bf0367281b805239e6030b73514f44ed7efb1'

for command_name in curl ncnnoptimize perl shasum uv; do
  if ! command -v "$command_name" >/dev/null 2>&1; then
    echo >&2 "缺少模型转换工具：$command_name"
    exit 1
  fi
done

temporary_root="$(mktemp -d "${TMPDIR:-/tmp}/jgv-general-v3.XXXXXX")"
trap 'rm -rf "$temporary_root"' EXIT
weights="$temporary_root/realesr-general-wdn-x4v3.pth"
torchscript="$temporary_root/realesr-general-wdn-x4v3.pt"

curl --fail --location --retry 3 --connect-timeout 20 --max-time 900 \
  'https://github.com/xinntao/Real-ESRGAN/releases/download/v0.2.5.0/realesr-general-wdn-x4v3.pth' \
  --output "$weights"

actual_hash="$(shasum -a 256 "$weights" | awk '{print $1}')"
if [[ "$actual_hash" != "$expected_weight_hash" ]]; then
  echo >&2 "官方弱降噪权重 SHA-256 校验失败：$actual_hash"
  exit 1
fi

uv tool run --from pnnx==20260526 python \
  "$project_root/scripts/export-srvgg-torchscript.py" \
  "$weights" "$torchscript"

(
  cd "$temporary_root"
  uv tool run --from pnnx==20260526 pnnx \
    "$torchscript" \
    'inputshape=[1,3,64,64]' \
    'inputshape2=[1,3,80,72]' \
    fp16=1
)

raw_param="$temporary_root/realesr_general_wdn_x4v3.ncnn.param"
raw_bin="$temporary_root/realesr_general_wdn_x4v3.ncnn.bin"
perl -pi -e 's/\bin0\b/data/g; s/\bout0\b/output/g' "$raw_param"

optimized_param="$temporary_root/realesr-general-wdn-x4v3.param"
optimized_bin="$temporary_root/realesr-general-wdn-x4v3.bin"
ncnnoptimize "$raw_param" "$raw_bin" "$optimized_param" "$optimized_bin" 65536

bin_hash="$(shasum -a 256 "$optimized_bin" | awk '{print $1}')"
param_hash="$(shasum -a 256 "$optimized_param" | awk '{print $1}')"
if [[ "$bin_hash" != "$expected_bin_hash" || "$param_hash" != "$expected_param_hash" ]]; then
  echo >&2 "转换结果与已验证模型不一致：bin=$bin_hash param=$param_hash"
  exit 1
fi

mkdir -p "$destination"
install -m 644 "$optimized_bin" "$destination/realesr-general-wdn-x4v3.bin"
install -m 644 "$optimized_param" "$destination/realesr-general-wdn-x4v3.param"
echo "已生成并校验极速照片 4× NCNN 模型：$destination"
