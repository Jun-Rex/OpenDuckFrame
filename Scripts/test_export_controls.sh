#!/bin/bash
# Exercise the AppKit export controls without opening a panel, rendering media or starting a worker.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir "$work/home"
python3 - "$work/main.swift" <<'PY'
from pathlib import Path
import sys
base = Path("Apps/Mac/UI/Enhancement")
ui = (base / "OfflineExport.swift").read_text()
queue = (base / "ExportQueue.swift").read_text()

def part(start, end):
    at = ui.index(start)
    return ui[at:ui.index(end, at)]

# Replace only the process launch. Deliver the actual button actions to the queue.
stop = queue.index("{", queue.index("private func run(")) + 1
Path(sys.argv[1]).write_text("""import AppKit
let SPOfflineErrorDomain = "fixture"
enum EnhancementText {
    static func t(_ en: String, _ zh: String) -> String { CommandLine.arguments[1] == "zh" ? zh : en }
}
""" + queue[:stop] + """
        sent = arguments
        done?(true)
    }
    var sent: [String] = []
    func set(_ fixtures: [Job]) { jobs = fixtures }
}
""" + part("@MainActor enum OfflineExportText", "/// Chooses how to export") +
      part("@MainActor private final class ExportJobRow", "private final class ExportFlippedView") + r"""
@MainActor final class Controls {
    private let queue = ExportQueue.shared
    private var unseen: Job?
    private let loadPopup = NSPopUpButton()
    private var popups: [NSPopUpButton] { [loadPopup] }
""" + part("    var statusTitle:", "    /// The command is always") +
      part("    private var load:", "    private var hasWork:") +
      "    func choices(keeping: Bool) {\n" +
      part("        let chosen = popups", "        func sized") +
      part("        fill(loadPopup,", "        fillRates(chosen:") + r"""
    }

    func run() {
        let path = URL(fileURLWithPath: "/fixture/" + String(repeating: "Film-", count: 20) + ".mov")
        choices(keeping: false)
        precondition(load == "high")
        for (index, name) in ["low", "medium", "high"].enumerated() {
            loadPopup.selectItem(at: index)
            choices(keeping: true)
            queue.add([path], [], load: load) { precondition($0) }
            precondition(queue.sent == ["add", "--load", name, "--", path.path])
        }

        let row = ExportJobRow()
        row.frame = NSRect(x: 0, y: 0, width: 472, height: ExportJobRow.height)
        func show(_ job: Job) -> [NSButton] {
            row.show(job, changing: false, failed: false, togglePause: {
                self.queue.togglePause(job) { precondition($0) }
            }, action: { self.queue.cancel(job) })
            row.layoutSubtreeIfNeeded()
            let buttons = row.subviews.compactMap { $0 as? NSStackView }.first!.arrangedSubviews
                .compactMap { $0 as? NSButton }.filter { !$0.isHidden }
            for button in buttons {
                let box = button.convert(button.bounds, to: row)
                precondition(box.minX > 0 && box.maxX <= row.bounds.width + 4)
            }
            return buttons
        }
        var job = Job(input: path.path, arguments: [])
        job.start()
        job.phase = "progress"
        job.fraction = 0.42
        let running = show(job)
        precondition(running.count == 2 && running[0].title == EnhancementText.t("Pause", "暂停"))
        running[0].performClick(nil)
        precondition(queue.sent == ["pause", job.id])
        job.requestPause()
        precondition(!show(job)[0].isEnabled)
        job.hold()
        queue.set([job])
        precondition(queue.runnable.isEmpty && !queue.active.isEmpty)
        precondition(statusTitle == EnhancementText.t("Exports paused · 1", "导出已暂停 · 1 个"))
        precondition(OfflineExportText.status(job) == EnhancementText.t("Paused · 42%", "已暂停 · 42%"))
        let paused = show(job)
        precondition(paused.count == 2 && paused[0].title == EnhancementText.t("Resume", "继续"))
        paused[0].performClick(nil)
        precondition(queue.sent == ["resume", job.id])
        paused[1].performClick(nil)
        precondition(queue.sent == ["cancel", job.id])
        let link = Job(input: "https://example.invalid/video.mp4", arguments: [])
        precondition(show(link).count == 1)
        queue.set([job, link])
        precondition(queue.runnable.map(\.id) == [link.id])
        print("Export load, pause, resume, stop and menu status passed", CommandLine.arguments[1])
    }
}
NSApplication.shared.setActivationPolicy(.prohibited)
Controls().run()
""")
PY
xcrun swiftc -swift-version 6 -target arm64-apple-macosx14.0 Apps/Mac/CLI/JobStore.swift "$work/main.swift" -o "$work/controls"
for language in en zh; do
    HOME="$work/home" CFFIXED_USER_HOME="$work/home" "$work/controls" "$language"
done
