#pragma once

#include "SPDisplayMatch.hpp"
#include "SPFileCadence.hpp"
#include "SPFilePacing.hpp"

namespace sp {

// Allow an NTSC movie to reach its whole-Hz display target (23.976 -> 120).
// Keep the file UI's 0.01 FPS allowance for microsecond timestamp rounding.
inline bool spFileRateAllowed(SPRational target, double sourceFPS) {
    const double fps = double(target.num) / target.den;
    const double limit = sourceFPS * 5;
    return sourceFPS <= 0 || fps <= limit + 0.01 ||
        (fps == 5 * std::round(sourceFPS) && std::abs(fps * 1000 / 1001 - limit) <= 0.01);
}

// Millisecond timestamps make the pictures of a 24 FPS movie 41 or 42 ms apart.
inline bool spFilePairAllowed(SPRational target, int64_t deltaUs) {
    return spFileRateAllowed(target, 1e6 / std::max<int64_t>(1, deltaUs - 1000));
}

inline void spFileEighthPhase(SPFileCadenceEvent &event, bool retainMotionPhase = false) {
    if (event.action != SPScheduleAction::Interpolate) return;
    const int eighth = spNearestEighth(event.phase);
    if (eighth == 0 || eighth == 8) {
        event.action = SPScheduleAction::PresentSource;
        event.sourceIdentity = eighth == 0 ? event.frameA : event.frameB;
    } else if (retainMotionPhase) {
        return; // Only direct VT inference needs an eighth. Keep the exact Metal time.
    }
    event.phase = spMake(eighth, 8);
}

// Under sustained pressure keep an even part of the requested grid. When none
// still doubles the source, as at 24 to 60, add one picture in the middle of each
// pair instead, and only then play the originals alone. A lower step gets a second to
// prove itself, or another app busy for a moment would take a movie from 120 to 24.
struct SPFileDisplayBudget {
    static constexpr int doubled = 0, original = -1;
    int divisor = 1;
    int64_t anchorUs = 0;
    double heldUs = 0, retryUs = 0;
    // A failed high-rate probe must not keep a much cheaper midpoint
    // disabled for the entire (possibly long) high-rate retry interval.
    double midpointRetryUs = 0, midpointUs = 0;
    double deficitUs = 0, earnedUs = 0, spikeUs = 0;
    bool deferredReduction = false;
    bool memoryLimited = false;
    unsigned recoveryPhases = 0;
    bool compactProbe = false, tryHalfGrid = false;

    // A multi-phase preflight includes input conversion and detail repair.
    // Avoid a burst of late frames before the feedback loop has any history.
    // A slow result is temporary, unlike the memory limit below.
    void start(const SPRateRequest &rate, double sourceFPS, double speed, double groupSeconds) {
        if (rate.kind != SPRateKind::FixedFPS || divisor != 1 || sourceFPS <= 0 ||
            double(rate.fps.num) <= 2.02 * sourceFPS * rate.fps.den ||
            !(groupSeconds * sourceFPS * speed > 1)) return;
        divisor = doubled;
        retryUs = 10e6;
        // The first group's interior eighths, as timed by file preflight.
        const double ratio = double(rate.fps.num) / rate.fps.den / sourceFPS;
        recoveryPhases = unsigned(std::clamp(std::ceil(ratio * 15 / 16) - 1, 2., 4.));
    }

    // Test the expensive group on a real pair but keep emitting just the
    // midpoint until it fits. A slow test is not a slow midpoint.
    bool needsProbe() const {
        return recoveryPhases && divisor == doubled && !memoryLimited && (compactProbe || heldUs >= retryUs);
    }

    bool canStartFromOriginals() const {
        return recoveryPhases && divisor == doubled && !memoryLimited && heldUs == 0 && retryUs == 10e6;
    }
    void regionReady(bool ready) {
        // A four-phase region can still fit half the requested grid
        // (e.g. 60 of 120 Hz). Measure that workload once, on a new
        // eligible pair, before the ordinary full-rate retry.
        compactProbe = ready && recoveryPhases && divisor == doubled && !memoryLimited &&
                       heldUs < retryUs && ((heldUs >= 500000 && retryUs == 10e6) ||
                                            (tryHalfGrid && heldUs >= 2e6));
    }

    unsigned probePhases() const {
        return compactProbe && tryHalfGrid ? 2 : recoveryPhases;
    }

    bool finishProbe(FileInferenceBudget &wait, int64_t elapsedUs, double periodUs) {
        if (!needsProbe()) return false;
        const bool half = compactProbe && tryHalfGrid;
        // Four preflight phases imply over four output ticks per source interval.
        // An expired probe has no usable cost and receives no shortcut.
        tryHalfGrid = compactProbe && recoveryPhases == 4 && retryUs == 10e6 &&
                      elapsedUs > periodUs && elapsedUs < 2 * periodUs;
        compactProbe = false;
        heldUs = 0;
        if (elapsedUs <= 0 || !(elapsedUs <= periodUs)) {
            if (!half) retryUs = std::min(960e6, retryUs * 2);
            return false;
        }
        divisor = half ? 2 : 1;
        deficitUs = earnedUs = spikeUs = 0;
        deferredReduction = false;
        wait.reset();
        return true;
    }

    // Timing recovery must not retry a grid that cannot fit in memory.
    // Keep the user's requested rate intact for the next plan or media.
    void limitToDoubleForMemory(FileInferenceBudget &wait, bool limited) {
        if (limited == memoryLimited) return;
        memoryLimited = limited;
        compactProbe = tryHalfGrid = false;
        if (divisor == original) return;
        divisor = limited ? doubled : 1;
        midpointUs = midpointRetryUs = 0;
        retryUs = limited ? 10e6 : 0;
        heldUs = deficitUs = earnedUs = spikeUs = 0;
        deferredReduction = false;
        wait.reset();
    }

    // A deliberately bypassed original ends the chain. Keep the actual
    // rate and recovery timer, but a new sequence starts with no history
    // of consecutive overruns or surplus from the interrupted one.
    void endSequence(FileInferenceBudget &wait) {
        wait.reset();
        deficitUs = earnedUs = spikeUs = 0;
        deferredReduction = false;
    }

    void completed(FileInferenceBudget &wait, int64_t elapsedUs, double wallPeriodUs,
                   const SPRateRequest &rate, double sourceFPS, int64_t availableUs = 0,
                   double readyUs = 0) {
        wait.completed(elapsedUs, wallPeriodUs);
        if (rate.kind != SPRateKind::FixedFPS || divisor == original || wallPeriodUs <= 0 || elapsedUs <= 0) return;
        // Alternating slow and fast groups may never trip the spike counter.
        // Accumulate their actual net cost. Discount only the largest single
        // excess above the 4% margin until the deficit is repaid.
        const double balance = deficitUs + elapsedUs - wallPeriodUs;
        deficitUs = std::max(0., balance);
        spikeUs = std::min(deficitUs, std::max(spikeUs, elapsedUs - 1.04 * wallPeriodUs));
        // The bounded emitter wait covers the sink only. Independently,
        // half of the generator's already completed output can absorb
        // bursts. Retain the other half for delivery and falling throughput.
        if (divisor == 1 || divisor == doubled) {
            // At startup the queue can contain originals from the old
            // plan. Spend only time earned by this provider on the current
            // cadence. The same bound protects the midpoint during retries.
            earnedUs = std::min(wallPeriodUs, earnedUs + std::max(0., -balance));
            // Small overruns can clear the pressure counter without ever
            // making back the time borrowed from the queue.
            if (deficitUs == 0) deferredReduction = false;
            const double margin=std::min<double>(availableUs,earnedUs) + readyUs*.5;
            if (availableUs > 0 && deficitUs < margin) {
                if (wait.pressured()) deferredReduction = true;
                return;
            }
        }
        if ((!wait.pressured() && !deferredReduction && deficitUs - spikeUs < wallPeriodUs) ||
            (divisor != 1 && heldUs < 1e6)) return;
        const double hz = double(rate.fps.num) / rate.fps.den;
        // Playback speed changes the inference deadline, not the timeline of the file.
        // Compare both rates in media seconds or a 24 FPS movie at 0.25x can drop to 12.
        const bool canDivide = divisor > 0 && sourceFPS > 0 && hz / (divisor + 1) >= 1.98 * sourceFPS;
        if (divisor == 1) retryUs = heldUs >= 60e6 || !retryUs ? 10e6 : std::min(2 * retryUs, 960e6);
        compactProbe = tryHalfGrid = false;
        if (canDivide) ++divisor;
        // At 30 to 60 doubling is no less work.
        else divisor = divisor != doubled && hz > 2.02 * sourceFPS * divisor ? doubled : original;
        if (divisor == original && (recoveryPhases || memoryLimited)) {
            midpointRetryUs = midpointUs >= 60e6 || !midpointRetryUs ? 10e6 : std::min(2*midpointRetryUs,960e6);
            midpointUs = 0;
        }
        heldUs = 0;
        endSequence(wait);
    }

    // Another app may hold the engine up for only a few seconds. Go back to the whole grid
    // after ten, and wait twice as long whenever that proves too much again within a minute.
    bool played(FileInferenceBudget &wait, double periodUs) {
        heldUs += periodUs;
        if (divisor == 1) return false;
        if (divisor == doubled) midpointUs += periodUs;
        const bool resumeMidpoint = divisor == original && (recoveryPhases || memoryLimited);
        const double interval = resumeMidpoint && midpointRetryUs ? midpointRetryUs : retryUs;
        if ((memoryLimited && divisor == doubled) || heldUs < interval || needsProbe()) return false;
        divisor = resumeMidpoint ? doubled : 1;
        heldUs = 0;
        endSequence(wait);
        return true;
    }

    // Pictures per second while the plan runs below its rate, otherwise 0.
    double reducedFPS(const SPRateRequest &rate, double sourceFPS) const {
        if (rate.kind != SPRateKind::FixedFPS || divisor == 1) return 0;
        return divisor > 1 ? double(rate.fps.num) / rate.fps.den / divisor
            : divisor == doubled ? 2 * sourceFPS : sourceFPS;
    }

    bool keep(int64_t ptsUs, SPRational fps) const {
        if (divisor <= 1) return divisor == 1;
        const int64_t tick = std::llround((ptsUs - anchorUs) * (double(fps.num) / fps.den / 1e6));
        return tick % divisor == 0;
    }
};

} // namespace sp
