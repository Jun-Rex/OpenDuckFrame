#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT
xcrun clang++ -std=c++17 -Wall -Wextra -pedantic -I "$ROOT/Modules/VideoEnhancement" \
  "$ROOT/Modules/VideoEnhancement/Tests/SPRateBudgetTests.cpp" -o "$TEST_DIR/rate-budget-tests"
"$TEST_DIR/rate-budget-tests"
cat > "$TEST_DIR/RateBudgetHUDTests.swift" <<'SWIFT'
import Foundation
@main struct RateBudgetHUDTests {
    static func main() {
        var stats: [String: Any] = [
            "sourceGeneration": UInt64(7), "configVersion": UInt64(13),
            "overlayInputEstimateFPS": 24.0, "overlayPresentedFPS": 48.0,
            "estimatedRequestedFPS": 72.0, "rateKind": "multiplier", "rateMultiplier": 3,
            "rateRequestedMultiplier": 3, "rateEffectiveMultiplier": 2,
            "rateBudgetPassthrough": false, "requestedFPSIsEstimated": true,
            "displayRefreshHz": 120.0, "nativeBudgetActive": false
        ]
        func render(_ chinese: Bool = true, now: Double = 10, running: Bool = true,
                    paused: Bool = false, generation: UInt64 = 7, config: UInt64 = 13, committed: Bool = true,
                    interpolating: Bool = true, visible: Bool = true, automatic: Bool = false, timed: Bool = true) -> String {
            LiveFPSOverlay.text(stats: stats, now: now, receipt: 9, generation: generation,
                config: config, running: running, paused: paused, committed: committed,
                interpolation: interpolating, canObserve: visible, outputObservable: timed, chinese: chinese,
                automatic: automatic)
        }
        func check(_ ok: Bool, _ message: String) {
            if !ok { print("FAIL HUD: " + message); exit(1) }
        }
        let down = render()
        check(down.contains("目标 ≈72.0 (3×→2×)") && down.contains(" · 算力受限"), "x3→x2 target and status")
        check(render(false).contains("Target ≈72.0 (3×→2×)") && render(false).contains(" · Limited by compute"), "English fallback")
        for stale in [render(now: 11), render(running: false), render(paused: true), render(generation: 8), render(config: 14)] {
            check(!stale.contains("×→") && !stale.contains("算力受限"), "stale fallback must clear")
        }
        stats["rateMultiplier"] = 2; stats["rateRequestedMultiplier"] = 2
        stats["rateEffectiveMultiplier"] = 1; stats["rateBudgetPassthrough"] = true
        stats["estimatedRequestedFPS"] = 120.0; stats["overlayInputEstimateFPS"] = 60.0
        let bypass = render()
        check(bypass.contains("120.0 (2×→1×)") && bypass.contains("算力受限") && !bypass.contains("原生直通"), "compute bypass label")
        stats["nativeBudgetActive"] = true
        check(render().contains("原生直通") && !render().contains("算力受限") && !render().contains("×→"), "native path has original label")
        stats["nativeBudgetActive"] = false; stats["rateEffectiveMultiplier"] = 2
        stats["rateBudgetPassthrough"] = false
        check(render().contains("120.0 (2×)") && !render().contains("算力受限"), "full rate keeps previous label")
        stats.removeValue(forKey: "rateRequestedMultiplier"); stats.removeValue(forKey: "rateEffectiveMultiplier")
        check(render().contains("120.0 (2×)"), "legacy snapshots remain supported")
        print("PASS HUD: requested target, effective multiplier, x1, stale state, English and native passthrough")
        stats["rateRequestedMultiplier"] = 2; stats["rateEffectiveMultiplier"] = 1
        stats["rateBudgetPassthrough"] = true; stats["rateBudgetLimit"] = "display"
        check(render().contains("120.0 (2×)") && render().contains("原生直通") &&
              !render().contains("算力受限") && !render().contains("×→"), "display x1 uses native label")
        check(render(false).contains("Native passthrough") && !render(false).contains("Limited by compute"), "display x1 English")
        stats["rateRequestedMultiplier"] = 3; stats["rateEffectiveMultiplier"] = 2
        stats["rateBudgetPassthrough"] = false; stats["estimatedRequestedFPS"] = 180.0
        check(render().contains("180.0 (3×→2×)") && render().contains(" · 屏幕上限") &&
              !render().contains("算力受限"), "display x2 keeps effective multiplier and display label")
        check(render(false).contains(" · Limited by display"), "display x2 English")
        for stale in [render(now: 11), render(running: false), render(paused: true), render(generation: 8), render(config: 14)] {
            check(!stale.contains("屏幕上限") && !stale.contains("原生直通") && !stale.contains("×→"), "stale display label clears")
        }
        stats["rateBudgetLimit"] = "compute"
        check(render().contains(" · 算力受限") && !render().contains("屏幕上限"), "explicit compute remains unchanged")
        print("PASS HUD: display passthrough, display cap, stale display state and English")
        // A display that reports no presentation times has no presented rate, only stale samples.
        check(render().contains("呈现 48.0 FPS"), "timed display shows the presented rate")
        stats["outputPresentationUntimed"] = true
        check(render().contains("呈现 — FPS") && render(false).contains("Presented — FPS"), "untimed display hides the presented rate")
        print("PASS HUD: untimed display")
        func footer() -> String {
            LiveFPSOverlay.target(stats, active: true, automatic: false, chinese: true, compact: true)
        }
        stats = ["sourceGeneration": UInt64(7), "configVersion": UInt64(13), "pumpedInputSequence": UInt64(1),
                 "rateKind": "multiplier", "automaticVideoCadence": true, "detectedVideoFPS": 0,
                 "rateRequestedMultiplier": 2, "overlayInputEstimateFPS": 59.73, "displayRefreshHz": 60.0,
                 "overlayPresentedFPS": 23.8, "estimatedRequestedFPS": -1.0]
        check(render().hasPrefix("目标 2× · 识别中…") && !render().contains("59.7"), "automatic detection before lock")
        check(render(false).hasPrefix("Target 2× · Detecting…") && footer() == "目标 2× · 识别中…", "shared detecting state")
        stats["videoUsingCaptureTiming"] = true
        check(footer() == "目标 2×" && !render(false).contains("Detecting") && !render().contains("59.7"),
              "timestamp scheduling after timeout must not invent a movie rate or keep saying detecting")
        stats["nativeBudgetActive"] = true
        check(render().contains("原生直通") && render(false).contains("Native passthrough"), "native display while unlocked")
        stats["nativeBudgetActive"] = false
        stats["videoUsingCaptureTiming"] = false
        stats["estimatedRequestedFPS"] = 119.46
        stats["detectedVideoFPS"] = 60
        check(!render().contains("119.5") && render().contains("识别中"), "desktop is not a valid lock")
        stats["detectedVideoFPS"] = 0
        stats["fastVideoFPS"] = 60
        stats["fastVideoMultiplier"] = 1
        stats["nativeBudgetActive"] = true
        check(footer() == "目标 ≈60" && render().contains("原生直通") && !render().contains("识别中"), "native 60 Hz video")
        stats["fastVideoMultiplier"] = 2
        stats["rateRequestedMultiplier"] = 4
        stats["rateEffectiveMultiplier"] = 2
        stats["nativeBudgetActive"] = false
        stats["displayRefreshHz"] = 120.0
        check(footer() == "目标 ≈120" && !render().contains("算力受限"), "cap high tier without a false load warning")
        stats["fastVideoFPS"] = 50
        check(footer() == "目标 ≈100", "50 Hz source uses its own cadence")
        stats.removeValue(forKey: "fastVideoFPS")
        stats.removeValue(forKey: "fastVideoMultiplier")
        stats.removeValue(forKey: "rateEffectiveMultiplier")
        stats["displayRefreshHz"] = 60.0
        stats["rateRequestedMultiplier"] = 2
        stats["detectedVideoFPS"] = 24
        check(render().contains("片源 ≈24.0 · 目标 ≈48.0 (2×)") && footer() == "目标 ≈48", "24 FPS film overrides desktop rate")
        check(render().contains("呈现 23.8 FPS"), "actual presentation remains separate from target")
        stats["rateRequestedMultiplier"] = 4
        stats["rateEffectiveMultiplier"] = 2
        stats["rateBudgetLimit"] = "display"
        check(render().contains("目标 ≈96.0 (4×→2×)") && footer() == "目标 ≈96", "requested x4 remains visible when capped")
        for stale in [render(now: 10.5),render(paused: true),render(config: 14),render(generation: 8),
                      render(committed: false),render(interpolating: false),render(visible: false)] {
            check(!stale.contains("96.0") && !stale.contains("4×") && !stale.contains("识别中"), "stale or disabled target")
        }
        stats["snapshotStale"] = true
        check(!render().contains("24.0") && footer().isEmpty, "stale content clears")
        stats["snapshotStale"] = false
        stats["pumpedInputSequence"] = UInt64(0)
        check(!render().contains("24.0") && footer().isEmpty, "source changed before first new frame")
        stats["pumpedInputSequence"] = UInt64(1)
        stats.removeValue(forKey: "automaticVideoCadence")
        check(render(automatic: true).contains("目标 4× · 识别中…"), "legacy snapshot on applied automatic mode")
        stats.removeValue(forKey: "estimatedRequestedFPS")
        stats.removeValue(forKey: "overlayInputEstimateFPS")
        check(render().hasPrefix("目标 4×") && footer() == "目标 4×", "general mode before first rate")
        stats["rateKind"] = "fixedFPS"
        stats["fixedFPSNumerator"] = NSNumber(value: 60000)
        stats["fixedFPSDenominator"] = NSNumber(value: 1001)
        check(render().contains("目标 59.94 FPS") && !render().contains("4×") && footer() == "目标 59.94", "fixed FPS without input")
        print("PASS HUD and footer: automatic lock, legacy snapshot, 2×/4×, fixed FPS, hidden and stale states")
        stats = ["sourceGeneration": UInt64(7), "configVersion": UInt64(13), "pumpedInputSequence": UInt64(10),
                 "favorsLatency": true, "measureMouseLatency": true, "mouseMonitorActive": true,
                 "mouseToPresentMs": 64.12, "gameProcessingMs": 3.14, "overlayPresentedFPS": 60.0]
        check(render().contains("点击→下一原帧 ≈64.1\u{00a0}ms · 处理 3.1\u{00a0}ms"), "click estimate and processing are distinct")
        check(render(false).contains("Click → next original ≈64.1\u{00a0}ms · Processing\u{00a0}3.1\u{00a0}ms"), "English click estimate")
        check(render().contains("呈现 60.0 FPS"), "metrics preserve the measured frame rate")
        stats["gameClickToChangeMs"] = 83.2
        stats["gameClickToChangeP95Ms"] = 95.6
        stats["gameChangeSamples"] = 3
        check(render().contains("点击→画面变化 ≈83.2\u{00a0}ms · 3 次") && !render().contains("P95"), "visual change with insufficient tail data")
        stats["gameChangeSamples"] = 20
        check(render(false).contains("Click → visual change ≈83.2\u{00a0}ms · n=20 · P95\u{00a0}95.6\u{00a0}ms"), "visual change latency percentiles")
        for stale in [render(paused: true), render(running: false), render(now: 11), render(config: 14),
                      render(generation: 8), render(committed: false), render(interpolating: false),
                      render(visible: false), render(timed: false)] {
            check(!stale.contains("点击") && !stale.contains("3.1\u{00a0}ms"), "hidden or stale game measurement")
        }
        for key in ["snapshotStale", "outputPresentationUntimed"] {
            stats[key] = true
            check(!render().contains("点击"), "a stale or untimed output cannot show click timing")
            stats.removeValue(forKey: key)
        }
        for key in ["favorsLatency", "measureMouseLatency"] {
            stats[key] = false
            check(!render().contains("点击"), "game mode and opt-in both required")
            stats[key] = true
        }
        stats["mouseMonitorActive"] = false
        check(!render().contains("64.1") && !render().contains("画面变化") && render().contains("处理 3.1\u{00a0}ms"), "inactive mouse never replays a click")
        stats["mouseMonitorActive"] = true
        for invalid in [-1.0, Double.infinity, Double.nan] {
            stats["mouseToPresentMs"] = invalid
            stats["gameClickToChangeMs"] = invalid
            stats["gameProcessingMs"] = invalid
            check(render().hasSuffix("点击→下一原帧 — · 处理 —"), "invalid samples stay blank")
        }
        print("PASS HUD: opt-in game click estimate, processing time, hidden and stale presentations")
    }
}
SWIFT
xcrun swiftc -parse-as-library "$ROOT/Apps/Mac/UI/Enhancement/LiveFPSOverlay.swift" \
  "$TEST_DIR/RateBudgetHUDTests.swift" -o "$TEST_DIR/rate-budget-hud-tests"
"$TEST_DIR/rate-budget-hud-tests"
