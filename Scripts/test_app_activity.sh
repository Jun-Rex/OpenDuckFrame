#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
echo 'enum EnhancementText { static func english(_ value: String) -> String { value } }' > "$tmp/text.swift"
xcrun swiftc -parse-as-library -swift-version 6 "$ROOT/Apps/Mac/UI/SPAppActivity.swift" \
  "$ROOT/Apps/Mac/UI/Enhancement/EnhancementFailure.swift" "$tmp/text.swift" \
  "$ROOT/Modules/VideoEnhancement/Tests/SPAppActivityTests.swift" -o "$tmp/check"
"$tmp/check"
