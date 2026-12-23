import AppKit

@MainActor final class WorkbenchScrubber: NSView {
    // Mouse movement previews the destination locally. Only release sends
    // the same target/action that keyboard and accessibility controls use.
    private final class Slider: NSSlider {
        private var drag: (start: Double, thumbX: CGFloat?)?
        var dragging: Bool { drag != nil }

        override func mouseDown(with event: NSEvent) {
            guard isEnabled, let cell = cell as? NSSliderCell else { return }
            layoutSubtreeIfNeeded()
            let knob = cell.knobRect(flipped: isFlipped)
            let point = convert(event.locationInWindow, from: nil)
            drag = (doubleValue, knob.contains(point) ? point.x : nil)
            isHighlighted = true
            mouseDragged(with: event)
        }

        override func mouseDragged(with event: NSEvent) {
            guard let drag, let cell = cell as? NSSliderCell else { return }
            let radius = cell.knobRect(flipped: isFlipped).width / 2
            let track = cell.barRect(flipped: isFlipped).insetBy(dx: radius, dy: 0)
            guard track.width > 0 else { return }
            let x = convert(event.locationInWindow, from: nil).x
            let rtl = userInterfaceLayoutDirection == .rightToLeft
            // Relative motion avoids snapping a long movie to the nearest pixel.
            let origin = drag.thumbX ?? (rtl ? track.maxX : track.minX)
            let delta = (x - origin) / track.width * maxValue
            let base = drag.thumbX == nil ? 0 : drag.start
            doubleValue = min(max(base + (rtl ? -delta : delta), 0), maxValue)
            (target as? WorkbenchScrubber)?.showTimes()
        }

        override func mouseUp(with event: NSEvent) {
            guard let drag else { return }
            mouseDragged(with: event)
            cancelDrag()
            if drag.start != doubleValue { sendAction(action, to: target) }
        }

        // A slider's default percentage step can skip minutes of a film.
        override func keyDown(with event: NSEvent) {
            switch event.specialKey {
            case .leftArrow, .downArrow: _ = step(-5)
            case .rightArrow, .upArrow: _ = step(5)
            default: super.keyDown(with: event)
            }
        }

        override func accessibilityPerformIncrement() -> Bool { step(5) }
        override func accessibilityPerformDecrement() -> Bool { step(-5) }

        private func step(_ seconds: Double) -> Bool {
            guard isEnabled, !dragging else { return false }
            let next = min(max(doubleValue + seconds, minValue), maxValue)
            guard next != doubleValue else { return false }
            doubleValue = next
            return sendAction(action, to: target)
        }

        func cancelDrag() {
            drag = nil
            isHighlighted = false
        }
    }

    private let slider = Slider(frame: .zero)
    private let elapsed = NSTextField(labelWithString: "")
    private let remaining = NSTextField(labelWithString: "")
    private weak var player: PlayerViewController?
    private var session: UInt64?
    private var chinese: Bool?

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: 38)
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        isHidden = true
        slider.controlSize = .small
        slider.isVertical = false
        slider.isContinuous = false
        slider.target = self
        slider.action = #selector(sliderMoved)
        slider.translatesAutoresizingMaskIntoConstraints = false
        addSubview(slider)
        for label in [elapsed, remaining] {
            label.translatesAutoresizingMaskIntoConstraints = false
            label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            label.textColor = .secondaryLabelColor
            addSubview(label)
        }
        NSLayoutConstraint.activate([
            slider.leadingAnchor.constraint(equalTo: leadingAnchor),
            slider.trailingAnchor.constraint(equalTo: trailingAnchor),
            slider.topAnchor.constraint(equalTo: topAnchor),
            elapsed.leadingAnchor.constraint(equalTo: leadingAnchor),
            elapsed.bottomAnchor.constraint(equalTo: bottomAnchor),
            remaining.trailingAnchor.constraint(equalTo: trailingAnchor),
            remaining.firstBaselineAnchor.constraint(equalTo: elapsed.firstBaselineAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(player: PlayerViewController?) {
        let progress = player?.workbenchTimeline
        if slider.dragging {
            if self.player === player, session == progress?.session { return }
            slider.cancelDrag()
        }
        guard let player, let timeline = progress else {
            self.player = nil
            session = nil
            if !isHidden { isHidden = true }
            return
        }
        self.player = player
        session = timeline.session
        if isHidden { isHidden = false }
        let language = EnhancementText.chinese
        if chinese != language {
            chinese = language
            slider.setAccessibilityLabel(EnhancementText.t("Playback position", "播放进度"))
        }
        if slider.maxValue != timeline.duration { slider.maxValue = timeline.duration }
        if slider.doubleValue != timeline.position { slider.doubleValue = timeline.position }
        showTimes()
    }

    @objc private func sliderMoved() {
        guard let session, !slider.dragging else { return }
        showTimes()
        player?.workbenchSeek(to: slider.doubleValue, session: session)
    }

    private func showTimes() {
        let current = SPTimeText.clock(slider.doubleValue)
        let left = "−" + SPTimeText.clock(ceil(slider.maxValue - slider.doubleValue))
        if elapsed.stringValue != current {
            elapsed.stringValue = current
            slider.setAccessibilityValueDescription(current)
        }
        if remaining.stringValue != left { remaining.stringValue = left }
    }
}
