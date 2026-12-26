#!/bin/bash
# Deterministic session refusal at a file cadence switch. No app or VT inference session.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
media=Modules/VideoEnhancement
bridge=Modules/MediaCore/Bridge
capture=Apps/Mac/Capture
xcrun clang++ -std=c++17 -O2 -fobjc-arc -Wno-incomplete-implementation -Wno-deprecated-declarations -Wno-nullability-completeness \
    -I "$media" -I "$bridge" -I Modules/MediaCore/Core -I "$capture" -I ThirdParty/ffmpeg-min/include \
    "$media/SPFRCEngine.mm" "$bridge/SPPlanarPixelFormat.mm" "$capture/SPFileLowLatencyEngine.mm" \
    "$media/Tests/SPFileLowLatencyPreflightTests.mm" -framework Foundation -framework CoreGraphics \
    -framework CoreMedia -framework CoreVideo -framework Metal -framework VideoToolbox -framework Accelerate \
    -framework IOSurface -framework ImageIO -o "$tmp/test"
"$tmp/test"
