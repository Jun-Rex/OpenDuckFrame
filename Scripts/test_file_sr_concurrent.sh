#!/bin/bash
# No window, audio or private media. Requires macOS 26+ VT low latency and split SR.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
media=Modules/VideoEnhancement
bridge=Modules/MediaCore/Bridge
capture=Apps/Mac/Capture
python3 Scripts/gen_shader_header.py --output "$tmp/ShaderSource.h"
xcrun clang++ -std=c++17 -O2 -fobjc-arc -Wno-deprecated-declarations -Wno-nullability-completeness \
    -I "$media" -I "$bridge" -I Modules/MediaCore/Core -I "$capture" -I "$tmp" \
    "$media/SPFileAppleSRScaler.mm" "$media/SPFileLanczosScaler.mm" "$media/SPFRCEngine.mm" \
    "$capture/SPLowLatencyEngine.mm" "$capture/SPFileLowLatencyEngine.mm" "$capture/SPAppleLowLatencySR.mm" \
    "$media/Tests/SPFileSRConcurrentTests.mm" -framework Foundation -framework CoreGraphics \
    -framework CoreMedia -framework CoreVideo -framework Metal -framework VideoToolbox -framework Accelerate \
    -framework MetalPerformanceShaders -framework IOSurface -framework ImageIO -o "$tmp/test"
"$tmp/test"
