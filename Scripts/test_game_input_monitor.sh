#!/bin/bash
# Synthetic clock and AppKit substitutes. Does not install an event monitor.
set -euo pipefail
cd "$(dirname "$0")/.."
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
xcrun clang++ -std=c++17 -fobjc-arc -mmacosx-version-min=14.0 -Wall -Wextra -Werror \
    -I Apps/Mac/Capture Modules/VideoEnhancement/Tests/SPGameInputMonitorTests.mm \
    -framework AppKit -framework Foundation -framework CoreGraphics -o "$out/test"
"$out/test"
