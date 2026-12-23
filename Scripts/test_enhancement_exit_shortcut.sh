#!/bin/bash
# Isolated settings and an in-memory registrar. No global shortcuts are installed or sent.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
xcrun swiftc -swift-version 6 -parse-as-library \
  "$ROOT/Apps/Mac/UI/Enhancement/EnhancementExitShortcut.swift" \
  "$ROOT/Modules/VideoEnhancement/Tests/SPEnhancementExitShortcutTests.swift" -o "$tmp/test"
"$tmp/test"
