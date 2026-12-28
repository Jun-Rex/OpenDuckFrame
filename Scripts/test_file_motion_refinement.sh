#!/bin/bash
# Pure NV12 motion and subtitle checks on Apple silicon. No VT session or media files.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
xcrun clang++ -std=c++17 -O2 -Wall -Wextra -I Apps/Mac/Capture \
    Modules/VideoEnhancement/Tests/SPFileMotionRefinementTests.cpp -o "$tmp/test"
"$tmp/test"
