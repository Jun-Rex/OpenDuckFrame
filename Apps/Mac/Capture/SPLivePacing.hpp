#pragma once

#include "SPLiveDisplayQueue.h"
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>

namespace sp {

// Automatic video closes a bucket within one X2 output tick of capture, a game not even that.
// The display link takes a frame roughly a tick before presentation.
// Neither interval owns another queued frame. Keep small queues conservative.
inline double videoQueueSeconds(uint64_t slots, double fps) {
    const auto usable = slots >= 5 ? slots : (slots > 2 ? slots - 2 : 1);
    return usable / fps;
}

// Pictures the playout queue may hold. Counted in bytes alone, a large display gets three. That
// is too few to wait for the next capture and the work on it, so every added picture is late.
// Allow 1/15 s of output besides the two in flight, within 1/16 of the Mac's memory.
inline uint64_t queueSlots(uint64_t pictureBytes, uint64_t budget, uint64_t memory, double fps,
                           double requestedSeconds = 0) {
    const uint64_t size = std::max<uint64_t>(pictureBytes, 1);
    const uint64_t wanted = uint64_t(std::ceil(std::max(fps / 15, fps * requestedSeconds))) + 2;
    return std::clamp<uint64_t>(std::max(budget / size, std::min(wanted, memory / 16 / size)), 3, 32);
}

// The next picture takes the screen once it is due. A generated one that cannot get there first would
// only take that turn away, so do not spend the queue's time on converting it. Any clock, one unit.
inline bool reachesScreen(int64_t now, int64_t lead, int64_t next) { return now + lead < next; }

// How long an original waits for the generated picture before it, without missing its own turn.
// Zero lead: not measured yet.
inline int64_t waitUntil(int64_t target, int64_t lead, int64_t next) {
    return lead > 0 ? std::min(target, next - lead) : target;
}

// Sample work for a locked video clock, not display callbacks. A late batch
// must not claim multiple seconds of pressure, and an idle gap is not a win.
enum class DetailChange { keep, reduce, restore };

// Zero means there is no smaller inference preset left.
inline int videoReductionPreset(int64_t pixels) {
    return pixels > 1600 * 900 ? 900 : (pixels > 1280 * 720 ? 720 : 0);
}

// A failed smaller session must not immediately start preparing again. Cool
// it down separately so a successful step down can still be followed by another.
struct VideoDetailRetry {
    double smallerMs = 0, largerMs = 0;

    void failed(double nowMs, bool reducing) {
        if (reducing) smallerMs = nowMs + 15000;
        else largerMs = nowMs + 90000;
    }

    bool ready(double nowMs, bool reducing) const {
        return nowMs >= (reducing ? smallerMs : largerMs);
    }
};

inline bool missingOriginals(uint64_t captured, uint64_t shown) {
    // Allow two callbacks across a sample boundary and up to 10% jitter.
    return shown+2<captured && shown*10<captured*9;
}

struct VideoDetailMonitor {
    double startMs = -1;
    uint64_t startPlanned = 0, startMisses = 0;
    int overloaded = 0, spare = 0;
    int hopeless = 0; // seconds in a row in which a game was hardly better off, or worse, than without
    uint64_t startCaptured = 0, startShown = 0;
    uint64_t startOriginals = UINT64_MAX;
    unsigned originalLossWindows = 0;

    // `captured` and `shown` count every picture of a game: different ones from the source, and all on
    // the screen. Leave them at zero while the display does not report what it shows.
    DetailChange observe(double nowMs, int fps, uint64_t planned, uint64_t misses,
                         bool reduced, double readyMs, double budgetMs, int thermal,
                         bool matching = false, double groupMs = 0, bool game = false,
                         uint64_t captured = 0, uint64_t shown = 0, uint64_t originals = UINT64_MAX) {
        const double elapsed = nowMs - startMs;
        if (startMs < 0 || elapsed > 1500 || elapsed < 0 || planned < startPlanned || misses < startMisses ||
            captured < startCaptured || shown < startShown) {
            *this = {nowMs, planned, misses, 0, 0, 0, captured, shown, originals};
            return DetailChange::keep;
        }
        if (elapsed < 1000) return DetailChange::keep;
        const uint64_t count = planned - startPlanned, lost = misses - startMisses;
        // A forecast cannot replace an original. On an integer game
        // timeline compare both totals and original coverage. Allow two
        // callbacks across a window boundary. UINT64_MAX means that the
        // display does not provide a comparable original count.
        const uint64_t inputs=captured-startCaptured;
        const bool comparable=game && startOriginals!=UINT64_MAX && originals!=UINT64_MAX &&
                              originals>=startOriginals;
        const uint64_t delivered=comparable ? originals-startOriginals : inputs;
        const bool sourceLoss=missingOriginals(inputs,delivered);
        const bool worse=startCaptured && ((shown-startShown)*10<inputs*9 || sourceLoss);
        startMs = nowMs;
        startPlanned = planned;
        startMisses = misses;
        startCaptured = captured;
        startShown = shown;
        startOriginals = originals;
        const bool moving = fps > 0 && count >= 0.65 * fps * elapsed / 1000;
        originalLossWindows = moving && sourceLoss
            ? std::min(2u,originalLossWindows+1) : 0;
        // A saturated engine may produce no completed timing samples.
        const bool tooSlow = matching && groupMs * fps > 1000;
        overloaded = moving && (tooSlow || worse || ((!reduced || matching) && lost * 8 >= count)) ? overloaded + 1 : 0;
        hopeless = moving && (worse || lost * 2 > count) ? hopeless + 1 : 0;
        // A game keeps a much smaller budget, so there the work itself decides. It has no room
        // for the odd slow picture either, and one in thirty does not mean pressure.
        const bool roomy = game ? readyMs * fps < 700 : readyMs + 500.0 / fps + 32 < budgetMs;
        const bool calm = game ? lost * 30 <= count : !lost;
        spare = moving && reduced && !tooSlow && !worse && calm && thermal < 2 && readyMs > 0 && roomy ? spare + 1 : 0;
        if (overloaded >= 3) return DetailChange::reduce;
        if (spare >= 30) return DetailChange::restore;
        return DetailChange::keep;
    }
};

// At the lightest detail, a game can try just the midpoint before waiting longer. If that
// doesn't help, only originals are shown for a while, without delay. A break is twice as long as the
// last one, unless the game ran well for longer than that in between.
struct GameRelief {
    bool reduced = false;
    bool waitsLonger = false;
    double restMs = 0, restUntilMs = 0;
    bool pauseScale = false;
    double retryScaleMs = 0, scaleBreakMs = 0;

    // If the capture itself is disappearing, avoid spending another
    // overload cycle on enlargement. Keep the existing game cadence.
    void protectOriginals(double nowMs, unsigned lostWindows) {
        if (lostWindows>=2) deferScaling(nowMs);
    }

    void scaledFrame(double nowMs, double hz, double gpuMs, double lateMs) {
        // A busy CPU alone, a slow draw submitted well in advance, or a
        // single stall during normal playback must not suspend scaling.
        if (retryScaleMs<=0 || nowMs<retryScaleMs || nowMs-retryScaleMs>5000 || !(hz>0)) return;
        const double twoTicks = 2000/hz;
        if (gpuMs>twoTicks && lateMs>twoTicks) deferScaling(nowMs);
    }

    void deferScaling(double nowMs) {
        // A retry can itself cost several originals. Back off if both
        // sampling windows fail or a scaled frame stalls during the retry.
        if (nowMs>=retryScaleMs) {
            scaleBreakMs = scaleBreakMs && nowMs-retryScaleMs<=5000
                ? std::min(120000.,scaleBreakMs*2) : 30000;
        }
        retryScaleMs = nowMs+scaleBreakMs;
    }

    bool skipScale(double nowMs) const {
        return nowMs<retryScaleMs || (pauseScale && resting(nowMs));
    }
    unsigned originalLossWindows = 0;
    double watchMs = -1;
    uint64_t watchCaptured = 0, watchShown = 0;

    // Interpolation stops during a break, so the regular motion budget
    // no longer samples original losses. Keep measuring the display. An
    // input faster than its screen is not evidence of missing originals.
    void observeRest(double nowMs, uint64_t captured, uint64_t shown, double hz) {
        const double elapsed = nowMs-watchMs;
        if (watchMs<0 || elapsed<0 || elapsed>1500 || captured<watchCaptured || shown<watchShown) {
            originalLossWindows = 0;
        } else {
            if (elapsed<1000) return;
            const uint64_t count = captured-watchCaptured;
            const bool lost = count<=hz*elapsed/1000+2 && missingOriginals(count,shown-watchShown);
            originalLossWindows = lost ? std::min(2u,originalLossWindows+1) : 0;
            if (originalLossWindows==2) pauseScale = true;
        }
        watchMs=nowMs; watchCaptured=captured; watchShown=shown;
    }

    bool resting(double nowMs) const { return nowMs < restUntilMs; }
    double limitSeconds(double interactive) const { return waitsLonger ? 0.120 : interactive; }

    // Returns true when a break starts. After the first call the caller watches afresh.
    bool overloaded(double nowMs, int hopelessSeconds, unsigned originalLoss = 0) {
        if (!waitsLonger) {
            waitsLonger = true;
            return false;
        }
        if (hopelessSeconds < 3) return false;
        restMs = nowMs - restUntilMs > restMs ? 60000 : std::min(960000.0, restMs * 2);
        restUntilMs = nowMs + restMs;
        watchMs = -1;
        originalLossWindows = 0;
        pauseScale = originalLoss>=2 || nowMs<retryScaleMs;
        return true;
    }
};

// The capture that starts a clock can arrive late, for example while an engine loads.
// Every later picture would then wait that much longer, and a full queue drops the
// generated ones. When all recent captures come in early, bring the clock forward
// by what the latest of them leaves unused.
struct ArrivalSlack {
    // `late` is arrival minus the anchored clock. Returns the change for the anchor.
    // An eighth of a source interval keeps the next target after the previous one.
    int64_t observe(int64_t late, int64_t interval, int64_t tolerance, bool limitedGame = false) {
        recent[count++ % recent.size()] = late;
        if (count < recent.size() || interval <= 0) return 0;
        const auto [first,last] = std::minmax_element(recent.begin(), recent.end());
        // At the ceiling, a sustained capture offset otherwise takes time
        // away from every later phase. Use only the delay common to all
        // 16 arrivals. Never put the anchor ahead of the earliest one.
        const bool behind = limitedGame && *first > tolerance;
        if (!behind && *last >= -tolerance) return 0;
        const int64_t step = behind ? std::min(*first, interval / 8) : std::max(*last, -interval / 8);
        for (auto &value : recent) value -= step;
        return step;
    }

    void reset() { *this = {}; }

private:
    std::array<int64_t, 16> recent{};
    std::size_t count = 0;
};

// One controller per Apple low-latency playout timeline. Budgets are in ms.
// Only the arrival of a new source changes the budget for subsequent work.
// Completion callbacks cannot shift the other phases in an existing pair.
struct LivePacing {
    bool active = false;
    double delayMs = 0, floorMs = 0, ceilingMs = 0, neededMs = 0, readyP90ms = -1, sourceLeadMs = 0;
    int backlog = 0, thermalState = 0;
    const char *state = "off";

    void reset() { *this = {}; }

    // A capture pause is not a new frame rate, so the pair that ends one keeps the earlier spacing.
    // A second interval of 50 to 100 ms in a row is the pace of the game itself.
    static constexpr double slowMs = 50, pauseMs = 100;
    bool resumed(bool game, double intervalMs) {
        const bool pause = game && intervalMs > slowMs && (!slow || intervalMs > pauseMs);
        pauseSpanMs = pause ? intervalMs : 0;
        slow = game && intervalMs > slowMs && intervalMs <= pauseMs;
        return pause;
    }

    // At full display cadence a surplus startup tick cannot drain without a drop.
    static double initialModelSeconds(bool game, double verifiedSeconds) {
        return game ? verifiedSeconds : 0.025;
    }

    static bool sourceOnly(bool game, bool native, bool budgetPassthrough) {
        return budgetPassthrough || (game && native);
    }

    // The byte ceiling can fall by more than a phase (e.g. 4K, 24 -> 60 Hz).
    // Keep the previous source's frozen deadline, even if a newer source had
    // to be skipped. These values are host ticks on the anchored PTS clock.
    void freezeSource(int64_t mediaHost, int64_t delayHost, int64_t resumedInterval = 0) {
        leftMedia = rightMedia;
        leftTarget = std::max(leftTarget, rightTarget);
        // After a stall, fit the new phases just before B. The missing display
        // slots during the pause are gone, but the original PTS stay intact.
        resumedSpan = resumedInterval;
        rightMedia = mediaHost;
        rightTarget = mediaHost + delayHost;
    }

    int64_t targetHost(int64_t mediaHost, int64_t delayHost) const {
        if (!active || rightMedia < 0 || mediaHost > rightMedia || mediaHost < leftMedia)
            return mediaHost + delayHost;
        if (mediaHost == rightMedia) return rightTarget > leftTarget ? rightTarget : 0;
        if (leftMedia < 0) return mediaHost + delayHost;
        if (mediaHost == leftMedia) return leftTarget;
        // When shrinking, spread X2/X4 phases between the two source targets.
        // Never move B past the ceiling. Zero means no ordered slot exists.
        const int64_t span = resumedSpan > 0 ? std::min(resumedSpan, rightTarget - leftTarget) : rightTarget - leftTarget;
        if (span < 4) return 0;
        const int64_t interval = rightMedia - leftMedia;
        if (span >= interval) return rightTarget - (rightMedia - mediaHost);
        const auto offset = (__int128)(mediaHost - leftMedia) * span;
        return rightTarget - span + int64_t((offset + interval / 2) / interval);
    }

    // One readiness sample per capture, not three votes for the same X4 job.
    // The first phase has the shortest deadline. Ignore out-of-order completions.
    /// Keep the recent samples through a pause in inference.
    void hold(double nowMs) {
        if (sampleCount) lastSampleMs = std::max(lastSampleMs, nowMs);
    }
    void recordReady(double captureMs, double ageMs, double mediaAgeMs = 0) {
        if (captureMs <= lastSampleMs || ageMs <= 0) return;
        if (captureMs - lastSampleMs > 1000) sampleCount = 0;
        lastSampleMs = captureMs;
        ready[sampleCount++ % ready.size()] = ageMs;
        pendingMediaAgeMs = std::max(pendingMediaAgeMs, mediaAgeMs);
    }

    // In forecast-only 2x the prediction is due *after* its source.
    // Budget the slower deadline-relative path once for this capture.
    // An unavailable original gives no proof that its deadline was met.
    void recordForecastReady(double captureMs, double ageMs, double extraMs) {
        if (sampleCount && captureMs == lastSampleMs) {
            double &work = ready[(sampleCount - 1) % ready.size()];
            work = std::max(work, ageMs - std::max(0., extraMs));
        } else {
            recordReady(captureMs, ageMs);
        }
    }

    // A 4× batch hands three phases to SR at once. Allow room for the
    // entire burst only while SR can sustain the requested rate. Close
    // this extra slot under thermal or measured pipeline pressure.
    bool allowsFourFrameBurst(double intervalMs, double scaleMs, int frames = 4) const {
        return active && thermalState < 2 && intervalMs > 0 && scaleMs > 0 &&
            scaleMs * frames <= intervalMs && readyP90ms <= intervalMs * 2 &&
            std::max(0., readyP90ms) + sourceLeadMs + scaleMs <= delayMs;
    }

    // A single late delivery can exceed the ceiling without spoiling the
    // next frame. Keep diagnostics immediate but avoid flashing a warning.
    bool videoWarningDue(double nowMs, bool constrained) {
        if (!constrained) constrainedSinceMs = -1;
        else if (constrainedSinceMs < 0 || nowMs < constrainedSinceMs) constrainedSinceMs = nowMs;
        return constrained && nowMs - constrainedSinceMs >= 1000;
    }

    bool needsThermalSample(double nowMs) const { return !active || nowMs >= thermalCheckMs; }

    double advance(double nowMs, double minimumMs, double limitMs, double leadMs,
                   double modelMs, double renderMs, double frameMs, int queued, int thermal,
                   bool adaptiveVideo = false, double arrivalLagMs = 0, bool favorsLatency = false) {
        if (needsThermalSample(nowMs)) {
            thermalState = thermal;
            thermalCheckMs = nowMs + 1000;
        }
        // A real pause advances both media time and arrival time. Do not
        // spend an apparent gap twice, or spend a timestamp jump arriving
        // as a burst. Leave one full source interval (at most four ticks)
        // for the resumed group, including all of its interpolation phases.
        const double gap = lastAdvanceMs > 0 ? std::min(pauseSpanMs, nowMs - lastAdvanceMs) : 0;
        pauseSpanMs = 0;
        lastAdvanceMs = nowMs;
        backlog = queued;
        floorMs = minimumMs;
        ceilingMs = limitMs;
        // Work samples start at capture, while presentation stays anchored
        // to media PTS. Allow for a late capture without moving that anchor.
        const double lagMs = adaptiveVideo || favorsLatency ? std::max(0.0, arrivalLagMs) : 0;
        sourceLeadMs = leadMs + lagMs;
        if (nowMs - lastSampleMs > 1000) sampleCount = 0;
        readyP90ms = -1;
        if (sampleCount >= 4) {
            auto recent = ready;
            const auto count = std::min(sampleCount, recent.size());
            const auto index = count - 1 - count / 10;
            std::nth_element(recent.begin(), recent.begin() + index, recent.begin() + count);
            readyP90ms = recent[index];
        }

        // Capture-to-ready includes everything up to enqueue. Do not add
        // inference or SR time a second time. Heat alone never adds latency.
        const bool hot = thermalState >= 2;
        if (favorsLatency) {
            // The latest completed pair can expose a step before P90 moves.
            // Keep the startup estimate until eight independent pairs finish.
            const double last = sampleCount ? ready[(sampleCount - 1) % ready.size()] : 0;
            const double work = std::max(last, sampleCount < 8 ? modelMs : readyP90ms);
            const double cost = sourceLeadMs + work + renderMs;
            const double slack = hot || backlog >= 2 ? 4 : 2;
            neededMs = std::ceil(cost + slack);
            const double goal = std::min(neededMs, limitMs);
            if (!active || cost > delayMs || (backlog >= 2 && goal > delayMs)) {
                active = true;
                delayMs = goal;
                quietSinceMs = nowMs;
                state = "building";
            } else if (goal >= delayMs - 1 || sampleCount < 8) {
                quietSinceMs = nowMs;
                state = "steady";
            } else if (nowMs - quietSinceMs < (hot ? 1000 : 500)) {
                state = "holding";
            } else {
                // Release surplus into the empty interval, not by squeezing
                // the following full-rate pairs past the display cadence.
                const double idle = queued || frameMs <= 0 ? 0 : gap - 4 * frameMs;
                const double step = std::max(idle, std::min(1.5, frameMs / 6));
                delayMs = std::max(goal, delayMs - step);
                state = "recovering";
            }
            delayMs = std::min(delayMs, limitMs);
            if (cost > limitMs) state = "limited";
            return delayMs;
        }
        const double workMs = std::max(modelMs, readyP90ms);
        neededMs = sourceLeadMs + workMs + renderMs;
        const double reserve = std::min(frameMs / 2, 8.0);
        if (adaptiveVideo) {
            // A later capture in one bucket can use the render margin once.
            // Keep the encoding guard and count persistent lateness in full.
            const double guardMs = presentationSelectionGuardNs(true, 0) / 1e6;
            const double transientMs = std::max(0.0, lagMs - previousLagMs);
            neededMs -= std::min(transientMs, std::max(0.0, renderMs - guardMs));
            previousLagMs = lagMs;
            // Retain the startup cushion until a window of 24 pairs has
            // arrived. Round the measured requirement up, then hold a recent
            // peak to avoid changing phase alignment with every sample.
            if (sampleCount < 24) {
                videoPeakMs = 0;
                nextWindowMs = 0;
                videoGoalMs = 140;
            } else {
                const double margin = hot || backlog >= 2 ? 2 * reserve : reserve;
                // A delayed capture can coincide with a slow interpolation.
                // Keep the observed joint cost plus the encoding guard even
                // if an isolated slow job falls outside the P90 window.
                const double guardFloor = pendingMediaAgeMs + guardMs;
                const double target = std::ceil(std::max(neededMs + margin, guardFloor) / 5) * 5;
                videoPeakMs = std::max(videoPeakMs, target);
                if (nowMs >= nextWindowMs) {
                    videoGoalMs = videoPeakMs;
                    videoPeakMs = 0;
                    nextWindowMs = nowMs + 1250;
                }
                // Use the headroom for small fluctuations. Rebuild promptly
                // if the last window would no longer leave an encoding guard.
                if (std::max(neededMs + guardMs, guardFloor) > videoGoalMs) videoGoalMs = target;
            }
            neededMs = std::max(neededMs, videoGoalMs);
        } else if (readyP90ms >= 0 && neededMs > minimumMs - reserve && (hot || backlog >= 2)) {
            neededMs += hot && backlog >= 2 ? reserve : reserve / 2;
        }
        pendingMediaAgeMs = 0;
        neededMs = std::max(minimumMs, neededMs);
        const double goal = std::min(neededMs, limitMs);
        const double base = std::min(minimumMs, limitMs);

        // Grow promptly but limit the impact on adjacent targets. After a
        // burst, ride out quiet gaps before returning slowly to the floor.
        if (!active) {
            active = true;
            delayMs = goal;
            quietSinceMs = nowMs;
        }
        delayMs = std::clamp(delayMs, base, limitMs);
        if (goal > delayMs) {
            const double dueMs = sourceLeadMs + readyP90ms;
            const bool fallingBehind = readyP90ms > 0 && dueMs > delayMs;
            double riseMs = std::min(fallingBehind ? 4.0 : 2.0, frameMs / 4);
            // A partial increase can stretch the gap between originals and
            // still miss the midpoint. Take a larger step only if measured
            // work can then finish with the presenter's encoding guard.
            const double catchUpMs = std::min(10.0, frameMs / 2);
            const double guardMs = presentationSelectionGuardNs(true, 0) / 1e6;
            if (fallingBehind && dueMs + guardMs <= std::min(goal, delayMs + catchUpMs))
                riseMs = catchUpMs;
            delayMs = std::min(goal, delayMs + riseMs);
            quietSinceMs = nowMs;
            state = "building";
        } else if (goal < delayMs && (goal == base || adaptiveVideo || delayMs - goal >= 1.0)) {
            if (nowMs - quietSinceMs < (hot ? 1500 : 750)) {
                state = "holding";
            } else {
                delayMs = std::max(goal, delayMs - std::min(0.5, frameMs / 12));
                state = "recovering";
            }
        } else {
            quietSinceMs = nowMs;
            state = "steady";
        }
        if (neededMs > limitMs && delayMs >= limitMs) state = "limited";
        return delayMs;
    }

private:
    int64_t leftMedia = -1, rightMedia = -1, leftTarget = 0, rightTarget = 0, resumedSpan = 0;
    std::array<double, 16> ready{};
    std::size_t sampleCount = 0;
    double previousLagMs = 0, pendingMediaAgeMs = 0, constrainedSinceMs = -1;
    double videoPeakMs = 0, videoGoalMs = 140, nextWindowMs = 0;
    double lastSampleMs = 0, quietSinceMs = 0, thermalCheckMs = 0;
    double lastAdvanceMs = 0, pauseSpanMs = 0;
    bool slow = false;
};

} // namespace sp
