#!/bin/bash
# CoreVideo buffer ownership and metadata only. No player or inference required.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
xcrun clang++ -std=c++17 -O2 -fobjc-arc -Wall -Wextra -Werror -I "$ROOT/Modules/VideoEnhancement" \
    "$ROOT/Modules/VideoEnhancement/Tests/SPFileOutputPoolTests.mm" -framework Foundation -framework CoreVideo -o "$tmp/test"
"$tmp/test"
