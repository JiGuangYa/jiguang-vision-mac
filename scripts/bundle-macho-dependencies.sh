#!/bin/bash
set -euo pipefail

if [[ "$#" -lt 2 ]]; then
  echo "用法：$0 <Frameworks 目录> <Mach-O 文件>..." >&2
  exit 2
fi

frameworks_dir="$1"
shift
mkdir -p "$frameworks_dir"

work_dir="$(mktemp -d /tmp/jgv-dylib-bundle.XXXXXX)"
queue_file="$work_dir/queue"
seen_file="$work_dir/seen"
: > "$queue_file"
: > "$seen_file"
trap 'rm -rf "$work_dir"' EXIT

for binary in "$@"; do
  if [[ ! -f "$binary" ]]; then
    echo "待打包的 Mach-O 文件不存在：$binary" >&2
    exit 1
  fi
  printf '%s\t%s\n' "$binary" "$binary" >> "$queue_file"
done

resolve_dependency() {
  local dependency="$1"
  local owner="$2"
  local candidate=""

  case "$dependency" in
    /System/Library/*|/usr/lib/*)
      return 1
      ;;
    @rpath/*)
      candidate="$(dirname "$owner")/${dependency#@rpath/}"
      if [[ -e "$candidate" ]]; then
        printf '%s\n' "$candidate"
        return 0
      fi
      candidate="/opt/homebrew/lib/${dependency#@rpath/}"
      if [[ -e "$candidate" ]]; then
        printf '%s\n' "$candidate"
        return 0
      fi
      ;;
    @loader_path/*)
      candidate="$(dirname "$owner")/${dependency#@loader_path/}"
      if [[ -e "$candidate" ]]; then
        printf '%s\n' "$candidate"
        return 0
      fi
      ;;
    @executable_path/*)
      return 1
      ;;
    /*)
      if [[ -e "$dependency" ]]; then
        printf '%s\n' "$dependency"
        return 0
      fi
      ;;
  esac

  echo "无法解析动态库：${dependency}（引用者：${owner}）" >&2
  return 2
}

while IFS=$'\t' read -r original target; do
  [[ -n "$target" ]] || continue
  if grep -Fqx "$target" "$seen_file"; then
    continue
  fi
  printf '%s\n' "$target" >> "$seen_file"
  # Homebrew 瓶装二进制通常自带签名；路径重写前移除，最终由应用统一重签。
  codesign --remove-signature "$target" 2>/dev/null || true

  target_basename="$(basename "$target")"
  while IFS= read -r dependency; do
    [[ -n "$dependency" ]] || continue
    dependency_basename="$(basename "$dependency")"

    # otool 会把动态库自身的 install name 列为第一项，它不是外部依赖。
    if [[ "$target" == "$frameworks_dir/"* && "$dependency_basename" == "$target_basename" ]]; then
      continue
    fi

    resolved=""
    if resolved="$(resolve_dependency "$dependency" "$original")"; then
      :
    else
      status="$?"
      if [[ "$status" -eq 1 ]]; then
        continue
      fi
      exit "$status"
    fi

    bundled="$frameworks_dir/$dependency_basename"
    if [[ ! -f "$bundled" ]]; then
      install -m 755 "$resolved" "$bundled"
      printf '%s\t%s\n' "$resolved" "$bundled" >> "$queue_file"
      # 记录来源，供许可证清单与对应源代码打包使用。
      if [[ -n "${JGV_BUNDLE_ORIGINS:-}" ]]; then
        printf 'Contents/Frameworks/%s\t%s\n' "$dependency_basename" "$resolved" >> "$JGV_BUNDLE_ORIGINS"
      fi
    fi

    if [[ "$target" == "$frameworks_dir/"* ]]; then
      replacement="@loader_path/$dependency_basename"
    else
      replacement="@executable_path/../../Frameworks/$dependency_basename"
    fi
    install_name_tool -change "$dependency" "$replacement" "$target"
  done < <(otool -L "$original" | awk '/^\t/{print $1}' | sort -u)

  if [[ "$target" == "$frameworks_dir/"* ]]; then
    install_name_tool -id "@rpath/$target_basename" "$target"
  fi
done < "$queue_file"

echo "已打包 $(find "$frameworks_dir" -maxdepth 1 -type f | wc -l | tr -d ' ') 个动态库。"
