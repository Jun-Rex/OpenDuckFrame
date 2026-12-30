#!/bin/bash
# Exercise the file generator directly, without an app build or a VT session.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
media=Modules/VideoEnhancement
bridge=Modules/MediaCore/Bridge
xcrun clang++ -std=c++17 -O2 -fobjc-arc -Wno-deprecated-declarations -Wno-nullability-completeness \
    -I "$media" -I "$bridge" -I Modules/MediaCore/Core -I ThirdParty/ffmpeg-min/include \
    "$media/SPFrameBudgetGenerator.mm" "$media/SPFrameBudgetMetal.mm" "$media/SPFRCEngine.mm" \
    "$bridge/SPPlanarPixelFormat.mm" "$media/Tests/SPFileDisplayMatchTests.mm" \
    -framework Foundation -framework CoreGraphics -framework CoreMedia -framework CoreVideo -framework Metal -framework VideoToolbox -framework IOSurface \
    -o "$tmp/test"
"$tmp/test"
