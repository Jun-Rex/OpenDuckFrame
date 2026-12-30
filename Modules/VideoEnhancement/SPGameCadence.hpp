#pragma once

#include "SPDisplayMatch.hpp"
#include <array>

namespace sp {

// A 60 Hz display takes 15 -> 60 and 20 -> 60. On a fractional
// display those same pairs are 1001/1000 as long. Round only the stall
// cutoff up to a microsecond so 66,666 and 66,667 us both qualify.
// Never change source timestamps or the game's latency budget.
inline SPRational gameForecastMaxSpan(int multiplier, double refreshHz = 60) {
    if (multiplier != 3 && multiplier != 4) return {1,20};
    const auto display = spDisplayRate(refreshHz);
    const int64_t micros = display.den == 1001 ? 1001000 : 1000000;
    return spMake((micros * multiplier + 59) / 60, 1000000);
}

// Predict one slot beyond B from the last real interval. The interpolation
// samples may be quantized to eighths, but prediction and PTS use exact thirds.
inline bool gameForecastPTS(SPRational a, SPRational b, int multiplier, SPRational &out, double refreshHz = 60) {
    SPRational span{}, step{};
    return multiplier >= 2 && multiplier <= 4 && spSub(b, a, span) && span.num > 0 &&
           spCmp(span, gameForecastMaxSpan(multiplier, refreshHz)) <= 0 && spMul(span, {1,multiplier}, step) &&
           spAdd(b, step, out);
}

// Compare the time required before the first display slot, in seconds.
// A separate quarter buys exactly one tick for the midpoint and last
// quarter. The full group still has to meet its throughput budget.
inline double gameGroupReadySeconds(double whole, double firstQuarter, double displayHz) {
    if (!(firstQuarter>0 && firstQuarter<whole && displayHz>0)) return whole;
    return std::max(firstQuarter,whole-1./displayHz);
}

// A covered first slot leaves the second phase as the earliest one that
// still needs the next capture. A missing prediction restores the full lead.
inline double gameForecastLead(double interval, int multiplier, bool firstCovered) {
    return interval * (multiplier - (firstCovered ? 2 : 1)) / multiplier;
}

// On a mixed 4x timeline a predicted quarter leaves only two real
// phases due after the next capture. Without it, asking for all three
// can repeatedly miss the first deadline. Before stepping down the whole
// game, keep the two later interpolations when both have consistently
// made their deadlines. No prediction is added.
struct GameMixedRelief {
    enum Mode { full, trailing, mixed, single } mode = full;
    uint64_t skipped = 0;
    unsigned readyPairs = 0;
    bool active() const { return mode != full; }
    void resume() { mode=full; readyPairs=0; }
    void observeTail(bool ready) {
        readyPairs = !active() && ready ? std::min(8u,readyPairs+1) : 0;
    }

    // Select a step only on sustained pressure. A single fast pair never
    // upgrades the plan. The normal stable-playback window handles recovery.
    bool begin(int multiplier, int percent, bool atLimit) {
        if (multiplier != 4 || percent <= 0 || percent > 100 || (percent == 100 && !atLimit)) return false;
        if (active() && mode != trailing && !(mode == mixed && atLimit)) return false;
        mode = !active() && readyPairs == 8 && percent < 100 ? trailing : (atLimit ? single : mixed);
        readyPairs = 0;
        return true;
    }

    void fit(std::vector<SPScheduleOutput> &phases) {
        if (!active()) return;
        if (mode == trailing) {
            // A covered pair already starts at the midpoint. Keep both
            // exact PTS. Only remove the quarter on an uncovered pair.
            if (phases.size()==3 && !spCmp(phases[0].phase,{1,4}) &&
                !spCmp(phases[1].phase,{1,2}) && !spCmp(phases[2].phase,{3,4})) {
                phases.erase(phases.begin());
                ++skipped;
            }
            return;
        }
        // With a forecast at 1/4, a single 3/4 interpolation keeps the
        // maximum gap at half an interval when scaling has no time left.
        if (phases.size() == 3) {
            if (spCmp(phases[1].phase,{1,2})) return;
        } else if (mode != single || phases.size() != 2 || spCmp(phases[1].phase,{3,4})) return;
        skipped += phases.size() - 1;
        phases[0] = phases[1];
        phases.resize(1);
    }
};

// A game may change rate without changing its capture mode. Work from the
// accepted source timestamps, never from the speed of the inference queue.
// Integer ratios retain each original's exact time, including 30000/1001.
// Other ratios use a rational grid with one nearest tick per original.
class GameCadence {
    std::array<double, 8> spans_{};
    size_t count_ = 0, cursor_ = 0;
    SPRational previous_{}, lastTick_{};
    bool havePrevious_ = false;
    SPRateRequest rate_{};

public:
    double inputFPS = 0;
    bool originalsOnly = false;
    bool grid() const { return rate_.kind == SPRateKind::FixedFPS; }
    int forecastMultiplier() const { return originalsOnly || grid() ? 0 : rate_.multiplier; }
    bool midpoint() const { return forecastMultiplier() == 2; }
    double multiplier() const {
        if (originalsOnly) return 1;
        if (grid()) return double(rate_.fps.num) / rate_.fps.den / inputFPS;
        return rate_.multiplier;
    }
    double outputFPS() const { return inputFPS * multiplier(); }
    int burst() const { return std::max(2, int(std::ceil(multiplier()))); }
    // At 90 -> 120 only 30 pairs a second need any interpolation.
    // Requiring 90 busy pairs to detect overload would prevent relief.
    int workRate(int sourceFPS) const {
        return grid() ? std::clamp(int(std::round(outputFPS() - inputFPS)), 1, std::max(1,sourceFPS)) : sourceFPS;
    }
    double leadSeconds(double interval) const {
        if (originalsOnly) return 0;
        // On a non-integral grid an original may own the tick just before
        // its timestamp. Budget the half-tick gap to the next phase.
        return grid() ? std::max(0., interval - .5 / outputFPS())
                      : interval * (rate_.multiplier - 1) / rate_.multiplier;
    }

    SPSchedulePushResult push(SPRateScheduler &scheduler, const SPScheduleInput &input,
                              double refreshHz, int capFPS, bool limited, bool midpointOnly = false,
                              bool retainMotionPhase = false) {
        if (input.generation != scheduler.generation()) return {SPScheduleReject::GenerationMismatch, {}};
        if (!input.identity || input.pts.den <= 0) return {SPScheduleReject::BadRate, {}};
        if (havePrevious_ && spCmp(input.pts, previous_) <= 0)
            return {spCmp(input.pts, previous_) ? SPScheduleReject::OutOfOrder : SPScheduleReject::DuplicatePTS, {}};
        const auto display = spDisplayRate(refreshHz);
        const bool capped = capFPS > 0 && capFPS * display.den < display.num;
        const auto target = capped ? SPRational{capFPS, 1} : display;
        const double hz = double(target.num) / target.den;
        bool restart = false;
        SPRational delta{};
        double span = 0;
        if (havePrevious_) {
            if (!spSub(input.pts, previous_, delta)) return {SPScheduleReject::Overflow, {}};
            span = double(delta.num) / delta.den;
            if (span > .100) {
                // Don't render a backlog across a pause or let it pollute
                // the source estimate, especially on a high-refresh screen.
                restart = true;
                count_ = cursor_ = 0;
            } else {
                spans_[cursor_] = span;
                cursor_ = (cursor_ + 1) % spans_.size();
                count_ = std::min(count_ + 1, spans_.size());
                auto sorted = spans_;
                std::sort(sorted.begin(), sorted.begin() + count_);
                // Keep a complete jitter cycle when the intervals are
                // similar. Trim outliers only across an abrupt rate change
                // or a dropped callback, so a sawtooth is still 40 FPS.
                const size_t trim = sorted[count_-1] > 1.35 * sorted[0] ? count_ / 4 : 0;
                double sum = 0;
                for (size_t i=trim; i<count_-trim; ++i) sum += sorted[i];
                inputFPS = double(count_ - 2 * trim) / sum;
            }
        }

        const double ratio = inputFPS > 0 ? hz / inputFPS : 2;
        // The goal limits added pictures, not the game itself.
        // Fractional refresh rates can sit slightly below an integer
        // multiple. An explicit lower cap must not round up to that
        // multiple. Allow only timestamp rounding at the chosen limit.
        const double minimumRatio = capped ? .9999 : .995;
        originalsOnly = ratio <= (originalsOnly ? 1.05 : 1.015) ||
            (midpointOnly && ratio < (capped ? 2 * minimumRatio : 1.95));
        SPRateRequest next;
        if (!originalsOnly && !midpointOnly) {
            const int maximum = limited ? 2 : 4;
            const int nearest = std::clamp(int(std::round(ratio)), 2, maximum);
            // Fractional displays (e.g. 119.88 Hz) keep a matching
            // integer path, but a 62 FPS game may not aim at 124 on 120.
            const double tolerance = !grid() && nearest == rate_.multiplier ? .02 : .01;
            if (ratio >= maximum || (ratio >= minimumRatio * nearest && ratio <= nearest * (1 + tolerance))) {
                next.multiplier = nearest;
            } else {
                next.kind = SPRateKind::FixedFPS;
                next.fps = target;
                next.reuseSources = true;
            }
        }
        if (havePrevious_ && next.kind == SPRateKind::FixedFPS) {
            // A burst shorter than one tick cannot contain another frame.
            // A missing capture must not force an oversized VT submission.
            if (span * hz < 1.0 || span * hz > 4.5) restart = true;
        } else if (grid()) {
            // The previous grid may already have presented this pair's
            // first slot with a slightly retimed original. Skip interpolation
            // across that boundary rather than rejecting the next original.
            SPRational offset{}, first{};
            restart = restart || !spMul(delta, {1,next.multiplier}, offset) ||
                !spAdd(previous_, offset, first) || spCmp(first,lastTick_) <= 0;
        }
        // Changing a grid's anchor on every callback would cause an
        // accumulated rate error (e.g. 90 -> 120 would stay at 90).
        if (rate_.kind != next.kind || rate_.multiplier != next.multiplier ||
            (grid() && spCmp(rate_.fps, next.fps))) scheduler.retargetLive(next);
        rate_ = next;
        // Preserve the desired instant only on non-integral grids
        // with a working guide. Fixed 3x already handles true thirds.
        auto result = spPushDisplayFrame(scheduler, rate_, input, restart, grid() && retainMotionPhase);
        if (result.reject == SPScheduleReject::None) {
            // A rate jump can deliver several originals within half of
            // the old grid period. A tick already used by the previous
            // original must never be emitted again after re-anchoring.
            if (havePrevious_ && !result.events.empty() && spCmp(result.events.front().pts,lastTick_) <= 0) {
                auto &events = result.events;
                events.erase(events.begin(), std::find_if(events.begin(), events.end(), [&](const auto &event) {
                    return spCmp(event.pts,lastTick_) > 0;
                }));
            }
            if (!result.events.empty()) lastTick_ = result.events.back().pts;
            havePrevious_ = true;
            previous_ = input.pts;
        }
        return result;
    }
};
} // namespace sp
