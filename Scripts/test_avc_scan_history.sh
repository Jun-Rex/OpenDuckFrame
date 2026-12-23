#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT
FFMPEG="$ROOT/ThirdParty/ffmpeg-min"
xcrun clang++ -std=c++17 -Wall -Wextra -I "$ROOT/Modules/MediaCore/Bridge" -isystem "$FFMPEG/include" \
  "$ROOT/Modules/VideoEnhancement/Tests/SPAVCScanHistoryTests.cpp" \
  "$FFMPEG/lib/libavcodec.a" "$FFMPEG/lib/libavutil.a" -o "$TEST_DIR/test"
"$TEST_DIR/test"
