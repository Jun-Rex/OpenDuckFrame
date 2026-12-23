#!/bin/bash
# Exercise the actual AppKit footer when a quality report becomes available.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
python3 - "$ROOT" "$tmp/main.swift" <<'PY'
from pathlib import Path
import sys
s=(Path(sys.argv[1])/'Apps/Mac/UI/Enhancement/EnhancementWorkbench.swift').read_text()
def section(begin,end):
    i=s.index(begin)
    return s[i:s.index(end,i)]
Path(sys.argv[2]).write_text('''import AppKit
enum EnhancementText {
    static func t(_ en: String, _ zh: String) -> String { zh }
}
@MainActor private class SPActivityPrivacy {
    static let shared: SPActivityPrivacy? = SPActivityPrivacy()
    func attachFeedbackButton(_ b: NSButton) { b.title = "反馈效果…"; b.isHidden = true }
}
''' + section('private final class CollapsingLabel:', 'final class EnhancementWorkbenchController:') + '''
@MainActor private class Fixture: NSObject {
    let statusLabel=FittingLabel(labelWithString:"")
    let statsLabel=CollapsingLabel(labelWithString:""), budgetLabel=CollapsingLabel(labelWithString:"")
    let statusIcon=NSImageView(), footerStack=NSStackView()
    var startButton:NSButton?, stopButton:NSButton?, delayedStartButton:NSButton?, qualityReportButton:NSButton?
    var actionButtons:NSStackView?
    @objc func start() {}
    @objc func stop() {}
    @objc func startDelayedWindow() {}
''' + section('    private func column(_ views:', '    private func divider()') +
section('    private func button(_ title:', '    private func showSourceTitle')+
section('    private func runPanel()','    private final class TopDownDocument') + '''
    func check(_ width: CGFloat, _ title: String) {
        let footer=runPanel()
        let view=NSView(frame:NSRect(x:0,y:0,width:width,height:112))
        view.addSubview(footer)
        footer.translatesAutoresizingMaskIntoConstraints=false
        footer.widthAnchor.constraint(equalToConstant:width).isActive=true
        footer.topAnchor.constraint(equalTo:view.topAnchor).isActive=true
        footer.leadingAnchor.constraint(equalTo:view.leadingAnchor).isActive=true
        statusLabel.stringValue="正在补帧"
        statsLabel.stringValue="目标 ≈60 · 输出 59.6 FPS"
        view.layoutSubtreeIfNeeded()
        footerStack.orientation = .vertical
        footerStack.alignment = .trailing
        let report=qualityReportButton!
        report.title=title
        report.isHidden=false
        startButton?.isHidden=true
        stopButton?.isHidden=false
        view.layoutSubtreeIfNeeded()
        let available=statsLabel.bounds.width
        let needed=(statsLabel.stringValue as NSString).size(withAttributes:[.font:statsLabel.font!]).width
        precondition(available >= needed && statusLabel.bounds.width >= needed && report.bounds.width <= 140,
                     "footer at \\(width) shows only \\(available) pt for \\(needed) pt of FPS, button \\(report.bounds.width)")
        let statusRect=statsLabel.convert(statsLabel.bounds,to:footer)
        let buttonRect=report.convert(report.bounds,to:footer)
        precondition(buttonRect.minX >= statusRect.maxX && buttonRect.maxX <= width+4 && buttonRect.width>20)
    }
}
_ = NSApplication.shared
for width in [CGFloat(348), 480, 546] {
    for text in ["反馈效果…", "取消待发送", "查看反馈编号", "Report Quality…", "Cancel Report", "View Receipt"] {
        Fixture().check(width,text)
    }
}
print("18 workbench feedback layouts keep status, target FPS and report controls visible")
''')
PY
xcrun swiftc -swift-version 6 "$tmp/main.swift" -o "$tmp/test"
"$tmp/test"
