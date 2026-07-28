#!/bin/bash
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
project_dir="$(cd "$script_dir/.." && pwd)"
source_path="${1:-}"
temporary_dir=""
staging_dir=""

usage() {
  echo "用法：$0 <JiGuang-VOSR-CoreML.zip 或模型目录>" >&2
  exit 2
}

cleanup() {
  if [[ -n "$temporary_dir" && "$temporary_dir" == /tmp/jgv-vosr-install.* && -d "$temporary_dir" ]]; then
    rm -rf -- "$temporary_dir"
  fi
  if [[ -n "$staging_dir" && "$staging_dir" == *'/.vosr-coreml-stage.'* && -d "$staging_dir" ]]; then
    rm -rf -- "$staging_dir"
  fi
}
trap cleanup EXIT

[[ -n "$source_path" ]] || usage
[[ -e "$source_path" ]] || { echo "找不到模型包：$source_path" >&2; exit 1; }

hash_matches() {
  local root="$1"
  local relative="$2"
  local expected="$3"
  local file="$root/$relative"
  [[ -f "$file" ]] && [[ "$(shasum -a 256 "$file" | awk '{print $1}')" == "$expected" ]]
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

if [[ -f "$source_path" ]]; then
  case "${source_path##*.}" in
    zip|ZIP) ;;
    *) echo "只支持 ZIP 或已解压模型目录：$source_path" >&2; exit 1 ;;
  esac
  temporary_dir="$(mktemp -d /tmp/jgv-vosr-install.XXXXXX)"
  if unzip -Z1 "$source_path" | awk '/^\// || /(^|\/)\.\.($|\/)/ { bad=1 } END { exit !bad }'; then
    echo "模型 ZIP 包含不安全路径，已拒绝。" >&2
    exit 1
  fi
  ditto -x -k "$source_path" "$temporary_dir"
  source_root="$temporary_dir"
else
  source_root="$(cd "$source_path" && pwd)"
fi

bundle_root=""
for candidate in \
  "$source_root" \
  "$source_root/models/vosr-coreml" \
  "$source_root/JiGuang-VOSR-CoreML/models/vosr-coreml" \
  "$source_root/SnowLeopard-VOSR-CoreML/models/vosr-coreml"; do
  if [[ -d "$candidate/VOSRSD2Encoder.mlmodelc" ]]; then
    bundle_root="$candidate"
    break
  fi
done

[[ -n "$bundle_root" ]] || { echo "模型包中缺少 VOSR Core ML 目录。" >&2; exit 1; }
verify_bundle "$bundle_root" || { echo "模型文件 SHA-256 校验失败，未安装。" >&2; exit 1; }

model_parent="${HOME}/Library/Application Support/JiGuang Vision Mac/models"
target="$model_parent/vosr-coreml"
mkdir -p "$model_parent"
staging_dir="$(mktemp -d "$model_parent/.vosr-coreml-stage.XXXXXX")"
ditto --noextattr --noqtn "$bundle_root" "$staging_dir"

for notice in \
  VOSR-COREML-README.md \
  VOSR-COREML-MANIFEST.json \
  VOSR-DINOV2-APACHE-2.0.txt \
  'STABLE-DIFFUSION-2.1-OPENRAIL++-M.txt'; do
  if [[ ! -f "$staging_dir/$notice" && -f "$project_dir/Resources/$notice" ]]; then
    install -m 644 "$project_dir/Resources/$notice" "$staging_dir/$notice"
  fi
done

verify_bundle "$staging_dir" || { echo "安装前二次校验失败。" >&2; exit 1; }
for notice in VOSR-COREML-README.md VOSR-COREML-MANIFEST.json VOSR-DINOV2-APACHE-2.0.txt 'STABLE-DIFFUSION-2.1-OPENRAIL++-M.txt'; do
  [[ -f "$staging_dir/$notice" ]] || { echo "缺少版权或清单文件：$notice" >&2; exit 1; }
done

if [[ -e "$target" ]]; then
  backup="$model_parent/vosr-coreml.previous.$(date +%Y%m%d-%H%M%S)"
  mv "$target" "$backup"
  echo "旧模型已备份到：$backup"
fi
mv "$staging_dir" "$target"
staging_dir=""
verify_bundle "$target" || { echo "安装后校验失败：$target" >&2; exit 1; }

echo "VOSR Core ML 模型已安装：$target"
du -sh "$target"

if [[ -x "/Applications/JiGuang Vision Mac.app/Contents/Resources/jgv-cli" ]]; then
  "/Applications/JiGuang Vision Mac.app/Contents/Resources/jgv-cli" check
elif [[ -x "$project_dir/.build/debug/jgv-cli" ]]; then
  "$project_dir/.build/debug/jgv-cli" check
fi
