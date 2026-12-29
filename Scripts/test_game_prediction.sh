#!/bin/bash
# Real Metal, synthetic captures. No recording, display loop or installed app.
set -euo pipefail
cd "$(dirname "$0")/.."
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
    Apps/Mac/Capture/SPGamePredictor.mm Modules/VideoEnhancement/Tests/SPGamePredictorTests.mm \
    -framework Foundation -framework Metal -framework CoreML -framework CoreGraphics -framework QuartzCore -framework CoreVideo \
    -o "$APP/MacOS/test"
"$APP/MacOS/test"
