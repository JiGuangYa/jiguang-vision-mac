#!/bin/bash
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
project_dir="$(cd "$script_dir/.." && pwd)"
tools_dir="$project_dir/vendor/tools"
models_dir="$project_dir/vendor/models"
dist_dir="$project_dir/dist"
app_name="JiGuang Vision.app"
app_bundle="$dist_dir/$app_name"
zip_bundle="$dist_dir/JiGuang-Vision.zip"
legacy_app_bundle="$dist_dir/JiGuang Vision Mac.app"
legacy_zip_bundle="$dist_dir/JiGuang-Vision-Mac.zip"
declared_version="$(tr -d '[:space:]' < "$project_dir/VERSION")"
plist_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$project_dir/packaging/Info.plist")"
if [[ -z "$declared_version" || "$declared_version" != "$plist_version" ]]; then
  echo "VERSION（${declared_version}）与 Info.plist（${plist_version}）不一致" >&2
  exit 1
fi

# Command Line Tools 27 currently ships a SwiftUI SDK whose @State macro plugin
# is absent. Prefer the bundled 26.5 SDK in that specific local-only setup;
# full Xcode and CI continue using their selected SDK normally.
swift_sdkroot="${JGV_SDKROOT:-}"
selected_developer_dir="${DEVELOPER_DIR:-$(xcode-select -p 2>/dev/null || true)}"
if [[ -z "$swift_sdkroot" \
   && "$selected_developer_dir" == "/Library/Developer/CommandLineTools" \
   && -d "/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk" \
   && ! -e "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/libSwiftUIMacros.dylib" ]]; then
  swift_sdkroot="/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
  echo "Command Line Tools 缺少 SwiftUIMacros；本次仅供本机验证的构建使用 macOS 26.5 SDK。"
fi

# Swift/Clang module caches are vulnerable to File Provider evictions when a
# checkout lives in Documents/iCloud. Keep build products in a local temporary
# directory by default; callers can provide a persistent local cache explicitly.
build_scratch_owned=0
if [[ -n "${JGV_SWIFT_SCRATCH_PATH:-}" ]]; then
  build_scratch="$JGV_SWIFT_SCRATCH_PATH"
  mkdir -p "$build_scratch"
else
  build_scratch="$(mktemp -d /tmp/jgv-release-build.XXXXXX)"
  build_scratch_owned=1
fi

cleanup() {
  if [[ "$build_scratch_owned" == "1" ]]; then
    rm -rf "$build_scratch"
  fi
}
trap cleanup EXIT

# Reuse the last verified self-contained package when File Provider has evicted
# loose vendor binaries or model weights. Packaging still performs all normal
# existence, signature, extraction, and isolated-PATH checks below.
packaged_app_bundle="$app_bundle"
if [[ ! -d "$packaged_app_bundle" && -d "$legacy_app_bundle" ]]; then
  packaged_app_bundle="$legacy_app_bundle"
fi
packaged_resources="$packaged_app_bundle/Contents/Resources"
using_packaged_resources=0
for candidate in \
  "$tools_dir/realesrgan-ncnn-vulkan" \
  "$tools_dir/rife-ncnn-vulkan" \
  "$models_dir/realesrgan/realesrgan-x4plus.bin" \
  "$models_dir/realesrgan/realesrnet-x4plus.bin" \
  "$models_dir/realesrgan/realesrgan-x2plus.bin" \
  "$models_dir/realesrgan/realesrgan-x2plus.param" \
  "$models_dir/realesrgan/realesr-general-wdn-x4v3.bin" \
  "$models_dir/realesrgan/realesr-general-wdn-x4v3.param" \
  "$models_dir/rife-v4.6/flownet.bin"; do
  if [[ -e "$candidate" && "$(ls -ldO "$candidate")" == *dataless* ]]; then
    tools_dir="$packaged_resources/tools"
    models_dir="$packaged_resources/models"
    using_packaged_resources=1
    echo "检测到未下载的 vendor 资源；改用上一版已验证应用中的完整 AI 资源。"
    break
  fi
done

ffmpeg_source="$(command -v ffmpeg || true)"
ffprobe_source="$(command -v ffprobe || true)"
if [[ "$using_packaged_resources" == "1" ]]; then
  ffmpeg_source="$tools_dir/ffmpeg"
  ffprobe_source="$tools_dir/ffprobe"
fi
if [[ -z "$ffmpeg_source" || -z "$ffprobe_source" ]]; then
  echo "缺少 FFmpeg/FFprobe。请先运行：brew install ffmpeg" >&2
  exit 1
fi

for required in \
  "$tools_dir/realesrgan-ncnn-vulkan" \
  "$tools_dir/rife-ncnn-vulkan" \
  "$models_dir/realesrgan/realesrgan-x4plus.bin" \
  "$models_dir/realesrgan/realesrgan-x4plus.param" \
  "$models_dir/realesrgan/realesrnet-x4plus.bin" \
  "$models_dir/realesrgan/realesrnet-x4plus.param" \
  "$models_dir/realesrgan/realesrgan-x2plus.bin" \
  "$models_dir/realesrgan/realesrgan-x2plus.param" \
  "$models_dir/realesrgan/realesr-general-wdn-x4v3.bin" \
  "$models_dir/realesrgan/realesr-general-wdn-x4v3.param" \
  "$models_dir/rife-v4.6/flownet.bin" \
  "$models_dir/rife-v4.6/flownet.param"; do
  if [[ ! -f "$required" ]]; then
    echo "缺少 AI 工具：$required" >&2
    echo "请先运行：$project_dir/scripts/setup-macos.sh" >&2
    exit 1
  fi
done

cd "$project_dir"
build_product() {
  local product="$1"
  if [[ -n "$swift_sdkroot" ]]; then
    if SDKROOT="$swift_sdkroot" xcrun swift build --scratch-path "$build_scratch" -c release --product "$product"; then
      return 0
    fi
    echo "首次构建失败，进行一次有界重试：${product}…" >&2
    SDKROOT="$swift_sdkroot" xcrun swift build --scratch-path "$build_scratch" -c release --product "$product"
    return 0
  fi
  if xcrun swift build --scratch-path "$build_scratch" -c release --product "$product"; then
    return 0
  fi
  echo "首次构建失败，进行一次有界重试：${product}…" >&2
  xcrun swift build --scratch-path "$build_scratch" -c release --product "$product"
}
build_product JiGuangVisionMac
build_product jgv-cli

mkdir -p "$dist_dir"
stage_dir="$(mktemp -d /tmp/jgv-app-stage.XXXXXX)"
stage_app="$stage_dir/$app_name"
stage_zip="$stage_dir/JiGuang-Vision.zip"
mkdir -p "$stage_app/Contents/MacOS" "$stage_app/Contents/Frameworks" "$stage_app/Contents/Resources/tools" "$stage_app/Contents/Resources/models/realesrgan" "$stage_app/Contents/Resources/models/rife-v4.6" "$stage_app/Contents/Resources/licenses"
if [[ "$using_packaged_resources" == "1" ]]; then
  ditto "$packaged_app_bundle/Contents/Frameworks" "$stage_app/Contents/Frameworks"
fi

install -m 755 "$build_scratch/release/JiGuangVisionMac" "$stage_app/Contents/MacOS/JiGuangVisionMac"
install -m 755 "$build_scratch/release/jgv-cli" "$stage_app/Contents/Resources/jgv-cli"
main_executable="$stage_app/Contents/MacOS/JiGuangVisionMac"

# SwiftPM's executable-product linker currently records the deployment target
# as both `minos` and `sdk` even when the full Xcode 27 SDK was used. Correct
# that load-command metadata with Apple's vtool before signing so release
# inspection reflects the SDK that actually compiled and linked the product.
if [[ -z "$swift_sdkroot" && "$selected_developer_dir" != "/Library/Developer/CommandLineTools" ]]; then
  release_sdk_version="$(
    DEVELOPER_DIR="$selected_developer_dir" \
      xcrun --sdk macosx --show-sdk-version 2>/dev/null || true
  )"
  repair_sdk_build_version() {
    local executable="$1"
    local expected_sdk="$2"
    local build_details observed_sdk minimum_os linker_version repaired
    build_details="$(
      DEVELOPER_DIR="$selected_developer_dir" \
        xcrun vtool -show-build "$executable"
    )"
    observed_sdk="$(awk '$1 == "sdk" { print $2; exit }' <<<"$build_details")"
    [[ "$observed_sdk" == "$expected_sdk" ]] && return 0
    minimum_os="$(awk '$1 == "minos" { print $2; exit }' <<<"$build_details")"
    linker_version="$(awk '$1 == "tool" && $2 == "LD" { getline; print $2; exit }' <<<"$build_details")"
    [[ -n "$minimum_os" && -n "$expected_sdk" ]] || {
      echo "无法读取 Mach-O 构建版本：$executable" >&2
      return 1
    }
    repaired="${executable}.sdk-version"
    if [[ -n "$linker_version" ]]; then
      DEVELOPER_DIR="$selected_developer_dir" xcrun vtool \
        -set-build-version macos "$minimum_os" "$expected_sdk" \
        -tool ld "$linker_version" \
        -replace -output "$repaired" "$executable"
    else
      DEVELOPER_DIR="$selected_developer_dir" xcrun vtool \
        -set-build-version macos "$minimum_os" "$expected_sdk" \
        -replace -output "$repaired" "$executable"
    fi
    chmod 755 "$repaired"
    mv -f "$repaired" "$executable"
    observed_sdk="$(
      DEVELOPER_DIR="$selected_developer_dir" xcrun vtool -show-build "$executable" \
        | awk '$1 == "sdk" { print $2; exit }'
    )"
    [[ "$observed_sdk" == "$expected_sdk" ]] || {
      echo "Mach-O SDK 版本修复失败：$executable" >&2
      return 1
    }
  }
  if [[ -n "$release_sdk_version" ]]; then
    repair_sdk_build_version "$main_executable" "$release_sdk_version"
    repair_sdk_build_version "$stage_app/Contents/Resources/jgv-cli" "$release_sdk_version"
  fi
fi

sparkle_dependency="$(
  otool -L "$main_executable" \
    | awk '/@rpath\/Sparkle\.framework\// { print $1; exit }'
)"
if [[ -z "$sparkle_dependency" ]]; then
  echo "主程序没有链接 Sparkle.framework；拒绝生成缺少更新运行时的发行包。" >&2
  exit 1
fi
sparkle_source="$build_scratch/release/Sparkle.framework"
if [[ ! -d "$sparkle_source" ]]; then
  echo "SwiftPM 构建产物缺少 Sparkle.framework：$sparkle_source" >&2
  exit 1
fi
ditto "$sparkle_source" "$stage_app/Contents/Frameworks/Sparkle.framework"
if ! otool -l "$main_executable" \
  | awk '/cmd LC_RPATH/{wanted=1; next} wanted && /path /{print $2; wanted=0}' \
  | grep -Fx '@executable_path/../Frameworks' >/dev/null; then
  install_name_tool -add_rpath '@executable_path/../Frameworks' "$main_executable"
fi
sparkle_relative="${sparkle_dependency#@rpath/}"
if [[ ! -f "$stage_app/Contents/Frameworks/$sparkle_relative" ]]; then
  echo "嵌入后的 Sparkle.framework 无法满足运行时依赖：$sparkle_dependency" >&2
  exit 1
fi
sparkle_framework="$stage_app/Contents/Frameworks/Sparkle.framework"
sparkle_version_dir="$stage_app/Contents/Frameworks/$(dirname "$sparkle_relative")"
sparkle_installer="$sparkle_version_dir/XPCServices/Installer.xpc"
sparkle_downloader="$sparkle_version_dir/XPCServices/Downloader.xpc"
sparkle_autoupdate="$sparkle_version_dir/Autoupdate"
sparkle_updater="$sparkle_version_dir/Updater.app"
for sparkle_component in \
  "$sparkle_installer" \
  "$sparkle_downloader" \
  "$sparkle_autoupdate" \
  "$sparkle_updater"; do
  if [[ ! -e "$sparkle_component" ]]; then
    echo "Sparkle 发行结构不完整：$sparkle_component" >&2
    exit 1
  fi
done
install -m 755 "$tools_dir/realesrgan-ncnn-vulkan" "$stage_app/Contents/Resources/tools/realesrgan-ncnn-vulkan"
install -m 755 "$tools_dir/rife-ncnn-vulkan" "$stage_app/Contents/Resources/tools/rife-ncnn-vulkan"
install -m 755 "$ffmpeg_source" "$stage_app/Contents/Resources/tools/ffmpeg"
install -m 755 "$ffprobe_source" "$stage_app/Contents/Resources/tools/ffprobe"
ditto "$models_dir/realesrgan" "$stage_app/Contents/Resources/models/realesrgan"
install -m 644 "$models_dir/rife-v4.6/flownet.bin" "$stage_app/Contents/Resources/models/rife-v4.6/flownet.bin"
install -m 644 "$models_dir/rife-v4.6/flownet.param" "$stage_app/Contents/Resources/models/rife-v4.6/flownet.param"
install -m 644 "$project_dir/packaging/Info.plist" "$stage_app/Contents/Info.plist"
"$script_dir/generate-app-icon.sh" \
  "$project_dir/Resources/Brand/AppIcon.png" \
  "$stage_app/Contents/Resources/AppIcon.icns"
install -m 644 "$project_dir/Resources/Brand/AppIcon.png" "$stage_app/Contents/Resources/AppIcon.png"
install -m 644 "$project_dir/Resources/THIRD_PARTY_NOTICES.md" "$stage_app/Contents/Resources/THIRD_PARTY_NOTICES.md"
install -m 644 "$project_dir/LICENSE" "$stage_app/Contents/Resources/licenses/JIGUANG-VISION-LICENSE"
install -m 644 "$project_dir/Resources/REAL-ESRGAN-BSD-3-CLAUSE.txt" "$stage_app/Contents/Resources/licenses/REAL-ESRGAN-BSD-3-CLAUSE.txt"
install -m 644 "$project_dir/Resources/VOSR-DINOV2-APACHE-2.0.txt" "$stage_app/Contents/Resources/licenses/VOSR-DINOV2-APACHE-2.0.txt"
install -m 644 "$project_dir/Resources/STABLE-DIFFUSION-2.1-OPENRAIL++-M.txt" "$stage_app/Contents/Resources/licenses/STABLE-DIFFUSION-2.1-OPENRAIL++-M.txt"
install -m 644 "$project_dir/Resources/VOSR-COREML-README.md" "$stage_app/Contents/Resources/licenses/VOSR-COREML-README.md"
install -m 644 "$project_dir/Resources/VOSR-COREML-MANIFEST.json" "$stage_app/Contents/Resources/licenses/VOSR-COREML-MANIFEST.json"
install -m 644 "$project_dir/Resources/SPARKLE-LICENSE.txt" "$stage_app/Contents/Resources/licenses/SPARKLE-LICENSE.txt"

if [[ -d "$project_dir/vendor/licenses" ]]; then
  ditto "$project_dir/vendor/licenses" "$stage_app/Contents/Resources/licenses"
fi

if command -v brew >/dev/null 2>&1; then
  ffmpeg_prefix="$(brew --prefix ffmpeg 2>/dev/null || true)"
  if [[ -n "$ffmpeg_prefix" ]]; then
    for license in LICENSE.md COPYING.GPLv2 COPYING.GPLv3 COPYING.LGPLv2.1 COPYING.LGPLv3; do
      if [[ -f "$ffmpeg_prefix/$license" ]]; then
        install -m 644 "$ffmpeg_prefix/$license" "$stage_app/Contents/Resources/licenses/FFmpeg-$license"
      fi
    done
  fi
fi

bundle_origins="$stage_dir/bundled-origins.tsv"
if [[ "$using_packaged_resources" == "1" ]]; then
  : > "$bundle_origins"
else
  printf 'Contents/Resources/tools/ffmpeg\t%s\nContents/Resources/tools/ffprobe\t%s\n' \
    "$ffmpeg_source" "$ffprobe_source" > "$bundle_origins"
fi
JGV_BUNDLE_ORIGINS="$bundle_origins" "$script_dir/bundle-macho-dependencies.sh" \
  "$stage_app/Contents/Frameworks" \
  "$stage_app/Contents/Resources/tools/realesrgan-ncnn-vulkan" \
  "$stage_app/Contents/Resources/tools/rife-ncnn-vulkan" \
  "$stage_app/Contents/Resources/tools/ffmpeg" \
  "$stage_app/Contents/Resources/tools/ffprobe"
if [[ "$using_packaged_resources" == "1" ]]; then
  # FFmpeg and its libraries come from the previous verified package, so its
  # component manifest and license files describe them.
  packaged_licenses="$packaged_app_bundle/Contents/Resources/licenses"
  if [[ -f "$packaged_licenses/BUNDLED-COMPONENTS.tsv" ]]; then
    install -m 644 "$packaged_licenses/BUNDLED-COMPONENTS.tsv" "$stage_app/Contents/Resources/licenses/BUNDLED-COMPONENTS.tsv"
    ditto "$packaged_licenses/homebrew" "$stage_app/Contents/Resources/licenses/homebrew"
  else
    echo "警告：上一版应用缺少 BUNDLED-COMPONENTS.tsv；本次包不能用于发布。" >&2
  fi
else
  "$script_dir/record-bundled-components.sh" "$stage_app" "$bundle_origins"
fi
rm -f "$bundle_origins"

xattr -cr "$stage_app"
xattr -d com.apple.FinderInfo "$stage_app" 2>/dev/null || true
# 显式由内向外签名，覆盖 Sparkle.framework 中的 Updater.app、Autoupdate、
# XPC Services，以及 Resources 下不会被 codesign --deep 自动识别的命令行工具。
while IFS= read -r candidate; do
  if file "$candidate" | grep -q "Mach-O"; then
    case "$candidate" in
      */Sparkle.framework/*)
        # Sparkle helpers follow the framework's documented per-component
        # signing sequence below; their entitlement rules are not uniform.
        continue
        ;;
      "$main_executable"|*/Contents/MacOS/*|*/Sparkle.framework/Versions/*/Sparkle)
        # codesign treats bundle executables as their enclosing bundle. Their
        # wrapper is signed in the depth-sorted pass below after inner code.
        continue
        ;;
    esac
    codesign --force \
      --sign - \
      --preserve-metadata=entitlements \
      "$candidate"
  fi
done < <(find "$stage_app/Contents" -type f)
while IFS=$'\t' read -r _depth nested_bundle; do
  [[ -n "$nested_bundle" ]] || continue
  case "$nested_bundle" in
    "$sparkle_framework"|"$sparkle_framework"/*) continue ;;
  esac
  codesign --force \
    --sign - \
    --preserve-metadata=entitlements \
    "$nested_bundle"
done < <(
  find "$stage_app/Contents" -type d \( \
    -name '*.framework' -o -name '*.xpc' -o -name '*.appex' -o \
    -name '*.app' -o -name '*.bundle' \
  \) -print \
    | awk '{ path=$0; depth=gsub("/", "/", path); print depth "\t" $0 }' \
    | sort -rn
)
# Sparkle's official manual signing order deliberately preserves entitlements
# only for Downloader.xpc. In particular, preserving Autoupdate's ad-hoc
# application-identifier would leave an identifier not owned by our signing
# identity and can make Developer ID/notarization builds invalid later.
codesign --force --sign - "$sparkle_installer"
codesign --force --sign - \
  --preserve-metadata=entitlements \
  "$sparkle_downloader"
codesign --force --sign - "$sparkle_autoupdate"
codesign --force --sign - "$sparkle_updater"
codesign --force --sign - "$sparkle_framework"
codesign --force --sign - "$stage_app"
codesign --verify --deep --strict "$stage_app"
ditto -c -k --norsrc --keepParent "$stage_app" "$stage_zip"

verify_dir="$(mktemp -d /tmp/jgv-app-verify.XXXXXX)"
ditto -x -k "$stage_zip" "$verify_dir"
codesign --verify --deep --strict "$verify_dir/$app_name"
for nested_code in \
  "$verify_dir/$app_name/Contents/Resources/jgv-cli" \
  "$verify_dir/$app_name/Contents/Resources/tools/ffmpeg" \
  "$verify_dir/$app_name/Contents/Resources/tools/ffprobe" \
  "$verify_dir/$app_name/Contents/Resources/tools/realesrgan-ncnn-vulkan" \
  "$verify_dir/$app_name/Contents/Resources/tools/rife-ncnn-vulkan"; do
  codesign --verify --strict "$nested_code"
done
env PATH="/usr/bin:/bin" "$verify_dir/$app_name/Contents/Resources/tools/ffmpeg" -version >/dev/null
env PATH="/usr/bin:/bin" "$verify_dir/$app_name/Contents/Resources/tools/ffprobe" -version >/dev/null
env PATH="/usr/bin:/bin" "$verify_dir/$app_name/Contents/Resources/jgv-cli" check
"$script_dir/verify-app-runtime.sh" "$verify_dir/$app_name"
rm -rf "$verify_dir"

previous_app_bundle="$dist_dir/JiGuang Vision.previous.app"
if [[ -d "$previous_app_bundle" ]]; then
  find "$previous_app_bundle" -depth -delete
fi
if [[ -e "$app_bundle" ]]; then
  mv "$app_bundle" "$previous_app_bundle"
  echo "上一构建已替换为单份备份：$previous_app_bundle"
elif [[ -e "$legacy_app_bundle" ]]; then
  mv "$legacy_app_bundle" "$previous_app_bundle"
  echo "旧名称应用已保留为单份备份：$previous_app_bundle"
fi
mv "$stage_app" "$app_bundle"
mv -f "$stage_zip" "$zip_bundle"
if [[ -f "$legacy_zip_bundle" ]]; then
  find "$legacy_zip_bundle" -delete
fi
rmdir "$stage_dir"

# 文稿/iCloud 等文件提供器可能在任何时刻给松散 app 重新附加 FinderInfo，
# 直接验证该路径会产生竞态。以 --noextattr 复制回 /tmp 后严格验证，既检查
# dist 中便利副本的实际代码内容，也不让文件提供器元数据污染签名检查。
xattr -cr "$app_bundle"
xattr -d com.apple.FinderInfo "$app_bundle" 2>/dev/null || true
loose_verify_dir="$(mktemp -d /tmp/jgv-loose-app-verify.XXXXXX)"
ditto --noextattr "$app_bundle" "$loose_verify_dir/$app_name"
xattr -cr "$loose_verify_dir/$app_name"
if ! codesign --verify --deep --strict "$loose_verify_dir/$app_name"; then
  rm -rf "$loose_verify_dir"
  echo "发布目录中的松散应用内容签名验证失败" >&2
  exit 1
fi
rm -rf "$loose_verify_dir"
if [[ -d "$previous_app_bundle" ]]; then
  find "$previous_app_bundle" -depth -delete
  echo "新构建验证通过；已删除上一构建备份。"
fi

echo "构建完成：$app_bundle"
echo "版本：$declared_version"
echo "可分发压缩包：$zip_bundle"
echo "ZIP 已在隔离 PATH 下通过签名与包内工具验证，松散应用也已通过无扩展属性副本复核。"
echo "提示：若项目位于 iCloud/文稿，文件提供器稍后可能给松散 app 添加 FinderInfo；分发请使用 ZIP，安装脚本会清理后重新签名。"
echo "命令行工具：$app_bundle/Contents/Resources/jgv-cli"
