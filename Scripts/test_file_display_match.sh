#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
for name in SPFileCadence SPFileDisplayMatch; do
    xcrun clang++ -std=c++17 -O2 -Wall -Wextra -Werror -I Modules/VideoEnhancement \
        "Modules/VideoEnhancement/Tests/${name}Tests.cpp" -o "$tmp/test"
    "$tmp/test"
done
