#!/bin/bash
# CPU checks for the rate that fits a display and the positions Apple low latency offers.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT
xcrun clang++ -std=c++20 -Wall -Wextra -Werror Modules/VideoEnhancement/Tests/SPDisplayMatchTests.cpp -o "$OUT/test"
"$OUT/test"
