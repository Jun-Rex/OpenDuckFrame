#!/bin/bash
# CPU only. Synthetic snapshots exercise the live monitor without networking.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
echo '@MainActor enum EnhancementText { static func english(_ value: String) -> String { value } }' > "$tmp/text.swift"
monitor="$ROOT/Apps/Mac/UI/SPPerformanceMonitor.swift"
xcrun swiftc -swift-version 6 -O -parse-as-library "$monitor" \
  "$ROOT/Apps/Mac/UI/Enhancement/LiveFPSOverlay.swift" \
  "$ROOT/Apps/Mac/UI/SPAppActivity.swift" "$ROOT/Apps/Mac/UI/Enhancement/EnhancementFailure.swift" "$tmp/text.swift" "$ROOT/Apps/Mac/UI/SPPerformanceReport.swift" \
  "$ROOT/Modules/VideoEnhancement/Tests/SPPerformanceMonitorTests.swift" -o "$tmp/check"
"$tmp/check"
xcrun swiftc -swift-version 6 -D SP_APP_STORE -parse-as-library -typecheck "$monitor"
