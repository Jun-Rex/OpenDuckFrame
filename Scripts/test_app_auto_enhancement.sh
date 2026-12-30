#!/bin/bash
# Isolated rule and identity checks. No player, screen access or live profile.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT
python3 - "$ROOT" "$TEST_DIR/sources.swift" <<'PY'
import pathlib, sys
root = pathlib.Path(sys.argv[1])
ui = root / 'Apps/Mac/UI'
workbench = (ui / 'Enhancement/EnhancementWorkbench.swift').read_text()
formats = (ui / 'DefaultPlayer.swift').read_text()
prefix = workbench[:workbench.index('final class EnhancementWorkbenchController:')]
player = formats[formats.index('enum SPDefaultPlayer {'):formats.index('    /// Resolve an extension')] + '}'
tests = (root / 'Modules/VideoEnhancement/Tests/SPAppAutoEnhancementTests.swift').read_text()
delay = workbench.split('    private func beginDelayedWindowSelection() {', 1)[1]
handoff = delay[delay.index('        stop()'):delay.index('        let seconds = EnhancementDelayPreference')]
gate = workbench.split('    private func checkApps() {', 1)[1].split('        let now =', 1)[0]
tests = tests.replace('// ACTUAL_DELAY_HANDOFF', handoff).replace('// ACTUAL_WATCH_GATE', gate)
# Keep the polling decisions intact, but substitute the clock and system observations.
poll = workbench.split('    private func checkApps() {', 1)[1].split('        let generation = capture.currentGeneration', 1)[0]
poll = poll.replace('ProcessInfo.processInfo.systemUptime', 'clock').replace('NSWorkspace.shared.frontmostApplication', 'frontApp')
poll = poll.replace('AppWindow.windows(pid: target.pid)', 'windows').replace('AppWindow.foreground(', 'foreground(')
tests = tests.replace('// ACTUAL_POLL', poll)
change = workbench.split('            try AppRules.save(new)\n', 1)[1].split('            appRules = new', 1)[0]
tests = tests.replace('// ACTUAL_RULES_UPDATED', change)
pathlib.Path(sys.argv[2]).write_text(prefix + '\n' + player + '\n' + tests)
PY
xcrun swiftc -parse-as-library \
    "$ROOT/Apps/Mac/UI/Enhancement/LiveFPSOverlay.swift" \
    "$ROOT/Apps/Mac/UI/Enhancement/PerformanceTier.swift" \
    "$ROOT/Apps/Mac/UI/Enhancement/ScreenCapturePermission.swift" \
    "$ROOT/Apps/Mac/UI/Enhancement/AppAutoEnhancement.swift" \
    "$TEST_DIR/sources.swift" -o "$TEST_DIR/test"
"$TEST_DIR/test" "$TEST_DIR"
