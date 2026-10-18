#!/bin/bash
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
test_dir="$(mktemp -d /tmp/jgv-fast-photo-download-test.XXXXXX)"
trap 'rm -rf -- "$test_dir"' EXIT

fail() {
  echo "照片快速下载离线自检失败：$1" >&2
  exit 1
}

# Load only the arrays and function declarations, never the setup workflow.
awk '/^fast_photo_files=/{copy=1} /^if fast_photo_models_ready; then/{exit} copy' \
  "$script_dir/setup-macos.sh" > "$test_dir/functions.sh"
source "$test_dir/functions.sh"
declare -F fetch_fast_photo_models >/dev/null || fail "没有找到待测下载函数"

# Routing fixtures replace transport and payload validation; no vendor weights,
# real GitHub credentials, or network are used by this test.
fast_photo_models_ready() {
  local model_file
  for model_file in "${fast_photo_files[@]}"; do
    [[ "$(cat "$1/$model_file")" == "fixture:$model_file" ]] || return 1
  done
}

gh() {
  [[ "$*" == 'auth token' ]] || fail "gh 调用参数错误"
  echo called >> "$test_dir/gh-calls"
  echo offline-gh-token
  if [[ "$gh_succeeds" != 1 ]]; then
    echo '模拟鉴权失败' >&2
    return 1
  fi
}

curl() {
  local url="" destination="" authorization="" accept=""
  while [[ "$#" -gt 0 ]]; do
    case "$1" in
      --output) destination="$2"; shift 2 ;;
      -H)
        case "$2" in
          'Authorization: Bearer '*) authorization="${2#Authorization: Bearer }" ;;
          'Accept: '*) accept="${2#Accept: }" ;;
        esac
        shift 2 ;;
      https://*) url="$1"; shift ;;
      *) shift ;;
    esac
  done
  [[ "$authorization" == "$expected_token" ]] || fail "鉴权来源不符合预期"
  if /usr/bin/env | grep -q '^download_token='; then fail "函数导出了本地 token"; fi
  echo called >> "$test_dir/curl-calls"
  if [[ "$curl_succeeds" != 1 ]]; then return 22; fi
  if [[ "$url" == 'https://api.github.com/repos/JiGuangYa/jiguang-vision-mac/releases/tags/model-assets-v1' ]]; then
    [[ -n "$expected_token" && "$accept" == application/vnd.github+json ]] || fail "Release API 头部错误"
    cat > "$destination" <<'JSON'
{"assets":[{"name":"unrelated","id":99},{"name":"realesrgan-x2plus.bin","id":100},{"name":"realesrgan-x2plus.param","id":101},{"name":"realesr-general-wdn-x4v3.bin","id":102},{"name":"realesr-general-wdn-x4v3.param","id":103}]}
JSON
  elif [[ "$url" == https://api.github.com/repos/JiGuangYa/jiguang-vision-mac/releases/assets/* ]]; then
    [[ -n "$expected_token" && "$accept" == application/octet-stream ]] || fail "资产 API 头部错误"
    local index=$((${url##*/} - 100))
    [[ "$index" -ge 0 && "$index" -lt 4 ]] || fail "资产 ID 错误"
    printf 'fixture:%s\n' "${fast_photo_files[$index]}" > "$destination"
  else
    [[ -z "$expected_token" && -z "$accept" ]] || fail "公开地址携带了鉴权头部"
    [[ "$url" == https://github.com/JiGuangYa/jiguang-vision-mac/releases/download/model-assets-v1/* ]] || fail "下载地址错误"
    printf 'fixture:%s\n' "${url##*/}" > "$destination"
  fi
}

for scenario in gh-token environment-token gh-failed gh-unavailable download-failed; do
  destination="$test_dir/$scenario"
  mkdir -p "$destination"
  : > "$test_dir/gh-calls"
  : > "$test_dir/curl-calls"
  unset GH_TOKEN
  gh_succeeds=1
  curl_succeeds=1
  expected_token=offline-gh-token
  expected_gh_calls=1
  expected_curl_calls=5
  case "$scenario" in
    environment-token)
      export GH_TOKEN=offline-environment-token
      expected_token="$GH_TOKEN"
      expected_gh_calls=0 ;;
    gh-failed)
      gh_succeeds=0
      expected_token=""
      expected_curl_calls=4 ;;
    gh-unavailable|download-failed)
      unset -f gh
      PATH=/usr/bin:/bin
      command -v gh >/dev/null 2>&1 && fail "无 gh 场景仍能找到 gh"
      expected_token=""
      expected_gh_calls=0
      expected_curl_calls=4
      if [[ "$scenario" == download-failed ]]; then
        curl_succeeds=0
        expected_curl_calls=1
      fi ;;
  esac
  status=0
  fetch_fast_photo_models "$destination" > "$test_dir/captured-log" 2>&1 || status=$?
  if [[ "$scenario" == download-failed ]]; then
    [[ "$status" -ne 0 ]] || fail "下载失败没有返回失败状态"
  else
    [[ "$status" -eq 0 ]] || fail "$scenario 下载失败"
  fi
  [[ "$(wc -l < "$test_dir/gh-calls" | tr -d ' ')" == "$expected_gh_calls" ]] || fail "$scenario gh 调用次数错误"
  [[ "$(wc -l < "$test_dir/curl-calls" | tr -d ' ')" == "$expected_curl_calls" ]] || fail "$scenario curl 调用次数错误"
  [[ -z "${download_token+x}" ]] || fail "本地 token 泄漏到函数外"
  if [[ "$scenario" != environment-token ]]; then
    [[ -z "${GH_TOKEN+x}" ]] || fail "函数修改了 GH_TOKEN"
  fi
  [[ ! -s "$test_dir/captured-log" ]] || fail "$scenario 输出了不应记录的鉴权内容"
  echo "通过：$scenario"
done
