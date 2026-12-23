import AppKit

/// The line between the original (left) and the enhanced picture (right).
@MainActor final class CompareDivider: NSView {
    private static let width: CGFloat = 220
    private static let grip: CGFloat = 36

    /// Reports the pointer's horizontal screen position while the line is dragged.
    var onDrag: ((CGFloat) -> Void)?
    private let line = NSView()
    private let handle = NSView()
    private let arrows = NSImageView()
    private let original = CompareDivider.label()
    private let enhanced = CompareDivider.label()

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        line.wantsLayer = true
        line.layer?.backgroundColor = NSColor.white.cgColor
        line.layer?.shadowColor = NSColor.black.cgColor
        line.layer?.shadowOpacity = 0.5
        line.layer?.shadowRadius = 2
        line.layer?.shadowOffset = .zero
        handle.wantsLayer = true
        handle.layer?.backgroundColor = NSColor.white.cgColor
        handle.layer?.cornerRadius = Self.grip / 2
        handle.layer?.shadowColor = NSColor.black.cgColor
        handle.layer?.shadowOpacity = 0.35
        handle.layer?.shadowRadius = 4
        handle.layer?.shadowOffset = .zero
        arrows.image = NSImage(systemSymbolName: "arrow.left.and.right", accessibilityDescription: nil)
        arrows.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
        arrows.contentTintColor = .black
        handle.addSubview(arrows)
        for view in [line, handle, original, enhanced] { addSubview(view) }
        localize()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    static func split(at x: CGFloat, in area: NSRect) -> Double {
        area.width > 0 ? Double(min(max((x - area.minX) / area.width, 0.02), 0.98)) : 0.5
    }

    static func frame(_ split: Double, in area: NSRect) -> NSRect {
        NSRect(x: (area.minX + area.width * split - width / 2).rounded(), y: area.minY, width: width, height: area.height)
    }

    static func gripFrame(_ split: Double, in area: NSRect) -> NSRect {
        let frame = frame(split, in: area)
        return NSRect(x: frame.midX - grip / 2, y: frame.midY - grip / 2, width: grip, height: grip)
    }

    func place(_ split: Double, in area: NSRect) {
        let next = Self.frame(split, in: area)
        if frame != next { frame = next }
    }

    func localize() {
        original.stringValue = EnhancementText.t("Original", "原片")
        enhanced.stringValue = EnhancementText.t("Enhanced", "增强")
        setAccessibilityElement(true)
        setAccessibilityRole(.splitter)
        setAccessibilityLabel(EnhancementText.t("Compare side by side", "左右对比"))
        needsLayout = true
    }

    override func layout() {
        super.layout()
        line.frame = NSRect(x: bounds.midX - 1, y: 0, width: 2, height: bounds.height)
        handle.frame = NSRect(x: bounds.midX - Self.grip / 2, y: bounds.midY - Self.grip / 2, width: Self.grip, height: Self.grip)
        arrows.frame = handle.bounds
        // Clear of the player's title bar and of the controls along the bottom.
        let height: CGFloat = 24, y = bounds.height - height - max(16, bounds.height * 0.1)
        for (label, left) in [(original, true), (enhanced, false)] {
            let wide = min(ceil(label.intrinsicContentSize.width) + 16, bounds.width / 2 - 14)
            label.frame = NSRect(x: left ? bounds.midX - 10 - wide : bounds.midX + 10, y: y, width: wide, height: height)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return bounds.contains(local) && abs(local.x - bounds.midX) <= Self.grip / 2 ? self : nil
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { onDrag?(NSEvent.mouseLocation.x) }
    override func mouseDragged(with event: NSEvent) { onDrag?(NSEvent.mouseLocation.x) }
    override func mouseUp(with event: NSEvent) {}
    override func resetCursorRects() {
        addCursorRect(NSRect(x: bounds.midX - Self.grip / 2, y: 0, width: Self.grip, height: bounds.height), cursor: .resizeLeftRight)
    }

    private static func label() -> NSTextField {
        let label = CompareLabel(labelWithString: "")
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.textColor = .white
        label.alignment = .center
        label.wantsLayer = true
        label.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.62).cgColor
        label.layer?.cornerRadius = 6
        return label
    }
}

/// Centers its one line of text vertically, which a plain label does not.
private final class CompareLabel: NSTextField {
    private final class Cell: NSTextFieldCell {
        override func drawingRect(forBounds rect: NSRect) -> NSRect {
            let height = cellSize(forBounds: rect).height
            return super.drawingRect(forBounds: rect.insetBy(dx: 0, dy: max(0, (rect.height - height) / 2)))
        }
    }
    override class var cellClass: AnyClass? { get { Cell.self } set {} }
}

/// The part of the line that takes the pointer above another app, whose window keeps every other click.
@MainActor final class CompareGrip: NSView {
    var onDrag: ((CGFloat) -> Void)?
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { onDrag?(NSEvent.mouseLocation.x) }
    override func mouseDragged(with event: NSEvent) { onDrag?(NSEvent.mouseLocation.x) }
    override func mouseUp(with event: NSEvent) {}
    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }
}
