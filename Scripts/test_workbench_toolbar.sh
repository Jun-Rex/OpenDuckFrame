#!/bin/bash
# Offscreen layout of the workbench toolbar; no window is shown and no preferences are written.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT
python3 - "$ROOT" "$TEST_DIR/source.swift" <<'PY'
import pathlib, sys
root=pathlib.Path(sys.argv[1])
source=(root/'Apps/Mac/UI/Enhancement/EnhancementWorkbench.swift').read_text()
prefix=source[:source.index('final class EnhancementWorkbenchController:')]
test=(root/'Modules/VideoEnhancement/Tests/SPWorkbenchToolbarTests.swift').read_text()
start='    private enum ToolbarID {'
end='    @objc private func pageControlChanged(_ sender: NSSegmentedControl) {'
assert source.count(start)==1 and source.count(end)==1
toolbar=start+source.split(start,1)[1].split(end,1)[0]
def between(first, last):
    return first+source.split(first,1)[1].split(last,1)[0]
toolbar+='\n'+between('    private let automaticUpdateControl =', '#endif')
toolbar+='\n'+between('    private func column(_ views: [NSView]', '    private func divider()')
toolbar+='\n'+between('    private func formGroup(', '    private func stageBand(')
toolbar+='\n'+between('    private final class FormGroup:', '    private func fill(_ box:')
assert '// ACTUAL_TOOLBAR' in test
pathlib.Path(sys.argv[2]).write_text(prefix+'\n'+test.replace('// ACTUAL_TOOLBAR', toolbar.replace('private ', '')))
PY
xcrun swiftc -parse-as-library "$ROOT/Apps/Mac/UI/Enhancement/LiveFPSOverlay.swift" "$ROOT/Apps/Mac/UI/Enhancement/PerformanceTier.swift" "$TEST_DIR/source.swift" -o "$TEST_DIR/test"
"$TEST_DIR/test"
