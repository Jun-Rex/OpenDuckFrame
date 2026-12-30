#!/bin/bash
# Standalone Apple low-latency file probe. Requires VT interpolation, no app build.
# ODF_TEST_DETAIL_SCROLL=1 checks all pixels of the 8-bit scroll against its reference.
# ODF_TEST_DETAIL_25=1 checks 25 to 60 Hz and native edges for 125 pairs.
# ODF_TEST_DETAIL_2X=1 checks all 121 original buffers and 120 midpoints at 48 Hz.
# ODF_TEST_DETAIL_BUSY_START=1 requires an overloaded 120 Hz preflight
# and checks the temporary 48 Hz cadence, not a 120 Hz pass.
# ODF_TEST_DETAIL_BUSY_RETRY=1 extends that overloaded 120 Hz case past
# the first retry. Require all 361 originals and 360 midpoints on time.
# ODF_TEST_MAIN10_SDR=1 checks the static 10-bit ramp on every emitted picture.
# ODF_TEST_SMOOTHNESS_FIRST=1 allows fitted inference. Combine with ODF_TEST_DETAIL_SCROLL
# to require pixel-exact full-size scrolls in that mode. All fixed-rate tests
# still require zero missing, repeated, off-grid or late slots.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
media=Modules/VideoEnhancement
bridge=Modules/MediaCore/Bridge
capture=Apps/Mac/Capture
xcrun clang++ -std=c++17 -O2 -fobjc-arc -Wno-deprecated-declarations -Wno-nullability-completeness \
    -I "$media" -I "$bridge" -I Modules/MediaCore/Core -I "$capture" -I ThirdParty/ffmpeg-min/include \
    "$media/SPFrameBudgetGenerator.mm" "$media/SPFrameBudgetMetal.mm" "$media/SPFRCEngine.mm" \
    "$bridge/SPPlanarPixelFormat.mm" "$capture/SPLowLatencyEngine.mm" "$capture/SPFileLowLatencyEngine.mm" \
    "$media/Tests/SPFileLowLatencyDisplayTests.mm" -framework Foundation -framework CoreGraphics \
    -framework CoreMedia -framework CoreVideo -framework Metal -framework VideoToolbox -framework Accelerate \
    -framework IOSurface -framework ImageIO -o "$tmp/test"
"$tmp/test"
