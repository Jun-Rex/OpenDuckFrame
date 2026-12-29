#!/bin/bash
# Real Apple inference with large synthetic capture buffers; no screen recording.
# Select "upscale", "size", "spatial", "teardown", "detail", "guide" or "game" to run one group.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
PRODUCTS="${ODF_TEST_FRAMEWORKS_DIR:-$ROOT/.build/Build/Products/Debug}"
DYLIB="${ODF_TEST_DEBUG_DYLIB:-$PRODUCTS/OpenDuckFrame.app/Contents/MacOS/OpenDuckFrame.debug.dylib}"
TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT
# A private bundle lets the headless executable find the app's Metal shaders.
TEST="$TEST_DIR/Probe.app/Contents/MacOS/test"
mkdir -p "${TEST%/*}" "$TEST_DIR/Probe.app/Contents/Resources"
cp "$PRODUCTS/OpenDuckFrame.app/Contents/Resources/default.metallib" "$TEST_DIR/Probe.app/Contents/Resources/"
printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>test.openduckframe.headless</string><key>CFBundleExecutable</key><string>test</string></dict></plist>' > "$TEST_DIR/Probe.app/Contents/Info.plist"
xcrun clang++ -std=c++17 -fobjc-arc -I "$ROOT/Apps/Mac/Capture" -I "$ROOT/Modules/VideoEnhancement" \
  "$ROOT/Modules/VideoEnhancement/Tests/SPAppleLiveSizeTests.mm" \
  -framework AppKit -framework Metal -framework Foundation -framework VideoToolbox -framework CoreVideo -framework CoreMedia \
  -Wl,-rpath,"$PRODUCTS" -o "$TEST"
case "${1:-}" in ""|size|upscale|game|teardown|spatial|detail|guide) ;; *) echo "expected size, upscale, game, spatial, guide, detail or teardown" >&2; exit 2;; esac
if [[ -z "${1:-}" || "$1" == size ]]; then "$TEST" "$DYLIB"; fi
if [[ -z "${1:-}" || "$1" == upscale ]]; then "$TEST" "$DYLIB" upscale; fi
if [[ -z "${1:-}" || "$1" == game ]]; then "$TEST" "$DYLIB" game; fi
if [[ -z "${1:-}" || "$1" == guide ]]; then "$TEST" "$DYLIB" guide; fi
if [[ -z "${1:-}" || "$1" == detail ]]; then "$TEST" "$DYLIB" detail; fi
if [[ "${1:-}" == teardown || "${1:-}" == spatial ]]; then "$TEST" "$DYLIB" "$1"; fi
