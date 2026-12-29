#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
dir="$(mktemp -d)"
trap 'rm -rf "$dir"' EXIT
"${CXX:-clang++}" -O2 -std=c++17 -Wall -Wextra -Werror -I Apps/Mac/Capture \
    Modules/VideoEnhancement/Tests/SPVerifiedPanTests.cpp -o "$dir/test"
"$dir/test"
