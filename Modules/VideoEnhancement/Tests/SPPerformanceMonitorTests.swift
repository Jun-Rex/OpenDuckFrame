import Foundation

@main struct SPPerformanceMonitorTests {
    typealias Stats = [String: Any]

    // Emulate the Objective-C dictionary delivered by SPLiveProcessor.
    static func snapshot(_ i: Int, originals: Int = 60, synthetic: Int = 60) -> Stats {
        let motion: Stats = ["generation": NSNumber(value: 1), "configVersion": NSNumber(value: 2),
                             "measurementEpoch": NSNumber(value: 3), "host": NSNumber(value: 1000 + 50 * i)]
        return [
            "sourceGeneration": NSNumber(value: 1), "configVersion": NSNumber(value: 2),
            "measurementEpoch": NSNumber(value: 3), "clockEpoch": NSNumber(value: 4),
            "r7ContentChange": motion, "outputPresentationUntimed": NSNumber(value: false),
            "presentationEndpoint": "output", "viewMode": "enhanced", "interpolationActive": true,
            "automaticVideoCadence": true, "detectedVideoFPS": 30, "overlayInputEstimateFPS": 60.0,
            "rateRequestedMultiplier": 2, "estimatedRequestedFPS": 60.0, "displayRefreshHz": 60.0,
            "epochPhysicalSource": NSNumber(value: i * originals), "epochPhysicalSynthetic": i * synthetic,
            "epochScheduled": i * 60, "syntheticOK": i * 60, "epochStaticHoldPhases": 0,
            "r9LatePhysicalSynthetic": 0, "epochDeadline": 0, "slotEvictionDrops": 0, "interrupted": 0,
            "epochQueueDrops": 0, "nativeBudgetSkippedPhases": 0, "rateBudgetSkippedPhases": 0,
            "intervalP95Ms": 16.7, "captureToOutputReadyP95ms": 40.3, "delayMs": 83.33,
            "sourceWidth": 2560, "sourceHeight": 1440, "resolvedOutputWidth": 2560, "resolvedOutputHeight": 1440,
            "processingWidth": 1280, "processingHeight": 720,
        ]
    }

    static func run(_ count: Int = 10, originals: Int = 60, synthetic: Int = 0,
                    visible: Bool = true, active: Bool = true, spacing: Double = 2,
                    edit: (Int, inout Stats) -> Void = { _,_ in }) -> SPPerformanceMonitor {
        var monitor = SPPerformanceMonitor()
        for i in 0..<count {
            var stats = snapshot(i, originals: originals, synthetic: synthetic)
            edit(i, &stats)
            monitor.observe(stats: stats, now: Double(i) * spacing, visible: visible, active: active)
        }
        return monitor
    }

    static func main() {
        var passed = 0
        func check(_ success: Bool, _ message: String) {
            precondition(success, message)
            passed += 1
        }

        // No raw callback rate may substitute for an identified video rate.
        let ok = run(synthetic: 60)
        check(ok.candidate == nil && ok.latest?.sourceFPS == 30 && ok.latest?.presentedFPS == 60, "normal")
        check(run(synthetic: 48).candidate == nil, "exactly 90%")
        check(run(7).candidate == nil, "six seconds of warmup plus six below target")
        let sample = run(8).candidate
        check(sample?.reason == "no_gain" && sample?.seconds == 8, "sustained low rate")
        check(sample?.original == 240 && sample?.synthetic == 0 && sample?.generated == 240 &&
              sample?.scheduled == 240 && sample?.presentedFPS == 30, "generation vs physical display")
        check(sample?.input == "1440p" && sample?.processing == "720p" && sample?.output == "1440p", "size bins")
        check(sample?.frameP95 == 17 && sample?.readyP95 == 40 && sample?.bufferMs == 83, "timings")

        // The detector can switch directly between positive rates. An
        // immediate stop must preserve the new target, without reusing FPS.
        var relock = SPPerformanceMonitor()
        for (index, fps) in [25, 30].enumerated() {
            var current = snapshot(index, originals: 60, synthetic: 60)
            current["detectedVideoFPS"] = fps
            current["estimatedRequestedFPS"] = Double(fps * 2)
            relock.observe(stats: current, now: Double(index) * 0.2, visible: true, active: true)
        }
        check(relock.latest?.sourceFPS == 30 && relock.latest?.targetFPS == 60 &&
              relock.latest?.presentedFPS == -1, "newly locked cadence replaces the old target immediately")

        let capped = run(originals: 120) { _, s in
            s["estimatedRequestedFPS"] = 120.0
            s["detectedVideoFPS"] = 60
        }
        check(capped.candidate == nil && capped.latest?.reason == "display_limit", "60 on 60 Hz")
        let four = run(synthetic: 60) { _, s in
            s["rateRequestedMultiplier"] = 4
            s["estimatedRequestedFPS"] = 120.0
        }
        check(four.candidate == nil && four.latest?.limit == "display", "requested vs achievable")
        // The whole-multiplier governor can only fit 2×24 on a 60 Hz display.
        let whole = run(originals: 48, synthetic: 48) { _,s in
            s["rateRequestedMultiplier"] = 4
            s["rateEffectiveMultiplier"] = 2
            s["rateBudgetLimit"] = "display"
            s["detectedVideoFPS"] = 24
            s["estimatedRequestedFPS"] = 96.0
        }
        check(whole.candidate == nil && whole.latest?.targetFPS == 96, "display cap is intentional")
        check(run(originals: 48, synthetic: 48) { _,s in
            s["rateRequestedMultiplier"] = 4
            s["rateEffectiveMultiplier"] = 2
            s["rateBudgetLimit"] = "compute"
            s["detectedVideoFPS"] = 24
            s["estimatedRequestedFPS"] = 96.0
        }.candidate?.reason == "partial_gain", "compute cap must not hide lost output")
        let fixed = run(originals: 48, synthetic: 48) { _, s in
            s["rateKind"] = "fixedFPS"
            s["automaticVideoCadence"] = false
            s["overlayInputEstimateFPS"] = 23.976
            s["estimatedRequestedFPS"] = 48.0
            s["intervalP95Ms"] = 33.33
        }
        check(fixed.candidate == nil && fixed.latest?.multiplier == 0 && fixed.latest?.sourceFPS == 24, "fixed FPS")
        let noLock = run { _, s in s["detectedVideoFPS"] = 0 }
        check(noLock.candidate?.reason == "cadence_unlocked" && noLock.candidate?.seconds == 10 &&
              noLock.latest?.sourceFPS == -1 && noLock.latest?.targetFPS == -1, "unlocked content")
        check(run(8) { _, s in s["detectedVideoFPS"] = 0 }.candidate == nil, "short unlock")
        check(run(originals: 120) { _, s in s["detectedVideoFPS"] = 0 }.candidate == nil, "full refresh while searching")
        // A fast video stays on capture timestamps. The matching tier may cap
        // a 4x request at 2x, or pass through the original pictures.
        func fast(_ fps: Int, _ factor: Int, synthetic: Int, hz: Int = 120) -> SPPerformanceMonitor {
            run(originals: fps * 2, synthetic: synthetic * 2) { i,s in
                s["detectedVideoFPS"] = 0
                s["videoUsingCaptureTiming"] = true
                s["fastVideoFPS"] = fps
                s["fastVideoMultiplier"] = factor
                s["estimatedRequestedFPS"] = Double(fps * factor)
                s["rateRequestedMultiplier"] = 4
                s["rateEffectiveMultiplier"] = factor
                s["nativeBudgetActive"] = factor == 1
                s["displayRefreshHz"] = Double(hz)
                s["epochScheduled"] = i * fps * 2 * (factor - 1)
                s["syntheticOK"] = s["epochScheduled"]
                s["intervalP95Ms"] = 1000.0 / Double(fps * factor)
            }
        }
        for fps in [48, 50, 60] {
            let good = fast(fps, 2, synthetic: fps)
            check(good.candidate == nil && good.latest?.cadence == "locked" && good.latest?.sourceFPS == fps &&
                  good.latest?.targetFPS == fps * 2 && good.latest?.presentedFPS == fps * 2, "matched fast video")
            let native = fast(fps, 1, synthetic: 0, hz: 60)
            check(native.candidate == nil && native.latest?.sourceFPS == fps && native.latest?.targetFPS == fps &&
                  native.latest?.reason == "display_limit", "matched fast native video")
        }
        check(fast(50, 2, synthetic: 0).candidate?.reason == "no_gain", "fast video lost every midpoint")
        check(fast(48, 2, synthetic: 20).candidate?.reason == "partial_gain", "fast video low rate")

        // The old capture-clock fallback has no movie estimate. A normal
        // 18 -> 36 conversion must not be compared to the refresh rate.
        func capture(_ synthetic: Int, planned: Int = 36) -> SPPerformanceMonitor {
            run(originals: 36, synthetic: synthetic) { i,s in
                s["detectedVideoFPS"] = 0
                s["videoUsingCaptureTiming"] = true
                s["estimatedRequestedFPS"] = -1.0
                s["epochScheduled"] = i * planned
                s["syntheticOK"] = i * planned
            }
        }
        let healthy = capture(36)
        check(healthy.candidate == nil && healthy.latest?.cadence == "unknown" && healthy.latest?.sourceFPS == -1 &&
              healthy.latest?.targetFPS == -1 && healthy.latest?.presentedFPS == 36, "unknown capture rate")
        check(capture(0).candidate?.reason == "no_gain", "none of the scheduled capture midpoints reached the screen")
        check(capture(0, planned: 0).candidate == nil, "no capture interpolation opportunity")
        let game = run(originals: 72, synthetic: 72) { _,s in
            s["automaticVideoCadence"] = false
            s["overlayInputEstimateFPS"] = 36.0
            s["displayRefreshHz"] = 120.0
            s["rateRequestedMultiplier"] = 4
            s["rateEffectiveMultiplier"] = 2
            s["rateBudgetLimit"] = "compute"
            s["estimatedRequestedFPS"] = 144.0
            s["favorsLatency"] = true
        }
        check(game.candidate?.reason == "partial_gain" && game.latest?.sourceFPS == 36 &&
              game.latest?.targetFPS == 144 && game.latest?.presentedFPS == 72 &&
              game.latest?.limit == "compute", "game relief preserves original request")
        check(run(synthetic: 60) { _, s in s["intervalP95Ms"] = 55.0 }.candidate?.reason == "uneven", "jitter")
        check(run(synthetic: 25).candidate?.reason == "partial_gain", "partial")
        let late = run(synthetic: 35) { i,s in
            s["r9LatePhysicalSynthetic"] = i * 2
            s["epochDeadline"] = i * 3
            s["slotEvictionDrops"] = i
            s["epochQueueDrops"] = i * 4
            s["rateBudgetSkippedPhases"] = i * 5
            s["delayClamped"] = true
        }.candidate
        check(late?.reason == "late_or_dropped" && late?.limit == "buffer", "late")
        check(late?.late == 8 && late?.deadline == 12 && late?.evicted == 4 &&
              late?.queue == 16 && late?.skipped == 20, "disjoint diagnostic fields")
        check(run { _,s in s["rateBudgetLimit"] = "compute" }.candidate?.limit == "compute", "compute cap")
        check(run { _,s in s["nativeBudgetActive"] = true }.candidate == nil, "native passthrough")
        check(run { i,s in s["epochStaticHoldPhases"] = i * 30 }.candidate == nil, "static holds")
        check(run { _,s in s["r7ContentChange"] = nil }.candidate == nil, "no motion evidence")
        check(run { _,s in s["r7ContentChange"] = snapshot(0)["r7ContentChange"] }.candidate == nil, "still")
        check(run { _,s in s["snapshotStale"] = true }.candidate == nil, "stale")
        check(run { _,s in s["presentationEndpoint"] = "preview" }.candidate == nil, "wrong endpoint")
        check(run { _,s in s["viewMode"] = "original" }.candidate == nil, "view original")
        check(run { _,s in s["delayMs"] = 0 }.latest?.bufferMs == 0, "zero buffer is measured")
        let failed = run { i,s in
            s["interpolationActive"] = false
            s["syntheticFail"] = i + 1
            s["syntheticOK"] = 0
        }
        check(failed.candidate?.reason == "no_gain" && failed.latest?.generated == 0 &&
              failed.latest?.presentedFPS == 30, "failed jobs retain actual source-only delivery")
        let degraded = run { i,s in
            s["interpolationActive"] = i < 3
            s["syntheticFail"] = max(0, i - 2)
            s["epochPhysicalSynthetic"] = min(i, 2) * 60
        }
        check(degraded.latest?.presentedFPS == 30, "do not retain a successful pre-failure rate")
        var lostOutput = SPPerformanceMonitor()
        for i in 0..<9 {
            var s = snapshot(i, originals: 60, synthetic: 60)
            if i >= 3 {
                s["interpolationActive"] = false
                s["syntheticFail"] = i - 2
                s["presentationEndpoint"] = "preview"
            }
            lostOutput.observe(stats: s, now: Double(i * 2), visible: i < 3, active: true)
        }
        check(lostOutput.latest?.presentedFPS == -1 && lostOutput.latest?.generated == -1 &&
              lostOutput.latest?.targetFPS == 60, "failure hid output, last good rate is no longer current")
        check(run { _,s in s["interpolationActive"] = false }.candidate == nil, "upscaling only")
        let hidden = run(visible: false)
        check(hidden.candidate == nil && hidden.latest?.reason == "unknown" &&
              hidden.latest?.presentedFPS == -1 && run(active: false).latest == nil, "hidden and inactive")
        var prior = run(synthetic: 60)
        prior.observe(stats: snapshot(10), now: 20, visible: false, active: true)
        check(prior.latest?.presentedFPS == 60, "preserve last valid sample while opening feedback")
        check(run(spacing:4).candidate == nil, "sleep gap")
        check(run { i,s in s["epochQueueDrops"] = 100 - i }.candidate == nil, "decreasing counter")
        let untimed = run { _,s in s["outputPresentationUntimed"] = true }
        check(untimed.candidate == nil && untimed.latest?.presentedFPS == -1 && untimed.latest?.synthetic == -1,
              "no usable display clock")
        check(run { i,s in s["interrupted"] = i / 4 }.candidate == nil, "interrupted stream")
        check(run { i,s in
            s["r7ContentChange"] = ["host": NSNumber(value: i), "generation": NSNumber(value: 9),
                                      "configVersion": NSNumber(value: 2), "measurementEpoch": NSNumber(value: 3)]
        }.candidate == nil, "old source motion cannot prime a new interval")
        for key in ["sourceGeneration", "measurementEpoch", "configVersion", "clockEpoch", "sourceWidth"] {
            let changed = run { i,s in if i >= 8 { s[key] = NSNumber(value: 500) } }
            check(changed.candidate == nil, "mixed epochs " + key)
        }
        let unknown = run { _,s in
            s["captureToOutputReadyP95ms"] = Double.nan
            s["delayMs"] = Double.infinity
            s["r9LatePhysicalSynthetic"] = nil
        }.latest
        check(unknown?.readyP95 == -1 && unknown?.bufferMs == -1 && unknown?.late == -1, "missing never equals zero")
        var stopped = run()
        stopped.observe(stats: [:], now: 20, visible: false, active: false)
        check(stopped.candidate?.seconds == 8 && stopped.latest != nil, "retain after stop")
        stopped.reset()
        check(stopped.candidate == nil && stopped.latest == nil, "clear session")
        // The wire format never serializes the raw capture snapshot.
        let draft = SPPerformanceDraft(sample: sample!, source: .window, engineID: "apple.lowlatency", scaleID: nil)
        let report = SPPerformanceReport(draft, version: "0.14.0", automatic: true)
        let body = try! JSONEncoder().encode(report)
        let fields = try! JSONSerialization.jsonObject(with: body) as! [String:Any]
        let expected = "schema id version build source engine chip os input processing output scale reason symptom cadence limit multiplier seconds sourceFPS targetFPS presentedFPS hz scheduled generated original synthetic late deadline queue evicted skipped frameP95 readyP95 bufferMs"
        check(Set(fields.keys) == Set(expected.split(separator: " ").map(String.init)), "exact public fields")
        check(report.source == "window" && report.engine == "apple_low" && report.scale == "off", "committed plan")
        check(report.symptom == "auto" && report.code.count == 8 && body.count <= 2048, "receipt and size")
        let manual = SPPerformanceReport(draft, version: "0.14.0", automatic: false)
        check(report.id != manual.id && manual.symptom == "no_change", "random per-draft ID")
        let untrusted = SPPerformanceDraft(sample: sample!, source: .display, engineID: "/private/name", scaleID: "user input")
        check(untrusted.engine == "other" && untrusted.scale == "other", "never include free text")
        print("Passed \(passed) performance monitor checks")

        // Exclude fixture construction. This measures parsing + rules, not playback or network performance.
        let fixtures = (0..<9).map { snapshot($0, synthetic: 0) }
        var hits = 0
        let n = 10_000
        let begin = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<n {
            var monitor = SPPerformanceMonitor()
            for (i,s) in fixtures.enumerated() {
                monitor.observe(stats: s, now: Double(i * 2), visible: true, active: true)
            }
            hits += monitor.candidate?.seconds ?? 0
        }
        let elapsed = DispatchTime.now().uptimeNanoseconds - begin
        precondition(hits == n * 8)
        print("Mean snapshot and gate: \(elapsed / UInt64(n * fixtures.count)) ns · inline state: \(MemoryLayout<SPPerformanceMonitor>.stride) bytes")
    }
}
