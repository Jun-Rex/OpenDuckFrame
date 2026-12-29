#!/bin/bash
# Run the real renderer on generated color bars without a window, audio or media files.
# Provide ODF_TEST_FRAMEWORKS_DIR to exercise a built framework instead of current sources.
# ODF_TEST_APPLE_SR=1 adds Apple FRC + SR using the framework and system models.
# ODF_TEST_FILE_METALFX=1 checks direct RGB presentation and fallback with the built framework.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
media=Modules/VideoEnhancement
bridge=Modules/MediaCore/Bridge
capture=Apps/Mac/Capture
common=(-std=c++20 -fobjc-arc -Wno-deprecated-declarations -Wno-nullability-completeness
        -I "$media" -I "$bridge" "$media/Tests/SPFileRendererSDR10Tests.mm"
        -framework AppKit -framework QuartzCore -framework Metal -framework CoreVideo -o "$tmp/test")
if [[ "${ODF_TEST_APPLE_SR:-0}" == 1 ]]; then
    common+=(-DSP_TEST_APPLE_SR=1)
    ODF_TEST_FRAMEWORKS_DIR="${ODF_TEST_FRAMEWORKS_DIR:-$PWD/.build/Build/Products/Debug}"
fi
if [[ "${ODF_TEST_FILE_METALFX:-0}" == 1 ]]; then
    common+=(-DSP_TEST_METALFX=1)
    ODF_TEST_FRAMEWORKS_DIR="${ODF_TEST_FRAMEWORKS_DIR:-$PWD/.build/Build/Products/Debug}"
fi
if [[ -n "${ODF_TEST_FRAMEWORKS_DIR:-}" ]]; then
    xcrun clang++ "${common[@]}" -F "$ODF_TEST_FRAMEWORKS_DIR" -framework OpenDuckFrameMediaCore \
        -Wl,-rpath,"$ODF_TEST_FRAMEWORKS_DIR"
else
    python3 Scripts/gen_shader_header.py --output "$tmp/ShaderSource.h"
    xcrun clang++ "${common[@]}" -O1 -DSP_APP_STORE=1 -I "$tmp" -I Modules/MediaCore/Core \
        -I "$capture" -I ThirdParty/ffmpeg-min/include Platform/macOS/Rendering/SPMetalRenderer.mm \
        "$bridge/SPPlanarPixelFormat.mm" "$bridge/SPDoviRPU.cpp" "$media/SPFileLanczosScaler.mm" \
        "$media/SPFileAppleVideoSRScaler.mm" "$capture/SPAppleVideoSR.mm" \
        -Wl,-dead_strip -framework VideoToolbox -framework CoreMedia -framework MetalPerformanceShaders
fi
"$tmp/test"
