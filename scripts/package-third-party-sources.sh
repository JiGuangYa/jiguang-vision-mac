#!/bin/bash
set -euo pipefail

# Packages the Corresponding Source of the copyleft components bundled with
# the app: FFmpeg (built with --enable-gpl --enable-version3) and every GPL,
# LGPL or MPL library it loads. For each Homebrew formula listed in the app's
# licenses/BUNDLED-COMPONENTS.tsv it collects, from the keg that was bundled:
#   - the upstream source archive (verified against the keg's SBOM SHA-256),
#     or a `git archive` of the recorded revision;
#   - the exact Homebrew recipe used to build it (.brew/<formula>.rb), which
#     holds the configure flags, and its INSTALL_RECEIPT.json;
#   - every patch and resource the recipe downloads, verified by SHA-256.
# Run it on the machine that built the app, with the same Homebrew kegs.
#
# 用法：package-third-party-sources.sh [--check] <应用包> [输出 .tar.gz]
#   --check  只核对每个组件的 keg、构建配方与源代码地址，不下载。

check_only=0
if [[ "${1:-}" == "--check" ]]; then
  check_only=1
  shift
fi
if [[ "$#" -lt 1 || ( "$check_only" == "0" && "$#" -ne 2 ) ]]; then
  echo "用法：$0 [--check] <应用包> [输出 .tar.gz]" >&2
  exit 2
fi

app="$1"
output="${2:-}"
manifest="$app/Contents/Resources/licenses/BUNDLED-COMPONENTS.tsv"
[[ -f "$manifest" ]] || { echo "应用缺少组件清单：$manifest" >&2; exit 1; }
cellar="$(brew --cellar 2>/dev/null || echo /opt/homebrew/Cellar)"
app_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")"

fail() {
  echo "第三方源代码打包失败：$*" >&2
  exit 1
}

sbom_value() {
  plutil -extract "$2" raw -o - "$1" 2>/dev/null || true
}

# One line per copyleft formula: formula, keg version, license, source URL.
components="$(
  awk -F'\t' 'NR > 1 && !seen[$2]++ && ($2 == "ffmpeg" || $4 ~ /GPL|MPL|EPL|CDDL|NOASSERTION/) {
    printf "%s\t%s\t%s\t%s\n", $2, $3, $4, $5
  }' "$manifest"
)"
[[ -n "$components" ]] || fail "清单中没有需要提供源代码的组件"

# Prints "kind<TAB>url<TAB>sha256" for every patch and resource block of a
# Homebrew recipe, including ones nested in on_macos/on_arm blocks.
recipe_downloads() {
  awk '
    function trim(text) { sub(/^[ \t]+/, "", text); sub(/[ \t]+$/, "", text); return text }
    {
      line = trim($0)
      sub(/[ \t]+#.*$/, "", line)
      if (line ~ /(^| )do( \|[^|]*\|)?$/) {
        depth++
        kind[depth] = (line ~ /^patch( |$)/) ? "patch" : (line ~ /^resource /) ? "resource" : kind[depth - 1]
        url[depth] = ""; sha[depth] = ""
        next
      }
      if (line == "end" && depth > 0) {
        if ((kind[depth] == "patch" || kind[depth] == "resource") && url[depth] != "" && kind[depth - 1] == "") {
          printf "%s\t%s\t%s\n", kind[depth], url[depth], sha[depth]
        }
        depth--
        next
      }
      if (depth > 0 && (kind[depth] == "patch" || kind[depth] == "resource")) {
        if (match(line, /^url "[^"]+"/)) { url[depth] = substr(line, 6, RLENGTH - 6) }
        if (match(line, /^sha256 "[0-9a-f]+"/)) { sha[depth] = substr(line, 9, RLENGTH - 9) }
      }
    }
  ' "$1"
}

# The stable git revision of a recipe whose source is a git repository.
recipe_git_revision() {
  awk '
    /^  url "[^"]+\.git"/ { want = 1 }
    want && match($0, /revision: "[0-9a-f]+"/) { print substr($0, RSTART + 11, RLENGTH - 12); exit }
    want && /^  [a-z_]+ / && !/^  url / && !/revision:/ && !/tag:/ { want = 0 }
  ' "$1"
}

download_verified() {
  local url="$1" expected="$2" destination="$3"
  curl --http1.1 -L --fail --retry 5 --retry-all-errors --silent --show-error \
    "$url" --output "$destination" || fail "无法下载 $url"
  if [[ -n "$expected" ]]; then
    local actual
    actual="$(shasum -a 256 "$destination" | awk '{print $1}')"
    [[ "$actual" == "$expected" ]] || fail "$url 的 SHA-256 不匹配：$actual，预期 $expected"
  fi
}

work=""
if [[ "$check_only" == "0" ]]; then
  work="$(mktemp -d /tmp/jgv-third-party-sources.XXXXXX)"
  trap 'rm -rf "$work"' EXIT
  root_name="JiGuang-Vision-${app_version}-third-party-sources"
  root="$work/$root_name"
  mkdir -p "$root"
  install -m 644 "$manifest" "$root/BUNDLED-COMPONENTS.tsv"
  printf 'formula\tversion\tlicense\tsource\tfile\tsha256\n' > "$root/SOURCES.tsv"
fi

count=0
while IFS=$'\t' read -r formula version license source; do
  keg="$cellar/$formula/$version"
  recipe="$keg/.brew/$formula.rb"
  [[ -d "$keg" ]] || fail "$formula $version 的 keg 不存在：请在构建应用的同一环境中运行"
  [[ -f "$recipe" ]] || fail "$formula $version 缺少构建配方：$recipe"
  [[ "$source" == https://* ]] || fail "$formula 没有可下载的源代码地址：$source"
  revision=""
  if [[ "$source" == *.git ]]; then
    revision="$(recipe_git_revision "$recipe")"
    [[ -n "$revision" ]] || fail "$formula 的 git 源缺少固定 revision"
  fi
  count=$((count + 1))
  [[ "$check_only" == "1" ]] && continue

  directory="$root/$formula"
  mkdir -p "$directory"
  install -m 644 "$recipe" "$directory/$formula.rb"
  [[ -f "$keg/INSTALL_RECEIPT.json" ]] && install -m 644 "$keg/INSTALL_RECEIPT.json" "$directory/INSTALL_RECEIPT.json"
  if [[ -n "$revision" ]]; then
    archive_name="$formula-$revision.tar.gz"
    clone="$work/clone-$formula"
    git init --quiet "$clone"
    if ! git -C "$clone" fetch --quiet --depth 1 "$source" "$revision" 2>/dev/null; then
      git -C "$clone" fetch --quiet "$source" || fail "无法获取 $source"
    fi
    git -C "$clone" archive --format=tar.gz --prefix="$formula-$revision/" "$revision" > "$directory/$archive_name" \
      || fail "$formula 无法导出 revision $revision"
    rm -rf "$clone"
  else
    expected="$(sbom_value "$keg/sbom.spdx.json" packages.0.checksums.0.checksumValue)"
    archive_name="$(basename "${source%%\?*}")"
    download_verified "$source" "$expected" "$directory/$archive_name"
  fi
  source_label="$source"
  [[ -z "$revision" ]] || source_label="$source@$revision"
  printf '%s\t%s\t%s\t%s\t%s/%s\t%s\n' "$formula" "$version" "$license" "$source_label" \
    "$formula" "$archive_name" "$(shasum -a 256 "$directory/$archive_name" | awk '{print $1}')" >> "$root/SOURCES.tsv"

  while IFS=$'\t' read -r kind url sha256; do
    [[ -n "$url" ]] || continue
    mkdir -p "$directory/${kind}es"
    name="$(basename "${url%%\?*}")"
    [[ -n "$name" && "$name" != "/" ]] || name="$kind-$sha256"
    download_verified "$url" "$sha256" "$directory/${kind}es/$name"
  done < <(recipe_downloads "$recipe")
done <<< "$components"

if [[ "$check_only" == "1" ]]; then
  echo "第三方源代码核对通过：$count 个 GPL/LGPL/MPL 组件均有对应 keg、构建配方与源代码地址。"
  exit 0
fi

cat > "$root/README.md" <<README
# JiGuang Vision $app_version 第三方组件源代码 / Third-party sources

JiGuang Vision 以独立程序方式调用随附的 FFmpeg。随附的 FFmpeg 由 Homebrew 构建，
启用了 \`--enable-gpl --enable-version3\`，因此整体按 GPL-3.0-or-later 分发。
本包提供随应用分发的全部 GPL、LGPL 与 MPL 组件的对应源代码：

- 每个目录对应一个 Homebrew 包，包含上游源代码（已按 Homebrew SBOM 中的 SHA-256 校验）、
  构建所用的 Homebrew 配方（\`<包名>.rb\`，含 configure 参数）、安装回执，
  以及配方下载的补丁和附加资源。
- \`SOURCES.tsv\` 列出每个包的版本、许可证、来源与归档 SHA-256。
- \`BUNDLED-COMPONENTS.tsv\` 列出应用内每个二进制文件对应的包；
  许可证全文位于应用的 \`Contents/Resources/licenses/homebrew/\`。

The bundled FFmpeg is a Homebrew build configured with --enable-gpl and
--enable-version3 and is distributed under GPL-3.0-or-later. JiGuang Vision
runs it as a separate program. This archive holds the Corresponding Source of
every GPL, LGPL and MPL component shipped with the app: upstream sources
(verified against the SHA-256 in Homebrew's SBOM), the exact Homebrew recipes
used to build them (including configure flags), and the patches and resources
those recipes download. To rebuild a component, install the recipe with
\`brew install --build-from-source ./<formula>.rb\`.
README

mkdir -p "$(dirname "$output")"
tar -czf "$output" -C "$work" "$root_name"
shasum -a 256 "$output" | awk -v name="$(basename "$output")" '{print $1 "  " name}' > "$output.sha256"
echo "第三方源代码已打包：$output（$count 个组件，$(du -h "$output" | awk '{print $1}')）"
