#!/bin/bash
# Real AVPlayer layers and seeks. Requires a logged-in desktop and ffmpeg.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir "$work/home"
ffmpeg -nostdin -v error -f lavfi -i testsrc2=size=320x180:rate=25 -t 5 \
  -c:v libx264 -pix_fmt yuv420p "$work/movie.mp4"
ffmpeg -nostdin -v error -ss 2 -i "$work/movie.mp4" -t 1.2 -r 50 \
  -c:v libx264 -pix_fmt yuv420p "$work/trial.mp4"

# Append the probe in the same file to observe private players without a shipping test API.
ui=Apps/Mac/UI/Enhancement
cat "$ui/ExportPreview.swift" > "$work/main.swift"
cat >> "$work/main.swift" <<'SWIFT'

enum EnhancementText {
    static func t(_ en: String, _ zh: String) -> String { en }
}

extension ExportPreview {
    private func waitFor(_ description: String, _ condition: () -> Bool) async {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while !condition() {
            precondition(ProcessInfo.processInfo.systemUptime < deadline, description)
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    func check(_ folder: URL) async {
        let movie = folder.appendingPathComponent("movie.mp4")
        let trial = folder.appendingPathComponent("trial.mp4")
        var failures = 0
        onFailure = { failures += 1 }
        for pass in 0..<12 {
            let begin = pass.isMultiple(of: 2) ? 0.0 : 2.0
            let factor = pass == 11 ? 2 : 1
            isHidden = true
            play(movie, from: begin, against: trial, slowdown: factor)
            isHidden = false
            await waitFor("stuck on the first frame at pass \(pass)") {
                originalLayer.isReadyForDisplay && enhancedLayer.isReadyForDisplay &&
                    enhanced.currentTime().seconds > 0.15 && original.currentTime().seconds > begin
            }
            let offset = (original.currentTime().seconds - begin) * Double(factor)
            precondition(abs(offset - enhanced.currentTime().seconds) < 0.06, "comparison drift")
            // Deliver both ready callbacks when both items are ready. Neither may re-seek.
            statusChanged(original.currentItem!)
            statusChanged(enhanced.currentItem!)
            precondition(phase == .playing && original.rate > 0 && enhanced.rate > 0)
        }
        await waitFor("near the end") { enhanced.currentTime().seconds > 0.85 }
        await waitFor("loop did not restart") {
            (0.1...0.6).contains(enhanced.currentTime().seconds) && original.rate == 0.5
        }
        precondition(abs((original.currentTime().seconds - 2) * 2 - enhanced.currentTime().seconds) < 0.06)

        // Replace the clip before a loop's asynchronous seeks finish.
        let previous = enhanced.currentItem!
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: previous)
        precondition(phase == .seeking)
        play(movie, from: 3, against: trial, slowdown: 1)
        NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: previous)
        await waitFor("replacement did not play") {
            original.currentTime().seconds > 3.1 && enhanced.currentTime().seconds > 0.1
        }
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: enhanced.currentItem)
        stop()
        try? await Task.sleep(nanoseconds: 400_000_000)
        precondition(original.currentItem == nil && enhanced.currentItem == nil && failures == 0)
        play(movie, from: 0, against: folder.appendingPathComponent("missing.mp4"), slowdown: 1)
        await waitFor("no failure reported") { failures == 1 }
        precondition(original.currentItem == nil && enhanced.currentItem == nil)
        print("Trial preview passed: 12 starts, duplicate ready, sync, slow loop, replace, stop, failure")
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let window = NSWindow(contentRect: NSRect(x: 50, y: 50, width: 472, height: 266),
                      styleMask: .borderless, backing: .buffered, defer: false)
let preview = ExportPreview()
window.contentView = preview
window.orderFrontRegardless()
Task { @MainActor in
    await preview.check(URL(fileURLWithPath: CommandLine.arguments[1]))
    window.orderOut(nil)
    exit(0)
}
app.run()
SWIFT
xcrun swiftc -swift-version 6 -target arm64-apple-macosx14.0 "$ui/CompareDivider.swift" "$work/main.swift" -o "$work/preview"
HOME="$work/home" CFFIXED_USER_HOME="$work/home" "$work/preview" "$work"
