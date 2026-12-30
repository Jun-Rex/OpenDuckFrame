#if !SP_APP_STORE
import Foundation

/// A short live interval. Missing metrics are -1. No media, names or identifiers.
struct SPPerformanceSample: Sendable {
    let reason: String
    let cadence: String
    let limit: String
    let input: String
    let processing: String
    let output: String
    let multiplier: Int
    let seconds: Int
    let sourceFPS: Int
    let targetFPS: Int
    let presentedFPS: Int
    let hz: Int
    let scheduled: Int
    let generated: Int
    let original: Int
    let synthetic: Int
    let late: Int
    let deadline: Int
    let queue: Int
    let evicted: Int
    let skipped: Int
    let frameP95: Int
    let readyP95: Int
    let bufferMs: Int
}

/// Reads an existing UI snapshot. Retain only scalar baselines and a single
/// result, never the processor's dictionary, timelines or surface references.
struct SPPerformanceMonitor {
    private(set) var candidate: SPPerformanceSample?
    private(set) var latest: SPPerformanceSample?

    private struct Epoch: Equatable {
        let source, config, measurement, clock: UInt64
        let width, height, outputWidth, outputHeight, hz, multiplier, detectedFPS: Int
        let captureFallback: Bool
    }

    private struct Point {
        let time: TimeInterval
        let motionHost: UInt64
        let planned, held, generated, original, synthetic: Int
        let late, deadline, queue, evicted, nativeSkipped, budgetSkipped, interrupted: Int
    }

    private enum Condition { case lowRate, searching, uneven }

    private var epoch: Epoch?
    private var previous: Point?
    private var warmSince: TimeInterval?
    private var condition: Condition?
    private var start: Point?

    init() {}
    mutating func reset() { self = Self() }

    private mutating func interrupt() {
        previous = nil
        warmSince = nil
        condition = nil
        start = nil
    }

    private static func size(_ w: Int, _ h: Int) -> String {
        guard (1...65536).contains(w), (1...65536).contains(h) else { return "unknown" }
        switch w * h {
        case ...(854 * 480): return "sd"
        case ...(1280 * 720): return "720p"
        case ...(1920 * 1080): return "1080p"
        case ...(2560 * 1440): return "1440p"
        case ...(3840 * 2160): return "4k"
        default: return "larger"
        }
    }

    mutating func observe(stats: [String: Any], now: TimeInterval, visible: Bool, active: Bool) {
        // A stopped session keeps the last valid sample for the user's explicit report.
        guard active, now.isFinite, stats["stopped"] as? Bool != true,
              stats["interpolationActive"] as? Bool == true || (stats["syntheticFail"] as? Int ?? 0) > 0,
              stats["snapshotStale"] as? Bool != true,
              let source = stats["sourceGeneration"] as? UInt64,
              let config = stats["configVersion"] as? UInt64,
              let measurement = stats["measurementEpoch"] as? UInt64,
              let clock = stats["clockEpoch"] as? UInt64 else {
            interrupt()
            return
        }
        func count(_ key: String) -> Int { stats[key] as? Int ?? -1 }
        func positive(_ key: String, max: Double = 1000) -> Double {
            guard let x = (stats[key] as? NSNumber)?.doubleValue, x > 0, x <= max else { return -1 }
            return x
        }

        let delay = (stats["delayMs"] as? NSNumber)?.doubleValue ?? -1
        let automatic = stats["automaticVideoCadence"] as? Bool == true
        let movie = automatic ? count("detectedVideoFPS") : -1
        let fast = movie <= 0 ? LiveFPSOverlay.fastRate(stats) : nil
        let detected = fast.map { Int($0.input) } ?? movie
        let unknownRate = automatic && detected <= 0
        let captureFallback = unknownRate && LiveFPSOverlay.usingCaptureTiming(stats)
        let hz = positive("displayRefreshHz")
        let multiplier = stats["rateKind"] as? String == "fixedFPS" ? 0 : count("rateRequestedMultiplier")
        let current = Epoch(source: source, config: config, measurement: measurement, clock: clock,
                            width: count("sourceWidth"), height: count("sourceHeight"),
                            outputWidth: count("resolvedOutputWidth"), outputHeight: count("resolvedOutputHeight"),
                            hz: Int(hz.rounded()), multiplier: (0...4).contains(multiplier) ? multiplier : 0,
                            detectedFPS: detected, captureFallback: captureFallback)
        if current != epoch {
            reset()
            epoch = current
        }
        let observable = visible && stats["presentationEndpoint"] as? String == "output" &&
            stats["viewMode"] as? String == "enhanced"
        // When the engine fails, the output window can close. An earlier
        // successful interval no longer describes this attempt. A normal
        // switch back to the workbench still preserves the last visible one.
        let failed = stats["interpolationActive"] as? Bool == false && count("syntheticFail") > 0
        if !observable, latest != nil, !failed {
            interrupt()
            return
        }
        if let previous, now >= previous.time, now - previous.time < 1 { return }

        let evidence = stats["r7ContentChange"] as? [String: Any]
        let matches = evidence?["generation"] as? UInt64 == source &&
            evidence?["configVersion"] as? UInt64 == config && evidence?["measurementEpoch"] as? UInt64 == measurement
        let point = Point(time: now, motionHost: matches ? (evidence?["host"] as? UInt64 ?? 0) : 0,
                          planned: count("epochScheduled"), held: count("epochStaticHoldPhases"),
                          generated: count("syntheticOK"), original: count("epochPhysicalSource"),
                          synthetic: count("epochPhysicalSynthetic"), late: count("r9LatePhysicalSynthetic"),
                          deadline: count("epochDeadline"), queue: count("epochQueueDrops"),
                          evicted: count("slotEvictionDrops"), nativeSkipped: count("nativeBudgetSkippedPhases"),
                          budgetSkipped: count("rateBudgetSkippedPhases"), interrupted: count("interrupted"))
        let timed = observable && stats["outputPresentationUntimed"] as? Bool == false
        let rate = automatic ? ((1...1000).contains(detected) ? Double(detected) : -1) : positive("overlayInputEstimateFPS")
        let target = unknownRate ? -1 : fast?.target ?? positive("estimatedRequestedFPS")
        let cadence = captureFallback ? "unknown" : unknownRate ? "searching" : automatic ? "locked" : "off"
        let budget = stats["rateBudgetLimit"] as? String
        let effective = count("rateEffectiveMultiplier")
        // A display may fit only a smaller whole multiplier, e.g. 2×24 on
        // 60 Hz. Never hide a compute downgrade by using its lowered rate.
        let ceiling = budget == "display" && effective > 0 ? min(hz, rate * Double(effective)) : hz
        let achievable = min(ceiling, target)
        let passthrough = stats["nativeBudgetActive"] as? Bool == true ||
            (budget == "display" && effective == 1) ||
            (hz > 0 && rate > 0 && hz <= rate * 1.02)
        let limit: String
        if passthrough || budget == "display" { limit = "display" }
        else if budget == "compute" || stats["r9BudgetLimited"] as? Bool == true { limit = "compute" }
        else if stats["delayClamped"] as? Bool == true { limit = "buffer" }
        else if hz > 0 && target > hz * 1.02 { limit = "display" }
        else { limit = hz > 0 ? "none" : "unknown" }

        let p95 = timed ? positive("intervalP95Ms", max: 60000) : -1
        func sample(from base: Point?, reason: String) -> SPPerformanceSample {
            let elapsed = base.map { now - $0.time } ?? 0
            func delta(_ current: Int, _ first: Int?) -> Int {
                guard let first, first >= 0, current >= first, current - first <= 500_000 else { return -1 }
                return current - first
            }
            let planned = delta(point.planned, base?.planned), held = delta(point.held, base?.held)
            let originals = timed ? delta(point.original, base?.original) : -1
            let synthetic = timed ? delta(point.synthetic, base?.synthetic) : -1
            let native = delta(point.nativeSkipped, base?.nativeSkipped)
            let skipped = delta(point.budgetSkipped, base?.budgetSkipped)
            let fps = elapsed > 0 && min(originals, synthetic) >= 0 ? Double(originals + synthetic) / elapsed : -1
            return SPPerformanceSample(
                reason: reason, cadence: cadence, limit: limit,
                input: Self.size(current.width, current.height),
                processing: Self.size(count("processingWidth"), count("processingHeight")),
                output: Self.size(current.outputWidth, current.outputHeight),
                multiplier: current.multiplier, seconds: Int(elapsed.rounded()),
                sourceFPS: Int(rate.rounded()), targetFPS: Int(target.rounded()),
                presentedFPS: fps <= 1000 ? Int(fps.rounded()) : -1, hz: current.hz,
                scheduled: held >= 0 && planned >= held ? planned - held : -1,
                generated: delta(point.generated, base?.generated), original: originals, synthetic: synthetic,
                late: timed ? delta(point.late, base?.late) : -1, deadline: delta(point.deadline, base?.deadline),
                queue: delta(point.queue, base?.queue), evicted: delta(point.evicted, base?.evicted),
                skipped: min(native, skipped) >= 0 && native + skipped <= 500_000 ? native + skipped : -1,
                frameP95: Int(p95.rounded()), readyP95: Int(positive("captureToOutputReadyP95ms", max: 60000).rounded()),
                bufferMs: (0...60000).contains(delay) ? Int(delay.rounded()) : -1)
        }

        // An invisible first sample can still describe the selected plan
        // for a manual report. Never claim a measured rate for that period.
        if !observable {
            interrupt()
            latest = sample(from: nil, reason: "unknown")
            return
        }
        defer { previous = timed ? point : nil }
        guard let prior = previous, (1...3).contains(now - prior.time),
              point.interrupted == prior.interrupted, point.original >= prior.original,
              point.synthetic >= prior.synthetic, point.planned >= prior.planned, point.held >= prior.held,
              point.generated >= prior.generated, point.late >= prior.late, point.queue >= prior.queue,
              point.deadline >= prior.deadline, point.evicted >= prior.evicted,
              point.nativeSkipped >= prior.nativeSkipped, point.budgetSkipped >= prior.budgetSkipped else {
            interrupt()
            latest = sample(from: nil, reason: timed && passthrough ? "display_limit" : "unknown")
            return
        }
        let snapshot = sample(from: prior, reason: !timed ? "unknown" : passthrough ? "display_limit" : "manual")
        latest = snapshot
        let held = point.held - prior.held
        guard candidate == nil, !passthrough, timed, hz > 0, snapshot.presentedFPS >= 0,
              point.motionHost > prior.motionHost, snapshot.scheduled >= 0,
              held == 0 || held < snapshot.scheduled else {
            interrupt()
            return
        }
        if warmSince == nil { warmSince = prior.time }
        guard prior.time - (warmSince ?? now) >= 6 else { return }

        let actual = Double(snapshot.original + snapshot.synthetic) / (now - prior.time)
        let problem: Condition?
        if captureFallback {
            // A capture clock can deliver a complete conversion below the
            // refresh rate. Only flag a sustained loss of all planned phases.
            problem = snapshot.scheduled > 0 && snapshot.synthetic == 0 && actual < hz * 0.98 ? .lowRate : nil
        } else if unknownRate {
            problem = actual < hz * 0.98 ? .searching : nil
        } else if rate > 0 && achievable > rate && actual < achievable * 0.90 {
            problem = .lowRate
        } else if rate > 0 && achievable > rate && p95 > 2500 / achievable {
            problem = .uneven
        } else {
            problem = nil
        }
        if condition != problem {
            condition = problem
            start = problem == nil ? nil : prior
        }
        guard let problem, let first = start, now - first.time >= (problem == .searching ? 10 : 8) else { return }
        let reason: String
        switch problem {
        case .searching: reason = "cadence_unlocked"
        case .uneven: reason = "uneven"
        case .lowRate:
            let shown = (point.original - first.original) + (point.synthetic - first.synthetic)
            if point.synthetic == first.synthetic || Double(shown) <= rate * (now - first.time) * 1.05 {
                reason = "no_gain"
            } else if point.deadline > first.deadline || point.late > first.late ||
                      point.queue > first.queue || point.evicted > first.evicted {
                reason = "late_or_dropped"
            } else {
                reason = "partial_gain"
            }
        }
        candidate = sample(from: first, reason: reason)
    }
}
#endif
