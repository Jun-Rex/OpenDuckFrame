#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT
mkdir -p "$ROOT/.build/ModuleCache"
xcrun swiftc -swift-version 6 -parse-as-library -module-cache-path "$ROOT/.build/ModuleCache" \
    "$ROOT/Apps/Mac/Capture/"{CaptureRatePolicy,CaptureResizePolicy,CaptureCallbackPolicy,CaptureRegion}.swift \
    "$ROOT/Modules/VideoEnhancement/Tests/CaptureRegionTests.swift" -o "$TEST_DIR/test"
"$TEST_DIR/test"
