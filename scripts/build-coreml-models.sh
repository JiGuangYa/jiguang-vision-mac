#!/bin/bash
# Usage: build-coreml-models.sh [destination] [model ...] [--verify | --force]
# e.g. build-coreml-models.sh --model span-photo-x2
#      build-coreml-models.sh /tmp/coreml realesr-animevideov3-x3
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
command -v uv >/dev/null || { echo >&2 "需要 uv 来运行 Core ML 转换环境"; exit 1; }

# Isolate the exporter from user site packages and PYTHONPATH (including Anaconda).
# The exporter calls xcrun coremlcompiler compile in a staging directory, then
# benchmarks the actual compiled model before installing it and the manifest.
exec uv run --no-project --python 3.12 \
  --with torch==2.7.0 --with torchvision==0.22.0 --with coremltools==9.0 \
  --with numpy==1.26.4 --with scipy==1.17.1 --with safetensors==0.8.0 \
  --with pillow==13.0.0 --with spandrel==0.4.2 --with ncnn==1.0.20260526 \
  python -I -u "$script_dir/export-coreml-models.py" "$@"
