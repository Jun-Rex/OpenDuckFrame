import AVFoundation
import AppKit

/// Plays a trial export over the same moments of the original, in a loop, with a line to drag between them.
@MainActor final class ExportPreview: NSView {
    private let original = AVPlayer(), enhanced = AVPlayer()
    private let originalLayer = AVPlayerLayer(), enhancedLayer = AVPlayerLayer(), uncovered = CALayer()
    private let divider = CompareDivider()
    private var split = 0.5
    private var start = CMTime.zero
    private var speed: Float = 1
    private var observers: [NSKeyValueObservation] = []
    private var ending: NSObjectProtocol?

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        for (player, surface) in [(original, originalLayer), (enhanced, enhancedLayer)] {
            player.isMuted = true
            player.automaticallyWaitsToMinimizeStalling = false
            player.actionAtItemEnd = .pause
            surface.player = player
            layer?.addSublayer(surface)
        }
        uncovered.backgroundColor = NSColor.black.cgColor
        enhancedLayer.mask = uncovered
        addSubview(divider)
        divider.onDrag = { [weak self] x in
            guard let self, let window else { return }
            split = CompareDivider.split(at: x, in: window.convertToScreen(convert(bounds, to: nil)))
            needsLayout = true
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// `begin` is where the enhanced clip starts in `movie`.
    func play(_ movie: URL, from begin: Double, against clip: URL, slowdown: Int) {
        stop()
        start = CMTime(seconds: begin, preferredTimescale: 600_000)
        speed = 1 / Float(slowdown)
        original.replaceCurrentItem(with: AVPlayerItem(url: movie))
        enhanced.replaceCurrentItem(with: AVPlayerItem(url: clip))
        for item in [original, enhanced].compactMap(\.currentItem) {
            observers.append(item.observe(\.status) { [weak self] _, _ in
                Task { @MainActor in self?.restart() }
            })
        }
        ending = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,
                                                        object: enhanced.currentItem, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.restart() }
        }
    }

    func stop() {
        observers.removeAll()
        if let ending { NotificationCenter.default.removeObserver(ending) }
        ending = nil
        for player in [original, enhanced] {
            player.pause()
            player.replaceCurrentItem(with: nil)
        }
    }

    /// Both start at the same instant of the host clock, so they stay on the same moment.
    private func restart() {
        guard let left = original.currentItem, let right = enhanced.currentItem,
              left.status == .readyToPlay, right.status == .readyToPlay else { return }
        original.pause()
        enhanced.pause()
        Task { @MainActor in
            async let one = original.seek(to: start, toleranceBefore: .zero, toleranceAfter: .zero)
            async let two = enhanced.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
            guard await one, await two, original.currentItem === left, enhanced.currentItem === right else { return }
            let host = CMTimeAdd(CMClockGetTime(CMClockGetHostTimeClock()), CMTime(value: 1, timescale: 4))
            original.setRate(speed, time: start, atHostTime: host)
            enhanced.setRate(1, time: .zero, atHostTime: host)
        }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        originalLayer.frame = bounds
        enhancedLayer.frame = bounds
        uncovered.frame = NSRect(x: bounds.width * split, y: 0, width: bounds.width * (1 - split), height: bounds.height)
        CATransaction.commit()
        divider.place(split, in: bounds)
    }

    func localize() { divider.localize() }
}
