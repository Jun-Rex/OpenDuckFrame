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

inline void spFileEighthPhase(SPFileCadenceEvent &event) {
    if (event.action != SPScheduleAction::Interpolate) return;
    const int eighth = spNearestEighth(event.phase);
    if (eighth == 0 || eighth == 8) {
        event.action = SPScheduleAction::PresentSource;
        event.sourceIdentity = eighth == 0 ? event.frameA : event.frameB;
    }
    event.phase = spMake(eighth, 8);
}

// Keep a subset of the requested grid under sustained pressure. A zero
// divisor means no display divisor can still double the source.
struct SPFileDisplayBudget {
    int divisor = 1;
    int64_t anchorUs = 0;

    void completed(FileInferenceBudget &wait, int64_t elapsedUs, double periodUs, const SPRateRequest &rate) {
        wait.completed(elapsedUs, periodUs);
        if (rate.kind != SPRateKind::FixedFPS || !wait.pressured() || !divisor) return;
        const double hz = double(rate.fps.num) / rate.fps.den;
        const auto lower = spDisplayTarget(1e6 / periodUs, hz, hz * periodUs / (1e6 * (divisor + 1)));
        divisor = lower.num ? int(std::lround(hz * lower.den / lower.num)) : 0;
        wait.reset();
    }

    bool keep(int64_t ptsUs, SPRational fps) const {
        if (divisor <= 1) return divisor == 1;
        const int64_t tick = std::llround((ptsUs - anchorUs) * (double(fps.num) / fps.den / 1e6));
        return tick % divisor == 0;
    }
};

} // namespace sp
