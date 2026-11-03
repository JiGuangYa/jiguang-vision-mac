#!/bin/bash
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
project_dir="$(cd "$script_dir/.." && pwd)"

fail() {
  echo "版本生成失败：$1" >&2
  exit 1
}

if [[ -n "${APP_VERSION+x}" ]]; then
  version="$APP_VERSION"
else
  tag="$(git -C "$project_dir" tag --merged HEAD --list 'v*' --sort=-version:refname \
    | awk '/^v[0-9]+\.[0-9]+\.[0-9]+$/ && !found { print; found=1 }')"
  [[ -n "$tag" ]] || fail "没有可追溯的 vX.Y.Z 标签，请设置 APP_VERSION"
  version="${tag#v}"
fi
build="${APP_BUILD-$(git -C "$project_dir" rev-list --count HEAD)}"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "版本号必须是三段式：$version"
[[ "$build" =~ ^[1-9][0-9]*$ ]] || fail "构建号必须是正整数：$build"
printf '%s\n%s\n' "$version" "$build"
