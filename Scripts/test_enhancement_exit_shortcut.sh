#!/bin/bash
# Isolated settings and an in-memory registrar. No global shortcuts are installed or sent.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
# Include the actual controls without loading the workbench or any engine.
workbench="$ROOT/Apps/Mac/UI/Enhancement/EnhancementWorkbench.swift"
{
  cat "$ROOT/Modules/VideoEnhancement/Tests/SPEnhancementExitShortcutTests.swift"
  sed -n '/^struct LiveLook: /,/^}/p; /^@MainActor private final class GameControlsPanel: /,/^}/p' "$workbench"
} > "$tmp/Controls.swift"
xcrun swiftc -swift-version 6 -parse-as-library \
  "$ROOT/Apps/Mac/UI/Enhancement/EnhancementExitShortcut.swift" \
  "$tmp/Controls.swift" -o "$tmp/test"
"$tmp/test"
