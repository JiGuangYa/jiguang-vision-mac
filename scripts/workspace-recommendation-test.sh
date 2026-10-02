#!/bin/bash
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
project_dir="$(cd "$script_dir/.." && pwd)"
test_root="$(mktemp -d /tmp/jgv-workspace-recommendation.XXXXXX)"
trap 'rm -rf "$test_root"' EXIT

# Compile the production Core analyzer; no synthetic classifier or UI hooks.
xcrun swiftc -swift-version 5 -strict-concurrency=complete -warnings-as-errors \
  -package-name JiGuangVisionMac \
  -emit-library -emit-module -module-name JiGuangVisionCore \
  "$project_dir"/Sources/JiGuangVisionCore/*.swift \
  -emit-module-path "$test_root/JiGuangVisionCore.swiftmodule" \
  -o "$test_root/libJiGuangVisionCore.dylib"
xcrun swiftc -swift-version 5 -strict-concurrency=complete -warnings-as-errors -parse-as-library \
  -I "$test_root" -L "$test_root" -lJiGuangVisionCore -Xlinker -rpath -Xlinker "$test_root" \
  "$project_dir/Sources/JiGuangVisionMac/WorkspaceMediaLoader.swift" \
  "$project_dir/Sources/JiGuangVisionMac/WorkspaceRecommendationService.swift" \
  "$script_dir/workspace-recommendation-tests.swift" -o "$test_root/workspace-recommendation-tests"
TMPDIR="$test_root" "$test_root/workspace-recommendation-tests"
