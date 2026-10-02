#!/bin/bash
set -euo pipefail

# An optional fresh output directory retains rendered evidence. Otherwise all
# generated pixels and the test executable are removed with this owned root.
script_dir="$(cd "$(dirname "$0")" && pwd)"
project_dir="$(cd "$script_dir/.." && pwd)"
test_root="$(mktemp -d /tmp/jgv-preview-compositing.XXXXXX)"
trap 'rm -rf "$test_root"' EXIT

xcrun swiftc -swift-version 5 -strict-concurrency=complete -warnings-as-errors -parse-as-library \
  "$project_dir/Sources/JiGuangVisionMac/PreviewImageSurface.swift" \
  "$script_dir/preview-compositing-tests.swift" -o "$test_root/preview-compositing-tests"
"$test_root/preview-compositing-tests" "${1:-$test_root/rendered}"
