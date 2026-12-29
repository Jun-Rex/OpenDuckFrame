#!/bin/bash
# Offscreen GPU readback. No window, recording, user settings or EDR screen.
set -euo pipefail
cd "$(dirname "$0")/.."
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
xcrun clang++ -std=c++17 -O2 -fobjc-arc -mmacosx-version-min=14.0 \
  Modules/VideoEnhancement/Tests/SPLiveLookTests.mm -framework Foundation -framework Metal -o "$out/test"
"$out/test" Apps/Mac/Capture/Enhancement.metal
