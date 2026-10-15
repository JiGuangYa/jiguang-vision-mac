#!/bin/bash
set -euo pipefail

# Records the Homebrew formula and keg version behind every bundled FFmpeg
# binary and dynamic library, and ships each formula's license files. The
# manifest lets package-third-party-sources.sh collect the exact sources of
# the copyleft (GPL/LGPL) components that are distributed with the app.

if [[ "$#" -ne 2 ]]; then
  echo "用法：$0 <应用包> <来源清单（应用内路径<TAB>原始路径）>" >&2
  exit 2
fi

app="$1"
origins="$2"
licenses_dir="$app/Contents/Resources/licenses"
manifest="$licenses_dir/BUNDLED-COMPONENTS.tsv"
cellar="$(brew --cellar 2>/dev/null || echo /opt/homebrew/Cellar)"
mkdir -p "$licenses_dir/homebrew"

sbom_value() {
  plutil -extract "$2" raw -o - "$1" 2>/dev/null || true
}

# Some kegs ship no license file. Take the license texts from the formula's
# source archive instead, verified against the SHA-256 in the keg's SBOM.
extract_source_licenses() {
  local url="$1" sha256="$2" destination="$3"
  [[ "$url" == https://* && "$url" != *.git && -n "$sha256" ]] || return 1
  local work
  work="$(mktemp -d /tmp/jgv-license-source.XXXXXX)"
  local archive="$work/source"
  if curl --http1.1 -L --fail --retry 3 --silent --show-error "$url" --output "$archive" \
    && [[ "$(shasum -a 256 "$archive" | awk '{print $1}')" == "$sha256" ]]; then
    # Top-level license files, plus a REUSE-style LICENSES/ folder that
    # such files may link into.
    tar -tf "$archive" \
      | awk -F/ '(NF <= 2 && tolower($NF) ~ /(licen[cs]e|copying|copyright|notice)/ && tolower($NF) !~ /\.(c|h|cc|cpp|py|sh|m4|in|am|cmake|rs|go|js)$/) || (NF == 3 && $2 == "LICENSES" && $3 != "")' \
      > "$work/members" || true
    if [[ -s "$work/members" ]]; then
      mkdir -p "$work/unpacked"
      tar -xf "$archive" -C "$work/unpacked" -T "$work/members"
      for top in "$work/unpacked"/*/; do
        for item in "$top"* "$top"LICENSES; do
          [[ -e "$item" ]] || continue
          cp -RL "$item" "$destination/"
        done
      done
      chmod -R u+w,go-w "$destination"
    fi
  fi
  rm -rf "$work"
  [[ -n "$(ls -A "$destination")" ]]
}

printf 'file\tformula\tversion\tlicense\tsource\n' > "$manifest"
while IFS=$'\t' read -r bundled original; do
  [[ -n "$bundled" ]] || continue
  real="$(realpath "$original")"
  case "$real" in
    "$cellar"/*) ;;
    *)
      echo "无法确认打包组件的 Homebrew 来源：$bundled ← $real" >&2
      exit 1
      ;;
  esac
  rest="${real#"$cellar"/}"
  formula="${rest%%/*}"
  rest="${rest#*/}"
  version="${rest%%/*}"
  keg="$cellar/$formula/$version"

  license=""
  source=""
  source_sha256=""
  sbom="$keg/sbom.spdx.json"
  if [[ -f "$sbom" ]]; then
    count="$(sbom_value "$sbom" packages)"
    for ((index = 0; index < ${count:-0}; index++)); do
      if [[ "$(sbom_value "$sbom" "packages.$index.name")" == "$formula" ]]; then
        license="$(sbom_value "$sbom" "packages.$index.licenseConcluded")"
        source="$(sbom_value "$sbom" "packages.$index.downloadLocation")"
        source_sha256="$(sbom_value "$sbom" "packages.$index.checksums.0.checksumValue")"
        break
      fi
    done
  fi
  printf '%s\t%s\t%s\t%s\t%s\n' \
    "$bundled" "$formula" "$version" "${license:-NOASSERTION}" "${source:-NOASSERTION}" >> "$manifest"

  destination="$licenses_dir/homebrew/$formula"
  if [[ ! -d "$destination" ]]; then
    mkdir -p "$destination"
    find "$keg" -maxdepth 1 -type f \( \
      -iname 'LICENSE*' -o -iname 'LICENCE*' -o -iname 'COPYING*' -o \
      -iname 'COPYRIGHT*' -o -iname 'NOTICE*' -o -iname 'AUTHORS*' \) \
      -exec install -m 644 {} "$destination/" \;
    if [[ -z "$(ls -A "$destination")" ]] \
      && ! extract_source_licenses "$source" "$source_sha256" "$destination"; then
      echo "警告：$formula 没有可附带的许可证文件，已写入说明。" >&2
      printf '%s %s\nSPDX: %s\n源代码：%s\n该 Homebrew 包没有附带单独的许可证文件；许可证全文见上述源代码。\n' \
        "$formula" "$version" "${license:-NOASSERTION}" "${source:-NOASSERTION}" > "$destination/LICENSE-NOTE.txt"
    fi
  fi
done < "$origins"

echo "已记录 $(($(wc -l < "$manifest") - 1)) 个打包组件，来自 $(ls "$licenses_dir/homebrew" | wc -l | tr -d ' ') 个 Homebrew 包。"
