#!/bin/bash
# Opens an owned synthetic test window with a warmup and a measured interval. Does not capture the screen.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
if [ "$#" -lt 1 ] || [ "$#" -gt 4 ]; then
  echo "usage: $0 OUTPUT.json [steady|jitter|source25|auto24|auto25|auto30|match60|match120|fast120|display58|game90|game60|game40|game30|game20|game15|gamespike|gamecycle] [0|720] [20|90 observation-seconds]" >&2
  exit 2
fi
PROFILE="${2:-jitter}"
PROCESSING_PRESET="${3:-0}"
OBSERVATION_SECONDS="${4:-20}"
case "$OBSERVATION_SECONDS" in 20|90) ;; *) echo 'expected observation duration 20 or 90 seconds' >&2; exit 2 ;; esac
case "$PROCESSING_PRESET" in 0|720) ;; *) echo 'expected processing preset 0 or 720' >&2; exit 2 ;; esac
case "$PROFILE" in steady|jitter|source25|auto24|auto25|auto30|match60|match120|fast120|display58|game90|game60|game40|game30|game20|game15|gamespike|gamecycle) ;; *) echo 'expected steady, jitter, source25, auto24, auto25, auto30, match60, match120, fast120, display58, game90, game60, game40, game30, game20, game15, gamespike or gamecycle' >&2; exit 2 ;; esac
# Hold the moving input and output size fixed while testing MetalFX alone.
case "${ODF_PROBE_SCALE_ONLY:-0}" in
  0) ;;
  1) [[ "$PROFILE" =~ ^game(20|30|60)$ && "${ODF_PROBE_SPATIAL:-}" == metalfx &&
       "${ODF_PROBE_SR_INPUT:-0}" == 0 && "${ODF_PROBE_PREDICTION_PERCENT:-0}" == 0 &&
       "${ODF_PROBE_PREDICT:-0}${ODF_PROBE_ADAPTIVE:-0}${ODF_PROBE_AUTOPREDICT:-0}${ODF_PROBE_NEURAL:-0}" == 0000 ]] ||
       { echo 'scaling only requires game20/30/60 with full input, MetalFX and no prediction or adaptive rate' >&2; exit 2; } ;;
  *) echo 'expected ODF_PROBE_SCALE_ONLY=0 or 1' >&2; exit 2 ;;
esac
# Adaptive rate uses the live game's timestamps, not the movie detector.
case "${ODF_PROBE_ADAPTIVE:-0}:${ODF_PROBE_AUTOPREDICT:-0}:${ODF_PROBE_NEURAL:-0}" in
  0:0:0) ;;
  [01]:[01]:[01]) [[ "$PROFILE" == game* && "${ODF_PROBE_GAME:-1}" == 1 &&
                   ( "${ODF_PROBE_ADAPTIVE:-0}" == 0 || "${ODF_PROBE_MULTIPLIER:-2}" == 2 ) ]] ||
    { echo 'use a latency-mode game profile and keep the adaptive-rate baseline at 2x' >&2; exit 2; } ;;
  *) echo 'expected ADAPTIVE, AUTOPREDICT and NEURAL flags to be 0 or 1' >&2; exit 2 ;;
esac
if [[ "${ODF_PROBE_GAME_TARGET:-0}" != 0 ]]; then
  [[ "${ODF_PROBE_ADAPTIVE:-0}" == 1 && "$ODF_PROBE_GAME_TARGET" =~ ^[1-9][0-9]{1,2}$ &&
      "$ODF_PROBE_GAME_TARGET" -ge 30 && "$ODF_PROBE_GAME_TARGET" -le 240 ]] ||
    { echo 'expected ODF_PROBE_GAME_TARGET=30..240 with ODF_PROBE_ADAPTIVE=1' >&2; exit 2; }
fi
if [[ "$PROFILE" == gamecycle ]]; then
  export ODF_PROBE_HZ="${ODF_PROBE_HZ:-60}" ODF_PROBE_PAN=1
fi
case "${ODF_PROBE_DENOISE:-none}" in
  none) ;;
  light|medium|strong) [[ "${ODF_PROBE_SPATIAL:-}" == metalfx ]] || { echo 'denoising requires MetalFX' >&2; exit 2; } ;;
  *) echo 'expected ODF_PROBE_DENOISE=none, light, medium or strong' >&2; exit 2 ;;
esac
# Optional game fixtures: add ODF_PROBE_NV12=1 for video-range input and
# ODF_PROBE_LAYERS=1 for independent foreground motion with occlusion.
for flag in "${ODF_PROBE_NV12:-0}" "${ODF_PROBE_LAYERS:-0}"; do
  [[ "$flag" == 0 || ( "$flag" == 1 && "$PROFILE" == game* && "${ODF_PROBE_PAN:-0}" == 1 ) ]] ||
    { echo 'NV12 and layers need a game profile and ODF_PROBE_PAN=1' >&2; exit 2; }
done
# Compare the same moving texture with ODF_PROBE_PAN=1 on both runs.
case "${ODF_PROBE_PAN-0}:${ODF_PROBE_PREDICT-0}" in
  0:0) ;;
  1:0|0:1|1:1)
    [[ "$PROFILE" == game* ]] || { echo 'pan and prediction require game15, game20, game30, game40, game60, game90, gamespike or gamecycle' >&2; exit 2; } ;;
  *) echo 'expected ODF_PROBE_PAN and ODF_PROBE_PREDICT to be 0 or 1' >&2; exit 2 ;;
esac
# An explicit percent overrides the legacy on/off flag. At 0 use regular
# interpolation, keeping the same input and warmup for both arms.
if [[ -n "${ODF_PROBE_PREDICTION_PERCENT+x}" ]]; then
  [[ "$PROFILE" == game* && "$ODF_PROBE_PREDICTION_PERCENT" =~ ^(0|[1-9][0-9]?|100)$ ]] ||
    { echo 'expected ODF_PROBE_PREDICTION_PERCENT=0..100 for a game profile' >&2; exit 2; }
  if [[ "$ODF_PROBE_PREDICTION_PERCENT" == 0 ]]; then export ODF_PROBE_PREDICT=0; else export ODF_PROBE_PREDICT=1; fi
fi
if [[ "${ODF_PROBE_AUTOPREDICT:-0}" == 1 || "${ODF_PROBE_NEURAL:-0}" == 1 ]]; then
  [[ "${ODF_PROBE_PREDICT:-0}" == 1 ]] ||
    { echo 'automatic prediction and neural motion need a positive prediction target' >&2; exit 2; }
fi
if [[ "${ODF_PROBE_PREDICT-0}" == 1 || -n "${ODF_PROBE_PREDICTION_PERCENT+x}" ]]; then
  [[ "${ODF_PROBE_GAME-1}" == 1 && "${ODF_PROBE_MULTIPLIER-2}" == [234] &&
     "${ODF_PROBE_ARTCNN-0}" == 0 ]] ||
    { echo 'game prediction requires latency mode, 2x/3x/4x and no animation scaling' >&2; exit 2; }
  case "${ODF_PROBE_SPATIAL-}:${ODF_PROBE_SR_INPUT-0}" in
    :0|metalfx:0|metalfx:-1|lanczos:0|lanczos:-1|integer:0|integer:-1|bilinear:0|bilinear:-1|edge-adaptive:0|edge-adaptive:-1|catmull-rom:0|catmull-rom:-1|fsr1:0|fsr1:-1) ;;
    *) echo 'use metalfx, lanczos, integer, bilinear, edge-adaptive, catmull-rom or fsr1 with full-size input, or turn scaling off' >&2; exit 2 ;;
  esac
fi
if [[ "$PROFILE" == game* || "$PROFILE" == display58 ]]; then
  case "${ODF_PROBE_GAME:-1}" in 0|1) ;; *) echo 'expected ODF_PROBE_GAME=0 or 1' >&2; exit 2 ;; esac
  case "${ODF_PROBE_WIDTH:-1920}x${ODF_PROBE_HEIGHT:-1080}" in
    1280x720|1920x1080|2560x1440|2940x1912|3840x2160) ;;
    *) echo 'expected 1280x720, 1920x1080, 2560x1440, 2940x1912 or 3840x2160' >&2; exit 2 ;;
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
MODEL="$PRODUCTS/OpenDuckFrame.app/Contents/Resources/ODFGameMotion.mlmodelc"
if [[ "${ODF_PROBE_NEURAL:-0}" == 1 && -d "$MODEL" ]]; then
  cp -R "$MODEL" "$PROBE/Resources/"
fi
xcrun clang++ -O2 -std=c++17 -fobjc-arc -I "$ROOT/Apps/Mac/Capture" -I "$ROOT/Modules/VideoEnhancement" \
  "$ROOT/Modules/VideoEnhancement/Tests/SPAppleLivePresentationProbe.mm" \
  -framework AppKit -framework CoreVideo -framework VideoToolbox -framework CoreMedia -framework QuartzCore \
  -Wl,-rpath,"$PRODUCTS" -o "$PROBE/MacOS/probe"
"$PROBE/MacOS/probe" "$DYLIB" "$1" "$PROFILE" "$PROCESSING_PRESET" "$OBSERVATION_SECONDS"
