#pragma once

#include "SPRateSchedule.hpp"
#include <algorithm>
#include <array>
#include <bitset>
#include <cmath>
#include <cstdint>
#include <deque>

namespace sp {

// This estimates visible picture timing, never decoder metadata. Sampling is
// used for detection only; the retimer chooses full captured pictures.
using VideoLumaSamples = std::array<std::array<uint8_t, 144>, 6>;

struct VideoCaptureTiming {
    enum Kind { Uncertain, Movie, Overlay, Untracked };
    int fps = 0;
    int64_t phaseNs = 0;
    bool concentrated = false, catchUp = false;
    Kind kind = Uncertain;
    int fastFPS = 0; // Saturation hint only. High-rate pictures stay on capture timestamps.
};

class VideoCadenceDetector {
    static constexpr double historySeconds = 3.2;
    static constexpr double confirmationSeconds = 1.0;
    static constexpr double inputWindowSeconds = 2.5;
    static constexpr double motionWindowSeconds = 1.3;
    static constexpr double tau = 6.283185307179586;
    std::array<std::deque<double>, 6> changes_;
    std::array<int, 6> zoneFPS_{};
    // Times after full-picture deduplication. These bound when a change
    // could have occurred. Only independent regions of motion get votes.
    struct Picture { double time; unsigned changed; };
    std::deque<Picture> pictures_;
    bool filmGridLock_ = false;
    bool matchingInput_ = false, gridLock_ = false;
    bool coarseInput_ = false, quantized30_ = false, intervalPhase_ = false;
    VideoLumaSamples previous_{};
    bool havePrevious_ = false;
    double gridOrigin_ = 0, lastTime_ = 0, evaluated_ = -1, candidateSince_ = 0, supported_ = 0;
    int candidate_ = 0;
    int fps_ = 0, fastFPS_ = 0;
    int64_t phaseNs_ = 0, previousChangeNs_ = 0;
    bool concentratedPhase_ = false, redrawLock_ = false;

    // A 24/25 FPS movie on a 30 Hz grid leaves every fifth/sixth tick
    // vacant. A short animation can fill some of those ticks without
    // making its regions fast over the whole window. Only separate it
    // when the remaining motion accounts for the entire film pattern.
    struct FilmGrid {
        unsigned controls = 0;
        int rate = 0;
        int64_t phaseNs = 0;
        bool sustained = false;
    };

    FilmGrid filmGrid(double span) const {
        if (span < motionWindowSeconds || pictures_.size() >= span * 28.5) return {};
        unsigned controls = 0;
        // Count ticks backwards from the current capture. A double
        // step and a control-only paint both locate an unused film tick.
        int previous = -1, unused = -1, first = -1, cycle = 0;
        bool slipped = false;
        double jitter = 0;
        for (const auto &pic : pictures_) {
            const double offset = (lastTime_ - pic.time) * 30;
            const int tick = int(offset + 0.5);
            // The first capture has no preceding luma samples to compare.
            if (std::abs(offset - tick) > 30 * 0.0045 || (!pic.changed && previous >= 0)) return {};
            jitter += offset - tick;
            const int step = previous < 0 ? 1 : previous - tick;
            previous = tick;
            const bool local = pic.changed && std::bitset<6>(pic.changed).count() <= 2;
            if (step < 1 || step > 2 || (step == 2 && local)) return {};
            if (step != 2 && !local) continue;
            const int gap = local ? tick : tick + 1;
            if (unused >= 0) {
                int distance = unused - gap;
                // 23.976 can advance a vacancy by one tick once in this
                // history. A lone early local change may still be a picture.
                if (distance == 4 && !slipped) {
                    if (local && !controls && tick == 0) return {};
                    slipped = true;
                    distance = 5;
                }
                if ((distance != 5 && distance != 6) || (cycle && distance != cycle)) return {};
                cycle = distance;
            }
            if (first < 0) first = gap;
            unused = gap;
            if (local) controls |= pic.changed;
        }
        if (!cycle || unused >= cycle || std::bitset<6>(controls).count() > 2) return {};
        const int rate = 30 - 30 / cycle;
        const double boundary = lastTime_ - (unused + jitter / pictures_.size()) / 30;
        return {controls, rate, std::llround(std::remainder(boundary + 0.5 / rate, 1.0 / rate) * 1e9),
                first - unused >= 30 * inputWindowSeconds};
    }

    // A throttled browser can deliver film on a 30 Hz grid and drop
    // enough pictures that its update rate falls below 24 Hz.
    // Identify a grid only from a sustained mix of single and double ticks.
    // The grid may rule out a 30 FPS vote but cannot select a movie rate.
    void updateCaptureGrid() {
        unsigned steps = 0, longSteps = 0, onGrid = 0, triples = 0, recoveries = 0;
        double span = 0;
        for (size_t i = 1; i < pictures_.size(); ++i) {
            const double gap = pictures_[i].time - pictures_[i - 1].time;
            // Three ticks can be a missing picture on a 30 Hz grid.
            // Count them only for that fit. Exclude longer interruptions.
            if (gap >= 0.095) {
                triples += std::abs(gap - 0.1) < 0.0045;
                continue;
            }
            // Allow ±2 ms on each endpoint and fractional refresh rates.
            onGrid += std::min(std::abs(gap - 1.0 / 30), std::abs(gap - 2.0 / 30)) < 0.0045;
            ++steps;
            span += gap;
            // A late browser paint can leave just one 60 Hz tick after
            // three or more. Consecutive page updates do not form a pair.
            if (i >= 2 && std::abs(gap - 1.0 / 60) < 0.0045) {
                const double prior = pictures_[i - 1].time - pictures_[i - 2].time;
                recoveries += prior > 0.045 && prior < 0.095;
            }
            longSteps += gap > 0.054; // Three 60 Hz ticks plus 4 ms of jitter.
        }
        coarseInput_ = quantized30_ = false;
        if (span < motionWindowSeconds || longSteps < 3) return;
        // One late redraw in five can displace both adjacent gaps. Still
        // require a majority of aligned gaps and independent motion votes.
        quantized30_ = steps - longSteps >= 3 && onGrid * 5 >= steps * 3 &&
            (steps + triples) / (span + 0.1 * triples) <= 25 + 0.65;
        // Repeated catch-up pairs can accompany missed paints. Allow twice
        // the usual shortfall when filtering redraw jitter. The moving
        // regions must still independently establish the film rate.
        const double rate = steps / span;
        const double tolerance = recoveries >= 3 ? 2 * 0.65 : 0.65;
        coarseInput_ = quantized30_ || (rate >= 24 - tolerance && rate <= 25 + 0.65);
    }

    // A 60 Hz browser may show one movie picture a tick late and the
    // next on time. Center the clock over the observed phases instead of
    // letting that pair pull the phase back and forth. Never votes for FPS.
    bool redrawPhase(int fps, int64_t &phase) const {
        if ((fps != 24 && fps != 25) || pictures_.size() < 32) return false;
        const double start = pictures_.front().time;
        const double rate = (pictures_.size() - 1) / (pictures_.back().time - start);
        // Only fit sustained, modest loss. A complete feed can use its
        // normal clock, and heavier loss leaves too little evidence.
        if (rate < fps - 2.5 || rate > fps - 0.5) return false;
        // 24/60 = 2/5 and 25/60 = 5/12. One refresh advances two or
        // five phase bins respectively; wrap at one picture.
        const int bins = fps == 24 ? 5 : 12;
        unsigned occupied = 0, previousChanges = 0;
        int previousTick = -1, early = -1, odd = 0;
        bool displaced = false;
        double jitter = 0;
        for (const auto &pic : pictures_) {
            const double offset = (pic.time - start) * 60;
            const int tick = int(offset + 0.5);
            if (std::abs(offset - tick) > 0.27) return false; // 4.5 ms
            // Two regions can be animated controls. Require broader
            // motion on both paints. A late 24 FPS redraw can also stretch
            // a normal three-tick gap to four. Ignore partial first gaps.
            const int gap = tick - previousTick;
            const int bin = tick * fps * bins / 60 % bins;
            if (previousTick > 0 && (gap == 1 || (fps == 24 && gap == 4)) &&
                std::bitset<6>(pic.changed & previousChanges).count() > 2) {
                displaced = true;
                if (gap == 1) early = bin;
            }
            odd += tick & 1;
            previousTick = tick;
            previousChanges = pic.changed;
            occupied |= 1u << bin;
            jitter += offset - tick;
        }
        if (!displaced) return false;
        // Preserve a clear 30 Hz grid. Only reconsider a mixed 24 FPS
        // stream when both display ticks recur and pictures are missing.
        const int count = int(pictures_.size());
        if (quantized30_ && (fps != 24 || rate >= fps - 0.5 || std::min(odd, count - odd) * 4 <= count))
            return false;
        // Find the shortest occupied arc. Reject unresolved ties and spreads wider
        // than ordinary tick rounding plus one late refresh.
        int width = bins, first = -1;
        for (int i = 0; i < bins; ++i) {
            if (!(occupied & (1u << i))) continue;
            int end = bins - 1;
            while (!(occupied & (1u << ((i + end) % bins)))) --end;
            if (end < width) { width = end; first = i; }
            else if (end == width) first = -1;
        }
        // At 24 FPS a single-tick pair straddles the unused phase.
        // Its second picture is the early end of the occupied arc.
        if (first < 0 && fps == 24 && width == 3 && early >= 0 &&
            !(occupied & (1u << ((early + 4) % 5)))) first = early;
        // If a recent catch-up contradicts that arc, the phase has moved.
        if (fps == 24 && early >= 0 && first != early) return false;
        if (first < 0 || width > (fps == 24 ? 3 : 9)) return false;
        const double center = (first + width * 0.5) / bins;
        const double base = start + jitter / (60 * pictures_.size());
        phase = std::llround(std::remainder(base * fps + center, 1.0) * 1e9 / fps);
        return true;
    }

    // Film on a 30 Hz grid leaves one tick unused every five or six.
    // Its opposite phase centers the picture buckets even when a dropped
    // frame makes the gap to the next picture ambiguous.
    bool gridPhase(int fps, int64_t &phase, double &origin) const {
        if (!quantized30_ || (fps != 24 && fps != 25)) return false;
        const int cycle = 30 / (30 - fps);
        const double start = pictures_.front().time;
        // A late paint may arrive one 60 Hz tick after the main 30 Hz
        // grid. Fit both possible alignments, including a late first sample.
        unsigned occupied[2]{};
        size_t odd = 0;
        double error = 0;
        for (const auto &pic : pictures_) {
            const double offset = (pic.time - start) * 60;
            const int tick = int(offset + 0.5);
            if (std::abs(offset - tick) > 0.30) return false;
            odd += tick & 1;
            occupied[0] |= 1u << ((tick / 2) % cycle);
            occupied[1] |= 1u << (((tick + 1) / 2) % cycle);
            error += offset - tick;
        }
        const size_t count = pictures_.size();
        const int alignment = odd > count / 2;
        const size_t delayed = std::min(odd, count - odd);
        // Require repeated late paints on a clear majority grid. An isolated
        // odd tick can simply be a switch back to faster capture.
        if (delayed * 4 > count || (delayed > 0 && delayed < 3)) return false;
        // A complete stream without late paints can use normal phase tracking.
        const int ticks = int(std::lround((pictures_.back().time - start) * 30));
        if (!gridLock_ && !delayed && int(count) - 1 >= ticks * fps / 30) return false;
        int missing = -1;
        for (int tick = 0; tick < cycle; ++tick) {
            if (occupied[alignment] & (1u << tick)) continue;
            if (missing >= 0) return false;
            missing = tick;
        }
        if (missing < 0) return false;
        const double boundary = start + (error / count - alignment + 2 * missing) / 60;
        if (delayed) origin = boundary;
        phase = std::llround(std::remainder(boundary * fps + 0.5, 1.0) * 1e9 / fps);
        return true;
    }

    // A 29.97 FPS movie and a 30 Hz control can occupy opposite ticks of
    // a 60 Hz display. Check both recent intervals and the longer history
    // before keeping the closing boundary midway between the two phases.
    bool alternatingTicks() const {
        constexpr size_t lookback = 12;
        if (fps_ != 30 || pictures_.size() <= lookback) return false;
        const auto periods = [&](size_t ago) {
            return (pictures_.back().time - pictures_[pictures_.size() - 1 - ago].time) * fps_;
        };
        // Overlapping motion can be a brief control animation. Require a
        // full second of double-rate changes before following that phase.
        const bool overlap = pictures_.back().changed & pictures_[pictures_.size() - 2].changed;
        if (overlap && (pictures_.size() <= 60 || periods(60) > 30.16)) return false;
        if (std::abs(periods(1) - 0.5) >= 0.16 || std::abs(periods(2) - 1) >= 0.16) return false;
        for (size_t i = 3; i <= lookback; ++i)
            if (std::abs(std::remainder(periods(i), 0.5)) > 0.125) return false;
        return true;
    }

    // In quiet shots motion votes can go silent after a missed capture.
    // A pair of two- and three-tick gaps still identifies the 24-on-60
    // rhythm. Use it only to track an existing clock, never to select FPS.
    bool quietFilmPair(double span) const {
        if (fps_ != 24 || pictures_.size() < 3 || pictures_.size() - 1 > span * fps_) return false;
        // Lost votes can also mean conflicting motion. Require actual
        // silence across all regions, including intermittent controls.
        for (const auto &zone : changes_)
            if (!zone.empty() && lastTime_ - zone.back() < 0.5) return false;
        const size_t last = pictures_.size() - 1;
        const double a = pictures_[last - 1].time - pictures_[last - 2].time;
        const double b = pictures_[last].time - pictures_[last - 1].time;
        return std::abs(std::min(a, b) - 2.0 / 60) < 0.0045 &&
               std::abs(std::max(a, b) - 3.0 / 60) < 0.0045;
    }

    struct PhaseFit {
        double confidence = 0, angle = 0;
    };

    // A movie must have one phase across all its moving regions. Treat
    // simultaneous changes as one event, excluding the fast overlay. Each
    // event votes for phases in (previous capture, current capture]. A
    // circular range sum tests 64 phases in one pass over the pictures.
    PhaseFit fitIntervals(unsigned regions, double rate, double captureRate = 0) const {
        constexpr int bins = 64;
        std::array<int, bins + 1> delta{};
        int observations = 0;
        double expectedMisses = 0;
        for (size_t i = 1; i < pictures_.size(); ++i) {
            if (!(pictures_[i].changed & regions)) continue;
            double prior = pictures_[i - 1].time, t = pictures_[i].time;
            if (captureRate) {
                prior = lastTime_ - std::round((lastTime_ - prior) * captureRate) / captureRate;
                t = lastTime_ - std::round((lastTime_ - t) * captureRate) / captureRate;
            }
            const double duration = (t - prior) * rate;
            if (duration >= 1) continue; // Every phase fits.
            const int start = int64_t(std::floor(prior * rate * bins)) & (bins - 1);
            const int end = int64_t(std::floor(t * rate * bins)) & (bins - 1);
            if (start == end && duration > 0.5) continue;
            ++observations;
            expectedMisses += 1 - duration;
            if (start > end) ++delta[0];
            ++delta[start + 1];
            --delta[end + 1];
        }
        // A few wide intervals can fit almost any phase by chance.
        if (expectedMisses < 2.5) return {};
        int hits = 0, best = 0;
        double x = 0, y = 0;
        for (int bin = 0; bin < bins; ++bin) {
            hits += delta[bin];
            if (hits > best) { best = hits; x = y = 0; }
            if (hits != best) continue;
            // Convert the picture boundary to the clock's bucket center.
            const double angle = tau * (double(bin) / bins - 0.5);
            x += std::cos(angle);
            y += std::sin(angle);
        }
        return {std::max(0.0, 1 - (observations - best) / expectedMisses), std::atan2(y, x)};
    }

    bool agreesWithLock() const {
        const double span = pictures_.back().time - pictures_.front().time;
        // Allow one missing sample and quantization onto the capture grid.
        // The nearest other nominal video rate is a full frame/s away.
        return fps_ && span >= inputWindowSeconds && std::abs((pictures_.size() - 1) / span - fps_) <= 0.65;
    }

    // Sampling 18 FPS at 60 Hz yields a 3,3,4 tick pattern whose second
    // harmonic aliases to 24 Hz. Check the actual spacing of broad changes
    // before interpreting their phase. Ignore local overlays and quiet shots.
    double steadyPictureRate(const std::deque<double> &changes) const {
        if (changes.size() < 12 || changes.back() - motionWindowSeconds < changes.front()) return 0;
        const auto first = std::upper_bound(changes.begin(), changes.end(), changes.back() - motionWindowSeconds) - 1;
        const auto count = changes.end() - first;
        if (count < 12) return 0;
        const double rate = (count - 1) / (changes.back() - *first);
        if ((lastTime_ - changes.back()) * rate > 1.5) return 0;
        if (rate < 21) {
            // Allow one missed capture. Intermittent regions in real film
            // can have the same average but repeatedly go quiet for longer.
            unsigned gaps = 0;
            for (auto it = first + 1; it != changes.end(); ++it) {
                const double step = (*it - it[-1]) * rate;
                if (step < 0.45 || step > 2.5 || (step > 1.5 && ++gaps > 1)) return 0;
            }
            return rate;
        }
        // A missed 60 Hz capture leaves a whole tick empty. Check that the
        // remaining pictures still land on that clock before counting the gap.
        // Otherwise a couple of missed callbacks can restart a 4x plan.
        if (rate >= 57 && rate < 61) {
            long previous = 0;
            for (auto it = first + 1; it != changes.end(); ++it) {
                const double tick = (*it - *first) * 60;
                const long slot = std::lround(tick);
                if (slot <= previous || slot - previous > 2 || std::abs(tick - slot) > 0.3) break;
                if (it + 1 == changes.end()) return 60;
                previous = slot;
            }
        }
        // Sampling at twice one film rate mirrors the other rate: at 48 Hz
        // 23 FPS has the same phase concentration as 25 FPS, and at 50 Hz
        // 26 FPS resembles 24 FPS. Require the full confirmation window:
        // a shorter run of 23.976 FPS can look just like 23 FPS.
        constexpr double aliasWindow = motionWindowSeconds + confirmationSeconds;
        if (changes.back() - aliasWindow >= changes.front()) {
            const auto begin = std::upper_bound(changes.begin(), changes.end(), changes.back() - aliasWindow) - 1;
            for (double fps : {23., 26.}) {
                const double missed = (changes.back() - *begin) * fps - (changes.end() - begin - 1);
                if (missed < -1 || missed > 2) continue;
                // Allow one capture tick plus jitter across both endpoints.
                // A single missing picture shifts the remaining offsets by
                // one period. An irregular sequence keeps drifting.
                constexpr double tolerance = 1.0 / 30 + 0.0045;
                auto fits = [&](auto gap) {
                    double low = 0, high = 0;
                    for (auto it = begin + 1; it != changes.end(); ++it) {
                        const auto index = (it - begin) + (it >= gap);
                        const double offset = *it - *begin - index / fps;
                        low = std::min(low, offset);
                        high = std::max(high, offset);
                        if (high - low > tolerance) return false;
                    }
                    return true;
                };
                if (fits(changes.end())) return fps;
                // Only a long interval can hide a picture. Its phase error
                // may not cross the tolerance until several ticks later.
                for (auto it = begin + 1; it != changes.end(); ++it)
                    if (*it - it[-1] > 1.5 / fps - 0.0045 && fits(it)) return fps;
            }
        }
        // Common playback speeds can approach throttled film. Require a
        // consistent phase across the window so dropped frames or a burst
        // of scrolling cannot masquerade as a speed change.
        for (double fps : {22.5, 31.25, 36., 37.5, 45., 48., 50., 60.}) {
            if (std::abs(rate - fps) >= 1) continue;
            double low = 0, high = 0;
            for (auto it = first + 1; it != changes.end(); ++it) {
                const double offset = *it - *first - (it - first) / fps;
                low = std::min(low, offset);
                high = std::max(high, offset);
            }
            if (high - low <= (fps == 22.5 ? 0.030 : 0.025)) return fps;
        }
        return 0;
    }
public:
    static constexpr int64_t startupLimitNs = static_cast<int64_t>((historySeconds + confirmationSeconds) * 1e9);
    int fps() const { return fps_; }

    VideoCaptureTiming timing() const {
        if (!fps_) {
            VideoCaptureTiming result;
            result.fastFPS = fastFPS_;
            return result;
        }
        VideoCaptureTiming result{fps_, phaseNs(), concentratedPhase_, filmCatchUp()};
        const double span = lastTime_ - pictures_.front().time;
        const double limit = span * (fps_ + 0.65) + 1;
        unsigned movie = 0, fast = 0;
        for (size_t z = 0; z < changes_.size(); ++z) {
            if (zoneFPS_[z] == fps_) movie |= 1u << z;
            else if (changes_[z].size() > limit) fast |= 1u << z;
        }
        const auto changed = pictures_.back().changed;
        constexpr unsigned all = (1u << 6) - 1;
        // Require independent paints. A rate switch can also make regions
        // fast, and frequent empty samples may just be display copies.
        const bool overlay = pictures_.size() > limit && (fast || pictures_.size() < span * fps_ * 1.5) &&
            std::bitset<6>(fast).count() <= 3 &&
            std::any_of(pictures_.begin(), pictures_.end(), [fast](const auto &p) {
                return fast ? p.changed && !(p.changed & ~fast) : std::bitset<6>(p.changed).count() <= 2;
            });
        if (!overlay) {
            // The first control paint can arrive before the rate evaluation.
            const bool early = !quantized30_ && movie == all && changed && std::bitset<6>(changed).count() <= 3 &&
                pictures_.size() > 1 && pictures_[pictures_.size() - 2].changed == all &&
                (lastTime_ - pictures_[pictures_.size() - 2].time) * fps_ < 0.9;
            if (!early) result.kind = VideoCaptureTiming::Untracked;
            return result;
        }
        // After a pause only the continuously moving overlay still has votes.
        if (!movie && fast) movie = all & ~fast;
        const auto zones = std::bitset<6>(movie).count();
        const auto moved = std::bitset<6>(changed & movie).count();
        // Subtitles alone can cover two regions.
        if (zones >= 3 && moved >= std::min<size_t>(zones, 4)) result.kind = VideoCaptureTiming::Movie;
        else if (zones >= 2 && ((changed && !(changed & ~fast)) || (!fast && intervalPhase_ && !changed))) {
            result.kind = VideoCaptureTiming::Overlay;
            // Lock may start on a repaint halfway between movie pictures.
            result.concentrated = true;
        }

        // Center the last second of movie paints. Local motion can mark
        // a full slot even when it cannot authorize immediate release.
        if (!fast && !intervalPhase_) return result;
        double low = 0, high = 0;
        int count = 0;
        for (auto it = pictures_.rbegin(); it != pictures_.rend() && count < fps_; ++it) {
            if (!(it->changed & movie)) continue;
            const double origin = it->time + double(count) / fps_;
            if (count && std::max(high - origin, origin - low) * fps_ >= 1) {
                // A pause ends the run. Faster changes can mean a rate switch.
                if ((lastTime_ - it->time) * fps_ < count + 1) return result;
                break;
            }
            if (!count || origin < low) low = origin;
            if (!count || origin > high) high = origin;
            ++count;
        }
        if (count) result.phaseNs = std::llround(std::remainder((low + high) / 2, 1.0 / fps_) * 1e9);
        return result;
    }

    // A late 30 Hz paint can arrive just one 60 Hz tick before the
    // next movie picture. Require broad changes on both sides so a
    // player control cannot claim a second picture slot.
    bool filmCatchUp() const {
        if (fps_ != 24 || !quantized30_ || intervalPhase_ || filmGridLock_ || pictures_.size() < 3) return false;
        const auto &previous = pictures_[pictures_.size() - 2];
        if (std::abs(lastTime_ - previous.time - 1.0 / 60) >= 0.0045 ||
            std::bitset<6>(previous.changed).count() <= 2 ||
            std::bitset<6>(pictures_.back().changed).count() <= 2) return false;

        // Count backwards on the 30 Hz grid, restoring half-tick late
        // paints to their original tick. A missing movie picture can
        // produce the same two gaps. Reclaim a slot only when the
        // recurring vacant tick is inside the long gap. Tick 0 is the
        // current picture, tick 1 the pending one. The last emitted
        // picture must be three or four ticks back.
        std::bitset<5> occupied;
        unsigned delayed = 0;
        for (const auto &pic : pictures_) {
            const double offset = (lastTime_ - pic.time) * 60;
            const int tick = int(offset + 0.5);
            if (std::abs(offset - tick) > 0.30) return false;
            delayed += tick & 1;
            occupied.set(((tick + 1) / 2) % occupied.size());
        }
        return delayed * 4 <= pictures_.size() && occupied.count() == 4 &&
            (!occupied.test(2) || !occupied.test(3));
    }

    int64_t phaseNs() const {
        // Shift the capture boundary for this late paint only. Output PTS
        // keep their original grid and no delay accumulates.
        if (gridLock_ && gridOrigin_ != 0) {
            const double offset = (lastTime_ - gridOrigin_) * 60;
            if (std::abs(std::remainder(offset, 2.0)) > 0.70) return phaseNs_ + 16666667;
        }
        return phaseNs_;
    }
    bool concentratedPhase() const { return concentratedPhase_; }
    void reset() { *this = {}; }

    void observe(const VideoLumaSamples &samples, int64_t timeNs) {
        std::array<bool, 6> changed{};
        if (havePrevious_) for (size_t zone = 0; zone < samples.size(); ++zone) {
            unsigned total = 0, count = 0;
            for (size_t i = 0; i < samples[zone].size(); ++i) {
                int delta = std::abs(int(samples[zone][i]) - int(previous_[zone][i]));
                total += delta;
                count += delta > 3;
            }
            changed[zone] = count >= 8 && total >= samples[zone].size();
        }
        previous_ = samples; havePrevious_ = true;
        observeChanges(changed, timeNs);
    }

    void observeChanges(const std::array<bool, 6> &changed, int64_t timeNs) {
        const double time = double(timeNs) / 1e9;
        if (lastTime_ > 0 && time <= lastTime_) { reset(); lastTime_ = time; return; }
        lastTime_ = time;
        const bool staleLock = fps_ && time - supported_ > historySeconds;
        // On the first motion after a long still, discard the pause's
        // forced copies. Keep the established rate and follow the new
        // capture phase while the visual voting window fills again.
        if (staleLock && std::find(changed.begin(), changed.end(), true) != changed.end() &&
            std::none_of(changes_.begin(), changes_.end(), [time](const auto &history) {
                return !history.empty() && time - history.back() <= historySeconds;
            })) {
            pictures_.clear();
            phaseNs_ = std::llround(std::remainder(double(timeNs), 1e9 / fps_));
            previousChangeNs_ = timeNs;
        }
        unsigned regions = 0;
        for (size_t z = 0; z < changed.size(); ++z) if (changed[z]) regions |= 1u << z;
        pictures_.push_back({time, regions});
        while (time - pictures_.front().time > historySeconds) pictures_.pop_front();
        // A burst of page redraws can begin between evaluations. Check two
        // intervals so that one capture tick of jitter does not look like a
        // second stream. Do not let a minority of animated controls pull
        // the clock away from the regions that established the lock.
        // On a changing 30/60 Hz grid, two film frames can be just three
        // display ticks apart (1.2 picture periods at 24 FPS).
        const bool burst = fps_ && pictures_.size() >= 3 &&
            (time - pictures_[pictures_.size() - 3].time) * fps_ < (coarseInput_ ? 1.1 : 1.4);
        const double span = time - pictures_.front().time;
        const bool resuming = staleLock && span < inputWindowSeconds;
        if (resuming) {
            // Wait for three intervals. Across the restart allow one missing
            // input plus half a picture for quantization onto display ticks.
            matchingInput_ = pictures_.size() < 4 ||
                std::abs(span * fps_ - double(pictures_.size() - 1)) <= 1.5;
        } else if (burst) {
            matchingInput_ = false;
        }
        unsigned videoChanges = 0, supportingZones = 0, fastZones = 0, recentFast = 0;
        for (size_t zone = 0; zone < changed.size(); ++zone) {
            auto &history = changes_[zone];
            // Four prior changes in five 50 Hz ticks plus capture jitter.
            // Expire a high-rate hint between evaluations after a pause.
            if (fastFPS_ && history.size() >= 4 && time - history[history.size() - 4] < 0.105) ++recentFast;
            if (changed[zone]) history.push_back(time);
            if (resuming && burst && history.size() >= 4 &&
                (time - history[history.size() - 4]) * fps_ < 1.9) ++fastZones;
            if (zoneFPS_[zone] == fps_) {
                ++supportingZones;
                // A control can also cover both of the only moving regions.
                // Keep its samples for voting, but do not steer the phase
                // using a region that just redrew well ahead of the picture.
                const bool rapid = history.size() >= 2 && (time - history[history.size() - 2]) * fps_ < 0.6;
                videoChanges += changed[zone] && !rapid;
            }
            while (!history.empty() && time - history.front() > historySeconds) history.pop_front();
        }
        // A new high-rate scene changes most regions rapidly. Release a
        // stale lock early so we don't coalesce its pictures at the old rate.
        if (fastZones >= 4) fps_ = 0;
        if (recentFast < 4) fastFPS_ = 0;
        // 23.976/29.97 content slips one whole picture against a 24/30 Hz
        // clock every 1000 pictures. With competing page motion, track only
        // regions supporting the lock. A matching input can bridge still shots.
        const bool visibleMotion = videoChanges >= 2 && (!burst || videoChanges * 2 > supportingZones);
        // Follow irregular browser paints more cautiously than a matching
        // feed. Keep page bursts and interval-fitted controls out of it.
        if (filmGridLock_) {
            const double step = pictures_.size() < 2 ? 0 : (time - pictures_[pictures_.size() - 2].time) * 30;
            if (!fps_ || burst || span < motionWindowSeconds || pictures_.size() >= span * 28.5 ||
                std::min(std::abs(step - 1), std::abs(step - 2)) > 30 * 0.0045) filmGridLock_ = false;
        }
        const bool local = std::bitset<6>(regions).count() <= 2;
        const bool shifted = filmGridLock_ && !local;
        const bool followInput = matchingInput_ || (quantized30_ && fps_ != 30 && !burst) || shifted;
        const bool followRedraw = !followInput && fps_ != 30 && !intervalPhase_ && !burst &&
            (coarseInput_ || quietFilmPair(span));
        // A control or a fractional-rate shift can enter the vacant tick
        // between votes. Align the capture boundary without changing PTS.
        const bool evaluate = time - evaluated_ >= 0.4;
        const bool checkPhase = fps_ && fps_ != 30 && !gridLock_ && (filmGridLock_ || (quantized30_ && local));
        const auto grid = evaluate || checkPhase ? filmGrid(span) : FilmGrid{};
        if (checkPhase && grid.rate == fps_) {
            if (!local) previousChangeNs_ = timeNs;
            phaseNs_ = grid.phaseNs;
            concentratedPhase_ = false;
        } else if (burst && alternatingTicks()) {
            const double period = 1e9 / fps_;
            const double offset = (concentratedPhase_ ? 0.125 : 0.25) * period;
            const double move = std::remainder(double(timeNs) - phaseNs_ + offset, period * 0.5);
            phaseNs_ = std::llround(std::remainder(phaseNs_ + move / 3, period));
            previousChangeNs_ = timeNs;
        } else if (fps_ && !gridLock_ && (followInput || followRedraw || (visibleMotion && !intervalPhase_))) {
            const double period = 1e9 / fps_;
            const double error = std::remainder(double(timeNs) - phaseNs_, period);
            // A 30 Hz picture can slip by exactly one 60 Hz capture tick.
            // Near a half-period, modulo arithmetic cannot tell early from
            // late. Use the direction of the actual change interval instead.
            const double drift = double(timeNs) - previousChangeNs_ - period;
            previousChangeNs_ = timeNs;
            const bool tied = std::abs(error) > period * 0.375 &&
                std::abs(drift) > period * 0.25 && std::abs(drift) < period * 0.75;
            double correction = tied ? drift / 2 : error / 8;
            // If one capture corresponds to one picture, use its interval
            // to unwrap the phase. A one-tick shift on a 60 Hz screen can
            // otherwise move two successive 24 FPS pictures into one bucket.
            // Even a matching average can hide a skip. Beyond the same
            // 1.5-picture allowance as on resume, avoid unwrapping. Nudge
            // toward the nearest phase for adjacent paints, and damp the
            // half-period tie when a missing picture makes it ambiguous.
            const bool missing = fps_ < 30 && !quantized30_ && span * fps_ - (pictures_.size() - 1) > 1.5;
            if (shifted && std::abs(drift) < period * 0.85) {
                // A cut can move the vacant tick before the old samples
                // expire. Follow broad changes only as far as necessary
                // to keep them inside the occupied part of the cycle.
                const double unwrapped = drift + std::remainder(error - drift, period);
                const double edge = 1e9 / 30 - period * 0.5;
                correction = unwrapped - std::clamp(unwrapped, -edge, edge);
            } else if (followInput && !missing && std::abs(drift) < period * 0.85)
                correction = (drift + std::remainder(error - drift, period)) / 3;
            else if ((followInput || followRedraw) && std::abs(drift) < period * 0.5)
                correction = error / 4;
            else if (followInput && missing && tied)
                correction = drift / 3;
            phaseNs_ = std::llround(std::remainder(phaseNs_ + correction, period));
        }

        // At 23.976 FPS the phase slowly advances on the nominal 24 FPS
        // clock. A paint entering the unused fifth bin can displace its
        // neighbor before the next evaluation. Move just one bin per fit
        // and leave the output PTS intact.
        if (redrawLock_ && fps_ == 24 &&
            std::abs(std::remainder((time - phaseNs_ / 1e9) * fps_, 1.0)) > 0.4) {
            const double period = 1e9 / fps_;
            phaseNs_ = std::llround(std::remainder(phaseNs_ + period / 5, period));
            redrawLock_ = false;
            previousChangeNs_ = timeNs;
        }
        // The long-window fit may lapse during a fractional-rate phase
        // change. If a short catch-up pair would straddle the wrong side
        // of a bucket edge, put the boundary halfway between the paints.
        // Require shared motion beyond the two possible control regions.
        if (fps_ == 24 && !matchingInput_ && !coarseInput_ && !gridLock_ && !intervalPhase_ &&
            pictures_.size() >= 3 && std::abs(std::remainder((time - phaseNs_ / 1e9) * fps_, 1.0)) > 0.4) {
            const size_t i = pictures_.size() - 1;
            const double previous = pictures_[i - 1].time;
            const double gap = time - previous;
            const double prior = previous - pictures_[i - 2].time;
            if (std::abs(gap - 1.0 / 60) < 0.0045 && prior > 0.045 && prior < 0.095 &&
                std::bitset<6>(pictures_[i].changed & pictures_[i - 1].changed).count() > 2)
                phaseNs_ = std::llround(std::remainder(time - gap / 2 + 0.5 / fps_, 1.0 / fps_) * 1e9);
        }
        if (!evaluate) return;
        evaluated_ = time;
        constexpr std::array<int, 3> rates{24, 25, 30};
        std::array<unsigned, 3> votes{}, intervalVotes{};
        std::array<double, 3> weights{}, phaseX{}, phaseY{};
        unsigned active = 0, continuing = 0;
        if (!resuming) matchingInput_ = agreesWithLock();
        zoneFPS_.fill(0);
        constexpr std::array<int, 3> fastRates{48, 50, 60};
        std::array<unsigned, 3> fastVotes{};
        unsigned slow = 0, quick = 0, moving = 0;
        fastFPS_ = 0;
        for (const auto &history : changes_) {
            const double rate = steadyPictureRate(history);
            slow += rate > 0 && rate < 30;
            quick += rate > 30;
            moving += !history.empty() && time - history.back() < 0.2;
            for (size_t i = 0; i < fastRates.size(); ++i)
                if (rate == fastRates[i] && ++fastVotes[i] >= 4) fastFPS_ = fastRates[i];
        }
        // Leave unsupported speeds on capture timestamps. Allow up to two
        // other moving regions for overlays. Require a majority to admit a
        // high-rate hint, since comments alone can cover an entire row.
        if ((slow >= 2 && slow + 2 >= moving) || quick >= 4) {
            fps_ = candidate_ = 0;
            return;
        }
        updateCaptureGrid();
        const bool centered = !intervalPhase_ && redrawPhase(fps_, phaseNs_);
        redrawLock_ = centered;
        if (centered) {
            gridLock_ = true;
            gridOrigin_ = 0;
            concentratedPhase_ = false;
        } else if (!quantized30_) gridLock_ = false;
        // A minority of fast regions may be webpage controls. Count them
        // over the same history span as the zone samples, including pauses.
        unsigned fastRegions = 0, filmRegions = 0;
        for (size_t z = 0; z < changes_.size(); ++z) {
            if (changes_[z].size() > span * 28.5) ++fastRegions;
            else filmRegions |= 1u << z;
        }
        if (grid.controls) {
            fastRegions = std::bitset<6>(grid.controls).count();
            filmRegions &= ~grid.controls;
        }
        // A real switch to 30 FPS also speeds up the areas outside the
        // controls. Count each changed picture once even if several move.
        unsigned motion = 0;
        for (auto it = pictures_.rbegin(); it != pictures_.rend() && time - it->time < motionWindowSeconds; ++it)
            motion += (it->changed & filmRegions) != 0;
        const bool fasterMovie = motion > 26 * motionWindowSeconds;
        const bool smooth30 = fasterMovie && span > motionWindowSeconds &&
            std::abs((pictures_.size() - 1) / span - 30) < 0.65;
        // Changes outside the six samples can keep captures coming at 30 Hz
        // even when all six still show the same movie picture. A few empty
        // ticks on that grid play the same role as control-only paints.
        const bool dense = span > motionWindowSeconds && pictures_.size() >= span * 28.5;
        const bool copies = dense && !fastRegions &&
            std::count_if(pictures_.begin(), pictures_.end(), [](const auto &p) { return !p.changed; }) >= 3;
        bool mixed = span > motionWindowSeconds && fastRegions > 0 && fastRegions <= 2;
        std::array<PhaseFit, 2> film{};
        if (mixed || copies) {
            auto scoreFilm = [&](double captureRate) {
                const auto pal = fitIntervals(filmRegions, 25, captureRate);
                if (pal.confidence > film[1].confidence) film[1] = pal;
                for (double rate : {24., 24000. / 1001}) {
                    auto fit = fitIntervals(filmRegions, rate, captureRate);
                    if (fit.confidence > film[0].confidence) {
                        fit.angle += tau * std::remainder(time * (24 - rate), 1.0);
                        film[0] = fit;
                    }
                }
            };
            // Remove capture jitter only for scoring. Either grid may fit
            // a short history. Let the visible movie changes distinguish them.
            bool aligned = false;
            if (dense) for (double hz : {30., 30000. / 1001}) {
                double low = 0, high = 0;
                for (const auto &p : pictures_) {
                    const double offset = std::remainder(time - p.time, 1 / hz);
                    low = std::min(low, offset);
                    high = std::max(high, offset);
                    if (high - low > 0.0045) break;
                }
                if (high - low > 0.0045) continue;
                scoreFilm(hz);
                aligned = true;
            }
            if (!aligned && mixed) scoreFilm(0);
            mixed |= aligned;
        }
        const size_t preferred = film[1].confidence > film[0].confidence ? 1 : 0;
        const auto &fit = film[preferred];
        // Demand stronger evidence to displace an established 30 FPS source.
        const bool fitted = fit.confidence >= (fps_ == 30 ? 0.90 : 0.68) &&
            std::abs(film[0].confidence - film[1].confidence) >= 0.2;
        for (size_t zone = 0; zone < changes_.size(); ++zone) {
            const auto &history = changes_[zone];
            unsigned recent = 0;
            for (double t : history) recent += time - t < 1.0;
            // Sustained 12/15 Hz animation is motion too, not a still.
            active += recent >= 10;
            if (history.size() < 12 || history.back() - history.front() < motionWindowSeconds) continue;
            const double measured = double(history.size() - 1) / (history.back() - history.front());
            std::array<double, 3> score{}, x{}, y{};
            bool useIntervals = false;
            const bool retaining = quantized30_ && (fps_ == 24 || fps_ == 25) && history.size() >= 16;
            double heldScore = 0, competing = 0;
            for (size_t c = 0; c < rates.size(); ++c) {
                if (quantized30_ && rates[c] == 30) continue;
                if (measured > rates[c] * 1.12) continue;
                const bool partial = measured < rates[c] * 0.7 || history.size() < 32;
                // Slow shots or captions may change only a few samples in
                // this region. Require runs of adjacent pictures and a
                // stronger phase concentration before admitting a sparse vote.
                if (partial) {
                    unsigned adjacent = 0;
                    for (size_t i = 1; i < history.size(); ++i) {
                        const double periods = (history[i] - history[i - 1]) * rates[c];
                        adjacent += periods > 0.55 && periods < 1.45;
                    }
                    if (adjacent < 5 || adjacent * 3 < history.size() - 1) continue;
                }
                // A 12 Hz animation with occasional page updates can look
                // exactly like 24 Hz. Reject motion concentrated on every
                // other picture. The double-angle identities give both
                // frequencies from one pair of trig calls per sample.
                double halfX = 0, halfY = 0;
                size_t i = 0;
                for (double t : history) {
                    if (coarseInput_ || (smooth30 && rates[c] == 30)) {
                        while (i + 2 < pictures_.size() && pictures_[i].time < t) ++i;
                        if (i >= 2 && i + 2 < pictures_.size() &&
                            pictures_[i + 2].time - pictures_[i - 2].time < 5.0 / 24)
                            t = (pictures_[i - 2].time + pictures_[i - 1].time + t +
                                 pictures_[i + 1].time + pictures_[i + 2].time) / 5;
                    }
                    const double angle = tau * std::remainder(t * rates[c] * 0.5, 1.0);
                    const double a = std::cos(angle), b = std::sin(angle);
                    halfX += a; halfY += b;
                    x[c] += a * a - b * b; y[c] += 2 * a * b;
                }
                if (std::hypot(halfX, halfY) > 0.50 * history.size()) continue;
                score[c] = std::hypot(x[c], y[c]) / history.size();
                if (retaining) {
                    if (rates[c] == fps_) heldScore = score[c];
                    else competing = score[c];
                }
                if (partial && score[c] < 0.58) score[c] = 0;
                if (fitted && c == preferred && measured < rates[c] * 1.04) useIntervals = true;
            }
            // Hysteresis for an existing lock only. Two corroborating
            // regions are still required. New locks retain the normal test.
            if (retaining && heldScore >= 0.40 && heldScore - competing >= 0.15)
                ++continuing;
            if (useIntervals) {
                score[preferred] = std::max(score[preferred], fit.confidence);
                score[2] = 0; // The capture tick explains the apparent 30 Hz phase.
                x[preferred] = std::cos(fit.angle) * history.size();
                y[preferred] = std::sin(fit.angle) * history.size();
            }
            size_t best = 0;
            for (size_t c = 1; c < rates.size(); ++c) if (score[c] > score[best]) best = c;
            double next = 0;
            for (size_t c = 0; c < rates.size(); ++c) if (c != best) next = std::max(next, score[c]);
            if (score[best] < 0.48 || score[best] - next < 0.15) continue;
            zoneFPS_[zone] = rates[best];
            intervalVotes[best] += useIntervals && best == preferred;
            ++votes[best]; weights[best] += score[best];
            phaseX[best] += x[best] / history.size(); phaseY[best] += y[best] / history.size();
        }
        size_t winner = 0;
        for (size_t c = 1; c < rates.size(); ++c) if (weights[c] > weights[winner]) winner = c;
        // Do not let two always-changing controls outvote a movie in the
        // other regions. Limit the hold if the movie itself changes rate.
        if (rates[winner] == 30 && mixed &&
            (intervalVotes[0] >= 2 || intervalVotes[1] >= 2 || votes[winner] <= fastRegions || intervalPhase_)) {
            if (votes[0] >= 2 || votes[1] >= 2) winner = votes[1] > votes[0] ? 1 : 0;
            else if (fps_ && fps_ != 30 && !fasterMovie && time - supported_ <= inputWindowSeconds) {
                candidate_ = 0;
                return;
            }
        }
        // Continuous controls over a slow animation alone cannot establish
        // a 30 FPS movie. Other regions must corroborate it.
        if (rates[winner] == 30 && mixed && votes[winner] <= fastRegions &&
            active >= fastRegions + 2 && motion < 16.5 * motionWindowSeconds &&
            (fitIntervals(filmRegions, 12).confidence > 0.85 || fitIntervals(filmRegions, 15).confidence > 0.85)) {
            votes[winner] = 0;
        }
        if (votes[winner] >= 2) {
            const int next = rates[winner];
            if (next != fps_ && fps_ < 30 && !mixed && matchingInput_ && !resuming) {
                candidate_ = 0;
                return;
            }
            const bool intervalPhase = intervalVotes[winner] >= 2;
            int64_t phase = std::llround(std::atan2(phaseY[winner], phaseX[winner]) / (tau * next) * 1e9);
            const bool controlGrid = intervalPhase && grid.controls && grid.rate == next;
            if (controlGrid) phase = grid.phaseNs;
            double origin = 0;
            bool gridded = gridPhase(next, phase, origin);
            const bool regularGrid = gridded;
            if (!gridded && !intervalPhase) {
                if (next == fps_ && centered) { gridded = true; phase = phaseNs_; }
                else if (next != fps_) gridded = redrawPhase(next, phase);
            }
            if (next == fps_) {
                if (controlGrid) filmGridLock_ = true;
                if (gridded || intervalPhase) concentratedPhase_ = false;
                redrawLock_ = gridded && !regularGrid;
                gridLock_ = gridded;
                gridOrigin_ = origin;
                supported_ = time; candidate_ = 0;
                intervalPhase_ = intervalPhase;
                if (intervalPhase_ || gridLock_) phaseNs_ = phase;
                return;
            }
            if (candidate_ != next) { candidate_ = next; candidateSince_ = time; }
            // An uninterrupted grid across the full input window already
            // confirms a change between film rates. Do not keep merging
            // pictures under the old rate for a second confirmation window.
            const bool confirmedSwitch = fps_ && fps_ != 30 && controlGrid && grid.sustained;
            if (confirmedSwitch || time - candidateSince_ >= confirmationSeconds) {
                filmGridLock_ = controlGrid;
                fps_ = next; supported_ = time; candidate_ = 0;
                matchingInput_ = agreesWithLock();
                previousChangeNs_ = timeNs;
                // Consistently same-phase motion (e.g. 24 on 48 or 30 on 60)
                // is vulnerable to a capture landing on the closing boundary.
                intervalPhase_ = intervalPhase;
                redrawLock_ = gridded && !regularGrid;
                gridLock_ = gridded;
                gridOrigin_ = origin;
                concentratedPhase_ = !gridLock_ && !intervalPhase_ && weights[winner] >= 0.9 * votes[winner];
                phaseNs_ = phase;
                const double period = 1e9 / next;
                if (controlGrid) {
                    // Anchor at the early edge of the occupied ticks so a
                    // phase advance after a cut has room before clock wrap.
                    // Keep the first capture inside its bucket at 60 kHz.
                    const double room = period * 0.5 - std::remainder(double(timeNs) - phase, period);
                    const double lead = std::min(1e9 / 30 - period * 0.5, room - 1e9 / 60000);
                    if (lead > 0) phaseNs_ = std::llround(phase - lead);
                } else if (matchingInput_ && !gridLock_ &&
                           std::abs(std::remainder(double(timeNs) - phaseNs_, period)) > period * 0.35) {
                    // Older votes can put this picture on the closing boundary.
                    phaseNs_ = std::llround(std::remainder(double(timeNs), period));
                }
            }
        } else {
            candidate_ = 0;
            if (continuing >= 2) supported_ = time;
            // Still scenes retain the last lock. Sustained incompatible motion
            // returns to source pictures while a new cadence is established.
            if (fps_ && active >= 2 && time - supported_ > historySeconds && !matchingInput_) fps_ = 0;
        }
    }
};

// Give the detector one history window and one confirmation interval.
// A later loss of lock must never restart timestamp-based interpolation.
class VideoCadenceStartup {
    int64_t firstNs_ = 0;
    bool finished_ = false;
public:
    void finish() { finished_ = true; }
    bool permits(int64_t captureNs) {
        if (finished_) return false;
        if (!firstNs_) firstNs_ = captureNs;
        if (captureNs <= 0 || captureNs < firstNs_ ||
            captureNs - firstNs_ >= VideoCadenceDetector::startupLimitNs) finish();
        return !finished_;
    }
};

// Buckets follow the observed picture-change phase. The caller keeps
// the latest full capture in a bucket until its closing boundary. This avoids
// an early page-control update consuming a video picture's time slot.
class VideoCadenceClock {
    int fps_ = 0;
    int64_t anchorTicks_ = 0;
    int64_t phaseNs_ = 0;
    double offsetNs_ = 0;
    double closeBias_ = 0;
public:
    void reset() { *this = {}; }
    void start(int fps, int64_t captureNs, int64_t phaseNs, bool concentratedPhase = false) {
        fps_ = fps;
        phaseNs_ = phaseNs;
        offsetNs_ = 0;
        // Leave one eighth of a picture for boundary jitter only when the
        // phase was tightly clustered at lock. Playout delay is unchanged.
        closeBias_ = concentratedPhase ? 0.125 : 0;
        const long double periods = std::round((static_cast<long double>(captureNs) - phaseNs) * fps / 1e9L);
        anchorTicks_ = std::llround((phaseNs / 1e9L + periods / fps) * 60000);
    }
    // Move capture boundaries only. Leave the 60 kHz output PTS grid intact.
    // Ignore small jitter and wrap with a quarter-period of hysteresis so
    // long playback cannot accumulate delay or flap at a half-period tie.
    void trackPhase(int64_t phaseNs, bool concentratedPhase, bool movie = false) {
        // A browser may start throttling without changing the movie rate.
        // A grid fit already centers these buckets. Drop the initial jitter
        // allowance without restarting or changing the output PTS grid.
        if (!concentratedPhase) closeBias_ = 0;
        const double period = 1e9 / fps_;
        double error = std::remainder(double(phaseNs) - phaseNs_, period);
        if (movie && error == period * 0.5) error = -error;
        if (std::abs(error) < period / 20) return;
        phaseNs_ = phaseNs;
        offsetNs_ += error;
        if (std::abs(offsetNs_) > period * 0.75) offsetNs_ = std::remainder(offsetNs_, period);
    }
    int64_t index(int64_t captureNs) const {
        return std::llround(((captureNs - offsetNs_) / 1e9L - anchorTicks_ / 60000.0L) * fps_ - closeBias_);
    }
    // Check the actual queue after any capture drops. Only reclaim a
    // vacant, uncommitted slot when filmCatchUp confirmed the cadence.
    bool canSeparatePending(int64_t lastIndex, int64_t lastNs, int64_t pendingIndex,
                            int64_t pendingNs, int64_t captureNs) const {
        if (fps_ != 24 || lastIndex == INT64_MIN) return false;
        const auto slots = pendingIndex - lastIndex;
        if (slots != 2 && slots != 3) return false;
        // The second paint must be near the closing edge. Five 60 Hz
        // ticks then one span two movie pictures. Seven then one leave
        // a missing picture before the late paint.
        constexpr double step = 1e9 / 60, tolerance = 4.5e6;
        const double remaining = double(closesNs(pendingIndex)) - captureNs;
        return remaining >= 0 && remaining < tolerance &&
            std::abs((double(captureNs) - pendingNs) - step) < tolerance &&
            std::abs((double(pendingNs) - lastNs) - (2 * slots + 1) * step) < tolerance;
    }

    SPRational pts(int64_t index) const { return spMake(anchorTicks_ + index * (60000 / fps_), 60000); }
    int64_t closesNs(int64_t index) const {
        return std::llround((anchorTicks_ / 60000.0L + (index + 0.5L + closeBias_) / fps_) * 1e9L + offsetNs_);
    }
};

/// Two seconds of buckets with a single capture mean that only the movie changes,
/// so its next picture need not wait for the bucket to close.
class VideoSingleCaptures {
    int run_ = 0;
public:
    void reset() { run_ = 0; }
    /// Call when a bucket gets its first capture. After a gap the wait returns:
    /// a late paint and the next picture may share this bucket.
    bool ready(int64_t lastIndex, int64_t index, int fps) {
        if (lastIndex == INT64_MIN || index - lastIndex > 1) run_ = 0;
        return ++run_ > 2 * fps;
    }
};

// The caller owns one full capture. Draining it (including from a timer)
// commits the slot, so no later repaint can emit that index again.
class VideoCadenceRetimer {
    VideoCadenceClock clock_;
    int64_t last_ = INT64_MIN, lastNs_ = 0, pendingNs_ = 0;
    int64_t bucket_ = INT64_MIN, deadline_ = 0;
    VideoSingleCaptures singles_;
    VideoCaptureTiming::Kind previous_ = VideoCaptureTiming::Uncertain;
public:
    enum Action { Reversed, Coalesce, Hold, Replace, Release };
    void reset() { *this = {}; }
    int64_t bucket() const { return bucket_; }
    int64_t deadline() const { return deadline_; }
    bool discontinuity() const { return last_ != INT64_MIN && bucket_ - last_ > 1; }
    SPRational take() {
        last_ = bucket_;
        lastNs_ = pendingNs_;
        return clock_.pts(bucket_);
    }

    template<class Drain>
    Action offer(const VideoCaptureTiming &timing, int64_t ns, Drain drain) {
        if (bucket_ == INT64_MIN) clock_.start(timing.fps, ns, timing.phaseNs, timing.concentrated);
        // Only merge a fast repaint near the previous movie paint. A
        // later one may hide local motion in the very same region.
        else if (timing.kind == VideoCaptureTiming::Overlay && previous_ == VideoCaptureTiming::Movie &&
                 ns - pendingNs_ <= 500000000LL / timing.fps + 4500000) {
            singles_.reset();
            return Coalesce;
        }
        // Aging movie samples must not move the clock during a pause.
        if (timing.kind != VideoCaptureTiming::Overlay)
            clock_.trackPhase(timing.phaseNs, timing.concentrated, timing.kind == VideoCaptureTiming::Movie);
        const auto index = clock_.index(ns);
        if (index <= last_ || index < bucket_) {
            singles_.reset();
            return index < bucket_ ? Reversed : Coalesce;
        }
        if (bucket_ != last_) {
            if (index == bucket_ && timing.catchUp &&
                clock_.canSeparatePending(last_, lastNs_, bucket_, pendingNs_, ns)) --bucket_;
            // The fitted phase can cross a boundary while a repaint is
            // waiting. The movie still replaces it until the timer fires.
            const bool replacePaint = previous_ == VideoCaptureTiming::Overlay &&
                timing.kind == VideoCaptureTiming::Movie && ns < deadline_;
            if (index > bucket_ && !replacePaint) drain();
        }
        const bool replace = bucket_ != last_;
        bucket_ = index;
        pendingNs_ = ns;
        if (!replace) deadline_ = clock_.closesNs(index);
        // Leave room for a late picture, but close before the next
        // period even with two milliseconds of jitter at either end.
        if (!replace && timing.kind == VideoCaptureTiming::Overlay && previous_ != timing.kind)
            deadline_ = std::max<int64_t>(deadline_, ns + 1000000000LL / timing.fps - 4000000);
        previous_ = timing.kind;
        if (replace) singles_.reset();
        const bool single = !replace && singles_.ready(last_, index, timing.fps);
        if ((timing.kind == VideoCaptureTiming::Movie && last_ != INT64_MIN) ||
            (timing.kind == VideoCaptureTiming::Untracked && single)) return Release;
        return replace ? Replace : Hold;
    }
};

} // namespace sp
