#!/bin/bash
# Native memory and pixel checks. The local tile uses a known oracle, not inference.
set -euo pipefail
cd "$(dirname "$0")/.."
products="${ODF_TEST_FRAMEWORKS_DIR:-$PWD/.build/Build/Products/Debug}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
xcrun clang++ -std=c++17 -fobjc-arc -O2 -Wall -Wextra -Werror -Wno-nullability-completeness \
    -I Apps/Mac/Capture -I Modules/VideoEnhancement Modules/VideoEnhancement/Tests/SPPanInterpolationTests.mm \
    -F "$products" -framework OpenDuckFrameMediaCore -framework Foundation -framework CoreVideo \
    -framework CoreMedia -framework Accelerate -Wl,-rpath,"$products" -o "$tmp/test"
"$tmp/test"
