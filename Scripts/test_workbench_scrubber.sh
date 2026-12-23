#!/bin/bash
# Exercise the native control and player seek guards with an offscreen window and a recording player.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT

python3 - "$ROOT" "$TEST_DIR/source.swift" <<'PY'
import pathlib, sys
root = pathlib.Path(sys.argv[1])
player = (root / 'Apps/Mac/UI/PlayerViewController.swift').read_text()
test = (root / 'Modules/VideoEnhancement/Tests/SPWorkbenchScrubberTests.swift').read_text()
def method(signature):
    assert player.count(signature) == 1, signature
    start = player.index(signature)
    end = player.index('\n    }', start) + len('\n    }')
    return player[start:end]
methods = [method('    var workbenchTimeline:'), method('    func workbenchSeek(')]
assert test.count('// ACTUAL_PLAYER_METHODS') == 1
pathlib.Path(sys.argv[2]).write_text(test.replace('// ACTUAL_PLAYER_METHODS', '\n'.join(methods)))
PY
xcrun swiftc -swift-version 6 -parse-as-library "$ROOT/Apps/Mac/UI/SPTimeText.swift" \
    "$ROOT/Apps/Mac/UI/Enhancement/WorkbenchScrubber.swift" "$TEST_DIR/source.swift" -o "$TEST_DIR/test"
"$TEST_DIR/test"
