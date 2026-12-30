#pragma once

#include "SPLiveDisplayQueue.h"
#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <vector>

namespace spAirDisplayPolicyB {

constexpr std::size_t refreshHistoryCapacity = 8;

// An unattached display has no known physical limit. Do not invent a
// period for it or for a timeline with no observations yet.
inline int64_t minimumPeriodNs(int64_t maximumHz) {
    return maximumHz > 0 ? 1000000000LL / maximumHz : 0;
}

// The presenter owns one future drawable at a time. Clustered callbacks
// must not replace an earlier usable ticket. After an overlap, select
// subsequent game frames earlier, without moving their display targets.
// A second of evenly spaced callbacks releases the temporary reserve.
struct GameSelectionReserve {
    int64_t lastNs = 0, tightNs = 0, periodNs = 0;
    int64_t observe(int64_t now, int64_t period, bool overlap) {
        if (period != periodNs || now <= lastNs) *this = {};
        periodNs = period;
        if (period <= 0) return 0;
        if (overlap || (tightNs && lastNs && now - lastNs < period * 4 / 5)) tightNs = now;
        lastNs = now;
        if (now - tightNs >= 1000000000LL) tightNs = 0;
        return tightNs ? std::min<int64_t>(6000000, period * 3 / 4) : 0;
    }
};

enum class Branch {
    original = 0,
    emptyPrefix = 1,
    boundedLag = 2,
    allStaleLatest = 3,
    unknownRefreshPeriod = 4
};

struct Decision {
    std::size_t selected = 0;
    std::size_t originalSelected = 0;
    std::size_t prefixCount = 0;
    int64_t refreshPeriodNs = 0;
    Branch branch = Branch::original;
};

// recentIntervals contains the last at most eight adjacent actual display-time
// differences. Nonpositive differences occupy history entries but are not V.
// The caller supplies its actual post-stale, PTS-ordered pending queue.
inline Decision decide(const std::vector<sp::DisplayQueueFrame> &pending,
                       int64_t scheduledDisplayNs,
                       const std::array<int64_t, refreshHistoryCapacity> &recentIntervals,
                       std::size_t intervalCount,
                       bool enabled, bool gamePair = false, int64_t nativeSelectionNs = 0,
                       int64_t minimumNs = 0) {
    Decision result;
    result.originalSelected = sp::chooseDisplayFrame(pending, scheduledDisplayNs);
    result.selected = result.originalSelected;
    if (result.originalSelected != pending.size()) result.prefixCount = result.originalSelected + 1;
    if (!enabled) return result;

    // intervalCount is bounded by refreshHistoryCapacity at the call boundary.
    for (std::size_t index = 0; index < intervalCount; ++index) {
        const int64_t interval = recentIntervals[index];
        if (interval > 0 && (result.refreshPeriodNs == 0 || interval < result.refreshPeriodNs))
            result.refreshPeriodNs = interval;
    }
    // Two display-link targets can bunch up under load. A 5.54 ms
    // difference on a 120 Hz screen is not a new 180 Hz refresh rate.
    if (result.refreshPeriodNs > 0 && result.refreshPeriodNs < minimumNs)
        result.refreshPeriodNs = minimumNs;
    if (result.prefixCount == 0) {
        result.branch = Branch::emptyPrefix;
        return result;
    }
    if (result.refreshPeriodNs == 0) {
        result.branch = Branch::unknownRefreshPeriod;
        return result;
    }

    // A wider intermediate preserves the exact strict integer comparison.
    // Native game frames are due on completion. Avoid carrying an extra
    // refresh of input lag after a late callback. Allow the same 35% jitter
    // as the native cadence gate and never wait for a future frame.
    const __int128 period = result.refreshPeriodNs;
    const __int128 oldestAllowedTarget = nativeSelectionNs > 0
        ? static_cast<__int128>(nativeSelectionNs) - period * 135 / 100
        : static_cast<__int128>(scheduledDisplayNs) - 2 * period;
    for (std::size_t index = 0; index < result.prefixCount; ++index) {
        if (static_cast<__int128>(pending[index].logicalTargetNs) > oldestAllowedTarget) {
            result.selected = index;
            // While a game drains extra delay, three pictures can be due
            // together. If the original expires at the next refresh and a
            // newer midpoint is already waiting to replace it, keep the
            // original now. Do not assume a future midpoint will be ready.
            if (gamePair && index + 2 < result.prefixCount) {
                const auto &left = pending[index], &source = pending[index + 1], &right = pending[index + 2];
                const __int128 nextCutoff = oldestAllowedTarget + result.refreshPeriodNs;
                if (left.synthetic && !source.synthetic && right.synthetic &&
                    !left.redraw && !source.redraw && !right.redraw &&
                    source.logicalTargetNs > oldestAllowedTarget && source.logicalTargetNs <= nextCutoff &&
                    right.logicalTargetNs > nextCutoff)
                    result.selected = index + 1;
            }
            result.branch = Branch::boundedLag;
            return result;
        }
    }
    result.branch = Branch::allStaleLatest;
    return result;
}

// A display link can hand out a target two refreshes ahead of its
// submission deadline. A late callback at any game multiplier can discard a
// just-ready original in favour of a prediction still in the future.
struct GameBurstSelection {
    unsigned spareSlots = 0;
    int64_t lastDisplayNs = 0;

    void apply(Decision &d, const std::vector<sp::DisplayQueueFrame> &frames,
               int64_t displayNs, int64_t selectionNs, int64_t enqueuedNs,
               bool requireContinuation = false) {
        if (d.branch != Branch::boundedLag || d.selected >= d.prefixCount) {
            *this = {};
            return;
        }
        const auto slot = d.selected;
        const auto &frame = frames[slot];
        const __int128 tick = d.refreshPeriodNs;
        // Only drain a tick of lag if every selection in two full 4x
        // groups could have been made a refresh earlier. A late phase,
        // empty slot, redraw or skipped frame invalidates that evidence.
        constexpr unsigned window = 8;
        if (displayNs <= lastDisplayNs || displayNs - static_cast<__int128>(lastDisplayNs) > tick * 3 / 2)
            spareSlots = 0;
        lastDisplayNs = displayNs;
        if (slot || !frame.counts || frame.redraw || enqueuedNs <= 0 ||
            enqueuedNs > selectionNs - tick || frame.logicalTargetNs > displayNs - tick)
            spareSlots = 0;
        else if (spareSlots < window) ++spareSlots;
        if (!frame.synthetic || frame.redraw || !frame.counts) return;
        if (slot) {
            const auto &source = frames[slot - 1];
            // Charge at most one missed refresh to a just-due original.
            // The following selection still uses the unmodified targets.
            if (!source.synthetic && !source.redraw && source.counts &&
                source.logicalTargetNs > 0 && source.logicalTargetNs > selectionNs - tick &&
                source.logicalTargetNs <= displayNs && source.logicalTargetNs < frame.logicalTargetNs &&
                frame.logicalTargetNs > selectionNs &&
                source.logicalTargetNs > displayNs - 3 * tick)
                --d.selected;
            return;
        }
        // At 2x the due successor is the next original. A full extra
        // refresh can persist even after every picture has been ready
        // a tick early. Leave an eighth of a tick for phase jitter. A
        // longer burst still needs the wider margin and continuation.
        const __int128 lag = requireContinuation ? tick * 3 / 2 : tick * 9 / 8;
        if (spareSlots < window || slot + 1 >= d.prefixCount ||
            frame.logicalTargetNs >= displayNs - lag) return;
        const auto &next = frames[slot + 1];
        // A mixed burst can have two early groups and then no forecast.
        // Jumping to the original now would merely leave the next display
        // slot empty. A later PTS alone cannot prove the next tick is ready.
        if (requireContinuation) {
            if (slot+2 >= frames.size()) return;
            const auto &after = frames[slot+2];
            if (!after.counts || after.redraw || after.logicalTargetNs <= next.logicalTargetNs ||
                after.logicalTargetNs > next.logicalTargetNs + tick*5/4 ||
                after.logicalTargetNs > displayNs + tick) return;
        }
        if (!next.synthetic && !next.redraw && next.counts &&
            next.logicalTargetNs > frame.logicalTargetNs && next.logicalTargetNs <= displayNs) {
            ++d.selected;
            spareSlots = 0;
        }
    }
};

// Updated only for actual newly created display-slot tokens. Each slot keeps
// its own copy so later observations cannot change that slot's policy input.
struct RefreshHistory {
    std::array<int64_t, refreshHistoryCapacity> intervals{};
    std::size_t count = 0, next = 0;
    int64_t lastDisplayNs = 0;
    bool haveLastDisplay = false;

    void reset() { *this = {}; }

    void observe(int64_t displayNs) {
        if (haveLastDisplay) {
            intervals[next] = displayNs - lastDisplayNs;
            next = (next + 1) % refreshHistoryCapacity;
            if (count < refreshHistoryCapacity) ++count;
        }
        lastDisplayNs = displayNs;
        haveLastDisplay = true;
    }
};

// Called only after normal admission has validated the incoming frame and
// found a full queue. While callbacks are suspended, keep moving the queue
// only if even a display at "now" would already skip its head. Retain an
// eligible replacement, even if every later target is still in the future.
inline bool canRetireHead(const std::vector<sp::DisplayQueueFrame> &pending,
                          sp::DisplayQueueFrame incoming, int64_t nowNs,
                          const RefreshHistory &refresh, int64_t minimumNs = 0) {
    if (pending.size() != sp::displayQueueCapacity || !incoming.counts || incoming.redraw ||
        sp::spCmp(incoming.pts, pending.back().pts) <= 0) return false;
    int64_t last = 0;
    for (const auto &frame : pending) {
        if (!frame.counts || frame.redraw || frame.logicalTargetNs <= last) return false;
        last = frame.logicalTargetNs;
    }
    if (incoming.logicalTargetNs <= last) return false;
    const auto choice = decide(pending, nowNs, refresh.intervals, refresh.count, true, false, 0, minimumNs);
    return choice.refreshPeriodNs > 0 && choice.prefixCount >= 2 && choice.selected > 0;
}

// If a live game's oldest original still has a display slot, leave
// it alone. Make room for the next on-time original only by retiring
// the earliest synthetic picture whose own target has already passed.
inline std::size_t replaceableGamePhase(const std::vector<sp::DisplayQueueFrame> &pending,
                                        sp::DisplayQueueFrame source, int64_t nowNs) {
    const auto none = pending.size();
    if (none != sp::displayQueueCapacity || !source.counts || source.redraw || source.synthetic ||
        source.logicalTargetNs <= nowNs || sp::spCmp(source.pts, pending.back().pts) <= 0) return none;
    std::size_t candidate = none;
    int64_t last = 0;
    for (std::size_t i = 0; i < none; ++i) {
        const auto &p = pending[i];
        if (p.redraw || !p.counts || p.logicalTargetNs <= last) return none;
        if (candidate == none && p.synthetic && p.logicalTargetNs <= nowNs) candidate = i;
        last = p.logicalTargetNs;
    }
    return source.logicalTargetNs > last ? candidate : none;
}

// While interpolation rests, the presenter uses the latest due
// original. Once all four sources and the next one are already due,
// the oldest cannot win another display slot, even after a stall.
inline bool canRefreshGameSources(const std::vector<sp::DisplayQueueFrame> &pending,
                                  sp::DisplayQueueFrame incoming, int64_t nowNs) {
    if (pending.size() != sp::displayQueueCapacity || incoming.redraw || incoming.synthetic || !incoming.counts ||
        incoming.logicalTargetNs > nowNs || sp::spCmp(incoming.pts, pending.back().pts) <= 0) return false;
    int64_t last = 0;
    for (const auto &p : pending) {
        if (!p.counts || p.redraw || p.synthetic || p.logicalTargetNs <= last) return false;
        last = p.logicalTargetNs;
    }
    return last < incoming.logicalTargetNs;
}

} // namespace spAirDisplayPolicyB
