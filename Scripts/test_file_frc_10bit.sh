#!/bin/bash
# Synthetic P010 frames through the packaged FRC and Lanczos implementations.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
PRODUCTS="${ODF_TEST_FRAMEWORKS_DIR:-$ROOT/.build/Build/Products/Debug}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
xcrun clang++ -std=c++17 -fobjc-arc -Wno-nullability-completeness -I "$ROOT/Modules/VideoEnhancement" \
  "$ROOT/Modules/VideoEnhancement/Tests/SPFileFRC10Tests.mm" -F "$PRODUCTS" \
  -framework OpenDuckFrameMediaCore -framework Foundation -framework CoreVideo -framework Metal \
  -Wl,-rpath,"$PRODUCTS" -o "$tmp/test"
"$tmp/test"
