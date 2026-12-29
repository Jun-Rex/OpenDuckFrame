#!/bin/bash
# Exercise the workbench's real file preparation and commit decisions without media or hardware.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT
python3 - "$ROOT" "$TEST_DIR/source.swift" <<'PY'
import pathlib, sys
root = pathlib.Path(sys.argv[1])
source = (root / 'Apps/Mac/UI/Enhancement/EnhancementWorkbench.swift').read_text()
test = (root / 'Modules/VideoEnhancement/Tests/SPWorkbenchFilePreparationTests.swift').read_text()
start = source.index('        let sourcePath = player.openMediaPath', source.index('    private func applyFileRequest('))
end = source.index('\n    }\n\n    /// The saved rate, or the one that fits this movie', start)
assert test.count('// ACTUAL_FILE_REQUEST') == 1
policy = source[source.index('private enum WorkbenchDimensionPolicy {'):source.index('enum P0DiagnosticPolicy {')]
pathlib.Path(sys.argv[2]).write_text('import Foundation\nprivate typealias EnhancementProfile = Profile\n' + policy + test.replace('// ACTUAL_FILE_REQUEST', source[start:end]))
PY
xcrun swiftc -swift-version 6 -parse-as-library "$ROOT/Apps/Mac/UI/SPAppActivity.swift" "$ROOT/Apps/Mac/UI/Enhancement/EnhancementFailure.swift" "$TEST_DIR/source.swift" -o "$TEST_DIR/test"
"$TEST_DIR/test"
