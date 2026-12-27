#!/bin/bash
# Opens an owned synthetic test window with a warmup and a measured interval. Does not capture the screen.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
if [ "$#" -lt 1 ] || [ "$#" -gt 4 ]; then
  echo "usage: $0 OUTPUT.json [steady|jitter|source25|auto24|auto25|auto30|match60|match120|fast120|display58|game60|game40|game30|gamespike] [0|720] [20|90 observation-seconds]" >&2
  exit 2
fi
PROFILE="${2:-jitter}"
PROCESSING_PRESET="${3:-0}"
OBSERVATION_SECONDS="${4:-20}"
case "$OBSERVATION_SECONDS" in 20|90) ;; *) echo 'expected observation duration 20 or 90 seconds' >&2; exit 2 ;; esac
case "$PROCESSING_PRESET" in 0|720) ;; *) echo 'expected processing preset 0 or 720' >&2; exit 2 ;; esac
case "$PROFILE" in steady|jitter|source25|auto24|auto25|auto30|match60|match120|fast120|display58|game60|game40|game30|gamespike) ;; *) echo 'expected steady, jitter, source25, auto24, auto25, auto30, match60, match120, fast120, display58, game60, game40, game30 or gamespike' >&2; exit 2 ;; esac
# Compare the same moving texture with ODF_PROBE_PAN=1 on both runs.
case "${ODF_PROBE_PAN-0}:${ODF_PROBE_PREDICT-0}" in
  0:0) ;;
  1:0|0:1|1:1)
    [[ "$PROFILE" == game* ]] || { echo 'pan and prediction require game30, game40, game60 or gamespike' >&2; exit 2; } ;;
  *) echo 'expected ODF_PROBE_PAN and ODF_PROBE_PREDICT to be 0 or 1' >&2; exit 2 ;;
esac
if [[ "${ODF_PROBE_PREDICT-0}" == 1 ]]; then
  [[ "${ODF_PROBE_GAME-1}" == 1 && "${ODF_PROBE_MULTIPLIER-2}" == 2 &&
     "${ODF_PROBE_SR_INPUT-0}" == 0 && "${ODF_PROBE_ARTCNN-0}" == 0 ]] ||
    { echo 'game prediction requires latency mode, 2x and no scaling' >&2; exit 2; }
fi
if [[ "$PROFILE" == game* || "$PROFILE" == display58 ]]; then
  case "${ODF_PROBE_GAME:-1}" in 0|1) ;; *) echo 'expected ODF_PROBE_GAME=0 or 1' >&2; exit 2 ;; esac
  case "${ODF_PROBE_WIDTH:-1920}x${ODF_PROBE_HEIGHT:-1080}" in
    1920x1080|2560x1440|2940x1912|3840x2160) ;;
    *) echo 'expected 1920x1080, 2560x1440, 2940x1912 or 3840x2160' >&2; exit 2 ;;
  esac
fi
PRODUCTS="${ODF_TEST_FRAMEWORKS_DIR:-$ROOT/.build/Build/Products/Debug}"
DYLIB="${ODF_TEST_DEBUG_DYLIB:-$PRODUCTS/OpenDuckFrame.app/Contents/MacOS/OpenDuckFrame.debug.dylib}"
[ -f "$DYLIB" ] || { echo 'Build the Debug app first.' >&2; exit 2; }
TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT
PROBE="$TEST_DIR/Probe.app/Contents"
mkdir -p "$PROBE/MacOS" "$PROBE/Resources"
# Production code loads its Metal library and the animation models from the main bundle.
cp -R "$PRODUCTS/OpenDuckFrame.app/Contents/Resources/"{default.metallib,ArtCNN_C4F16.mlmodelc} "$PROBE/Resources/"
xcrun clang++ -O2 -std=c++17 -fobjc-arc -I "$ROOT/Apps/Mac/Capture" -I "$ROOT/Modules/VideoEnhancement" \
  "$ROOT/Modules/VideoEnhancement/Tests/SPAppleLivePresentationProbe.mm" \
  -framework AppKit -framework CoreVideo -framework CoreMedia -framework QuartzCore \
  -Wl,-rpath,"$PRODUCTS" -o "$PROBE/MacOS/probe"
"$PROBE/MacOS/probe" "$DYLIB" "$1" "$PROFILE" "$PROCESSING_PRESET" "$OBSERVATION_SECONDS"
