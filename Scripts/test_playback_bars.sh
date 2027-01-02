#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
media=Modules/VideoEnhancement
flags=(-std=c++20 -O2 -fobjc-arc -I "$media" -I Modules/MediaCore/Bridge -I Apps/Mac/Capture -framework Foundation -framework CoreMedia -framework CoreVideo -framework IOSurface -framework VideoToolbox)
xcrun clang++ "${flags[@]}" Modules/MediaCore/Bridge/SPPlanarPixelFormat.mm "$media/Tests/SPPlaybackBarsTests.mm" -o "$tmp/cpu"
"$tmp/cpu"
if [[ "${1:-}" == --cpu ]]; then exit; fi

if (( $# )); then echo "usage: $0 [--cpu]" >&2; exit 2; fi
products="${ODF_TEST_FRAMEWORKS_DIR:-$PWD/.build/Build/Products/Debug}"
export ODF_TEST_RESOURCE_APP="${ODF_TEST_RESOURCE_APP:-$products/OpenDuckFrame.app}"
export ODF_TEST_DEBUG_DYLIB="${ODF_TEST_DEBUG_DYLIB:-$ODF_TEST_RESOURCE_APP/Contents/MacOS/OpenDuckFrame.debug.dylib}"
host="$tmp/Probe.app/Contents"
mkdir -p "$host/MacOS" "$host/Resources"
cp "$ODF_TEST_RESOURCE_APP/Contents/Resources/default.metallib" "$host/Resources/"
printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>test.openduckframe.bars</string><key>CFBundleExecutable</key><string>bars</string></dict></plist>' > "$host/Info.plist"
xcrun clang++ "${flags[@]}" -Wno-nullability-completeness "$media/Tests/SPPlaybackBarsProbe.mm" \
    -F "$products" -Wl,-rpath,"$products" -framework OpenDuckFrameMediaCore -framework AppKit -framework Metal -o "$host/MacOS/bars"
"$host/MacOS/bars"
