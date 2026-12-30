#!/bin/bash
# Standalone Metal check. Uses only synthetic NV12 surfaces and the MediaCore owned-buffer wrapper.
set -euo pipefail
cd "$(dirname "$0")/.."
products="${ODF_TEST_FRAMEWORKS_DIR:-$PWD/.build/Build/Products/Debug}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
xcrun clang++ -O2 -std=c++17 -fobjc-arc -I Apps/Mac/Capture -I Modules/VideoEnhancement \
    Modules/VideoEnhancement/Tests/SPFileMotionGuideTests.mm \
    -F "$products" -framework OpenDuckFrameMediaCore -Wl,-rpath,"$products" \
    -framework Foundation -framework CoreVideo -framework CoreMedia -framework Metal -o "$tmp/test"
"$tmp/test" Apps/Mac/Capture/SPFileMotionGuide.metal
