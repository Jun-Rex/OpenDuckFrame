#!/bin/bash
# Synthetic frame pairs only. No display, capture or event monitoring.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# -gt 1 || ( $# -eq 1 && "$1" != "--require-coreml" ) ]]; then
    echo "usage: $0 [--require-coreml]" >&2
    exit 2
fi
D="$(mktemp -d)"
cleanup() {
    local registry=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
    if [[ -x "$registry" && -d "$D/Probe.app" ]]; then "$registry" -u "$D/Probe.app" >/dev/null 2>&1 || true; fi
    rm -rf "$D"
}
trap cleanup EXIT
APP="$D/Probe.app/Contents"
mkdir -p "$APP/MacOS" "$APP/Resources"
xcrun -sdk macosx metal -c -target air64-apple-macos14.0 Apps/Mac/Capture/SPGamePredictor.metal -o "$D/game.air"
xcrun -sdk macosx metallib "$D/game.air" -o "$APP/Resources/default.metallib"
xcrun clang++ -std=c++17 -O2 -fobjc-arc -I Apps/Mac/Capture \
    Apps/Mac/Capture/SPGamePredictor.mm Modules/VideoEnhancement/Tests/SPGameMotionTests.mm \
    -framework Foundation -framework Metal -framework CoreML -framework QuartzCore -framework CoreVideo -framework CoreGraphics \
    -o "$APP/MacOS/test"
"$APP/MacOS/test" --missing
xcrun coremlcompiler compile Apps/Mac/Resources/Models/ODFGameMotion.mlmodel "$APP/Resources"
"$APP/MacOS/test" "$@"
