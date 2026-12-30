import AVFoundation
import AppKit

/// Plays a trial export over the same moments of the original, in a loop, with a line to drag between them.
@MainActor final class ExportPreview: NSView {
    var onFailure: (() -> Void)?

    private let original = AVPlayer(), enhanced = AVPlayer()
    private let originalLayer = AVPlayerLayer(), enhancedLayer = AVPlayerLayer(), uncovered = CALayer()
    private let divider = CompareDivider()
    private var split = 0.5
    private var start = CMTime.zero
    private var speed: Float = 1
    private var observers: [NSKeyValueObservation] = []
    private var notifications: [NSObjectProtocol] = []
    private enum Phase { case waiting, seeking, playing }
    private var phase = Phase.waiting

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
        let left = AVPlayerItem(url: movie), right = AVPlayerItem(url: clip)
        original.replaceCurrentItem(with: left)
        enhanced.replaceCurrentItem(with: right)
        let center = NotificationCenter.default
        for item in [left, right] {
            observers.append(item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                Task { @MainActor in self?.statusChanged(item) }
            })
            notifications.append(center.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification,
                                                     object: item, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.enhanced.currentItem === right else { return }
                    self.fail()
                }
            })
        }
        notifications.append(center.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,
                                                 object: right, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.enhanced.currentItem === right, self.phase == .playing else { return }
                self.restart()
            }
        })
    }

    func stop() {
        observers.removeAll()
        notifications.forEach { NotificationCenter.default.removeObserver($0) }
        notifications.removeAll()
        phase = .waiting
        for player in [original, enhanced] {
            player.pause()
            player.currentItem?.cancelPendingSeeks()
            player.replaceCurrentItem(with: nil)
        }
    }

    private func fail() {
        stop()
        onFailure?()
    }

    private func statusChanged(_ item: AVPlayerItem) {
        guard original.currentItem === item || enhanced.currentItem === item else { return }
        if item.status == .failed { fail() }
        else if phase == .waiting { restart() }
    }

    /// Both start at the same instant of the host clock, so they stay on the same moment.
    private func restart() {
        guard let left = original.currentItem, let right = enhanced.currentItem,
              left.status == .readyToPlay, right.status == .readyToPlay else { return }
        // Both ready callbacks can see two ready items. Claim this start before
        // either seek can suspend, or duplicate pairs can cancel opposite sides.
        phase = .seeking
        original.pause()
        enhanced.pause()
        Task { @MainActor [weak self, start] in
            // Seek these items, never a replacement installed in the same players.
            async let one = left.seek(to: start, toleranceBefore: .zero, toleranceAfter: .zero)
            async let two = right.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
            let finished = await (one, two)
            guard let self, original.currentItem === left, enhanced.currentItem === right else { return }
            guard finished.0, finished.1 else { fail(); return }
            phase = .playing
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
