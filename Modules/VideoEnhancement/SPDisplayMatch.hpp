#pragma once

// Picks an output rate the display can show evenly, and the interpolation
// positions Apple low latency can produce for it. No clocks and no GPU here.

#include "SPRateSchedule.hpp"

#include <algorithm>
#include <cmath>

namespace sp {

// Displays report 59.94 or 23.976 as a rounded decimal. Everything else is whole.
inline SPRational spDisplayRate(double hz) {
    if (!std::isfinite(hz) || hz < 24 || hz > 1000) return {60, 1};
    const double whole = std::round(hz);
    const double ntsc = whole * 1000 / 1001;
    if (std::abs(hz - ntsc) < std::abs(hz - whole)) return spMake((int64_t)whole * 1000, 1001);
    return {(int64_t)whole, 1};
}

// The highest rate that divides the display's refresh rate evenly while making at
// most `maxRatio` pictures from each source picture. A 24 FPS movie becomes 60 on a
// 60 Hz display, and 60 or 120 on a 120 Hz one depending on what this Mac can carry.
// Returns {0, 1} when no such rate at least doubles the source.
inline SPRational spDisplayTarget(double sourceFPS, double displayHz, double maxRatio, SPRational below = {}) {
    if (!std::isfinite(sourceFPS) || sourceFPS <= 0 || !std::isfinite(maxRatio)) return {0, 1};
    const SPRational display = spDisplayRate(displayHz);
    const double hz = (double)display.num / (double)display.den;
    for (int divisor = 1; divisor <= 8; ++divisor) {
        const double ratio = hz / divisor / sourceFPS;
        if (ratio < 1.98) break;
        const auto target = spMake(display.num, display.den * divisor);
        if (below.num && spCmp(target, below) >= 0) continue;
        if (ratio <= maxRatio * 1.01) return target;
    }
    return {0, 1};
}

// Apple low latency only produces eighths of the interval between two pictures.
// 0 and 8 mean the first and the second source picture. At 24 FPS the nearest
// eighth is at most 2.6 ms from the requested moment.
inline int spNearestEighth(SPRational phase) {
    if (phase.den == 0) return 0;
    const double value = (double)phase.num / (double)phase.den;
    return (int)std::lround(std::fmin(1, std::fmax(0, value)) * 8);
}

// The first grid above the current rate is excluded while the engine catches up.
// Only moving, cool, on-time seconds from the detail monitor count towards a retry.
struct SPLiveDisplayBudget {
    SPRational below{};
    int quietSeconds = 10;
    double lastRaiseMs = -1;

    // Start on a midpoint when even the faster of two warmed, full-size
    // movie groups already takes longer than one source interval. Keep
    // the requested grid available for the regular playback retry.
    void startSpatial(int fps, double hz, double ratio, double groupSeconds) {
        if (below.num || lastRaiseMs >= 0 || (fps!=24 && fps!=25 && fps!=30) ||
            !std::isfinite(groupSeconds) || groupSeconds*fps <= 1) return;
        const auto target = spDisplayTarget(fps,hz,ratio);
        if (target.num > 2.02*fps*target.den) below=target;
    }

    bool lower(double nowMs, int fps, SPRational current) {
        // A 59.94 Hz grid for 30 FPS is already effectively double.
        if (current.num <= 2.02 * fps * current.den) return false;
        if (lastRaiseMs >= 0) {
            quietSeconds = nowMs - lastRaiseMs < 60000 ? std::min(120, quietSeconds * 2) : 10;
            lastRaiseMs = -1;
        }
        below = current;
        return true;
    }

    bool raise(double nowMs, int spare, int fps, double hz, double ratio) {
        if (!below.num || spare < quietSeconds) return false;
        // Walk back one step, e.g. 48 -> 60 -> 120. Each step has to prove itself.
        SPRational higher{};
        for (auto grid = spDisplayTarget(fps, hz, ratio); grid.num && spCmp(grid, below) > 0;
             grid = spDisplayTarget(fps, hz, ratio, higher)) higher = grid;
        below = higher;
        lastRaiseMs = nowMs;
        return true;
    }
};

// A fast-motion hint limits work on capture timestamps. It never retimes those
// pictures or promotes a manually selected multiplier. Allow fractional refresh.
inline int spFastVideoMultiplier(int fps, double hz, int multiplier) {
    if ((fps != 48 && fps != 50 && fps != 60) || !std::isfinite(hz) || hz < 24) return 0;
    // Match display gives the 4x movie preset only to the unscaled high
    // tier. Its ceiling is 120 FPS. Other presets stop at 60, so even a
    // 48 FPS source cannot take another complete set of pictures there.
    return multiplier >= 4 && hz >= 1.98 * fps ? 2 : 1;
}

inline SPRateRequest spLiveDisplayRate(int fps, double hz, double ratio, int multiplier, SPRational below = {}) {
    SPRateRequest rate;
    rate.multiplier = multiplier;
    // Source-only output bypasses the scheduler, which has no 1x mode.
    if (int fast = spFastVideoMultiplier(fps, hz, multiplier)) {
        rate.multiplier = std::max(2, fast);
        return rate;
    }
    if (fps != 24 && fps != 25 && fps != 30) return rate;
    auto target = spDisplayTarget(fps, hz, ratio, below);
    // With no lower divisor, keep one midpoint per pair instead of returning to
    // the configured multiplier. Publish the temporary target even at exactly 2x.
    if (!target.num && below.num > 2 * fps * below.den) target = {2 * fps, 1};
    if (target.num && (below.num || spCmp(target, {fps * multiplier, 1}) != 0)) {
        rate.kind = SPRateKind::FixedFPS;
        rate.fps = target;
        rate.reuseSources = true;
    }
    return rate;
}

// Keep the nearest original on the grid even at a cut. Only the intervening
// motion samples become holds. A pause starts a new grid without a backlog.
inline SPSchedulePushResult spPushDisplayFrame(SPRateScheduler &scheduler, SPRateRequest rate,
                                               SPScheduleInput input, bool discontinuity,
                                               bool retainMotionPhase = false) {
    if (discontinuity) scheduler.reset(rate, input.generation, {1, 2});
    const bool cut = input.sceneCutBefore;
    input.sceneCutBefore = false;
    auto result = scheduler.push(input);
    for (auto &event : result.events) {
        if (event.action != SPScheduleAction::Interpolate) continue;
        const int eighth = spNearestEighth(event.phase);
        if (cut || eighth == 0 || eighth == 8) {
            event.action = cut ? SPScheduleAction::Hold : SPScheduleAction::PresentSource;
            if (cut) event.skipReason = SPScheduleSkipReason::SceneCut;
            event.sourceIdentity = !cut && eighth == 8 ? event.frameB : event.frameA;
            event.frameA = event.sourceIdentity;
            event.frameB = 0;
            event.phase = {};
        } else if (!retainMotionPhase) {
            event.phase = spMake(eighth, 8);
        }
    }
    return result;
}

} // namespace sp
