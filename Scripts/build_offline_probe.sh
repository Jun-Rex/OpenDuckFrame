#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
SRC="$ROOT/Modules/VideoEnhancement"
source "$ROOT/Scripts/lib/offline_sources.sh"
OUT="${1:-$ROOT/.build/SPOfflineRenderProbe}"
mkdir -p "$(dirname "$OUT")"
xcrun clang++ -std=c++20 -O2 -Wall -Wextra -fobjc-arc -mmacosx-version-min=14.0 \
  "$SRC/Offline/SPOfflineRender.mm" "${OFFLINE_SOURCES[@]}" "$SRC/Offline/SPOfflineFrames.mm" "$SRC/Offline/SPOfflineClean.mm" \
  "$SRC/Offline/SPOfflineDetail.mm" "$SRC/Offline/SPOfflineThrottle.mm" -framework IOKit \
  "$SRC/Tests/SPOfflineRenderProbe.mm" -framework Foundation -framework CoreGraphics \
  -framework AVFoundation -framework CoreVideo -framework CoreMedia -framework Accelerate \
  -framework VideoToolbox -framework Metal -framework CoreML -o "$OUT"
"$ROOT/Scripts/compile_detail_model.sh" "$(dirname "$OUT")"
echo "$OUT"
