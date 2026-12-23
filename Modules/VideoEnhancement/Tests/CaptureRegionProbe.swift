// Run with xcrun swift CaptureRegionProbe.swift /absolute/path/to/live.jsonl
import AppKit

final class RegionFixture: NSView {
    override var isFlipped: Bool { true }
    private var clicks = 0
    private var lastReport = ""
    private var pending = Data()
    private var log: FileHandle?

    override func mouseDown(with event: NSEvent) {
        clicks += 1
        print("source click", clicks, convert(event.locationInWindow, from: nil))
    }

    private var box: CGRect {
        let scale = window?.backingScaleFactor ?? 1
        func edges(_ length: CGFloat) -> (CGFloat, CGFloat) {
            let left = ceil(length * scale / 4), right = floor(length * scale * 3 / 4)
            return (left / scale, 2 * floor((right - left) / 2) / scale)
        }
        let (x, width) = edges(bounds.width), (y, height) = edges(bounds.height)
        return CGRect(x: x, y: y, width: width, height: height)
    }

    override func draw(_ dirtyRect: NSRect) {
        let box = self.box
        let pixel = 1 / (window?.backingScaleFactor ?? 1)
        NSColor.darkGray.setFill(); bounds.fill()
        NSColor.magenta.setFill(); box.insetBy(dx: -pixel, dy: -pixel).fill()
        NSColor.cyan.setFill(); box.fill()
        NSColor.black.setFill(); box.insetBy(dx: pixel, dy: pixel).fill()
        NSColor.white.setFill()
        for i in 1...7 {
            CGRect(x: bounds.width * CGFloat(i) / 8, y: 40, width: pixel, height: bounds.height - 80).fill()
        }
        let t = ProcessInfo.processInfo.systemUptime
        let x = box.midX + (box.width / 2 - 24) * sin(t * 2)
        NSColor.orange.setFill()
        NSBezierPath(ovalIn: CGRect(x: x - 18, y: box.midY - 18, width: 36, height: 36)).fill()
        let label = "ODF   (0.25, 0.25, 0.50, 0.50)    clicks \(clicks)"
        label.draw(at: CGPoint(x: 20, y: 48), withAttributes: [.foregroundColor: NSColor.white,
                  .font: NSFont.monospacedSystemFont(ofSize: 16, weight: .bold)])
    }

    func checkLog() {
        guard let window else { return }
        if log == nil { log = FileHandle(forReadingAtPath: CommandLine.arguments[1]) }
        guard let log else { return }
        pending.append(log.availableData)
        while let end = pending.firstIndex(of: 10) {
            let data = pending[..<end]
            pending.removeSubrange(...end)
            guard let row = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  row["targetWindowID"] as? Int == window.windowNumber,
                  row["outputPanelVisible"] as? Bool == true, row["outputPanelAlpha"] as? Double == 1,
                  let panel = row["outputPanelFrame"] as? [Double], panel.count == 4,
                  let capture = row["capture"] as? [String: Any],
                  let w = capture["pixelWidth"] as? Int, let h = capture["pixelHeight"] as? Int else { continue }
            let expected = window.convertToScreen(convert(box, to: nil))
            let scale = window.backingScaleFactor
            let errors = [panel[0] - expected.minX, panel[1] - expected.minY,
                          panel[0] + panel[2] - expected.maxX, panel[1] + panel[3] - expected.maxY].map { $0 * scale }
            let shared = row["sharedGeometry"] as? [String: Any]
            let report = "generation \(capture["generation"] ?? "?")  capture \(w)x\(h)  expected \(expected.width * scale)x\(expected.height * scale)  edges(px) \(errors)  clickThrough \(row["outputPanelClickThrough"] ?? "?")  presentedGeometry \(shared?["valid"] ?? "?")"
            if report != lastReport { print(report); lastReport = report }
        }
    }
}

precondition(CommandLine.arguments.count == 2, "Supply the app's new --odf-live-log path")
let app = NSApplication.shared
app.setActivationPolicy(.regular)
let frame = NSRect(x: 0, y: 0, width: 960, height: 640)
let window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                      backing: .buffered, defer: false)
window.title = "ODF Region Probe"
window.titlebarAppearsTransparent = true
window.isReleasedWhenClosed = false
window.setFrame(frame, display: false)
let view = RegionFixture(frame: frame)
window.contentView = view
window.center()
window.makeKeyAndOrderFront(nil)
app.activate(ignoringOtherApps: true)
let animation = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { _ in
    MainActor.assumeIsolated { view.needsDisplay = true }
}
let samples = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
    MainActor.assumeIsolated {
        if !window.isVisible { app.terminate(nil) }
        view.checkLog()
    }
}
app.run()
