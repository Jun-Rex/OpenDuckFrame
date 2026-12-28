#!/bin/bash
# CoreVideo buffers only. No playback, screen capture or GPU inference.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
xcrun clang++ -std=c++17 -O2 -fobjc-arc -Wall -Wextra -Werror \
    -I Modules/VideoEnhancement -isystem Modules/MediaCore/Bridge \
    Modules/VideoEnhancement/Tests/SPFileSDRInputTests.mm -framework Foundation -framework CoreVideo -framework CoreGraphics -o "$tmp/test"
"$tmp/test"
