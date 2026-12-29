#!/bin/bash
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
project_dir="$(cd "$script_dir/.." && pwd)"
source "$script_dir/coreml-upscale-models.sh"
vendor_dir="$project_dir/vendor"
tools_dir="$vendor_dir/tools"
real_models_dir="$vendor_dir/models/realesrgan"
rife_models_dir="$vendor_dir/models/rife-v4.6"
licenses_dir="$vendor_dir/licenses"

rife_sha="d11429c72f0cddfb170fd131ee9373dc5329a5729c4382c0acfd40092e5ed19a"
rife_bin_sha="f334ed2260149ce0188a6dcf049844e8b0cdd912e01cbcfb63553157d2508958"
rife_param_sha="724569596bcd1e7b9fa50455c604777ebed99746d2ef40aa86e31b5725f1053c"
real_source_commit="37026f49824c5cf84062e7c6a5dd71445dcf610f"
real_source_sha="3fa27bd0b89269da613d6a232ffed81cc7e1b621950ebc4907418892db23503b"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "此脚本只支持 macOS。" >&2
  exit 1
fi

if ! command -v brew >/dev/null 2>&1; then
  echo "缺少 Homebrew。请先安装：https://brew.sh" >&2
  exit 1
fi

required_formulae=(ffmpeg cmake ncnn molten-vk webp glslang libomp)
for formula in "${required_formulae[@]}"; do
  if ! brew list --versions "$formula" >/dev/null 2>&1; then
    echo "正在安装 ${formula}…"
    brew install "$formula"
  fi
done

mkdir -p "$tools_dir" "$real_models_dir" "$rife_models_dir" "$licenses_dir"

# Downloads and the native build are staged in /tmp; verified results are
# installed under vendor/, so the staging directories never need to survive.
temp_dirs=()
cleanup_temp_dirs() {
  for temp_dir in ${temp_dirs[@]+"${temp_dirs[@]}"}; do
    rm -rf -- "$temp_dir"
  done
}
trap cleanup_temp_dirs EXIT

hash_matches() {
  local file="$1"
  local expected="$2"
  [[ -f "$file" ]] && [[ "$(shasum -a 256 "$file" | awk '{print $1}')" == "$expected" ]]
}

real_models_ready() {
  hash_matches "$real_models_dir/realesr-animevideov3-x2.bin" "548a36f9c3f4ab8da56cd3b13badf23968bee207b396dad14d04b830e5f2ab2d" && \
  hash_matches "$real_models_dir/realesr-animevideov3-x2.param" "b88ff4f00ebf019a7fdac17fdd45a7fd3665d37509efc5baf2e4da2e24420a04" && \
  hash_matches "$real_models_dir/realesr-animevideov3-x3.bin" "548a36f9c3f4ab8da56cd3b13badf23968bee207b396dad14d04b830e5f2ab2d" && \
  hash_matches "$real_models_dir/realesr-animevideov3-x3.param" "d1a5755008791d09b57e3425fc9dd0bd26b00fdf79c606210bc0e693f8230881" && \
  hash_matches "$real_models_dir/realesr-animevideov3-x4.bin" "548a36f9c3f4ab8da56cd3b13badf23968bee207b396dad14d04b830e5f2ab2d" && \
  hash_matches "$real_models_dir/realesr-animevideov3-x4.param" "850a248e7c14c27e5bd8cf7265113a9441036a7db63963bb8aa5169d788a435e" && \
  hash_matches "$real_models_dir/realesrgan-x4plus-anime.bin" "fe01c269cfd10cdef8e018ab66ebe750cf79c7af4d1f9c16c737e1295229bacc" && \
  hash_matches "$real_models_dir/realesrgan-x4plus-anime.param" "2b8fb6e0ae4d2d85704ca08c119a2f5ea40add4f2ecd512eb7f4cd44b6127ed4" && \
  hash_matches "$real_models_dir/realesrgan-x4plus.bin" "713ee713b0353afaa27976f0563a64a5043bd70b9bd8936c2e26e25ebcdbcddf" && \
  hash_matches "$real_models_dir/realesrgan-x4plus.param" "35330ececcea33b6c397a72548e788d5d53becee4734c50b7fada36e89f10a86"
}

if real_models_ready; then
  echo "Real-ESRGAN 模型已准备。"
else
  temp_models="$(mktemp -d /tmp/jgv-real-models.XXXXXX)"
  temp_dirs+=("$temp_models")
  model_zip="$temp_models/realesrgan-ncnn-vulkan-20220424-macos.zip"
  package_url="https://github.com/xinntao/Real-ESRGAN/releases/download/v0.2.5.0/realesrgan-ncnn-vulkan-20220424-macos.zip"
  echo "正在从 Real-ESRGAN 官方发行包下载模型（约 52 MB）…"
  curl --http1.1 -L --fail --retry 5 --retry-all-errors --silent --show-error \
    "$package_url" --output "$model_zip"
  unzip -t "$model_zip" >/dev/null
  unzip -q "$model_zip" -d "$temp_models/unpacked"
  model_probe="$(find "$temp_models/unpacked" -type f -name realesrgan-x4plus.bin -print -quit)"
  [[ -n "$model_probe" ]] || { echo "Real-ESRGAN 官方包中没有预期模型。" >&2; exit 1; }
  model_root="$(dirname "$model_probe")"

  model_files=(
    realesr-animevideov3-x2.bin realesr-animevideov3-x2.param
    realesr-animevideov3-x3.bin realesr-animevideov3-x3.param
    realesr-animevideov3-x4.bin realesr-animevideov3-x4.param
    realesrgan-x4plus-anime.bin realesrgan-x4plus-anime.param
    realesrgan-x4plus.bin realesrgan-x4plus.param
  )
  for model_file in "${model_files[@]}"; do
    install -m 644 "$model_root/$model_file" "$real_models_dir/$model_file"
  done
  if ! real_models_ready; then
    echo "Real-ESRGAN 模型校验失败，已停止。" >&2
    exit 1
  fi
fi

fidelity_model_ready() {
  hash_matches "$real_models_dir/realesrnet-x4plus.bin" "26bccfcc82d9e8260c0c6b0dffb34ab297982740882d1f33c6d423f70b562c40" && \
  hash_matches "$real_models_dir/realesrnet-x4plus.param" "35330ececcea33b6c397a72548e788d5d53becee4734c50b7fada36e89f10a86"
}

if fidelity_model_ready; then
  echo "Real-ESRNet 照片保真模型已准备。"
else
  temp_fidelity="$(mktemp -d /tmp/jgv-fidelity-model.XXXXXX)"
  temp_dirs+=("$temp_fidelity")
  fidelity_zip="$temp_fidelity/realesrgan-20211212-macos.zip"
  fidelity_url="https://github.com/xinntao/Real-ESRGAN/releases/download/v0.2.3.0/realesrgan-ncnn-vulkan-20211212-macos.zip"
  echo "正在从 Real-ESRGAN 官方发行包下载照片保真模型（约 81 MB）…"
  # The unauthenticated GitHub assets API is rate-limited per runner IP and can
  # reject parallel range requests with HTTP 403. The stable browser download
  # URL obtains a fresh signed redirect in one request; extracted model hashes
  # below remain the authoritative supply-chain check.
  curl --http1.1 -L --fail --retry 5 --retry-all-errors --retry-delay 2 \
    --silent --show-error "$fidelity_url" --output "$fidelity_zip"
  unzip -t "$fidelity_zip" "models/realesrnet-x4plus.bin" "models/realesrnet-x4plus.param" >/dev/null
  unzip -q "$fidelity_zip" "models/realesrnet-x4plus.bin" "models/realesrnet-x4plus.param" -d "$temp_fidelity/unpacked"
  install -m 644 "$temp_fidelity/unpacked/models/realesrnet-x4plus.bin" "$real_models_dir/realesrnet-x4plus.bin"
  install -m 644 "$temp_fidelity/unpacked/models/realesrnet-x4plus.param" "$real_models_dir/realesrnet-x4plus.param"
  if ! fidelity_model_ready; then
    echo "Real-ESRNet 照片保真模型校验失败，已停止。" >&2
    exit 1
  fi
fi

fast_photo_files=(
  realesrgan-x2plus.bin realesrgan-x2plus.param
  realesr-general-wdn-x4v3.bin realesr-general-wdn-x4v3.param
)
fast_photo_hashes=(
  6fb1c4138f2fe971f981cb8e702b2e0a5d446bdf8e32cc09eea15c411f75f6d9
  536ebe27c91c4c029711b5d165fd73015c1e7637824676481f5fa3d461e1519e
  e1a48f579154b22e556a0e0d328c6525cac4e9887f964ec72eb9c8a821ea1231
  a75bce9a2cab3629e2d75da7b65bf0367281b805239e6030b73514f44ed7efb1
)

fast_photo_models_ready() {
  local directory="${1:-$real_models_dir}"
  local index
  for index in "${!fast_photo_files[@]}"; do
    hash_matches "$directory/${fast_photo_files[$index]}" "${fast_photo_hashes[$index]}" || return 1
  done
}

fetch_fast_photo_models() {
  local destination="$1"
  local download_token="${GH_TOKEN:-}"
  if [[ -z "$download_token" ]] && command -v gh >/dev/null 2>&1; then
    download_token="$(gh auth token 2>/dev/null)" || download_token=""
  fi
  local metadata="$destination/release.json"
  local repo_api="https://api.github.com/repos/JiGuangYa/jiguang-vision-mac"
  if [[ -n "$download_token" ]]; then
    curl --http1.1 -L --fail --retry 3 --silent --show-error \
      -H "Accept: application/vnd.github+json" -H "Authorization: Bearer $download_token" \
      "$repo_api/releases/tags/model-assets-v1" --output "$metadata" || return 1
  fi
  local model_file download_url asset_name asset_id index
  local curl_headers=()
  for model_file in "${fast_photo_files[@]}"; do
    download_url="https://github.com/JiGuangYa/jiguang-vision-mac/releases/download/model-assets-v1/$model_file"
    if [[ -n "$download_token" ]]; then
      index=0
      asset_id=""
      while asset_name="$(plutil -extract "assets.$index.name" raw -o - "$metadata" 2>/dev/null)"; do
        if [[ "$asset_name" == "$model_file" ]]; then
          asset_id="$(plutil -extract "assets.$index.id" raw -o - "$metadata")" || return 1
          break
        fi
        index=$((index + 1))
      done
      [[ "$asset_id" =~ ^[0-9]+$ ]] || return 1
      download_url="$repo_api/releases/assets/$asset_id"
      curl_headers=(-H "Accept: application/octet-stream" -H "Authorization: Bearer $download_token")
    fi
    curl --http1.1 -L --fail --retry 5 --retry-all-errors --retry-delay 2 \
      --silent --show-error ${curl_headers[@]+"${curl_headers[@]}"} \
      "$download_url" --output "$destination/$model_file" || return 1
  done
  fast_photo_models_ready "$destination"
}

if fast_photo_models_ready; then
  echo "照片快速模型已准备。"
else
  temp_fast_photo="$(mktemp -d /tmp/jgv-fast-photo-models.XXXXXX)"
  temp_dirs+=("$temp_fast_photo")
  echo "正在从本仓库 model-assets-v1 下载照片快速模型（约 36 MB）…"
  if ! fetch_fast_photo_models "$temp_fast_photo"; then
    if command -v uv >/dev/null 2>&1 && command -v ncnnoptimize >/dev/null 2>&1; then
      echo "下载或校验失败，正在从官方权重转换照片快速模型…"
      "$script_dir/build-x2plus-model.sh" "$temp_fast_photo"
      "$script_dir/build-general-v3-model.sh" "$temp_fast_photo"
    else
      echo "照片快速模型下载或校验失败。请确认本仓库 model-assets-v1 Release 已上传四个模型文件，私有仓库需有读取权限的 GH_TOKEN 或已登录的 gh；或安装 uv 和 ncnnoptimize 后重试官方权重转换。" >&2
      exit 1
    fi
  fi
  fast_photo_models_ready "$temp_fast_photo" || { echo "照片快速模型校验失败，已停止。" >&2; exit 1; }
  for model_file in "${fast_photo_files[@]}"; do
    install -m 644 "$temp_fast_photo/$model_file" "$real_models_dir/$model_file"
  done
fi

real_binary_is_modern() {
  # Upstream help exits 255; match its text without failing under pipefail.
  [[ -x "$tools_dir/realesrgan-ncnn-vulkan" ]] && \
  file "$tools_dir/realesrgan-ncnn-vulkan" | grep -q "arm64" && \
  otool -L "$tools_dir/realesrgan-ncnn-vulkan" | grep -q "libncnn" && \
  ("$tools_dir/realesrgan-ncnn-vulkan" -h 2>&1 || true) | grep -q realesrgan-x2plus
}

if real_binary_is_modern; then
  echo "Real-ESRGAN M5 兼容后端已准备。"
else
  temp_real="$(mktemp -d /tmp/jgv-real-build.XXXXXX)"
  temp_dirs+=("$temp_real")
  source_zip="$temp_real/realesrgan-source.zip"
  echo "正在针对当前 macOS 和 ncnn 构建 Real-ESRGAN 原生后端…"
  curl -L --fail --retry 3 --silent --show-error \
    "https://codeload.github.com/xinntao/Real-ESRGAN-ncnn-vulkan/zip/$real_source_commit" \
    --output "$source_zip"
  if ! hash_matches "$source_zip" "$real_source_sha"; then
    echo "Real-ESRGAN 源码校验失败，已停止。" >&2
    exit 1
  fi
  unzip -q "$source_zip" -d "$temp_real/source"
  source_root="$temp_real/source/Real-ESRGAN-ncnn-vulkan-$real_source_commit"
  (cd "$source_root" && patch -p1 < "$project_dir/patches/realesrgan-modern-ncnn.patch")

  cmake -S "$source_root/src" -B "$source_root/build" \
    -DCMAKE_BUILD_TYPE=Release \
    -DUSE_SYSTEM_NCNN=ON \
    -DUSE_SYSTEM_WEBP=ON \
    -DUSE_STATIC_MOLTENVK=ON \
    -DCMAKE_PREFIX_PATH="$(brew --prefix ncnn);$(brew --prefix webp);$(brew --prefix libomp)" \
    -DVulkan_INCLUDE_DIR="$(brew --prefix molten-vk)/libexec/include" \
    -DVulkan_LIBRARY="$(brew --prefix molten-vk)/lib/libMoltenVK.a" \
    -DGLSLANGVALIDATOR_EXECUTABLE="$(brew --prefix glslang)/bin/glslangValidator" \
    -DOpenMP_C_FLAGS="-Xpreprocessor -fopenmp -I$(brew --prefix libomp)/include" \
    -DOpenMP_C_LIB_NAMES=omp \
    -DOpenMP_CXX_FLAGS="-Xpreprocessor -fopenmp -I$(brew --prefix libomp)/include" \
    -DOpenMP_CXX_LIB_NAMES=omp \
    -DOpenMP_omp_LIBRARY="$(brew --prefix libomp)/lib/libomp.dylib"
  cmake --build "$source_root/build" --parallel "$(sysctl -n hw.logicalcpu)"
  install -m 755 "$source_root/build/realesrgan-ncnn-vulkan" "$tools_dir/realesrgan-ncnn-vulkan"
  install -m 644 "$source_root/LICENSE" "$licenses_dir/Real-ESRGAN-LICENSE"
  if ! real_binary_is_modern; then
    echo "Real-ESRGAN 原生后端构建失败，已停止。" >&2
    exit 1
  fi
fi

if hash_matches "$tools_dir/rife-ncnn-vulkan" "$rife_sha" && \
   hash_matches "$rife_models_dir/flownet.bin" "$rife_bin_sha" && \
   hash_matches "$rife_models_dir/flownet.param" "$rife_param_sha"; then
  echo "RIFE 4.6 已准备。"
else
  temp_rife="$(mktemp -d /tmp/jgv-rife-setup.XXXXXX)"
  temp_dirs+=("$temp_rife")
  partial_zip="$temp_rife/rife-partial.zip"
  rife_asset="https://api.github.com/repos/nihui/rife-ncnn-vulkan/releases/assets/82696419"
  rife_browser_asset="https://github.com/nihui/rife-ncnn-vulkan/releases/download/20221029/rife-ncnn-vulkan-20221029-macos.zip"
  echo "正在按需下载 RIFE 通用二进制和 4.6 模型（约 18 MB）…"
  mkfile -n 436537917 "$partial_zip"

  fetch_rife_range() {
    local index="$1"
    local start="$2"
    local end="$3"
    local expected_size=$((end - start + 1))
    local part_file="$temp_rife/part-$index"
    local download_url="$rife_browser_asset"
    local curl_headers=()
    if [[ -n "${GH_TOKEN:-}" ]]; then
      download_url="$rife_asset"
      curl_headers=(-H "Accept: application/octet-stream" -H "Authorization: Bearer $GH_TOKEN")
    fi
    curl --http1.1 -L --fail --retry 5 --retry-all-errors --retry-delay 2 \
      --silent --show-error ${curl_headers[@]+"${curl_headers[@]}"} \
      --range "$start-$end" "$download_url" --output "$part_file"
    local actual_size
    actual_size="$(wc -c < "$part_file" | tr -d '[:space:]')"
    [[ "$actual_size" -eq "$expected_size" ]] || {
      echo "RIFE 分段 $index 长度错误：预期 $expected_size，实际 $actual_size。" >&2
      return 1
    }
  }

  fetch_rife_range 0 0 1657642
  fetch_rife_range 1 1657643 3315285
  fetch_rife_range 2 3315286 4972928
  fetch_rife_range 3 4972929 6630571
  fetch_rife_range 4 6630572 8288218
  fetch_rife_range 5 341803345 343778000
  fetch_rife_range 6 343778001 345752656
  fetch_rife_range 7 345752657 347727312
  fetch_rife_range 8 347727313 349701968
  fetch_rife_range 9 349701969 351676582
  fetch_rife_range 10 436529010 436537916

  rife_starts=(0 1657643 3315286 4972929 6630572 341803345 343778001 345752657 347727313 349701969 436529010)
  for index in {0..10}; do
    dd if="$temp_rife/part-$index" of="$partial_zip" bs=1 seek="${rife_starts[$index]}" conv=notrunc 2>/dev/null
  done

  unzip -t "$partial_zip" \
    "rife-ncnn-vulkan-20221029-macos/rife-ncnn-vulkan" \
    "rife-ncnn-vulkan-20221029-macos/rife-v4.6/flownet.bin" \
    "rife-ncnn-vulkan-20221029-macos/rife-v4.6/flownet.param" \
    >/dev/null
  unzip -q "$partial_zip" \
    "rife-ncnn-vulkan-20221029-macos/rife-ncnn-vulkan" \
    "rife-ncnn-vulkan-20221029-macos/rife-v4.6/*" \
    -d "$temp_rife/unpacked"
  rife_root="$temp_rife/unpacked/rife-ncnn-vulkan-20221029-macos"
  install -m 755 "$rife_root/rife-ncnn-vulkan" "$tools_dir/rife-ncnn-vulkan"
  install -m 644 "$rife_root/rife-v4.6/flownet.bin" "$rife_models_dir/flownet.bin"
  install -m 644 "$rife_root/rife-v4.6/flownet.param" "$rife_models_dir/flownet.param"
  cp "$project_dir/Resources/RIFE-LICENSE" "$licenses_dir/RIFE-LICENSE"

  if ! hash_matches "$tools_dir/rife-ncnn-vulkan" "$rife_sha" || \
     ! hash_matches "$rife_models_dir/flownet.bin" "$rife_bin_sha" || \
     ! hash_matches "$rife_models_dir/flownet.param" "$rife_param_sha"; then
    echo "RIFE 校验失败，已停止。" >&2
    exit 1
  fi
fi

# Loose ncnn weights stay in vendor/ for development and fallback testing.
if ! check_coreml_upscale_models "$vendor_dir/models/coreml"; then
  echo "准备运行 ./scripts/build-coreml-models.sh 生成 Core ML 超分模型…"
  "$script_dir/build-coreml-models.sh"
  check_coreml_upscale_models "$vendor_dir/models/coreml"
fi
echo "工具准备完成。"
"$script_dir/build-app.sh"

if [[ "${1:-}" == "--install" ]]; then
  source_app="$project_dir/dist/JiGuang Vision.app"
  check_coreml_upscale_models "$source_app/Contents/Resources/models/coreml"
  [[ -x "$source_app/Contents/Resources/tools/realesrgan-ncnn-vulkan" ]] || {
    echo "缺少自定义模型引擎 realesrgan-ncnn-vulkan，已停止安装。" >&2
    exit 1
  }
  target_app="/Applications/JiGuang Vision.app"
  legacy_target_app="/Applications/JiGuang Vision Mac.app"
  install_backups=()
  mkdir -p "$HOME/Applications"
  for existing_app in "$target_app" "$legacy_target_app"; do
    if [[ -e "$existing_app" ]]; then
      existing_name="$(basename "$existing_app" .app)"
      backup="$HOME/Applications/${existing_name}.previous.$(date +%Y%m%d-%H%M%S).app"
      mv "$existing_app" "$backup"
      install_backups+=("$backup")
      echo "旧版本已备份到：$backup"
    fi
  done
  ditto --noextattr --noqtn "$source_app" "$target_app"
  xattr -cr "$target_app"
  xattr -d com.apple.FinderInfo "$target_app" 2>/dev/null || true
  codesign --force --deep --sign - "$target_app"
  codesign --verify --deep --strict "$target_app"
  for backup in ${install_backups[@]+"${install_backups[@]}"}; do
    if [[ -d "$backup" ]]; then
      find "$backup" -depth -delete
      echo "新版本验证通过；已删除安装备份：$backup"
    fi
  done
  echo "已安装到：$target_app"
fi
