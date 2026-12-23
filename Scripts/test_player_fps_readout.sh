#!/bin/bash
# Exercise the real player controls offscreen. No playback, preferences or visible windows.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT
cat "$ROOT/Apps/Mac/UI/SPChrome.swift" \
    "$ROOT/Modules/VideoEnhancement/Tests/SPPlayerMotionControlsTests.swift" > "$TEST_DIR/test.swift"
xcrun swiftc -parse-as-library "$ROOT/Apps/Mac/UI/PlayerUIModel.swift" \
    "$ROOT/Apps/Mac/UI/SPTimeText.swift" "$TEST_DIR/test.swift" -o "$TEST_DIR/test"
"$TEST_DIR/test"
