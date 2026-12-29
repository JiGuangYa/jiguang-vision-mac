#!/bin/bash
# Shared by setup, app staging, and verification of both release artifacts.
coreml_upscale_models=(
  span-photo-x2
  realesr-general-wdn-x4v3
  realesrgan-x2plus
  realesrnet-x4plus
  realesrgan-x4plus
  realesrgan-x4plus-anime
  realesr-animevideov3-x2
  realesr-animevideov3-x3
  realesr-animevideov3-x4
)

check_coreml_upscale_models() {
  local root="$1" name directory
  for name in "${coreml_upscale_models[@]}"; do
    directory="$root/$name.mlmodelc"
    if [[ ! -d "$directory" || ! -s "$directory/coremldata.bin" || ! -s "$directory/weights/weight.bin" ]]; then
      echo "缺少或不完整的 Core ML 超分模型：$directory" >&2
      return 1
    fi
  done
}
