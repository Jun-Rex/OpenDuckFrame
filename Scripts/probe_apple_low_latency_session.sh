#!/bin/bash
# Compare identical integer phases with dedicated and eighth-resolution VT sessions.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT
xcrun clang++ -O2 -std=c++17 -fobjc-arc -mmacosx-version-min=26.0 \
  Modules/VideoEnhancement/Tests/SPLowLatencySessionProbe.mm \
  -framework Foundation -framework CoreMedia -framework CoreVideo -framework VideoToolbox -o "$OUT/probe"
"$OUT/probe"
