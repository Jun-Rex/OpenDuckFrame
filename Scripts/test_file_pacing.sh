#!/bin/bash
# Uses the same presentation selector and pacing policy as file playback.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
xcrun clang++ -std=c++17 -O2 -Wall -Wextra -Werror \
    -I "$ROOT/Modules/VideoEnhancement" -I "$ROOT/Modules/MediaCore/Bridge" \
    "$ROOT/Modules/MediaCore/Bridge/SPFrameSelectionPolicy.cpp" \
    "$ROOT/Modules/VideoEnhancement/Tests/SPFilePacingTests.cpp" -o "$tmp/test"
"$tmp/test"
