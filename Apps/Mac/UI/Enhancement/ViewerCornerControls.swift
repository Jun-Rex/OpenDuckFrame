import AppKit

enum ViewerControlMode: String, CaseIterable {
    case always, corner, hidden

    private static let key = "OpenDuckFrameViewerControls"

    static func load(from defaults: UserDefaults = .standard) -> Self {
        defaults.string(forKey: key).flatMap(Self.init(rawValue:)) ?? .corner
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.key)
    }

    func effective(shortcutAvailable: Bool, requiresNotice: Bool) -> Self {
        // Input routing can make the controls click-through. Keep its emergency instructions visible.
        if requiresNotice { return .always }
        return self == .hidden && !shortcutAvailable ? .corner : self
    }
}

/// The nonactivating panel itself shrinks with the handle. A transparent full-size
/// overlay would still swallow clicks intended for the source window.
@MainActor final class ViewerCornerControls: NSView {
    private final class Handle: NSButton {
        override func draw(_ dirtyRect: NSRect) {
            NSColor.black.withAlphaComponent(0.62).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 3, dy: 2), xRadius: 7, yRadius: 7).fill()
            super.draw(dirtyRect)
        }
    }

    let controls: NSStackView
    private let handle = Handle()
    private var mode: ViewerControlMode = .corner
    private var source: NSRect = .zero
    private var expanded = false
    private var hoverChange: DispatchWorkItem?
    private lazy var controlsWidth = controls.widthAnchor.constraint(equalTo: widthAnchor)

    private let stopTitle: String
    private let shortStopTitle: String
    private let stopWidth: CGFloat

    init(controls: NSStackView, shortStopTitle: String) {
        self.controls = controls
        self.shortStopTitle = shortStopTitle
        let stop = controls.arrangedSubviews.last as? NSButton
        stopTitle = stop?.title ?? ""
        stopWidth = stop?.intrinsicContentSize.width ?? 0
        super.init(frame: .zero)
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.78).cgColor
        controls.translatesAutoresizingMaskIntoConstraints = false
        addSubview(controls)
        controls.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        controls.trailingAnchor.constraint(equalTo: trailingAnchor).isActive = true
        handle.title = ""
        handle.isBordered = false
        handle.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: nil)
        handle.imagePosition = .imageOnly
        handle.contentTintColor = .white
        handle.target = self
        handle.action = #selector(reveal)
        addSubview(handle)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { fatalError() }

    func present(in source: NSRect, mode: ViewerControlMode, revealTitle: String) {
        guard let window else { return }
        if mode == .hidden && self.mode == .hidden && !window.isVisible { return }
        if self.mode != mode || !window.isVisible {
            cancelHover()
            layer?.removeAnimation(forKey: "viewerReveal")
            expanded = false
            // A click aimed at the tab while it opens must not land on Stop.
            controls.edgeInsets.right = mode == .corner ? 30 : 10
        }
        self.mode = mode
        self.source = source
        guard mode != .hidden else {
            if window.isVisible { window.orderOut(nil) }
            return
        }
        if handle.toolTip != revealTitle {
            handle.toolTip = revealTitle
            handle.setAccessibilityLabel(revealTitle)
        }
        resizePanel()
        if !window.isVisible { window.orderFrontRegardless() }
    }

    private func resizePanel() {
        guard let window else { return }
        let compact = mode == .corner && !expanded
        let size: NSSize
        if compact {
            size = NSSize(width: 28, height: 28)
        } else {
            let available = max(1, source.width - 24)
            // A narrow source needs an intact Stop button. Never hide a standalone emergency notice.
            let items = controls.arrangedSubviews
            let stopOnly = available < max(200, stopWidth + 110) && items.count == 2 && !items[1].isHidden
            let title = stopOnly && available < stopWidth + 40 ? shortStopTitle : stopTitle
            if let stop = items.last as? NSButton, stop.title != title { stop.title = title }
            if let status = items.first as? NSTextField, status.isHidden != stopOnly {
                status.isHidden = stopOnly
            }
            let fit = controls.fittingSize
            size = NSSize(width: min(available, max(stopOnly ? 0 : 220, fit.width)),
                          height: max(40, fit.height))
        }
        let frame = NSRect(x: source.maxX - size.width - 12, y: source.maxY - size.height - 12,
                           width: size.width, height: size.height)
        if controls.isHidden != compact || handle.isHidden == compact {
            controls.isHidden = compact
            handle.isHidden = !compact
            layer?.backgroundColor = compact ? NSColor.clear.cgColor : NSColor.black.withAlphaComponent(0.78).cgColor
        }
        if window.frame != frame {
            controlsWidth.isActive = false
            window.setFrame(frame, display: true)
        }
        if compact {
            if handle.frame != bounds { handle.frame = bounds }
        } else if !controlsWidth.isActive {
            controlsWidth.isActive = true
        }
    }

    private func cancelHover() {
        hoverChange?.cancel()
        hoverChange = nil
    }

    private func setExpanded(_ value: Bool) {
        cancelHover()
        guard mode == .corner, window?.isVisible == true, expanded != value else { return }
        expanded = value
        resizePanel()
        // Change hit testing immediately. Fade in only the new surface, never a transparent wide panel.
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.25
        fade.toValue = 1
        fade.duration = value ? 0.15 : 0.10
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer?.add(fade, forKey: "viewerReveal")
    }

    @objc private func reveal() { setExpanded(true) }

    private func hover(_ inside: Bool) {
        cancelHover()
        guard mode == .corner, expanded != inside else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, let window = self.window, window.isVisible else { return }
            if !inside && window.frame.contains(NSEvent.mouseLocation) { return }
            self.setExpanded(inside)
        }
        hoverChange = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (inside ? 0.13 : 0.40), execute: work)
    }

    override func mouseEntered(with event: NSEvent) { hover(true) }
    override func mouseExited(with event: NSEvent) { hover(false) }
}
