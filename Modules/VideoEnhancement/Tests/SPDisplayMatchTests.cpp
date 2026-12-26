#include "../SPDisplayMatch.hpp"
#include "../SPVideoCadence.hpp"
#include <cassert>
#include <cstdio>
using namespace sp;
static void target(double fps, double hz, double ratio, int64_t n, int64_t d) {
    const SPRational got = spDisplayTarget(fps, hz, ratio);
    if (spCmp(got, SPRational{n, d}) != 0) {
        std::printf("%.3f on %.2f Hz, ratio %.1f: got %lld/%lld, wanted %lld/%lld\n", fps, hz, ratio,
                    (long long)got.num, (long long)got.den, (long long)n, (long long)d);
        assert(false);
    }
}
static void timeline(int source, int hz, double limit, int expected) {
    VideoCadenceClock clock;
    clock.start(source, 123456789000LL, 123456789000LL);
    SPRateScheduler scheduler;
    const auto rate = spLiveDisplayRate(source, hz, limit, 2);
    assert((rate.kind == SPRateKind::FixedFPS) == (expected != source * 2));
    assert(scheduler.reset(rate, 7, {1, 2}));
    int tick = 0;
    for (int i = 0; i <= source; ++i) {
        SPScheduleInput input{clock.pts(i), uint64_t(i + 1), 7};
        auto result = rate.kind == SPRateKind::FixedFPS
            ? spPushDisplayFrame(scheduler, rate, input, false) : scheduler.push(input);
        assert(result.reject == SPScheduleReject::None);
        int previous = 0, phases = 0, originals = 0;
        for (const auto &event : result.events) {
            SPRational offset;
            assert(spSub(event.pts, clock.pts(0), offset));
            assert(spCmp(offset, {tick++, expected}) == 0);
            if (event.action == SPScheduleAction::Interpolate) {
                const auto phase = spNearestEighth(event.phase);
                assert(spCmp(event.phase, {phase, 8}) == 0);
                SPRational into;
                assert(spSub(event.pts, clock.pts(i-1), into));
                assert(phase == spNearestEighth({into.num * source, into.den}));
                ++phases;
                assert(phase > previous && phase < 8);
                assert(event.frameA == input.identity - 1 && event.frameB == input.identity);
                previous = phase;
            } else {
                ++originals;
                assert(event.action == SPScheduleAction::PresentSource && event.sourceIdentity == input.identity);
            }
        }
        assert(originals == 1 && phases <= 4);
    }
    assert(tick == expected + 1);
}

static void transitions() {
    SPRateScheduler scheduler;
    auto rate = spLiveDisplayRate(0, 60, 5, 2);
    assert(rate.kind == SPRateKind::Multiplier && rate.multiplier == 2);
    assert(scheduler.reset(rate, 7, {1, 2}));
    scheduler.push({{0, 1}, 1, 7});
    assert(scheduler.push({{1, 60}, 2, 7}).events.size() == 2);
    rate = spLiveDisplayRate(24, 60, 5, 2);
    assert(scheduler.reset(rate, 7, {1, 2}));
    scheduler.push({{1, 24}, 3, 7});
    auto cut = spPushDisplayFrame(scheduler, rate, {{2, 24}, 4, 7, false, true}, false);
    assert(cut.events.size() == 2 && cut.events.front().skipReason == SPScheduleSkipReason::SceneCut);
    assert(cut.events.back().sourceIdentity == 4);
    auto resume = spPushDisplayFrame(scheduler, rate, {{180, 1}, 5, 7}, true);
    assert(resume.events.size() == 1 && resume.events.front().sourceIdentity == 5);
    auto next = spPushDisplayFrame(scheduler, rate, {{4321, 24}, 6, 7}, false);
    assert(next.events.size() == 2 && next.events.front().phase.num == 3);
    const auto last = next.events.back().pts;
    rate = spLiveDisplayRate(24, 120, 5, 4);
    scheduler.retargetLive(rate);
    auto moved = spPushDisplayFrame(scheduler, rate, {{4322, 24}, 7, 7}, false);
    assert(moved.events.size() == 5 && spCmp(moved.events.front().pts, last) > 0);
    const auto lower = spLiveDisplayRate(24, 120, 5, 4, rate.fps);
    assert(lower.kind == SPRateKind::FixedFPS && spCmp(lower.fps, {60, 1}) == 0);
    // Once no even grid fits, use just the midpoint, even on a Mac set to 4x.
    for (int multiplier : {2, 4}) {
        const auto midpoint = spLiveDisplayRate(24, multiplier == 2 ? 60 : 120, 5, multiplier, lower.fps);
        assert(midpoint.kind == SPRateKind::FixedFPS && spCmp(midpoint.fps, {48, 1}) == 0);
    }
    scheduler.retargetLive(lower);
    auto reduced = spPushDisplayFrame(scheduler, lower, {{4323, 24}, 8, 7}, false);
    SPRational step;
    assert(reduced.events.size() == 2 && spSub(reduced.events.front().pts, moved.events.back().pts, step));
    assert(spCmp(step, {1,60}) == 0);
    assert(spLiveDisplayRate(30, 120, 5, 4).kind == SPRateKind::Multiplier);
    // An even multiple that this Mac can't carry still drops to a rate below it.
    assert(spCmp(spDisplayTarget(30, 120, 5), {120, 1}) == 0 && spCmp(spLiveDisplayRate(30, 120, 5, 4, {120, 1}).fps, {60, 1}) == 0);
    assert(spLiveDisplayRate(0, 120, 5, 4).multiplier == 4);
    assert(spLiveDisplayRate(60, 120, 5, 4).kind == SPRateKind::Multiplier);
    assert(spLiveDisplayRate(60, 120, 5, 4).multiplier == 2);

    // At 7/24 the 50 Hz schedule has already assigned the original to 300 ms.
    rate = spLiveDisplayRate(24, 100, 2.5, 2);
    assert(scheduler.reset(rate, 7, {1, 2}));
    SPSchedulePushResult old;
    for (int i = 0; i <= 7; ++i)
        old = spPushDisplayFrame(scheduler, rate, {{i,24}, uint64_t(i+1), 7}, false);
    rate = spLiveDisplayRate(24, 120, 5, 4);
    scheduler.retargetLive(rate);
    moved = spPushDisplayFrame(scheduler, rate, {{8,24}, 9, 7}, false);
    assert(moved.reject == SPScheduleReject::None && moved.events.size() == 4);
    assert(spCmp(moved.events.front().pts, old.events.back().pts) > 0);
    rate = spLiveDisplayRate(0, 120, 5, 4);
    assert(scheduler.reset(rate, 7, {1, 2}));
    scheduler.push({{1,1}, 10, 7});
    auto lost = scheduler.push({{61,60}, 11, 7});
    assert(lost.events.size() == 4 && spCmp(lost.events.front().pts, {241,240}) == 0);
    rate = spLiveDisplayRate(25, 120, 5, 4);
    assert(scheduler.reset(rate, 7, {1, 2}));
    scheduler.push({{2,1}, 12, 7});
    auto relocked = spPushDisplayFrame(scheduler, rate, {{51,25}, 13, 7}, false);
    assert(relocked.events.size() == 5 && spCmp(relocked.events.front().pts, {241,120}) == 0);
}

// Change the target partway through a display cycle. Even a fractional
// grid that has already reused the next tick must keep each original once.
static void recoverGrid(int fps, double hz, double ratio, int multiplier) {
    for (int offset = 0; offset < fps; ++offset) {
        SPRateScheduler scheduler;
        SPLiveDisplayBudget budget;
        auto rate = spLiveDisplayRate(fps, hz, ratio, multiplier);
        assert(scheduler.reset(rate, 7, {1, 2}));
        auto schedule = [&] {
            rate = spLiveDisplayRate(fps, hz, ratio, multiplier, budget.below);
            scheduler.retargetLive(rate);
        };
        SPRational last{-1, 1};
        for (int i = 0; i <= 4 * fps; ++i) {
            if (i == 1 + offset) {
                assert(budget.lower(3000, fps, spDisplayTarget(fps, hz, ratio)));
                schedule();
            }
            if (i == 2 * fps + 1) {
                assert(!budget.raise(12000, 9, fps, hz, ratio));
                assert(budget.raise(13000, 10, fps, hz, ratio));
                schedule();
            }
            SPScheduleInput input{{i, fps}, uint64_t(i + 1), 7};
            auto result = rate.kind == SPRateKind::FixedFPS
                ? spPushDisplayFrame(scheduler, rate, input, false) : scheduler.push(input);
            assert(result.reject == SPScheduleReject::None);
            int originals = 0;
            for (const auto &event : result.events) {
                assert(spCmp(last, event.pts) < 0);
                last = event.pts;
                if (event.action == SPScheduleAction::PresentSource) {
                    assert(event.sourceIdentity == input.identity);
                    ++originals;
                }
            }
            assert(originals == 1);
        }
        assert(!budget.below.num);
    }
}

// Leave the capture timestamps alone. Only a display that can show another
// complete set of pictures should cause work between those timestamps.
static void fastMotion(int fps, double hz, int tier, int expected) {
    const int multiplier = spFastVideoMultiplier(fps, hz, tier);
    assert(multiplier == expected);
    const auto rate = spLiveDisplayRate(fps, hz, tier == 2 ? 2.5 : 5, tier);
    assert(rate.kind == SPRateKind::Multiplier);
    SPRateScheduler scheduler;
    assert(scheduler.reset(rate, 1, {1, 2}));
    int originals = 0, generated = 0;
    for (int i = 0; i <= fps * 10; ++i) {
        if (multiplier == 1) { ++originals; continue; }
        auto result = scheduler.push({{i, fps}, uint64_t(i + 1), 1});
        assert(result.reject == SPScheduleReject::None);
        for (const auto &event : result.events) {
            if (event.action == SPScheduleAction::PresentSource) {
                assert(spCmp(event.pts, {i, fps}) == 0);
                ++originals;
            } else {
                assert(event.action == SPScheduleAction::Interpolate);
                ++generated;
            }
        }
    }
    assert(originals == 10 * fps + 1 && generated == 10 * fps * (expected - 1));
}

int main() {
    transitions();
    assert(!spFastVideoMultiplier(0, 60, 2) && !spFastVideoMultiplier(24, 60, 2));
    fastMotion(60, 60, 2, 1);
    // Low, medium and any upscaled tier use the 2x movie preset. They
    // should not double fast sources past the 60 FPS tier limit.
    fastMotion(60, 120, 2, 1);
    fastMotion(50, 120, 2, 1);
    fastMotion(48, 120, 2, 1);
    fastMotion(60, 119.88, 4, 2);
    fastMotion(60, 120, 4, 2);
    fastMotion(60, 240, 4, 2);
    fastMotion(60, 240, 2, 1);
    fastMotion(50, 60, 2, 1);
    fastMotion(50, 100, 4, 2);
    fastMotion(50, 120, 4, 2);
    fastMotion(48, 96, 4, 2);
    recoverGrid(24, 60, 2.5, 2);
    recoverGrid(25, 59.94, 2.5, 2);
    recoverGrid(24, 120, 5, 4);
    recoverGrid(25, 120, 5, 4);
    recoverGrid(30, 120, 5, 4);
    const int expected[3][4][2] = {
        {{60,60}, {50,100}, {60,120}, {48,72}},
        {{60,60}, {50,100}, {60,120}, {50,72}},
        {{60,60}, {60,100}, {60,120}, {72,144}}
    };
    const int sources[] = {24,25,30}, displays[] = {60,100,120,144};
    for (int i = 0; i < 3; ++i)
        for (int j = 0; j < 4; ++j)
            for (int k = 0; k < 2; ++k)
                timeline(sources[i], displays[j], k ? 5 : 2.5, expected[i][j][k]);
    target(24, 60, 2.5, 60, 1);
    target(24000.0 / 1001, 60, 2.5, 60, 1);
    target(25, 60, 2.5, 60, 1);
    target(30, 60, 2.5, 60, 1);
    target(24, 120, 2.5, 60, 1);
    target(24, 120, 5, 120, 1);
    target(25, 120, 5, 120, 1);
    target(30, 120, 5, 120, 1);
    target(24, 144, 2.5, 48, 1);
    target(24, 144, 5, 72, 1);
    target(25, 100, 2.5, 50, 1);
    target(24000.0 / 1001, 59.94, 2.5, 60000, 1001);
    target(60, 120, 2.5, 120, 1);
    target(60, 60, 2.5, 0, 1);
    target(50, 60, 5, 0, 1);
    target(0, 60, 5, 0, 1);
    assert(spNearestEighth({1, 5}) == 2 && spNearestEighth({2, 5}) == 3);
    assert(spNearestEighth({3, 5}) == 5 && spNearestEighth({4, 5}) == 6);
    assert(spNearestEighth({0, 1}) == 0 && spNearestEighth({1, 1}) == 8);
    for (int k = 0; k < 60; ++k) { // never further than a sixteenth
        const SPRational phase{k, 60};
        assert(std::abs(spNearestEighth(phase) / 8.0 - k / 60.0) <= 1.0 / 16 + 1e-9);
    }
    std::puts("display match: ok");
}
