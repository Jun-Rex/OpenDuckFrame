#!/bin/bash
# Synthetic CPU pixel buffers only. No display, capture, GPU or input monitoring.
set -euo pipefail
cd "$(dirname "$0")/.."
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
xcrun clang++ -std=c++17 -O2 -fobjc-arc -mmacosx-version-min=14.0 -Wall -Wextra -Werror \
    -I Apps/Mac/Capture Modules/VideoEnhancement/Tests/SPGameTurnCheckTests.mm \
    -framework CoreVideo -framework Foundation -o "$out/test"
"$out/test"
