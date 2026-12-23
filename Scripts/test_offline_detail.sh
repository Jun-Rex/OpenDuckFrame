#!/bin/bash
# Compares P010 conversion with VideoToolbox and checks the bundled ArtCNN on synthetic frames.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
SRC="$ROOT/Modules/VideoEnhancement"
TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT
xcrun clang++ -std=c++20 -O2 -fobjc-arc -mmacosx-version-min=14.0 -Wall -Wextra \
  "$SRC/Offline/SPOfflineDetail.mm" "$SRC/Tests/SPOfflineDetailReference.mm" \
  "$SRC/Tests/SPOfflineDetailTests.mm" -framework Foundation -framework VideoToolbox \
  -framework CoreGraphics -framework CoreMedia -framework CoreVideo -framework Accelerate -framework Metal -framework CoreML -o "$TEST_DIR/test"
"$ROOT/Scripts/compile_detail_model.sh" "$TEST_DIR"
"$TEST_DIR/test"
