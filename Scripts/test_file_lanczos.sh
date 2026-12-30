#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT
python3 "$ROOT/Scripts/gen_shader_header.py" --output "$TEST_DIR/ShaderSource.h"
xcrun clang++ -I "$TEST_DIR" -std=c++17 -fobjc-arc -I "$ROOT/Modules/VideoEnhancement" -isystem "$ROOT/Modules/MediaCore/Bridge" \
  "$ROOT/Modules/VideoEnhancement/SPFileLanczosScaler.mm" "$ROOT/Modules/VideoEnhancement/Tests/SPFileLanczosTests.mm" \
  -framework Foundation -framework CoreVideo -framework CoreGraphics -framework Metal -framework MetalPerformanceShaders -o "$TEST_DIR/test"
"$TEST_DIR/test"
