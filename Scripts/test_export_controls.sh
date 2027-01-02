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

# Replace process launch and Dock attention. Deliver actual button actions to the queue.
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
    private var window: NSWindow?
    private let loadPopup = NSPopUpButton()
    private var popups: [NSPopUpButton] { [loadPopup] }
    private enum Size: Int { case upscaleNone = 0, fourK = 2160 }
    private enum Cleanup { case none, noise }
    private enum SPOfflineCodec { case HEVC10, proRes422HQ }
    private struct Track {
        let type: String
        let keep: Set<SPOfflineCodec>
        func isKept(in codec: SPOfflineCodec) -> Bool { keep.contains(codec) }
    }
    private struct SPOfflineMediaInfo {
        let height: Int
        let hdr10Plus: Bool
        let joined: Bool
        let tracks: [Track]
        let dynamicRange = "hdr10", dolbyVision = ""
        func dropsDynamicMetadata(in codec: SPOfflineCodec) -> Bool { hdr10Plus && (joined || codec != .HEVC10) }
        func reaches(_ size: Size) -> Bool { height >= size.rawValue }
    }
""" + part("    private struct Movie {", "    private struct Trial {") + """
    private var movies: [Movie] = []
    private var codec = SPOfflineCodec.HEVC10
    private var upscale = Size.fourK
    private var slowdown = 1
    private var cleanup = Cleanup.none
    private var sharpness = 0
    private var interpolates: Bool { slowdown > 1 }
""" + part("    var statusTitle:", "    /// The command is always") +
      part("    private func exportEnded(", "    /// Each state").replace("NSApp.requestUserAttention(.informationalRequest)", "") +
      part("    private var load:", "    // MARK: Window") +
      part("    private static let ranges =", "    private func refreshQueue()") +
      """
    private func checkTrial() {
        let large = Movie(url: URL(fileURLWithPath: "/fixture/large.mkv"),
            info: SPOfflineMediaInfo(height: 2160, hdr10Plus: true, joined: true, tracks: [
                Track(type: "audio", keep: [])]))
        let small = Movie(url: URL(fileURLWithPath: "/fixture/small.mov"),
            info: SPOfflineMediaInfo(height: 720, hdr10Plus: false, joined: false, tracks: [
                Track(type: "video", keep: []), Track(type: "subtitle", keep: [.HEVC10, .proRes422HQ]),
                Track(type: "subtitle", keep: [.proRes422HQ])]))
        movies = [large, small]
        let subtitle = EnhancementText.t("1 subtitle track", "1 条字幕")
        let audio = EnhancementText.t("1 audio track", "1 条音轨")
        precondition(trialMovie?.info.height == 720 && notes.count == 1)
        precondition(notes[0].contains(subtitle) && !notes[0].contains(audio))
        codec = .proRes422HQ
        precondition(notes.isEmpty)
        codec = .HEVC10
        upscale = .upscaleNone
        precondition(trialMovie == nil && notes.isEmpty)
        cleanup = .noise
        precondition(trialMovie?.info.height == 2160)
        precondition(notes.count == 2 && notes[1].contains(audio) && notes[1].contains(subtitle))
        // HDR10+ stays in an HEVC copy of an ordinary movie, and is lost in ProRes.
        movies = [Movie(url: large.url, info: SPOfflineMediaInfo(height: 2160, hdr10Plus: true, joined: false, tracks: []))]
        precondition(notes.isEmpty)
        codec = .proRes422HQ
        precondition(notes.count == 1 && notes[0].contains("HDR10+"))
        codec = .HEVC10
        movies = [large, small]
        cleanup = .none
        sharpness = 25
        precondition(trialMovie?.info.height == 2160)
        sharpness = 0
        slowdown = 2
        let candidate = trialMovie
        precondition(candidate?.info.height == 2160)
        let trialRange = ExportTrialRange(button: NSButton())
        let problem: (() -> String)? = nil
        let trial: (paused: String?, comparable: Bool)? = (nil, true)
        let verdict: (() -> String)? = { "Estimate" }
        let bar = NSProgressIndicator(), message = NSTextField(wrappingLabelWithString: "")
        for trying in [true, false] {
""" + part("        let status = if let problem", "        message.isHidden =") + """
            precondition(notes.count == 2 && notes.allSatisfy(message.stringValue.contains))
            precondition(message.stringValue.contains("Estimate") == !trying)
        }
    }
""" +
      "    func choices(keeping: Bool) {\n" +
      part("        let chosen = popups", "        func sized") +
      part("        fill(loadPopup,", "        fillRates(chosen:") + r"""
    }

    private func checkRange() {
        let range = ExportTrialRange(button: NSButton())
        let source = URL(fileURLWithPath: "/fixture/movie.mp4")
        range.configure(source: source, duration: 6771.24, enabled: true)
        let controls = range.arrangedSubviews.compactMap { $0 as? NSStackView }.flatMap(\.arrangedSubviews)
        let field = controls.compactMap { $0 as? NSTextField }.first { $0.isEditable }!
        let slider = controls.compactMap { $0 as? NSSlider }.first!
        let stepper = controls.compactMap { $0 as? NSStepper }.first!
        let preset = controls.compactMap { $0 as? NSPopUpButton }.first!
        precondition(field.stringValue == "56:20" && range.start == 3380)
        for (index, expected) in [(1, 0.0), (3, 6761.0), (2, 3380.0)] {
            preset.menu!.performActionForItem(at: index)
            precondition(range.start == expected && stepper.doubleValue == expected)
        }
        func enter(_ text: String) {
            field.stringValue = text
            range.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: field))
        }
        for wrong in ["", "-2", "0::02", "1:60", "1:52:42", "0:02.0", "x"] {
            enter(wrong)
            precondition(!range.commit() && range.validationMessage != nil && range.start == 3380)
        }
        enter("1：02：03")
        precondition(range.commit() && range.start == 3723 && slider.doubleValue == 3723)
        stepper.doubleValue += 1
        stepper.sendAction(stepper.action, to: stepper.target)
        precondition(field.stringValue == "1:02:04" && range.start == 3724)
        slider.doubleValue = 100.7
        slider.sendAction(slider.action, to: slider.target)
        precondition(field.stringValue == "1:41" && range.start == 101)
        range.configure(source: source, duration: 6771.24, enabled: true)
        precondition(range.start == 101)
        range.configure(source: URL(fileURLWithPath: "/fixture/another.mp4"), duration: 6771.24, enabled: true)
        precondition(range.start == 3380)
        range.configure(source: source, duration: 6.5, enabled: true)
        precondition(range.start == 0 && !field.isEnabled && !slider.isEnabled && !preset.isEnabled)
    }

    func run() {
        checkRange()
        checkTrial()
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
        job.output = "/fixture/First.mp4"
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
        let name = row.subviews.compactMap { $0 as? NSTextField }.first!
        let bar = row.subviews.compactMap { $0 as? NSProgressIndicator }.first!
        precondition(name.stringValue == "First.mp4" && name.toolTip?.contains(path.path) == true)
        precondition(paused[0].accessibilityLabel()?.contains("First.mp4") == true)
        paused[0].performClick(nil)
        precondition(queue.sent == ["resume", job.id])
        paused[1].performClick(nil)
        precondition(queue.sent == ["cancel", job.id])
        let link = Job(input: "https://example.invalid/video.mp4", arguments: [])
        precondition(show(link).count == 1)
        precondition(name.toolTip == nil)
        queue.set([job, link])
        precondition(queue.runnable.map(\.id) == [link.id])
        var transfer = link
        transfer.start()
        for phase in ["downloading", "waiting"] {
            transfer.phase = phase
            queue.set([transfer])
            precondition(statusTitle == OfflineExportText.status(transfer))
        }
        transfer.cancelRequested = true
        queue.set([transfer])
        precondition(statusTitle == EnhancementText.t("Stopping…", "正在停止…"))

        // The first job can finish after a newer export of the same source.
        var other = Job(input: path.path, arguments: ["--out", "/fixture/Second.mp4"])
        other.created = job.created.addingTimeInterval(1)
        _ = show(other)
        precondition(name.stringValue == "Second.mp4")
        other.finish(nil)
        job.resume()
        _ = show(job)
        precondition(name.stringValue == "First.mp4" && !bar.isHidden && bar.doubleValue == 0.42)
        precondition(OfflineExportText.status(job) == EnhancementText.t("Waiting · 42%", "排队中 · 42%"))
        queue.set([job, other])
        job.start()
        job.finish("source_changed")
        let expected = EnhancementText.t("The original changed. Check it before retrying.", "原片已更改，请确认文件后再试。")
        precondition(OfflineExportText.status(job) == expected)
        precondition(OfflineExportText.error(NSError(domain: SPOfflineErrorDomain, code: 13)) == expected)
        let store = JobStore.standard
        precondition(FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path ==
                     URL(fileURLWithPath: CommandLine.arguments[2]).resolvingSymlinksInPath().path)
        try! store.transaction { try store.save(job); try store.save(other) }
        queue.ended = { [weak self] in self?.exportEnded($0) }
        queue.refresh()
        precondition(unseen?.id == job.id && statusTitle == EnhancementText.t("Export didn't finish", "导出没有完成"))
        unseen = nil
        queue.refresh()
        precondition(unseen == nil)
        job.retry()
        queue.set([job, other])
        job.finish(nil)
        try! store.save(job)
        queue.refresh()
        precondition(unseen?.id == job.id && statusTitle == EnhancementText.t("Export finished", "导出完成"))
        // Simultaneous completion must also surface the failure.
        job.retry()
        other.retry()
        queue.set([job, other])
        job.finish("incomplete_source")
        other.finish(nil)
        try! store.transaction { try store.save(job); try store.save(other) }
        queue.refresh()
        precondition(unseen?.error == "incomplete_source")
        precondition(OfflineExportText.status(job) == OfflineExportText.error(NSError(domain: SPOfflineErrorDomain, code: 14)))
        precondition(OfflineExportText.status(job) != OfflineExportText.error(nil))
        queue.set([])
        precondition(statusTitle == nil)
        print("Batch trial, warnings, export load, pause, resume, stop and menu status passed", CommandLine.arguments[1])
    }
}
NSApplication.shared.setActivationPolicy(.prohibited)
Controls().run()
""")
PY
xcrun swiftc -swift-version 6 -target arm64-apple-macosx14.0 Apps/Mac/CLI/JobStore.swift Apps/Mac/UI/Enhancement/ExportTrialRange.swift "$work/main.swift" -o "$work/controls"
for language in en zh; do
    mkdir "$work/home/$language"
    HOME="$work/home/$language" CFFIXED_USER_HOME="$work/home/$language" "$work/controls" "$language" "$work/home/$language"
done
