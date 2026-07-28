#!/bin/bash
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
project_dir="$(cd "$script_dir/.." && pwd)"
source_root="${1:-${HOME}/Library/Application Support/JiGuang Vision Mac/models/vosr-coreml}"
output_zip="${2:-$project_dir/dist/JiGuang-VOSR-CoreML.zip}"
temporary_dir="$(mktemp -d /tmp/jgv-vosr-package.XXXXXX)"

cleanup() {
  if [[ "$temporary_dir" == /tmp/jgv-vosr-package.* && -d "$temporary_dir" ]]; then
    rm -rf -- "$temporary_dir"
  fi
}
trap cleanup EXIT

hash_matches() {
  local root="$1"
  local relative="$2"
  local expected="$3"
  [[ -f "$root/$relative" ]] && [[ "$(shasum -a 256 "$root/$relative" | awk '{print $1}')" == "$expected" ]]
}

verify_bundle() {
  local root="$1"
  hash_matches "$root" "VOSRDINOv2BLayer8.mlmodelc/weights/weight.bin" "0648cee5209431fff4db96254b99a32c48e347139c09f11d959c4eb1830fb4b0" &&
  hash_matches "$root" "VOSRDINOv2BLayer8.mlmodelc/model.mil" "34fe5b3e96c7b2ba2bfbca66b6f9565f39116c8fd604d24f2af0b332d503976b" &&
  hash_matches "$root" "VOSRDiT05BOneStep.mlmodelc/weights/weight.bin" "85666f9adf9c6873ca82beeb0b09baf6716f969f08d0426c6d9b621074adde0d" &&
  hash_matches "$root" "VOSRDiT05BOneStep.mlmodelc/model.mil" "9ff2247ec59b86e1b58651fad82b9af415a89e953e6530d2b85b016f9dfe5890" &&
  hash_matches "$root" "VOSRLightDecoderExport.mlmodelc/weights/weight.bin" "770c826f5033f29680023153920f5c9001dc2d624666c4020106fa6836601970" &&
  hash_matches "$root" "VOSRLightDecoderExport.mlmodelc/model.mil" "dcd9107c3c84bdc7ff89422cdf1817c400696fe86e6e31107484ba1b5b4f12c0" &&
  hash_matches "$root" "VOSRSD2Encoder.mlmodelc/weights/weight.bin" "71bf826e5ee1b455462aff0b34e3a469f5f58955ae715708962b1d81db92dc64" &&
  hash_matches "$root" "VOSRSD2Encoder.mlmodelc/model.mil" "2992e4fc17e1071f1f5be8be969c6d73eac85f5e3d03123814899ddc306f2d95"
}

[[ -d "$source_root" ]] || { echo "找不到模型目录：$source_root" >&2; exit 1; }
verify_bundle "$source_root" || { echo "源模型 SHA-256 校验失败。" >&2; exit 1; }

package_root="$temporary_dir/JiGuang-VOSR-CoreML"
model_root="$package_root/models/vosr-coreml"
mkdir -p "$model_root"
ditto --noextattr --noqtn "$source_root" "$model_root"
for notice in \
  VOSR-COREML-README.md \
  VOSR-COREML-MANIFEST.json \
  VOSR-DINOV2-APACHE-2.0.txt \
  'STABLE-DIFFUSION-2.1-OPENRAIL++-M.txt'; do
  install -m 644 "$project_dir/Resources/$notice" "$model_root/$notice"
done
install -m 755 "$project_dir/scripts/install-generative-models.sh" "$package_root/install-generative-models.sh"

verify_bundle "$model_root" || { echo "暂存模型 SHA-256 校验失败。" >&2; exit 1; }
mkdir -p "$(dirname "$output_zip")"
if [[ -e "$output_zip" ]]; then
  backup_zip="$output_zip.previous.$(date +%Y%m%d-%H%M%S)"
  mv "$output_zip" "$backup_zip"
  echo "旧模型包已备份到：$backup_zip"
fi
ditto -c -k --norsrc --keepParent "$package_root" "$output_zip"

verify_root="$temporary_dir/verify"
mkdir -p "$verify_root"
ditto -x -k "$output_zip" "$verify_root"
verify_bundle "$verify_root/JiGuang-VOSR-CoreML/models/vosr-coreml" || {
  echo "ZIP 解压后二次校验失败。" >&2
  exit 1
}

echo "模型包构建完成：$output_zip"
du -h "$output_zip"
shasum -a 256 "$output_zip"
