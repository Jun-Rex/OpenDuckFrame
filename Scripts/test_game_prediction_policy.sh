#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
dir="$(mktemp -d)"
trap 'rm -rf "$dir"' EXIT
"${CXX:-clang++}" -std=c++17 -Wall -Wextra -Werror -I Apps/Mac/Capture Modules/VideoEnhancement/Tests/SPGamePredictionPolicyTests.cpp -o "$dir/test"
"$dir/test"
