#pragma once

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>

namespace sp {

// A file provider serializes jobs. When the player is already several frames
// ahead, use some of that time to finish a slow midpoint. The next original must
// still have room to render, even if the model never calls back.
class FileInferenceBudget {
    double tailUs_ = 0;
    unsigned overload_ = 0;
    uint64_t lastDeferred_ = 0, lastGroup_ = 0;
public:
    void reset() { *this = {}; }

    // The queue can contain slots from both sides of a cadence change. Use
    // the shorter period for wait credit. A fixed target defines its own slots.
    static double sourcePeriod(int64_t nominalUs, int64_t pairUs) {
        const auto nominal = nominalUs > 0 ? nominalUs : 41667;
        return pairUs > 0 ? std::min(nominal, pairUs) : nominal;
    }

    // A stalled job can outlive several source pairs in the emitter.
    // A later job across that gap is not a consecutive overrun. Keep
    // the tail estimate and the display budget's entire unpaid cost.
    void beginGroup(uint64_t seq) {
        if (lastGroup_ && seq!=lastGroup_+1) overload_=0;
        lastGroup_=seq;
    }

    void completed(int64_t elapsedUs, double sourceUs) {
        if (elapsedUs <= 0 || sourceUs <= 0) return;
        // A slow job raises the budget immediately. Don't oscillate between a
        // missed pair and a short wait after one fast completion.
        const double sample = std::min<int64_t>(elapsedUs, 100000);
        tailUs_ = std::max(sample, 0.9 * tailUs_ + 0.1 * sample);
        if (elapsedUs > 1.04 * sourceUs) overload_ = std::min(4u, overload_ + 1);
        else if (elapsedUs < 0.90 * sourceUs) overload_ = 0;
        else if (overload_) --overload_;
    }

    bool pressured() const { return overload_ >= 2; }

    // At 2×, protect the next original and avoid spending another full
    // inference on a midpoint that will expire ahead of it. The output time
    // slot is still emitted as an explicit hold. Never preempt adjacent pairs.
    bool deferMidpoint(uint64_t seq, double queuedUs, double sourceUs, bool hot) {
        if (!pressured() || !(sourceUs > 0) || (lastDeferred_ && seq == lastDeferred_ + 1)) return false;
        const double reserve = (hot ? 1.35 : 1.0) * sourceUs;
        if (queuedUs >= tailUs_ + reserve) return false;
        lastDeferred_ = seq;
        return true;
    }

    // At startup the first original is already enqueued. Its first
    // midpoint has up to one slot before display, even when there is no
    // second queued image yet. Deduct work already spent on the pair.
    static int64_t startupWaitUs(double slotUs, int64_t elapsedUs) {
        const double available = std::clamp(slotUs - 10000., 0., 10000.);
        return std::max<int64_t>(0, int64_t(available) - std::max<int64_t>(0, elapsedUs));
    }

    int64_t waitUs(size_t depth, double sourceUs, double slotUs, bool hot) const {
        if (depth < 2 || !(sourceUs > 0 && slotUs > 0)) return 0;
        // Never bank the frame the display link can consume right now, nor
        // spend the margin for scaling and submission. Severe thermal stress
        // and persistently slow inference need a larger reserve.
        const double horizon = double(std::min<size_t>(depth - 1, 32)) * slotUs;
        const double reserve = std::max(10000., (hot ? 0.80 : 0.45) * slotUs);
        const double credit = horizon - reserve;
        if (credit <= 0) return 0;
        // One long completion may span several output slots. Stretch only
        // while there is real queue credit, never by delaying the media clock.
        const double usual = std::max(sourceUs, slotUs);
        const double burst = std::max(1.6 * usual, tailUs_ + 0.25 * usual);
        return static_cast<int64_t>(std::min({credit, 2.0 * usual, burst, 80000.}));
    }
};

// Stabilize the presentation cutoff, not frame timestamps, the playback clock
// or observed FPS. CADisplayLink's target is sampled in host time. A small
// phase error in the audio clock must not move a frame across the same vsync
// boundary on alternating ticks. Real discontinuities remain authoritative.
class FilePresentationClock {
    double phaseUs_ = 0;
    double driftUs_ = 0;
    double lastRate_ = 0;
    int64_t lastTargetUs_ = 0;
    int64_t generation_ = 0;
    uint64_t epoch_ = 0;
    bool audio_ = false;
    int64_t slotUs_ = 0, dueUs_ = 0;
    int64_t lateSinceUs_ = -1, latePtsUs_ = -1;
    bool recovering_ = false;

    bool adjacent(int64_t a, int64_t b) const {
        return a >= 0 && b > a && std::abs(b - a - slotUs_) <= 1;
    }
public:
    void reset() { *this = {}; }

    // An empty queue is evidence of interrupted delivery even if that
    // callback had no valid target. Clock jitter alone must never arm recovery.
    void noteStarved(int64_t generation, uint64_t epoch) {
        if (!lastTargetUs_) {
            generation_ = generation;
            epoch_ = epoch;
        }
        recovering_ = true;
        lateSinceUs_ = latePtsUs_ = -1;
    }

    // Only consecutive, successfully submitted generated frames count.
    // A timely frame, original, hold or failed submission ends recovery.
    void noteGenerated(int64_t ptsUs) {
        if (!recovering_) return;
        // Match the selector's 5% refresh tolerance when deciding whether
        // playback has recovered. A marginal tick cannot authorize a skip.
        if (slotUs_ < 2 || ptsUs < 0 || std::llround(phaseUs_) - ptsUs < slotUs_ - slotUs_ / 20) {
            recovering_ = false;
            return;
        }
        // Either timing sample can interrupt the run. Require a fresh
        // uninterrupted stretch of full-slot delays after a jittery tick.
        if (dueUs_ - ptsUs < slotUs_ - 1) ptsUs = -1;
        if (!adjacent(latePtsUs_, ptsUs)) lateSinceUs_ = ptsUs;
        latePtsUs_ = ptsUs;
    }

    bool canCatchUpGenerated(int64_t selectedUs, int64_t nextUs) const {
        // Give ordinary cadence a chance to recover on a source frame.
        // Fractional conversion can go seconds without one on the output grid.
        constexpr int64_t sustainedUs = 250000;
        return recovering_ && lateSinceUs_ >= 0 && adjacent(latePtsUs_, selectedUs) &&
               selectedUs - lateSinceUs_ >= sustainedUs &&
               adjacent(selectedUs, nextUs) && nextUs <= dueUs_;
    }

    int64_t align(int64_t targetUs, int64_t rawUs, double rate, double hz,
                  int64_t generation, uint64_t epoch, bool audio) {
        if (targetUs <= 0 || rawUs < 0 || !(rate > 0 && rate <= 8) ||
            !(hz >= 20 && hz <= 500)) {
            reset();
            return rawUs;
        }
        const int64_t delta = targetUs - lastTargetUs_;
        const double period = 1000000. / hz;
        const double predicted = phaseUs_ + double(delta) * rate;
        const double error = double(rawUs) - predicted;
        const bool continuous = lastTargetUs_ && delta > 0 && delta < 100000 &&
            lastRate_ == rate && generation_ == generation && epoch_ == epoch && audio_ == audio &&
            std::abs(error) < std::clamp(1.15 * period, 12000., 24000.) * rate;
        if (!continuous) {
            phaseUs_ = double(rawUs);
            driftUs_ = 0;
        } else {
            // Correct sustained skew over a few refreshes. A narrow dead band
            // prevents a slow phase hunt around an exact display divisor.
            driftUs_ += (error - driftUs_) * std::min(1.0, delta / 65000.);
            const double deadBand = std::min(period * 0.10, 1500.) * rate;
            const double slew = std::min(1000., delta * 0.06) * rate;
            const double correction = std::clamp(driftUs_ - std::clamp(driftUs_, -deadBand, deadBand), -slew, slew);
            phaseUs_ = predicted + correction;
            driftUs_ -= correction;
        }
        const int64_t slot = std::llround(period * rate);
        if (generation_ != generation || epoch_ != epoch ||
            (lastTargetUs_ && (!continuous || slotUs_ != slot))) {
            recovering_ = false;
        } else if (continuous && delta > period * 1.5) {
            noteStarved(generation, epoch);
        }
        slotUs_ = slot;
        // Neither clock smoothing nor the renderer's submission lead
        // alone may make a new generated frame due for catch-up.
        const int64_t aligned = std::llround(phaseUs_);
        dueUs_ = std::min(rawUs, aligned);
        generation_ = generation;
        epoch_ = epoch;
        audio_ = audio;
        lastRate_ = rate;
        lastTargetUs_ = targetUs;
        return aligned;
    }
};

} // namespace sp
