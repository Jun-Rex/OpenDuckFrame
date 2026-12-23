#!/bin/bash
# Map engine messages to a cause and a next step. CPU only.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT
xcrun swiftc -parse-as-library -swift-version 6 "$ROOT/Apps/Mac/UI/Enhancement/EnhancementFailure.swift" \
    "$ROOT/Modules/VideoEnhancement/Tests/SPEnhancementFailureTests.swift" -o "$TEST_DIR/test"
"$TEST_DIR/test"
# A reworded engine message would silently fall back to the generic advice.
"$TEST_DIR/test" --untranslated | while IFS= read -r text; do
    grep -qF -e "(\"$text\", \"" "$ROOT/Apps/Mac/UI/Enhancement/EnhancementWorkbench.swift" ||
        { echo "Add an English version to EnhancementText.runtime: $text" >&2; exit 1; }
done
"$TEST_DIR/test" --list | while IFS= read -r text; do
    grep -rqF --include='*.mm' --include='*.swift' --exclude-dir=Tests -e "$text" \
        "$ROOT/Apps/Mac/Capture" "$ROOT/Modules/VideoEnhancement" "$ROOT/Apps/Mac/UI/PlayerViewController.swift" ||
        { echo "Engine message changed, update EnhancementFailure and its test: $text" >&2; exit 1; }
done
