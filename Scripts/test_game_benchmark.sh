#!/bin/bash
# CPU checks by default. --gpu measures a Debug app's real processors on synthetic frames.
set -euo pipefail
cd "$(dirname "$0")/.."
D="$(mktemp -d)"
trap 'rm -rf "$D"' EXIT
PRODUCTS="${ODF_TEST_FRAMEWORKS_DIR:-$PWD/.build/Build/Products/Debug}"
case "${1:-}" in
    "") testbin="$D/test"; set -- ;;
    --gpu)
        app="$D/Probe.app/Contents"
        mkdir -p "$app/MacOS" "$app/Resources"
        cp "$PRODUCTS/OpenDuckFrame.app/Contents/Resources/default.metallib" "$app/Resources"
        testbin="$app/MacOS/test"
        set -- "${ODF_TEST_DEBUG_DYLIB:-$PRODUCTS/OpenDuckFrame.app/Contents/MacOS/OpenDuckFrame.debug.dylib}" ;;
    *) echo "Usage: $0 [--gpu]" >&2; exit 2 ;;
esac
xcrun clang++ -std=c++17 -O2 -fobjc-arc -I Apps/Mac/Capture \
  Modules/VideoEnhancement/Tests/SPGameBenchmarkTests.mm -framework Foundation -framework AppKit \
  -Wl,-rpath,"$PRODUCTS" -o "$testbin"
"$testbin" "$@"
