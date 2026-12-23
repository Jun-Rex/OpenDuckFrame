#!/bin/bash
# Exercise the real nonactivating panel offscreen without changing app preferences or the system pointer.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT
cat > "$TEST_DIR/main.swift" <<'SWIFT'
import AppKit

let suite = "ViewerCornerTests." + UUID().uuidString
let defaults = UserDefaults(suiteName: suite)!
defer { defaults.removePersistentDomain(forName: suite) }
precondition(ViewerControlMode.load(from: defaults) == .corner)
for mode in ViewerControlMode.allCases {
    mode.save(to: defaults)
    precondition(ViewerControlMode.load(from: defaults) == mode)
    precondition(mode.effective(shortcutAvailable: true, requiresNotice: false) == mode)
    precondition(mode.effective(shortcutAvailable: true, requiresNotice: true) == .always)
}
precondition(ViewerControlMode.hidden.effective(shortcutAvailable: false, requiresNotice: false) == .corner)

_ = NSApplication.shared
let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
panel.hidesOnDeactivate = false
panel.isOpaque = false
panel.backgroundColor = .clear
let source = NSRect(x: -100000, y: -100000, width: 640, height: 360)
let stop = NSButton(title: "Stop enhancement", target: nil, action: nil)
let label = NSTextField(labelWithString: "Aligned to source · interactive")
label.lineBreakMode = .byTruncatingTail
label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
stop.setContentCompressionResistancePriority(.required, for: .horizontal)
let stack = NSStackView(views: [label, stop])
stack.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
let corner = ViewerCornerControls(controls: stack, shortStopTitle: "Stop")
panel.contentView = corner
let event = NSEvent.enterExitEvent(with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0,
                                  windowNumber: panel.windowNumber, context: nil, eventNumber: 0,
                                  trackingNumber: 0, userData: nil)!
corner.present(in: source, mode: .corner, revealTitle: "Show")
let compact = panel.frame
precondition(panel.isVisible && compact.size == NSSize(width: 28, height: 28) && stack.isHidden)
precondition(compact.maxX == source.maxX - 12 && compact.maxY == source.maxY - 12)
// Passing over the tab briefly should never cover the picture.
corner.mouseEntered(with: event)
RunLoop.current.run(until: Date().addingTimeInterval(0.05))
corner.mouseExited(with: event)
RunLoop.current.run(until: Date().addingTimeInterval(0.18))
precondition(stack.isHidden && panel.frame == compact)
corner.mouseEntered(with: event)
RunLoop.current.run(until: Date().addingTimeInterval(0.07))
precondition(stack.isHidden)
corner.present(in: source, mode: .corner, revealTitle: "Show")
RunLoop.current.run(until: Date().addingTimeInterval(0.11))
let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
if reduceMotion { precondition(corner.layer?.animation(forKey: "viewerReveal") == nil) }
corner.layoutSubtreeIfNeeded()
precondition(!stack.isHidden && panel.frame.width > 220 && panel.frame.contains(compact))
precondition(stop.convert(stop.bounds, to: nil).maxX <= panel.frame.width - compact.width)
corner.mouseExited(with: event)
RunLoop.current.run(until: Date().addingTimeInterval(0.08))
precondition(!stack.isHidden)
corner.mouseEntered(with: event)
RunLoop.current.run(until: Date().addingTimeInterval(0.5))
precondition(!stack.isHidden)
corner.mouseExited(with: event)
RunLoop.current.run(until: Date().addingTimeInterval(0.30))
precondition(!stack.isHidden)
corner.present(in: source, mode: .corner, revealTitle: "Show")
RunLoop.current.run(until: Date().addingTimeInterval(0.18))
precondition(stack.isHidden && panel.frame == compact)
let handle = corner.subviews.compactMap { $0 as? NSButton }.first!
handle.performClick(nil)
precondition(!stack.isHidden)
panel.orderOut(nil)
corner.present(in: source, mode: .corner, revealTitle: "Show")
precondition(stack.isHidden && panel.frame == compact)
corner.present(in: source, mode: .always, revealTitle: "Show")
precondition(panel.isVisible && !stack.isHidden)
for width in [220, 162, 540] {
    let area = NSRect(x: source.minX, y: source.minY, width: CGFloat(width), height: 360)
    corner.present(in: area, mode: .always, revealTitle: "Show")
    corner.layoutSubtreeIfNeeded()
    precondition(label.isHidden == (width < 250))
    precondition(stop.title == (width == 162 ? "Stop" : "Stop enhancement"))
    precondition(area.contains(panel.frame) && stop.frame.width >= stop.intrinsicContentSize.width)
}
stop.isHidden = true
corner.present(in: NSRect(x: source.minX, y: source.minY, width: 190, height: 360), mode: .always, revealTitle: "Show")
precondition(!label.isHidden)
corner.present(in: source, mode: .hidden, revealTitle: "Show")
corner.mouseEntered(with: event)
precondition(!panel.isVisible)
print("PASS viewer controls: isolated preferences, fallback, 28pt tab, dwell, click, cancellation, delayed collapse, narrow layout, emergency notice, reset and hide")
SWIFT
xcrun swiftc -swift-version 6 "$ROOT/Apps/Mac/UI/Enhancement/ViewerCornerControls.swift" "$TEST_DIR/main.swift" -o "$TEST_DIR/test"
"$TEST_DIR/test"
