#include "SPFilePacing.hpp"
#include "SPFileCadence.hpp"
#include "SPFrameBudgetPlanner.hpp"
#include "SPFrameBudgetGeneratorRate.hpp"
#include "SPFrameSelectionPolicy.hpp"
#include <cassert>
#include <cstdio>
#include <vector>

using namespace sp;

struct Playback {
    int shown = 0, dropped = 0, maxTicks = 0, outside = 0;
    int lateAfterMiss = 0, discardedOriginals = 0, maxOutputStep = 0;
    double maxPhaseErrorUs = 0;
};

// Project identical output timestamps onto the panel clock. Fractional frame
// rates naturally use adjacent tick counts (e.g. 48-on-60 repeats one in four).
// Only intervals outside those two distances constitute pacing failures here.
static Playback replay(double fps, double hz, double phase, double jitterUs,
                       bool align, double skew = 0, double rate = 1,
                       int multiplier = 1, int missedTick = -1) {
    FilePresentationClock clock;
    Playback report;
    int next = 0, last = -1, previousOutput = -1;
    const double refreshUs = 1e6 / hz;
    const double cadence = hz / (fps * rate * (1 + skew));
    const int lo = int(std::floor(cadence + 1e-7));
    const int hi = int(std::ceil(cadence - 1e-7));
    const int64_t epoch = 9000000000LL;
    for (int i = 0; i < int(hz * 120); ++i) {
        if (i == missedTick) continue;
        const int64_t target = std::llround(i * refreshUs);
        const double ideal = target * (1 + skew) * rate + phase;
        // Timing noise in callback-to-audio-clock sampling, not a slowdown
        // of either the decoded video or the reference display.
        const double noise = 0.6 * std::sin(i * 1.3) + 0.4 * std::cos(i * 0.36);
        const int64_t raw = std::llround(ideal + noise * jitterUs);
        const int64_t presented = align ? clock.align(target + epoch, raw, rate, hz, 1, 1, true) : raw;
        report.maxPhaseErrorUs = std::max(report.maxPhaseErrorUs, std::abs(presented - ideal));
        SPSteadyFrameSelectionContext ctx;
        ctx.presentUs = presented + 3000;
        ctx.lateReplaceThresholdUs = int64_t(refreshUs);
        ctx.mediaRefreshUs = std::llround(rate * refreshUs);
        ctx.syntheticPolicy = {multiplier > 1, true, 0};
        int64_t selectedPtsUs = -1;
        for (;;) {
            SPFrameCandidateMetadata frame;
            frame.synthetic = next % multiplier != 0;
            frame.ptsUs = std::llround(next * 1e6 / fps);
            const auto decision = spEvaluateSteadyFrame(frame, ctx);
            if (decision.action == SPFrameSelectionAction::HoldFuture) break;
            assert(decision.action == SPFrameSelectionAction::Select);
            if (ctx.hasSelectedFrame) {
                ++report.dropped;
                if (ctx.selectedSyntheticPtsUs < 0) ++report.discardedOriginals;
            }
            selectedPtsUs = frame.ptsUs;
            ctx.selectedSyntheticPtsUs = frame.synthetic ? frame.ptsUs : -1;
            ctx.hasSelectedFrame = true;
            ++next;
        }
        if (!ctx.hasSelectedFrame) continue;
        if (missedTick >= 0 && i > missedTick && presented - selectedPtsUs >= ctx.mediaRefreshUs - 1)
            ++report.lateAfterMiss;
        if (previousOutput >= 0) report.maxOutputStep = std::max(report.maxOutputStep, next - previousOutput);
        previousOutput = next;
        if (last >= 0) {
            const int ticks = i - last;
            report.maxTicks = std::max(report.maxTicks, ticks);
            report.outside += (ticks < lo || ticks > hi);
        }
        last = i;
        ++report.shown;
    }
    return report;
}

// At fractional source rates it can take hundreds of fixed-rate slots
// before another original lands exactly on a display tick.
static void checkFixedRecovery(int source, int miss, bool emptyQueue, bool jitter = false,
                               bool targetJitter = false) {
    SPFileCadence cadence;
    SPRateRequest request;
    request.kind = SPRateKind::FixedFPS;
    request.fps = {60, 1};
    assert(cadence.reset(request, 1));
    std::vector<SPFileCadenceEvent> frames;
    for (int i = 0; i <= 4 * source / 1000 + 1; ++i) {
        auto batch = cadence.push(std::llround(i * 1001e6 / source), i + 1, 1);
        assert(batch.reject == SPScheduleReject::None);
        frames.insert(frames.end(), batch.events.begin(), batch.events.end());
    }

    FilePresentationClock clock;
    size_t next = 0;
    int dropped = 0;
    for (int i = 0; i < 240; ++i) {
        if (i == miss && !emptyQueue) continue;
        const auto now = std::llround(i * 1e6 / 60);
        const auto raw = jitter && i == miss + 2 ? now - 2 : now;
        const auto target = targetJitter && i == miss + 2 ? now - 2 : now;
        const auto due = clock.align(9000000000LL + target, raw, 1, 60, 1, 1, true);
        if (i == miss) {
            // The display target can have expired during a supply gap.
            clock.reset();
            clock.noteStarved(1, 1);
            continue;
        }
        SPSteadyFrameSelectionContext ctx;
        ctx.presentUs = due + 3000;
        ctx.currentGeneration = 1;
        ctx.syntheticPolicy = {true, true, 1};
        ctx.lateReplaceThresholdUs = 16666;
        ctx.mediaRefreshUs = 16667;
        int64_t selected = -1;
        for (; next < frames.size(); ++next) {
            const auto &event = frames[next];
            const bool generated = event.action == SPScheduleAction::Interpolate;
            ctx.generatedCatchUpDepth = generated && clock.canCatchUpGenerated(ctx.selectedSyntheticPtsUs, event.ptsUs)
                ? std::min<size_t>(8, frames.size() - next) : 0;
            const auto action = spEvaluateSteadyFrame({event.ptsUs, 1, generated, 1}, ctx).action;
            if (action == SPFrameSelectionAction::HoldFuture) break;
            assert(action == SPFrameSelectionAction::Select && event.ptsUs <= due);
            if (ctx.hasSelectedFrame) {
                assert(ctx.selectedSyntheticPtsUs >= 0 && selected + 16666 <= due);
                ++dropped;
            }
            selected = event.ptsUs;
            ctx.hasSelectedFrame = true;
            ctx.selectedSyntheticPtsUs = generated ? selected : -1;
        }
        assert(ctx.hasSelectedFrame);
        clock.noteGenerated(ctx.selectedSyntheticPtsUs);
        if (miss < 0 || i < miss || i > miss + (jitter || targetJitter ? 30 : 15)) assert(selected == now);
    }
    assert(dropped == (miss < 0 ? 0 : 1));
}

static void checkLateRunReset() {
    FilePresentationClock clock;
    auto pts = [](int i) { return std::llround(i * 1e6 / 60); };
    auto align = [&](int i, int generation = 1, int epoch = 1) {
        clock.align(9000000000LL + pts(i), pts(i), 1, 60, generation, epoch, true);
    };
    // Simulate a streak of late submissions with and without a real gap.
    for (bool gap : {false, true}) {
        clock.reset();
        align(0);
        if (gap) clock.noteStarved(1, 1);
        for (int i = 1; i <= 20; ++i) {
            align(i);
            if (i < 12) assert(!clock.canCatchUpGenerated(pts(i - 1), pts(i)));
            clock.noteGenerated(pts(i - 1));
        }
        align(21);
        assert(clock.canCatchUpGenerated(pts(20), pts(21)) == gap);
        assert(!clock.canCatchUpGenerated(pts(20), pts(21) + 1)); // Only within render lead.
        assert(!clock.canCatchUpGenerated(pts(20), pts(20) + 8333));
    }
    auto prior = clock;
    clock.noteGenerated(-1); // Hold, original or unsuccessful submission.
    assert(!clock.canCatchUpGenerated(pts(20), pts(21)));
    clock = prior;
    align(22, 2);
    assert(!clock.canCatchUpGenerated(pts(20), pts(21)));
    clock = prior;
    align(22, 1, 2);
    assert(!clock.canCatchUpGenerated(pts(20), pts(21)));

    // A slow phase swing can make both clocks late for many ticks.
    // The queue never empties and no display callback is missing.
    clock.reset();
    for (int i = 0; i < 2400; ++i) {
        const auto raw = pts(i) + 15150 + std::llround(3200 * std::sin(i * 2 * M_PI / 60));
        clock.align(9000000000LL + pts(i), raw, 1, 60, 1, 1, true);
        assert(!clock.canCatchUpGenerated(pts(i), pts(i + 1)));
        clock.noteGenerated(pts(i));
    }
}

int main() {
    for (int source : {24000, 30000}) {
        checkFixedRecovery(source, -1, false);
        checkFixedRecovery(source, 121, false);
        checkFixedRecovery(source, 121, true);
        checkFixedRecovery(source, 121, false, true);
        checkFixedRecovery(source, 121, false, true, true);
        checkFixedRecovery(source, 121, false, false, true);
    }
    checkLateRunReset();
    constexpr uint64_t gib = 1ull << 30, uhd = 3840 * 2160, hd = 1920 * 1080;
    using Pressure = SPBudgetMemoryPressure;
    auto old = spBudgetAllocate(8*gib, uhd*3, uhd, 24, 3, Pressure::Normal, {});
    auto nv12 = spFileNV12Plan(8*gib, 1920, 1080, hd, 25, Pressure::Normal, {});
    auto p010 = spFileNV12Plan(8*gib, 1920, 1080, hd, 25, Pressure::Normal, {}, true);
    const auto frameBytes = 2048LL * 1088 * 3 / 2;
    assert(p010.fits && p010.seconds < nv12.seconds);
    assert((p010.seconds * 25 * 4 + 3) * frameBytes <= 512LL * 1024 * 1024);
    auto p010Dense = spFileNV12Plan(8*gib, 1920, 1080, hd, 25, Pressure::Normal, {}, true, 3);
    assert(p010Dense.fits && p010Dense.seconds < p010.seconds);
    assert((p010Dense.seconds * 25 * 6 + 4) * frameBytes <= 512LL * 1024 * 1024);
    assert(!spFileNV12Plan(8*gib, 3840, 2160, hd, 24, Pressure::Normal, {}, true, 5).fits);
    // Main10 UHD, native 1080p inference, 8 GiB. A manual multiplier must
    // not change. Fixed 60 can still show every original plus a midpoint.
    auto requested = spFileNV12Plan(8*gib, 3840, 2160, hd, 24, Pressure::Normal, {}, true, 3);
    auto adaptive = spFileNV12Plan(8*gib, 3840, 2160, hd, 24, Pressure::Normal, {}, true, 3, true);
    auto doubled = spFileNV12Plan(8*gib, 3840, 2160, hd, 24, Pressure::Normal, {}, true, 2);
    assert(spFileNV12Plan(16*gib, 1920, 1080, hd, 24, Pressure::Normal, {}, true, 5, true).fileRegionFits);
    assert(!spFileNV12Plan(16*gib, 1920, 1080, hd, 24, Pressure::Warn, {}, true, 5, true).fileRegionFits);
    assert(!spFileNV12Plan(16*gib, 1920, 1080, hd, 24, Pressure::Normal, {}, true, 2, true).fileRegionFits);
    assert(!adaptive.fileRegionFits && !requested.fileRegionFits);
    auto tooSmall = spFileNV12Plan(4*gib, 3840, 2160, hd, 24, Pressure::Normal, {}, true, 3, true);
    auto enough = spFileNV12Plan(16*gib, 3840, 2160, hd, 24, Pressure::Normal, {}, true, 3, true);
    assert(!requested.fits && !requested.fileDoubleLimit && requested.requiredGB > 2);
    assert(adaptive.fits && adaptive.fileDoubleLimit && adaptive.requiredGB <= 2);
    assert(adaptive.requiredGB == doubled.requiredGB && adaptive.seconds == doubled.seconds);
    assert(!tooSmall.fits && !tooSmall.fileDoubleLimit && enough.fits && !enough.fileDoubleLimit);
    SPFileDisplayBudget display;
    FileInferenceBudget wait;
    SPRateRequest rate;
    rate.kind = SPRateKind::FixedFPS;
    rate.fps = {60, 1};
    display.limitToDoubleForMemory(wait, adaptive.fileDoubleLimit);
    assert(display.reducedFPS(rate, 24) == 48 && !display.played(wait, 30e6));
    for (int i = 0; i < 2; ++i) display.completed(wait, 80000, 41667, rate, 24);
    assert(display.reducedFPS(rate, 24) == 24);
    assert(display.played(wait, 11e6) && display.reducedFPS(rate, 24) == 48);
    display.limitToDoubleForMemory(wait, enough.fileDoubleLimit);
    assert(display.reducedFPS(rate, 24) == 0 && display.divisor == 1);
    printf("UHD Main10 fixed 60 on 8 GiB: %.3f GiB requested, %.3f GiB at 48\n",
           requested.requiredGB, adaptive.requiredGB);
    auto fitted = spFileNV12Plan(8*gib, 3840, 2160, hd, 24, Pressure::Normal, {});
    assert(!old.fits && fitted.fits && fitted.sessions == 1 && fitted.seconds == 1);
    assert(fitted.fileMidpointFits && !fitted.fileRegionFits);
    assert(!nv12.fileMidpointFits && !p010.fileMidpointFits);
    assert(spFileNV12Plan(16*gib,3840,2160,hd,30,Pressure::Normal,{},true,2,true).fileMidpointFits);
    assert(!spFileNV12Plan(16*gib,3840,2160,hd,30,Pressure::Warn,{},true,2,true).fileMidpointFits);
    assert(!spFileNV12Plan(16*gib,3840,2160,hd,30,Pressure::Critical,{},true,2,true).fileMidpointFits);
    // Fitted VT midpoint pipelining bounds the actual number of
    // full-size frames. The provider still owns its full-size textures.
    SPBudgetMemoryPolicy guided;
    guided.baseBytes += 128ULL<<20;
    for (double fps : {24000./1001,24.,25.,30.}) {
        const auto plan = spFileNV12Plan(8*gib,3840,2160,hd,fps,Pressure::Normal,guided,true,3,true,true);
        assert(plan.fits && !plan.fileDoubleLimit && plan.requiredGB<=2);
        assert(std::ceil(plan.seconds*fps)==std::max(8.,std::ceil(fps/3)));
        auto limited = spFileNV12Plan(8*gib,3840,2160,hd,fps,Pressure::Warn,guided,true,3,true,true);
        assert(limited.seconds<=plan.seconds && !limited.fileMidpointFits);
    }
    assert(!spFileNV12Plan(8*gib,3840,2160,hd,24,Pressure::Normal,guided,true,3,false,true).fits);
    assert(!spFileNV12Plan(4*gib,3840,2160,hd,24,Pressure::Normal,guided,true,3,true,true).fits);
    assert(spFileNV12Plan(16*gib,1920,1080,hd,24,Pressure::Normal,{},false,3,true,true).seconds>=1);
    assert(spFileNV12Plan(8*gib,3840,2160,hd,30,Pressure::Normal,{},true,2,true,true).fileMidpointFits);
    auto normal = spFileNV12Plan(32*gib, 3840, 2160, hd, 24, Pressure::Normal, {});
    auto warn = spFileNV12Plan(32*gib, 3840, 2160, hd, 24, Pressure::Warn, {});
    auto critical = spFileNV12Plan(32*gib, 3840, 2160, hd, 24, Pressure::Critical, {});
    assert(normal.seconds * 24 >= 24 && normal.seconds * 24 <= 32);
    assert(warn.seconds < normal.seconds && critical.seconds == 1);
    assert(spFileNV12Plan(8*gib, 1280, 720, 1280*720, 24, Pressure::Normal, {}).seconds == 5);
    assert(!spFileNV12Plan(4*gib, 3840, 2160, hd, 24, Pressure::Normal, {}).fits);
    int baseGaps = 0, gaps = 0, runs = 0;
    for (const double hz : {60., 90., 120.}) {
        for (const double fps : {24000./1001, 24., 25., 30000./1001, 30., 48000./1001, 48., 50., 60.}) {
            const auto reference = replay(fps, hz, 1000, 0, false);
            const auto stable = replay(fps, hz, 1000, 0, true);
            assert(stable.shown == reference.shown && stable.outside == reference.outside);
            assert(stable.dropped == 0 && stable.maxPhaseErrorUs <= 1.5);
            for (const double phase : {0., 3300., 7900., 11400.}) {
                const auto raw = replay(fps, hz, phase, 3200, false);
                const auto result = replay(fps, hz, phase, 3200, true);
                assert(result.shown >= raw.shown - 1);
                assert(result.dropped == 0);
                assert(result.maxPhaseErrorUs < 3400);
                baseGaps += raw.outside;
                gaps += result.outside;
                ++runs;
            }
        }
    }
    std::printf("Simulated clock jitter, %d 120-second runs: irregular tick intervals %d -> %d\n",
                runs, baseGaps, gaps);
    assert(baseGaps > 0 && gaps < baseGaps / 10);
    for (double skew : {-0.0002, 0.0002})
        for (double rate : {0.5, 1., 1.5, 2.}) {
            const auto matched = replay(24, 60, 5000, 1800, true, skew, rate);
            assert(std::abs(matched.shown - 120 * 24 * rate * (1. + skew)) <= 2);
            assert(matched.maxPhaseErrorUs < 2800);
        }

    // At 30→60 on a 60 Hz panel a missed vsync leaves the selector one frame
    // behind with no spare refresh. Keep a due original even if it was the
    // missed tick, then discard only the expired midpoint on the next original.
    for (int missed : {121, 122}) {
        for (double speed : {1.0, 0.5}) {
            const auto result = replay(60 / speed, 60, 0, 0, true, 0, speed, 2, missed);
            assert(result.shown == 7199 && result.dropped == 1);
            assert(result.discardedOriginals == 0);
            assert(result.lateAfterMiss == (missed == 121 ? 0 : 1));
        }
    }
    // A 24 fps movie at 4× on a 60 Hz panel normally steps by one or
    // two slots. An extra catch-up here would introduce three-slot jumps.
    const auto highRate = replay(96, 60, 0, 0, true, 0, 1, 4);
    assert(highRate.shown == 7200 && highRate.maxOutputStep == 2);
    SPSteadyFrameSelectionContext ctx;
    ctx.currentGeneration = 2;
    ctx.mediaRefreshUs = 16666;
    ctx.presentUs = 100000;
    ctx.lateReplaceThresholdUs = 16666;
    ctx.hasSelectedFrame = true;
    ctx.selectedSyntheticPtsUs = 83335;
    assert(spEvaluateSteadyFrame({100000, 2}, ctx).action == SPFrameSelectionAction::HoldFuture);
    ctx.selectedSyntheticPtsUs = 83334;
    assert(spEvaluateSteadyFrame({100000, 2}, ctx).action == SPFrameSelectionAction::Select);
    assert(spEvaluateSteadyFrame({100001, 2}, ctx).action == SPFrameSelectionAction::HoldFuture);
    assert(spEvaluateSteadyFrame({100000, 1}, ctx).action == SPFrameSelectionAction::DropStaleGeneration);
    assert(spEvaluateSteadyFrame({100000, 2, true}, ctx).action == SPFrameSelectionAction::HoldFuture);
    // If only the current pair arrived, spending the last queued picture
    // can create another empty tick when the next pair is late.
    for (size_t depth : {1, 2, 3, 4}) {
        ctx.generatedCatchUpDepth = depth;
        const auto action = spEvaluateSteadyFrame({100000, 2, true}, ctx).action;
        assert(action == (depth < 4 ? SPFrameSelectionAction::HoldFuture : SPFrameSelectionAction::Select));
    }
    ctx.seekTargetUs = 110000;
    assert(spEvaluateSteadyFrame({100000, 2}, ctx).action == SPFrameSelectionAction::DropBeforeSeekTarget);

    // An actual discontinuity must be visible immediately; never resample
    // media timestamps or keep phase learned in a different playback context.
    FilePresentationClock clock;
    assert(clock.align(50000, 50000, 1, 60, 1, 1, true) == 50000);
    assert(clock.align(66667, 66100, 1, 60, 1, 1, true) == 66667);
    assert(clock.align(83333, 82000, 1, 60, 2, 1, true) == 82000);
    assert(clock.align(100000, 97000, 1, 60, 2, 2, true) == 97000);
    assert(clock.align(116667, 114000, 1, 60, 2, 2, false) == 114000);
    assert(clock.align(133333, 148000, 2, 60, 2, 2, false) == 148000);
    assert(clock.align(150000, 410000, 2, 60, 2, 2, false) == 410000);
    assert(clock.align(166667, 30000, 2, 60, 2, 2, false) == 30000);
    assert(clock.align(800000, 800000, 1, 60, 2, 2, false) == 800000);
    assert(clock.align(800000, 800020, 1, 60, 2, 2, false) == 800020);

    FileInferenceBudget budget;
    const int source = 41667, slot = 20833;
    const auto rapid = FileInferenceBudget::sourcePeriod(source, 16667);
    assert(rapid == 16667 && budget.waitUs(3, rapid, rapid / 2, false) == 6667);
    assert(FileInferenceBudget::sourcePeriod(source, 0) == source);
    assert(FileInferenceBudget::sourcePeriod(source, 83333) == source);
    assert(FileInferenceBudget::sourcePeriod(0, 16667) == rapid);
    assert(budget.waitUs(3, rapid, 1e6 / 60, false) == 23333); // fixed target
    for (int i = 0; i < 25; ++i) budget.completed(30000, rapid);
    assert(budget.pressured() && budget.deferMidpoint(26, 3 * rapid / 2, rapid, false));
    budget.reset();
    assert(FileInferenceBudget::startupWaitUs(20833, 0) == 10000);
    assert(FileInferenceBudget::startupWaitUs(20833, 4000) == 6000);
    assert(FileInferenceBudget::startupWaitUs(16667, 3000) == 3667);
    assert(FileInferenceBudget::startupWaitUs(16667, 7500) == 0);
    assert(FileInferenceBudget::startupWaitUs(8333, 0) == 0);
    assert(!budget.waitUs(0, source, slot, false));
    assert(!budget.waitUs(1, source, slot, false));
    assert(budget.waitUs(2, source, slot, false) <= slot - 10000);
    assert(budget.waitUs(6, source, slot, false) > source);
    assert(budget.waitUs(3, source, slot, true) < budget.waitUs(3, source, slot, false));
    budget.completed(55000, source);
    assert(!budget.deferMidpoint(1, 40000, source, false)); // one spike isn't saturation
    budget.completed(55000, source);
    assert(!budget.deferMidpoint(2, 125000, source, false)); // sufficient queue credit
    assert(budget.deferMidpoint(3, 80000, source, false));
    assert(!budget.deferMidpoint(4, 80000, source, false));
    assert(!budget.deferMidpoint(5, 101000, source, false));
    assert(budget.deferMidpoint(6, 101000, source, true));
    budget.completed(12000, source);
    assert(!budget.pressured() && !budget.deferMidpoint(8, 40000, source, true));
    for (int i = 0; i < 6; ++i) budget.completed(75000, source);
    assert(budget.waitUs(3, source, slot, false) <= source);
    for (int n = 0; n < 64; ++n)
        for (int interval : {4167, 8333, 16667, 20833, 41667, 100000}) {
            const int64_t wait = budget.waitUs(n, interval * 2., interval, n % 2);
            assert(wait >= 0 && wait <= 80000);
            assert(wait <= std::max<int64_t>(0, (n-1) * interval - 10000));
        }
    budget.reset();
    assert(budget.waitUs(8, source, slot, false) == FileInferenceBudget{}.waitUs(8, source, slot, false));
}
