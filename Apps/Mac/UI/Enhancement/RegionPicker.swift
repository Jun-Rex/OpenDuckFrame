import AppKit

/// Lets the viewer drag out the part of a source to enhance. One at a time.
@MainActor final class RegionPicker: NSPanel {
    private static var current: RegionPicker?
    private let view = RegionPickerView()
    private let done: (CGRect?) -> Void

    /// `area` is the source's picture on screen. Reports the choice as a fraction of it, measured from
    /// the top left, or nil when the viewer cancels.
    static func show(over area: NSRect, done: @escaping (CGRect?) -> Void) {
        current?.finish(nil)
        let picker = RegionPicker(area: area, done: done)
        current = picker
        picker.makeKeyAndOrderFront(nil)
        picker.makeFirstResponder(picker.view)
    }

    static var isShown: Bool { current != nil }
    static func cancel() { current?.finish(nil) }

    private init(area: NSRect, done: @escaping (CGRect?) -> Void) {
        self.done = done
        super.init(contentRect: area, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 4)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        ignoresMouseEvents = false
        contentView = view
        view.minimum = { [weak self] in
            // The smallest picture the enhancer takes, in points on this display, and one for snapping to whole points.
            let scale = self?.backingScaleFactor ?? 2
            return NSSize(width: 160 / scale + 1, height: 90 / scale + 1)
        }
        view.done = { [weak self] in self?.finish($0) }
    }

    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { finish(nil) }

    private func finish(_ region: CGRect?) {
        guard Self.current === self else { return }
        Self.current = nil
        orderOut(nil)
        done(region)
    }
}

@MainActor private final class RegionPickerView: NSView {
    var minimum: () -> NSSize = { .zero }
    var done: ((CGRect?) -> Void)?
    private var start: NSPoint?
    private var selection = NSRect.zero
    private var tooSmall = false

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { done?(nil) } else { super.keyDown(with: event) }
    }

    override func mouseDown(with event: NSEvent) {
        start = clamped(event)
        selection = .zero
        tooSmall = false
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start else { return }
        let end = clamped(event)
        selection = NSRect(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(end.x - start.x), height: abs(end.y - start.y))
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard start != nil else { return }
        start = nil
        let least = minimum()
        guard selection.width >= least.width, selection.height >= least.height else {
            tooSmall = true
            selection = .zero
            needsDisplay = true
            return
        }
        done?(CGRect(x: selection.minX / bounds.width, y: 1 - selection.maxY / bounds.height,
                     width: selection.width / bounds.width, height: selection.height / bounds.height))
    }

    private func clamped(_ event: NSEvent) -> NSPoint {
        let point = convert(event.locationInWindow, from: nil)
        return NSPoint(x: min(max(point.x, 0), bounds.width), y: min(max(point.y, 0), bounds.height))
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.45).setFill()
        bounds.fill()
        if !selection.isEmpty {
            NSColor.clear.setFill()
            selection.fill(using: .copy)
            NSColor.controlAccentColor.setStroke()
            let border = NSBezierPath(rect: selection.insetBy(dx: 1, dy: 1))
            border.lineWidth = 2
            border.stroke()
            return
        }
        let text = tooSmall ? EnhancementText.t("That area is too small. Drag a larger one.", "选得太小了，请框大一点")
            : EnhancementText.t("Drag over the part to enhance · Esc to cancel", "拖动框出要增强的部分 · 按 Esc 取消")
        let line = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 15, weight: .semibold), .foregroundColor: NSColor.white])
        let size = line.size()
        let plate = NSRect(x: bounds.midX - size.width / 2 - 14, y: bounds.midY - size.height / 2 - 8,
                           width: size.width + 28, height: size.height + 16)
        NSColor.black.withAlphaComponent(0.7).setFill()
        NSBezierPath(roundedRect: plate, xRadius: 9, yRadius: 9).fill()
        line.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2))
    }
}
