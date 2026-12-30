#!/bin/bash
# CPU checks for native region detection, extraction and compositing.
set -eu -o pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
xcrun clang++ -std=c++17 -O2 -fobjc-arc -Wall -Wextra -Werror -I Apps/Mac/Capture -I Modules/VideoEnhancement \
    Modules/VideoEnhancement/Tests/SPFileMotionRegionTests.mm -framework Foundation -framework CoreVideo -o "$tmp/test"
"$tmp/test"
