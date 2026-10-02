#!/bin/bash
set -euo pipefail

fail() {
  echo "应用运行时验证失败：$1" >&2
  exit 1
}

[[ "$(uname -s)" == "Darwin" ]] || fail "只能在 macOS 上验证应用运行时"
[[ "$#" -eq 1 ]] || { echo "用法：$0 <应用.app>" >&2; exit 2; }

app_path="$1"
main_executable="$app_path/Contents/MacOS/JiGuangVisionMac"
frameworks_dir="$app_path/Contents/Frameworks"
lsregister_path="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
[[ -x "$main_executable" ]] || fail "缺少主程序：$main_executable"

unregister_temporary_app() {
  local attempt

  case "$app_path" in
    /tmp/jgv-*/*.app|/private/tmp/jgv-*/*.app) ;;
    *) return 0 ;;
  esac
  [[ -d "$app_path" && -x "$lsregister_path" ]] || return 0
  for attempt in 1 2 3; do
    "$lsregister_path" -u "$app_path" >/dev/null 2>&1 && return 0
    sleep 0.1
  done
  echo "警告：未能注销临时应用的 LaunchServices 记录：$app_path" >&2
}

sparkle_dependency="$(
  otool -L "$main_executable" \
    | awk '/@rpath\/Sparkle\.framework\// { print $1; exit }'
)"
[[ -n "$sparkle_dependency" ]] || fail "主程序没有链接 @rpath/Sparkle.framework"
sparkle_relative="${sparkle_dependency#@rpath/}"
[[ -f "$frameworks_dir/$sparkle_relative" ]] \
  || fail "Sparkle 运行时依赖没有嵌入 Contents/Frameworks：$sparkle_relative"

if ! otool -l "$main_executable" \
  | awk '/cmd LC_RPATH/{wanted=1; next} wanted && /path /{print $2; wanted=0}' \
  | grep -Fx '@executable_path/../Frameworks' >/dev/null; then
  fail "主程序缺少 @executable_path/../Frameworks 运行时搜索路径"
fi

probe_root="$(mktemp -d /tmp/jgv-launch-probe.XXXXXX)"
probe_home="$probe_root/home"
probe_log="$probe_root/launch.log"
process_id=""
mkdir -p "$probe_home"

cleanup() {
  if [[ -n "$process_id" ]] && kill -0 "$process_id" 2>/dev/null; then
    kill -TERM "$process_id" 2>/dev/null || true
    wait "$process_id" 2>/dev/null || true
  fi
  unregister_temporary_app
  if [[ "$probe_root" == /tmp/jgv-launch-probe.* && -d "$probe_root" ]]; then
    rm -rf -- "$probe_root"
  fi
}
trap cleanup EXIT

env HOME="$probe_home" PATH="/usr/bin:/bin" \
  "$main_executable" --jgv-release-launch-probe >"$probe_log" 2>&1 &
process_id="$!"

for _attempt in $(seq 1 20); do
  if ! kill -0 "$process_id" 2>/dev/null; then
    set +e
    wait "$process_id"
    process_status="$?"
    set -e
    cat "$probe_log" >&2
    fail "主程序在启动探针期间提前退出（退出码 ${process_status}）"
  fi
  sleep 0.1
done

if grep -E 'Library not loaded|dyld\[[0-9]+\]:.*(missing|not found)|Symbol not found' "$probe_log" >/dev/null; then
  cat "$probe_log" >&2
  fail "主程序启动时报告动态链接错误"
fi

kill -TERM "$process_id" 2>/dev/null || true
set +e
wait "$process_id" 2>/dev/null
set -e
process_id=""
echo "应用运行时验证通过：Sparkle 已嵌入、@rpath 可解析，主程序在隔离 HOME/PATH 下稳定启动"
