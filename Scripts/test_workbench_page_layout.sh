#!/bin/bash
# Offscreen layout of the Input and Library pages; no window is shown and no preferences are written.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT
python3 - "$ROOT" "$TEST_DIR/source.swift" <<'PY'
import pathlib, re, sys
root=pathlib.Path(sys.argv[1])
source=(root/'Apps/Mac/UI/Enhancement/EnhancementWorkbench.swift').read_text()
prefix=source[:source.index('final class EnhancementWorkbenchController:')]
test=(root/'Modules/VideoEnhancement/Tests/SPWorkbenchPageLayoutTests.swift').read_text()
def between(start, end):
    return start+source.split(start,1)[1].split(end,1)[0]
state='\n'.join(re.findall(r'^    private (?:let|var) (?:sourceLabel|fileLimitLabel|captureCapPopup|recentStack|shareStack|srLibraryButtons)\b.*$', source, re.M))
assert state.count('\n')==5, state
scrolls=between('        let sourceScroll = scrolled(', '        NSLayoutConstraint.activate([\n            stageHost.topAnchor')
constraints=between('            sourceHost.topAnchor', '            source.topAnchor')
layout='\n'.join([
    between('    private func column(_ views: [NSView], spacing: CGFloat = 8)', '    private func divider()'),
    between('    private func formGroup(', '    private func stageBand('),
    between('    private func readableColumn(', '    private func inspectorColumn()'),
    between('    private final class TopDownDocument: NSView {', '    @objc private func showStage()'),
    between('    private func heading(_ text: String)', '    private func showSourceTitle('),
    between('    private func revokeGameInput()', '    private func switchToLiveSource('),
    between('    private func rebuildShareList()', '    private func rememberRunningSource()'),
    between('    private func reloadRecents()', '    @objc private func start()'),
])
for marker, actual in (('ACTUAL_PAGE_STATE', state), ('ACTUAL_PAGE_SCROLLS', scrolls),
                       ('ACTUAL_PAGE_CONSTRAINTS', constraints), ('ACTUAL_PAGE_LAYOUT', layout)):
    test=test.replace('// '+marker, actual.replace('private ', ''))
pathlib.Path(sys.argv[2]).write_text(prefix+'\n'+test)
PY
xcrun swiftc -parse-as-library "$ROOT/Apps/Mac/UI/Enhancement/LiveFPSOverlay.swift" "$ROOT/Apps/Mac/UI/Enhancement/PerformanceTier.swift" "$TEST_DIR/source.swift" -o "$TEST_DIR/test"
"$TEST_DIR/test"
