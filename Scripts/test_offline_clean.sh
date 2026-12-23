#!/bin/bash
# Runs the bundled compression model on synthetic pictures. Works without a GPU.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
SRC="$ROOT/Modules/VideoEnhancement"
source "$ROOT/Scripts/lib/offline_sources.sh"
TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT
xcrun clang++ -std=c++20 -O2 -fobjc-arc -mmacosx-version-min=14.0 -Wall -Wextra -I"$SRC/Offline" -I"$ROOT/ThirdParty/ffmpeg-min/include" \
  "$SRC/Tests/SPOfflineCleanTests.mm" "$SRC/Offline/SPOfflineClean.mm" "${OFFLINE_SOURCES[@]}" -framework Foundation -framework CoreGraphics -framework CoreVideo \
  -framework CoreMedia -framework AVFoundation -framework VideoToolbox -framework CoreML -o "$TEST_DIR/test"
"$ROOT/Scripts/compile_detail_model.sh" "$TEST_DIR"
"$TEST_DIR/test"
