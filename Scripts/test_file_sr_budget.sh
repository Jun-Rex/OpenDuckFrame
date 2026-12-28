#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
xcrun clang++ -std=c++17 -Wall -Wextra -IModules/VideoEnhancement \
    Modules/VideoEnhancement/Tests/SPFileSRBudgetTests.cpp -o "$tmp/test"
"$tmp/test"
