#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT
xcrun clang++ -std=c++20 -fobjc-arc -mmacosx-version-min=14.0 -Wall -Wextra \
  "$ROOT/Modules/VideoEnhancement/Tests/SPOfflineRenderPolicyTests.mm" \
  -framework Foundation -framework AVFoundation -framework CoreMedia -framework CoreGraphics -framework CoreVideo -o "$TEST_DIR/test"
"$TEST_DIR/test" "$TEST_DIR"
