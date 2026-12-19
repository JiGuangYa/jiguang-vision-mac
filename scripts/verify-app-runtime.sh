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
lsregister_path="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
[[ -x "$main_executable" ]] || fail "缺少主程序：$main_executable"

unregister_temporary_app() {
  case "$app_path" in
    /tmp/jgv-*/*.app|/private/tmp/jgv-*/*.app) ;;
    *) return 0 ;;
  esac
  [[ -d "$app_path" && -x "$lsregister_path" ]] || return 0
  # The probe exits before AppKit starts, so the temporary copy is normally
  # never registered and lsregister -u fails. Unregister only as a precaution.
  "$lsregister_path" -u "$app_path" >/dev/null 2>&1 || true
}

probe_parent="${TMPDIR:-/tmp}"
probe_root="$(mktemp -d "$probe_parent/jgv-launch-probe.XXXXXX")"
probe_home="$probe_root/home"
probe_tmp="$probe_root/tmp"
probe_stdout="$probe_root/stdout.log"
probe_stderr="$probe_root/stderr.log"
process_id=""

cleanup() {
  if [[ -n "$process_id" ]] && kill -0 "$process_id" 2>/dev/null; then
    # A stuck probe must not make cleanup wait indefinitely.
    kill -KILL "$process_id" 2>/dev/null || true
    wait "$process_id" 2>/dev/null || true
  fi
  unregister_temporary_app
  if [[ "$probe_root" == "$probe_parent"/jgv-launch-probe.* && -d "$probe_root" ]]; then
    rm -rf -- "$probe_root"
  fi
}
trap cleanup EXIT
mkdir -p "$probe_home" "$probe_tmp"

env -i HOME="$probe_home" CFFIXED_USER_HOME="$probe_home" TMPDIR="$probe_tmp/" \
  CFPREFERENCES_AVOID_DAEMON=1 PATH="/usr/bin:/bin" JGV_DISABLE_UPDATES=1 \
  "$main_executable" --jgv-release-launch-probe >"$probe_stdout" 2>"$probe_stderr" &
process_id="$!"

for _attempt in $(seq 1 100); do
  kill -0 "$process_id" 2>/dev/null || break
  sleep 0.1
done

if kill -0 "$process_id" 2>/dev/null; then
  cat "$probe_stdout" "$probe_stderr" >&2
  fail "主程序启动探针超时"
fi
process_status=0
wait "$process_id" || process_status="$?"
process_id=""

if grep -E 'Library not loaded|dyld\[[0-9]+\]:.*(missing|not found)|Symbol not found' "$probe_stdout" "$probe_stderr" >/dev/null; then
  cat "$probe_stdout" "$probe_stderr" >&2
  fail "主程序启动时报告动态链接错误"
fi
if [[ "$process_status" -ne 0 ]]; then
  cat "$probe_stdout" "$probe_stderr" >&2
  fail "主程序启动探针失败（退出码 ${process_status}）"
fi
if ! grep -Fxq 'JGV_RELEASE_LAUNCH_PROBE_OK' "$probe_stdout"; then
  cat "$probe_stdout" "$probe_stderr" >&2
  fail "主程序未输出启动探针标记"
fi
echo "应用运行时验证通过：无界面启动探针已在隔离环境中正常退出（JGV_RELEASE_LAUNCH_PROBE_OK）"
