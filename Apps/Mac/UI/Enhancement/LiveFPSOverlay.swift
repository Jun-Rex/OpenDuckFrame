import Foundation

// Uses only the current committed processor snapshot; an edited but unapplied
// control, an old source, and a stale sample cannot contribute a target label.
enum LiveFPSOverlay {
    static func fresh(stats: [String: Any], now: TimeInterval, receipt: TimeInterval,
                      generation: UInt64, config: UInt64, running: Bool, paused: Bool) -> Bool {
        running && !paused && receipt > 0 && now >= receipt && now - receipt < 1.5 &&
            (stats["snapshotStale"] as? Bool) != true &&
            (stats["sourceGeneration"] as? UInt64) == generation &&
            (stats["configVersion"] as? UInt64) == config
    }

    // In automatic mode the capture meter also sees desktop updates. Only the
    // detector can identify the cadence of the video behind those updates.
    static func input(_ stats: [String: Any], automatic: Bool) -> Double? {
        guard stats["snapshotStale"] as? Bool != true, stats["pumpedInputSequence"] as? UInt64 != 0 else { return nil }
        if automatic {
            guard stats["automaticVideoCadence"] as? Bool == true else { return nil }
            if let fps = stats["detectedVideoFPS"] as? Int, fps == 24 || fps == 25 || fps == 30 {
                return Double(fps)
            }
            return fastRate(stats)?.input
        }
        guard let fps = stats["overlayInputEstimateFPS"] as? Double, fps.isFinite, fps > 0 else { return nil }
        return fps
    }

    // A display-matched session can run on capture timestamps even without a movie lock.
    // Keep the source rate unknown: capture callbacks can include unrelated desktop updates.
    static func usingCaptureTiming(_ stats: [String: Any]) -> Bool {
        stats["videoUsingCaptureTiming"] as? Bool == true
    }

    static func multiplierLabel(_ multiplier: Int, detecting: Bool, chinese: Bool) -> String {
        let label = (chinese ? "目标" : "Target") + " \(multiplier)×"
        return detecting ? label + (chinese ? " · 识别中…" : " · Detecting…") : label
    }

    // Shared by the HUD and footer. Never derive a target from presentation
    // rate, capture ceiling, display refresh rate, or the throttled multiplier.
    static func target(_ stats: [String: Any], active: Bool, automatic: Bool,
                       chinese: Bool, compact: Bool) -> String {
        guard active, stats["snapshotStale"] as? Bool != true,
              stats["pumpedInputSequence"] as? UInt64 != 0 else { return "" }
        if stats["gameAdaptiveRate"] as? Bool == true,
           let fps = stats["gameAdaptiveFPS"] as? Double, fps.isFinite, fps > 0 {
            return (chinese ? "目标 " : "Target ") + String(format: "%.0f", fps) + (compact ? "" : " FPS")
        }
        let fixed = stats["rateKind"] as? String == "fixedFPS"
        let multiplier = requestedMultiplier(stats)
        let auto = !fixed && (automatic || stats["automaticVideoCadence"] as? Bool == true)
        var requested = stats["estimatedRequestedFPS"] as? Double ?? -1
        if let fast = fastRate(stats) {
            return (chinese ? "目标 ≈" : "Target ≈") + String(Int(fast.target)) + (compact ? "" : " FPS")
        }
        if let matched = matchedTarget(stats) {
            return (chinese ? "目标" : "Target") + String(format: matched.rounded() == matched ? " %.0f" : " %.2f", matched) + (compact ? "" : " FPS")
        }
        if fixed, let n = stats["fixedFPSNumerator"] as? Int, let d = stats["fixedFPSDenominator"] as? Int,
           n > 0, d > 0 {
            requested = Double(n) / Double(d)
        } else if auto || (multiplier > 1 && (!requested.isFinite || requested <= 0)) {
            guard multiplier > 1 else { return "" }
            guard let source = input(stats, automatic: auto) else {
                return multiplierLabel(multiplier, detecting: auto && !usingCaptureTiming(stats), chinese: chinese)
            }
            requested = source * Double(multiplier)
        }
        guard requested.isFinite, requested > 0 else { return "" }
        let approximate = !fixed && (multiplier > 1 || stats["requestedFPSIsEstimated"] as? Bool == true)
        let label = chinese ? "目标" : "Target"
        if compact {
            let format = approximate ? " ≈%.0f" : (requested.rounded() == requested ? " %.0f" : " %.2f")
            return label + String(format: format, requested)
        }
        let effective = stats["rateEffectiveMultiplier"] as? Int ?? multiplier
        let limited = multiplier > 1 && effective >= 1 && effective < multiplier && !native(stats)
        let suffix = multiplier > 1 ? (limited ? " (\(multiplier)×→\(effective)×)" : " (\(multiplier)×)") : ""
        let format = fixed && requested.rounded() != requested ? "%.2f" : "%.1f"
        return label + (approximate ? " ≈" : " ") + String(format: format, requested) + suffix + " FPS"
    }

    // A fast source stays on the capture clock. Show its actual multiplier cap,
    // never infer an extra movie rate from the window's callback frequency.
    static func fastRate(_ stats: [String: Any]) -> (input: Double, target: Double)? {
        guard stats["automaticVideoCadence"] as? Bool == true,
              let fps = stats["fastVideoFPS"] as? Int, [48, 50, 60].contains(fps),
              let multiplier = stats["fastVideoMultiplier"] as? Int, [1, 2, 4].contains(multiplier)
        else { return nil }
        return (Double(fps), Double(fps * multiplier))
    }

    static func matchedTarget(_ stats: [String: Any]) -> Double? {
        if let fast = fastRate(stats) { return fast.target }
        guard let fps = stats["matchedTargetFPS"] as? Double, fps.isFinite, fps > 0 else { return nil }
        return fps
    }

    private static func requestedMultiplier(_ stats: [String: Any]) -> Int {
        guard stats["rateKind"] as? String == "multiplier" else { return 0 }
        return stats["rateRequestedMultiplier"] as? Int ?? stats["rateMultiplier"] as? Int ?? 0
    }

    fileprivate static func native(_ stats: [String: Any]) -> Bool {
        stats["nativeBudgetActive"] as? Bool == true ||
            (stats["rateBudgetLimit"] as? String == "display" && stats["rateEffectiveMultiplier"] as? Int == 1)
    }

    static func clickChange(_ stats: [String: Any], chinese: Bool) -> String? {
        guard stats["mouseMonitorActive"] as? Bool == true,
              stats["outputPresentationUntimed"] as? Bool != true,
              let count = stats["gameChangeSamples"] as? Int, count > 0,
              let ms = stats["gameClickToChangeMs"] as? Double, ms.isFinite, ms > 0, ms <= 500 else { return nil }
        var line = (chinese ? "点击→画面变化 " : "Click → visual change ") + String(format: "≈%.1f\u{00a0}ms", ms)
        line += chinese ? " · \(count) 次" : " · n=\(count)"
        if count >= 20, let p95 = stats["gameClickToChangeP95Ms"] as? Double,
           p95.isFinite, p95 >= ms, p95 <= 500 {
            line += String(format: " · P95\u{00a0}%.1f\u{00a0}ms", p95)
        }
        return line
    }

    static func text(stats: [String: Any], now: TimeInterval, receipt: TimeInterval,
                     generation: UInt64, config: UInt64, running: Bool, paused: Bool,
                     committed: Bool, interpolation: Bool, canObserve: Bool,
                     outputObservable: Bool, chinese: Bool, automatic: Bool = false) -> String {
        let current = canObserve && fresh(stats: stats, now: now, receipt: receipt, generation: generation,
                                           config: config, running: running, paused: paused)
            && stats["pumpedInputSequence"] as? UInt64 != 0
        let auto = automatic || stats["automaticVideoCadence"] as? Bool == true
        func value(_ rate: Double?) -> String {
            guard let rate, rate.isFinite, rate > 0 else { return "—" }
            return String(format: "%.1f", rate)
        }
        let source = current ? input(stats, automatic: auto) : nil
        let active = current && committed && interpolation
        let goal = target(stats, active: active, automatic: auto, chinese: chinese, compact: false)
        let sourceLabel = auto ? (chinese ? "片源" : "Source") : (chinese ? "内容" : "Content")
        let content = sourceLabel + (source == nil ? " —" : " ≈" + value(source))
        let first = goal.isEmpty ? content + " FPS" : (source == nil ? goal : content + " · " + goal)
        // Without presentation times (monitor off, virtual display) any presented rate is a stale sample.
        let timed = current && outputObservable && stats["outputPresentationUntimed"] as? Bool != true
        let output = timed ? stats["overlayPresentedFPS"] as? Double : nil
        let display = current ? (stats["displayRefreshHz"] as? Double ?? 0) : 0
        let screen = display.isFinite && display > 0 ? String(format: "%.0f", display) : "—"
        let multiplier = requestedMultiplier(stats)
        let effective = stats["rateEffectiveMultiplier"] as? Int ?? multiplier
        let showBudget = active && (!auto || source != nil || usingCaptureTiming(stats))
        let limited = showBudget && matchedTarget(stats) == nil && effective >= 1 && effective < multiplier
        let displayLimited = stats["rateBudgetLimit"] as? String == "display"
        let passthrough = showBudget && native(stats) ? (chinese ? " · 原生直通" : " · Native passthrough")
            : (limited ? (displayLimited ? (chinese ? " · 屏幕上限" : " · Limited by display")
                                        : (chinese ? " · 算力受限" : " · Limited by compute")) : "")
        let lines = first + "\n" + (chinese ? "呈现" : "Presented") + " \(value(output)) FPS · " +
            (chinese ? "屏幕" : "Display") + " \(screen) Hz" + passthrough
        guard active, timed, stats["favorsLatency"] as? Bool == true,
              stats["measureMouseLatency"] as? Bool == true else { return lines }

        // Both timers use original presentations. An observed change can
        // arrive later than the next original, and need not be a response.
        func time(_ key: String, approximate: Bool = false) -> String {
            guard let ms = stats[key] as? Double, ms.isFinite, ms >= 0 else { return "—" }
            return (approximate ? "≈" : "") + String(format: "%.1f\u{00a0}ms", ms)
        }
        let click = stats["mouseMonitorActive"] as? Bool == true ? time("mouseToPresentMs", approximate: true) : "—"
        let timing = lines + "\n" + (chinese ? "点击→下一原帧 " : "Click → next original ") + click +
            (chinese ? " · 处理 " : " · Processing\u{00a0}") + time("gameProcessingMs")
        return timing + (clickChange(stats, chinese: chinese).map { "\n" + $0 } ?? "")
    }
}

/// How long the picture takes to reach the screen, and why pictures go missing.
/// Reads counters the processor already keeps; a cause is named only when they show it.
struct LiveHealth {
    enum Cause { case smooth, compute, heat, lowPower, missingOriginals }
    private struct Sample { let time: TimeInterval, key: String, scheduled: Int, late: Int }
    private var samples: [Sample] = []

    /// Share of generated pictures that missed their moment during the last four seconds.
    private(set) var missed = 0.0
    private(set) var cause: Cause?
    private(set) var latencyMs: Double?
    private var usesOriginals = false
    private var longGapMs: Double?

    init() {}

    /// Files count whole pairs of originals. A negative value means there is no measurement.
    init(missed share: Double, latencyMs delay: Double) {
        if delay > 0 { latencyMs = delay }
        guard share >= 0 else { return }
        judge(share, hot: ProcessInfo.processInfo.thermalState.rawValue >= 2, saving: ProcessInfo.processInfo.isLowPowerModeEnabled)
    }

    mutating func reset() { self = LiveHealth() }

    private mutating func judge(_ share: Double, hot: Bool, saving: Bool) {
        missed = min(1, max(0, share))
        cause = missed < 0.03 ? .smooth : hot ? .heat : saving ? .lowPower : .compute
    }

    mutating func observe(_ stats: [String: Any], now: TimeInterval) {
        func count(_ key: String) -> Int { (stats[key] as? NSNumber)?.intValue ?? 0 }
        let key = "\(count("sourceGeneration")):\(count("configVersion")):\(count("measurementEpoch"))"
        if samples.last.map({ $0.key != key }) == true { samples.removeAll() }
        // Pictures skipped on purpose, for content already at the display's rate, were never missed.
        samples.append(.init(time: now, key: key,
                             scheduled: count("epochScheduled") - count("nativeBudgetSkippedPhases") - count("rateBudgetSkippedPhases"),
                             late: count("epochDeadline") + count("epochTurnedAway")))
        // Keep one sample older than the window so it always spans four seconds.
        while samples.count > 2, now - samples[1].time >= 4 { samples.removeFirst() }
        // Only original frames share the same clock across prediction
        // settings. Never substitute the old mixed reading while waiting.
        usesOriginals = stats["favorsLatency"] as? Bool == true
        let median = stats[usesOriginals ? "gameSourceToDisplayMs" : "captureToDisplayMedianMs"] as? Double ?? -1
        latencyMs = median.isFinite && median > 0 && stats["outputPresentationUntimed"] as? Bool != true &&
            stats["snapshotStale"] as? Bool != true ? median : nil
        // A single long display gap barely moves a four-second loss
        // percentage. Report the measured interval without attributing
        // a stall to the GPU, capture source or another application.
        longGapMs = nil
        if stats["outputPresentationUntimed"] as? Bool != true, stats["snapshotStale"] as? Bool != true,
           let p95 = stats["intervalP95Ms"] as? Double, p95 > 0,
           let longest = stats["intervalMaxMs"] as? Double, longest.isFinite, longest >= max(100, 3*p95) {
            longGapMs = longest
        }
        guard stats["outputPresentationUntimed"] as? Bool != true, stats["snapshotStale"] as? Bool != true else {
            missed = 0; cause = nil; return
        }
        if let first = samples.first, let last = samples.last, last.time - first.time >= 2,
           last.scheduled - first.scheduled >= 24 {
            judge(Double(last.late - first.late) / Double(last.scheduled - first.scheduled),
                  hot: count("processThermalState") >= 2, saving: stats["processLowPowerMode"] as? Bool == true)
        } else {
            missed = 0; cause = nil
        }
        if usesOriginals, stats["nativeBudgetActive"] as? Bool != true, stats["gameOriginalShortfall"] as? Bool == true {
            cause = .missingOriginals
        }
    }

    func text(chinese: Bool) -> String {
        var parts: [String] = []
        if let latencyMs {
            let name = usesOriginals ? (chinese ? "原画上屏" : "Original to screen") : (chinese ? "延迟" : "Latency")
            parts.append(name + String(format: chinese ? " %.0f 毫秒" : " %.0f ms", latencyMs))
        }
        let share = max(1, Int((missed * 100).rounded()))
        switch cause {
        case .smooth:
            if let longGapMs {
                parts.append(String(format: chinese ? "最长间隔 %.0f 毫秒" : "Longest gap %.0f ms", longGapMs))
            } else {
                parts.append(chinese ? "流畅" : "Smooth")
            }
        case .missingOriginals: parts.append(chinese ? "部分原帧未上屏" : "Missed originals")
        case .compute: parts.append(chinese ? "漏帧 \(share)%" : "\(share)% missed")
        case .heat: parts.append(chinese ? "漏帧 \(share)% · 温度偏高" : "\(share)% missed · High temperature")
        case .lowPower: parts.append(chinese ? "漏帧 \(share)% · 低电量模式" : "\(share)% missed · Low Power Mode")
        case nil: break
        }
        return parts.joined(separator: " · ")
    }
}

/// What a start did to the picture, counted from frames that reached the screen.
/// The requested rate is never reported as a result.
struct LiveOutcome {
    enum Result: Equatable {
        case raised(from: Int, to: Int)
        case added(Int, to: Int)
        /// Nothing to add: the picture already fills the display, or the chosen settings add no more.
        case enough(Int, fillsDisplay: Bool)
        case still
        case behind

        func text(window: Bool, chinese: Bool) -> String {
            switch self {
            case let .raised(from, to):
                return chinese ? "已从每秒 \(from) 帧补到 \(to) 帧" : "Raised from \(from) to \(to) FPS"
            case let .added(count, to):
                return chinese ? "每秒补了 \(count) 帧，现在每秒 \(to) 帧" : "Adding \(count) frames per second, now \(to) FPS"
            case .enough(let fps, true):
                return chinese ? "画面本来就有每秒 \(fps) 帧，已到屏幕上限，不用补" : "Already \(fps) FPS, as much as this display shows"
            case .enough(let fps, false):
                return chinese ? "画面本来就有每秒 \(fps) 帧，按现在的设置不用再补" : "Already \(fps) FPS. These settings add no more"
            case .still:
                return chinese ? "画面现在没在动，动起来就会补帧" : "Nothing is moving yet. Frames are added once it does"
            case .behind where window:
                return chinese ? "这台 Mac 忙不过来，没能补上，把窗口调小再试" : "This Mac can't keep up, so nothing was added. Try a smaller window"
            case .behind:
                return chinese ? "这台 Mac 忙不过来，没能补上，可在工作台用「框选区域」只补一部分"
                    : "This Mac can't keep up, so nothing was added. Use Select Area in the workbench"
            }
        }
    }

    private struct Sample { let time: TimeInterval, original: Int, synthetic: Int, planned: Int, late: Int }
    private var key = ""
    /// Since the output appeared, or since the picture last stood still.
    private var began: TimeInterval?
    /// Measure only from here on, once the queue is full and the movie rate is known.
    private var ready: TimeInterval = 0
    private var source: Int?
    private var first: Sample?
    private var last: TimeInterval = 0
    /// Measurements in a row without a net gain, and those of them without one added frame.
    private var flat = (slow: 0, empty: 0)
    private var reportedStill = false

    /// The output is hidden. Frames from before and after never share one measurement.
    mutating func pause() {
        began = nil
        first = nil
        flat = (0, 0)
    }

    /// Call while the output is visible. Returns each result once.
    mutating func observe(_ stats: [String: Any], receipt time: TimeInterval, automatic: Bool) -> Result? {
        // The counters belong to the moment they arrived. Across a gap they describe neither side.
        guard time > last else { return nil }
        if time - last > 1 { first = nil; flat = (0, 0) }
        last = time
        // Without presentation times nothing can be counted.
        guard stats["outputPresentationUntimed"] as? Bool != true else { pause(); return nil }
        func count(_ key: String) -> Int { (stats[key] as? NSNumber)?.intValue ?? 0 }
        let sample = Sample(time: time, original: count("epochPhysicalSource"), synthetic: count("epochPhysicalSynthetic"),
                            planned: count("epochScheduled") - count("epochStaticHoldPhases"),
                            late: count("epochDeadline") + count("epochTurnedAway"))
        let current = "\(count("sourceGeneration")):\(count("configVersion")):\(count("measurementEpoch"))"
        if current != key { key = current; first = nil; flat = (0, 0) }
        if began == nil { began = time; ready = time + 1 }
        // Until a movie's rate is found, its frames are spaced more coarsely.
        let source = LiveFPSOverlay.input(stats, automatic: automatic).map { Int($0.rounded()) }
        if automatic, source != self.source { first = nil; flat = (0, 0); ready = max(ready, time + 0.5) }
        // A game's estimate wavers by a frame or two.
        if let source, let old = self.source, abs(source - old) * 10 > old { flat = (0, 0) }
        self.source = source
        guard let start = first, sample.original >= start.original, sample.synthetic >= start.synthetic else {
            if time >= ready { first = sample }
            return nil
        }
        let seconds = time - start.time
        guard seconds >= 2, let began else { return nil }
        first = sample
        func rate(_ count: Int) -> Int { Int((Double(count) / seconds).rounded()) }
        let made = sample.synthetic - start.synthetic, added = rate(made)
        let shown = rate(sample.original - start.original + made)
        let planned = sample.planned - start.planned

        guard shown >= 5 || rate(planned) >= 10 else {
            flat = (0, 0)
            self.began = time
            defer { reportedStill = true }
            return reportedStill ? nil : .still
        }
        let display = Int((stats["displayRefreshHz"] as? Double ?? 0).rounded())
        func enough(_ fps: Int) -> Result { .enough(fps, fillsDisplay: display > 0 && fps >= display - 1) }
        if LiveFPSOverlay.native(stats) { return source.map(enough) }
        if let source {
            if added > 0, shown > source { return .raised(from: source, to: shown) }
        } else {
            // Finding a movie's rate takes a few seconds. Some pictures never have one.
            guard !automatic || time - began >= 6 else { return nil }
            if added >= 5 { return .added(added, to: shown) }
        }
        // One slow stretch can be the engine warming up.
        flat = (flat.slow + 1, made == 0 ? flat.empty + 1 : 0)
        guard flat.slow >= 2 else { return nil }
        let overloaded = stats["rateBudgetLimit"] as? String == "compute" || stats["rateBudgetPassthrough"] as? Bool == true ||
            (planned >= 24 && (sample.late - start.late) * 2 >= planned)
        if added > 0 { return overloaded || source != nil ? .added(added, to: shown) : nil }
        // Even one added frame makes "nothing was added" untrue.
        guard flat.empty >= 2 else { return nil }
        if overloaded { return .behind }
        // Small changes, such as a cursor, add nothing on a Mac that keeps up well.
        return source.flatMap { $0 >= 24 ? enough($0) : nil }
    }
}

enum LiveRuntimeStatus {
    static let interactiveBudgetWarning = "互动预算已用尽，赶不上的帧会计入覆盖率"
    /// A game that is too much for this Mac. Until the next attempt it plays without added pictures.
    static let gameRestWarning = "游戏暂时只放原画面"
    static let budgetWarnings = [interactiveBudgetWarning, gameRestWarning]
    static func nativePassthroughIsCurrent(stats: [String: Any], now: TimeInterval, receipt: TimeInterval,
                                           generation: UInt64, config: UInt64, running: Bool, paused: Bool,
                                           committed: Bool, interpolation: Bool, pending: Bool) -> Bool {
        committed && interpolation && !pending && (stats["nativeBudgetActive"] as? Bool) == true &&
            LiveFPSOverlay.fresh(stats: stats, now: now, receipt: receipt, generation: generation,
                                 config: config, running: running, paused: paused)
    }
    static func shouldClearDisplayedWarning(_ displayed: String, localizedWarning: String, nativeCurrent: Bool) -> Bool {
        nativeCurrent && displayed == localizedWarning
    }
}
