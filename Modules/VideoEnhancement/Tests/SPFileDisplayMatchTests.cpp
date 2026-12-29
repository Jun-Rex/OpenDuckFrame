#include "SPFrameBudgetGeneratorRate.hpp"
#include <cassert>
#include <cmath>
#include <cstdio>

using namespace sp;

static void grid(int n, int d, int hz) {
    const auto sourceUs = [=](int i) { return (1000000LL*i*d + n/2)/n; };
    SPRateRequest request;
    request.kind = SPRateKind::FixedFPS;
    request.fps = spDisplayTarget(double(n)/d, hz, 5);
    assert(spCmp(request.fps, {hz, 1}) == 0);
    SPFileCadence cadence;
    uint64_t generation = 0;
    for (int64_t anchor : {0LL, 12345678LL}) {
        assert(cadence.reset(request, ++generation));
        assert(cadence.push(anchor, 1, generation-1).reject == SPScheduleReject::GenerationMismatch);
        int64_t k = 0;
        for (int i = 0; i <= 1800; ++i) {
            const bool cut = i == 7 || i == 153;
            const auto milliseconds = [=](int j) { return (sourceUs(j) + 500) / 1000 * 1000; };
            if (i) assert(spFilePairAllowed(request.fps, sourceUs(i) - sourceUs(i-1)));
            if (i) assert(spFilePairAllowed(request.fps, milliseconds(i) - milliseconds(i-1)));
            auto result = cadence.push(anchor + sourceUs(i), i+1, generation, cut);
            assert(result.reject == SPScheduleReject::None);
            for (auto event : result.events) {
                const auto requested = event.phase;
                auto continuous = event;
                spFileEighthPhase(continuous,true);
                spFileEighthPhase(event);
                assert(continuous.ptsUs==event.ptsUs && continuous.action==event.action &&
                       continuous.sourceIdentity==event.sourceIdentity && continuous.skipReason==event.skipReason);
                if (continuous.action==SPScheduleAction::Interpolate)
                    assert(spCmp(continuous.phase,requested)==0);
                const int64_t pts = (1000000LL*k + hz/2)/hz;
                assert(event.ptsUs == anchor + pts);
                if (pts == sourceUs(i)) {
                    assert(event.action == SPScheduleAction::PresentSource && event.sourceIdentity == uint64_t(i+1));
                } else if (cut) {
                    assert(event.action == SPScheduleAction::Hold && event.sourceIdentity == uint64_t(i));
                    assert(event.skipReason == SPScheduleSkipReason::SceneCut);
                } else {
                    const double exact = (1e6*k/hz - sourceUs(i-1))/(sourceUs(i)-sourceUs(i-1));
                    const int eighth = int(std::round(8 * exact));
                    if (eighth == 0 || eighth == 8) {
                        assert(event.action == SPScheduleAction::PresentSource);
                        assert(event.sourceIdentity == uint64_t(i + (eighth == 8)));
                    } else {
                        assert(event.action == SPScheduleAction::Interpolate);
                        assert(event.frameA == uint64_t(i) && event.frameB == uint64_t(i+1));
                        assert(spCmp(event.phase, {eighth, 8}) == 0);
                    }
                }
                ++k;
            }
            assert((1000000LL*k + hz/2)/hz > sourceUs(i));
        }
    }
}

static void checkBudget() {
    constexpr double film = 41667;
    SPRateRequest rate;
    rate.kind = SPRateKind::FixedFPS;
    {
        // Slow 24 -> 60 preflight. Two failed retries must not make
        // a later midpoint hiccup look like a 40-second outage.
        rate.fps = {60,1};
        SPFileDisplayBudget trial;
        FileInferenceBudget wait;
        trial.start(rate,24,1,0.060);
        for (int seconds : {10,20}) {
            assert(!trial.played(wait, seconds*1e6) && trial.needsProbe());
            assert(!trial.finishProbe(wait,65000,film));
        }
        assert(trial.retryUs==40e6 && trial.divisor==trial.doubled);
        assert(!trial.played(wait,2e6));
        for (int i=0;i<8;++i) trial.completed(wait,35000,film,rate,24,24000);
        auto noHeadroom=trial;
        auto empty=wait;
        for(int i=0;i<2;++i) {
            trial.completed(wait,45000,film,rate,24,24000);
            noHeadroom.completed(empty,45000,film,rate,24,0);
        }
        assert(noHeadroom.divisor==trial.original);
        assert(trial.divisor==trial.doubled);
        trial.completed(wait,32000,film,rate,24,24000);
        assert(trial.divisor==trial.doubled && trial.deficitUs==0);
        for(int i=0;i<5;++i) trial.completed(wait,50000,film,rate,24,24000);
        assert(trial.divisor==trial.original);
        // A 48 FPS retry is independent of the 60 FPS probe.
        assert(!trial.played(wait,9999999) && trial.played(wait,1));
        assert(trial.divisor==trial.doubled && !trial.needsProbe());
        assert(!trial.played(wait,10e6) && !trial.needsProbe());
        for(int i=0;i<2;++i) trial.completed(wait,50000,film,rate,24,0);
        assert(trial.divisor==trial.original);
        assert(!trial.played(wait,19999999) && trial.played(wait,1));
        assert(trial.divisor==trial.doubled && trial.retryUs==40e6);
    }
    {
        SPFileDisplayBudget first;
        FileInferenceBudget wait;
        rate.fps = {120, 1};
        first.start(rate, 24, 1, 0.030);
        first.start(rate, 24, 0.5, 0.060);
        assert(first.divisor == 1);
        first.start(rate, 24, 1, 0.060);
        assert(first.reducedFPS(rate, 24) == 48);
        assert(!first.played(wait, 9999999));
        assert(!first.needsProbe() && !first.finishProbe(wait, 30000, film));
        assert(!first.played(wait, 1) && first.needsProbe() && first.recoveryPhases == 4);
        assert(!first.finishProbe(wait, 74000, film));
        assert(first.reducedFPS(rate, 24) == 48 && !wait.pressured());
        assert(!first.played(wait, 19999999) && !first.needsProbe());
        assert(!first.played(wait, 1) && first.needsProbe());
        assert(first.finishProbe(wait, 30000, film) && first.divisor == 1);
        assert(!first.needsProbe() && !first.finishProbe(wait, 30000, film));
        // An actual memory limit supersedes a due or in-flight timing check.
        for (int hz : {60, 90, 120}) {
            SPFileDisplayBudget retry;
            rate.fps = {hz, 1};
            retry.start(rate, 25, 1, 0.065);
            assert(!retry.played(wait, 10e6) && retry.needsProbe());
            assert(retry.recoveryPhases == unsigned(hz/30));
            retry.limitToDoubleForMemory(wait, true);
            assert(!retry.played(wait, 60e6) && !retry.needsProbe());
            assert(!retry.finishProbe(wait, 10000, 40000));
            assert(retry.reducedFPS(rate, 25) == 50);
        }
        rate.fps = {48, 1};
        first.start(rate, 24, 1, 0.080);
        assert(first.divisor == 1);
        rate.kind = SPRateKind::Multiplier;
        rate.multiplier = 4;
        first.start(rate, 24, 1, 0.080);
        assert(first.divisor == 1);
        rate.kind = SPRateKind::FixedFPS;
    }
    {
        SPFileDisplayBudget trial;
        FileInferenceBudget wait;
        rate.fps = {120,1};
        trial.start(rate, 24, 1, 0.060);
        trial.regionReady(true);
        assert(!trial.needsProbe());
        assert(!trial.played(wait, 500000));
        trial.regionReady(true);
        assert(trial.needsProbe());
        trial.regionReady(false);
        assert(!trial.needsProbe());
        trial.regionReady(true);
        assert(!trial.canStartFromOriginals());
        assert(!trial.finishProbe(wait, 63000, film));
        assert(!trial.played(wait, 1000000));
        trial.regionReady(true);
        assert(!trial.needsProbe() && trial.retryUs == 20000000);
        assert(!trial.played(wait, 19000000));
        assert(trial.needsProbe() && trial.finishProbe(wait, 19000, film));
    }
    // A cold regional group took 47 ms at 24 FPS. Require fresh
    // eligibility, two seconds of cooldown, and
    // the same processing deadline. Expired pairs get no early retry.
    for (int elapsed : {0, 47000, 90000}) {
        SPFileDisplayBudget trial;
        FileInferenceBudget wait;
        rate.fps = {120,1};
        trial.start(rate, 24, 1, 0.060);
        trial.played(wait, 500000);
        trial.regionReady(true);
        assert(!trial.finishProbe(wait, elapsed, film));
        trial.played(wait, 1999999);
        trial.regionReady(true);
        assert(!trial.needsProbe());
        trial.played(wait, 1);
        trial.regionReady(false);
        assert(!trial.needsProbe());
        trial.regionReady(true);
        assert(trial.needsProbe() == (elapsed == 47000));
        if (trial.needsProbe()) {
            assert(trial.probePhases() == 2);
            auto recovered = trial;
            assert(recovered.finishProbe(wait, 39500, film) && recovered.divisor == 2);
            assert(recovered.reducedFPS(rate, 24) == 60);
            assert(recovered.played(wait, 20000000) && recovered.divisor == 1);
            assert(!trial.finishProbe(wait, 46000, film));
            trial.played(wait, 2000000);
            trial.regionReady(true);
            assert(!trial.needsProbe() && trial.retryUs == 20000000);
        }
    }
    // Replay short bursts at 24 -> 60 and 24 -> 120. Neither should throw
    // seconds of decoded work off the requested grid when the sink is ahead.
    for (int hz : {60, 120}) {
        SPFileDisplayBudget playback;
        FileInferenceBudget available;
        rate.fps = {hz, 1};
        const auto finish = [&](int elapsed, size_t queued = 8) {
            playback.completed(available, elapsed, film, rate, 24,
                               available.waitUs(queued, film, 1e6 / hz, false));
        };
        const auto warm = [&] {
            playback = {}; available.reset();
            for (int i = 0; i < 23; ++i) finish(35000);
        };
        // A queue supplied by an earlier mode does not establish headroom.
        finish(48000);
        finish(48000);
        assert(playback.divisor != 1);
        warm();
        finish(hz == 60 ? 44500 : 53600);
        finish(hz == 60 ? 43500 : 53800);
        assert(playback.divisor == 1);
        for (int i = 0; i < 4; ++i) finish(31000);
        assert(!available.pressured() && playback.deficitUs == 0);
        // Two pipeline starts separated by an intentionally uncovered
        // original are not back-to-back slow groups.
        playback={}; available.reset();
        finish(94000);
        finish(37000);
        playback.endSequence(available);
        finish(84000);
        assert(playback.divisor==1);
        for (int i=0; i<5; ++i) finish(30000);
        assert(playback.deficitUs==0 && !available.pressured());

        // Actual completed outputs still in the generator cover a brief
        // stall. Once spent, neither stale work nor depth alone can help.
        warm();
        auto withReady=[&](int elapsed, size_t depth=8) {
            playback.completed(available,elapsed,film,rate,24,
                               available.waitUs(depth,film,1e6/hz,false),film);
        };
        withReady(61000); withReady(57000); withReady(52000);
        assert(playback.divisor==1 && playback.deficitUs>film);
        for (int i=0; i<5; ++i) withReady(30000);
        assert(playback.deficitUs==0 && !available.pressured());
        for (int i=0; i<8; ++i) withReady(55000);
        assert(playback.divisor!=1);
        warm();
        withReady(61000); withReady(57000,1);
        assert(playback.divisor!=1);
        warm();
        // A deep queue of real results can absorb a longer burst. The
        // reduction must still happen as it drains, with sink depth intact.
        for (int i=0; i<12; ++i) {
            playback.completed(available,52000,film,rate,24,60000,(18-i)*film);
            assert(playback.divisor==1);
        }
        playback.completed(available,52000,film,rate,24,60000,4*film);
        assert(playback.divisor!=1);
        warm();
        // A genuinely slow provider must still drop even with a full queue.
        for (int i = 0; i < 5; ++i) finish(55000);
        assert(playback.divisor != 1);
        warm();
        finish(45000);
        finish(45000, 1);
        assert(playback.divisor != 1);
        warm();
        finish(45000);
        finish(45000);
        assert(playback.divisor == 1);
        // Subsequent 43 ms pairs are too slow to pay back the loan, even
        // though none of them crosses the sustained pressure threshold.
        for (int i = 0; i < 28; ++i) finish(43000);
        assert(playback.divisor != 1);
        warm();
        finish(45000);
        finish(45000);
        finish(32000);
        finish(43000, 1);
        assert(playback.divisor == 1 && !available.pressured());
        // Even without an initial pair of spikes, a steady 43 ms provider
        // falls a whole frame behind a 24 FPS movie in 32 groups.
        warm();
        for (int i = 0; i < 31; ++i) finish(43000, std::max(1, 8 - i / 6));
        assert(playback.divisor == 1 && !available.pressured());
        finish(43000, 1);
        assert(playback.reducedFPS(rate, 24) == (hz == 120 ? 60 : 48));
        assert(!playback.played(available, 9e6) && playback.played(available, 1e6));
        finish(43000, 1);
        assert(playback.divisor == 1);
        // A faster group between slower ones clears the spike counter. Count
        // both durations in full so the same mean load also triggers relief.
        for (int slow : {42200, 44500}) {
            warm();
            for (int i = 0; i < 60 && playback.divisor == 1; ++i) {
                finish(slow, 1);
                finish(84400 - slow, 1);
            }
            assert(playback.reducedFPS(rate, 24) == (hz == 120 ? 60 : 48));
        }
        warm();
        for (int i = 0; i < 120; ++i) {
            finish(44500, 1);
            finish(38834, 1);
        }
        assert(playback.divisor == 1 && playback.deficitUs == 0);
        for (int i = 0; i < 24; ++i) finish(43000, 1);
        for (int i = 0; i < 3; ++i) finish(30000, 1);
        assert(playback.divisor == 1 && playback.deficitUs == 0);
        for (int i = 0; i < 24; ++i) finish(43000, 1);
        assert(playback.divisor == 1);
        // One large stall followed by alternating jitter is not sustained overload.
        warm();
        finish(100000, 1);
        for (int i = 0; i < 120; ++i) {
            finish(43000, 1);
            finish(40000, 1);
        }
        assert(playback.divisor == 1);
    }
    FileInferenceBudget wait;
    SPFileDisplayBudget budget;
    const auto slow = [&](double source = 24) {
        for (int i = 0; i < 2; ++i) budget.completed(wait, int64_t(1.2e6 / source), 1e6 / source, rate, source);
    };
    const auto play = [&](double seconds) {
        for (int i = 0; i < seconds * 24; ++i) assert(!budget.played(wait, film));
    };
    // 120 still has an even half. Below that, one picture in the middle of each pair beats none.
    rate.fps = {120, 1};
    budget.anchorUs = 12345678;
    budget.completed(wait, 50000, film, rate, 24);
    assert(budget.divisor == 1 && budget.reducedFPS(rate, 24) == 0);
    budget.completed(wait, 50000, film, rate, 24);
    assert(budget.divisor == 2 && budget.reducedFPS(rate, 24) == 60);
    for (int k = 0; k < 120; ++k)
        assert(budget.keep(budget.anchorUs + (1000000LL*k+60)/120, rate.fps) == (k%2 == 0));
    budget.completed(wait, 18000, film, rate, 24);
    assert(budget.divisor == 2);
    // Every lower step gets a second to prove itself.
    slow();
    assert(budget.divisor == 2);
    play(1);
    slow();
    assert(budget.divisor == budget.doubled && budget.reducedFPS(rate, 24) == 48);
    play(1);
    slow();
    assert(budget.divisor == budget.original && budget.reducedFPS(rate, 24) == 24);
    play(1);
    slow();
    assert(budget.divisor == budget.original);

    // The whole grid comes back after ten seconds, then after twice as long each time it fails soon.
    const auto secondsUntilRetry = [&] {
        double played = 0;
        while (!budget.played(wait, film)) played += film;
        assert(budget.divisor == 1 && !wait.pressured());
        return int(std::lround(played / 1e6));
    };
    rate.fps = {60, 1};
    budget = {}; wait.reset();
    for (int seconds : {10, 20, 40, 80, 160, 320, 640, 960, 960}) {
        slow();
        assert(budget.divisor == budget.doubled);
        assert(secondsUntilRetry() == seconds);
    }
    play(61);
    slow();
    assert(secondsUntilRetry() == 10);

    // Doubling is no less work than 30 to 60.
    budget = {}; wait.reset();
    slow(30);
    assert(budget.divisor == budget.original);

    rate.kind = SPRateKind::Multiplier;
    budget = {}; wait.reset();
    slow();
    assert(budget.divisor == 1 && budget.reducedFPS(rate, 24) == 0);
}

static void checkSlowPlayback() {
    // The engine has more time per pair at slow speed. Its output grid is
    // still in media time, so the fallback steps stay the same.
    for (double speed : {0.25, 0.5, 1.0}) {
        for (int source : {24, 25, 30, 50}) {
            for (int target : {60, 120}) {
                SPRateRequest rate;
                rate.kind = SPRateKind::FixedFPS;
                rate.fps = {target, 1};
                const double wallUs = 1e6 / (source * speed);
                FileInferenceBudget wait;
                SPFileDisplayBudget budget;
                auto pressure = [&] {
                    for (int i = 0; i < 2; ++i)
                        budget.completed(wait, int64_t(wallUs * 1.2), wallUs, rate, source);
                    assert(!budget.played(wait, 1e6));
                    return budget.reducedFPS(rate, source);
                };
                for (int i = 0; i < 48; ++i)
                    budget.completed(wait, int64_t(wallUs * 1.02), wallUs, rate, source);
                assert(budget.divisor == 1);
                for (int i = 0; i < 4; ++i)
                    budget.completed(wait, int64_t(wallUs * 1.02), wallUs, rate, source);
                assert(budget.divisor != 1);
                budget = {}; wait.reset();
                if (speed < 1) {
                    for (int i = 0; i < 2; ++i)
                        budget.completed(wait, int64_t(1.2e6 / source), wallUs, rate, source);
                    assert(budget.divisor == 1);
                }
                if (target == 120 && source <= 30) assert(pressure() == 60);
                if (target > 2 * source && source != 30) assert(pressure() == 2 * source);
                assert(pressure() == source);
            }
        }
    }
}

static void checkInterruptedGroups() {
    SPRateRequest rate;
    rate.kind=SPRateKind::FixedFPS;
    rate.fps={60,1};
    // Replay a 30 FPS source. The second completion came from a new
    // group after the emitter had already retired five intervening pairs.
    for (bool adjacent : {true,false}) {
        FileInferenceBudget wait;
        SPFileDisplayBudget budget;
        auto complete=[&](uint64_t seq, int cost, int available) {
            wait.beginGroup(seq);
            budget.completed(wait,cost,33333.,rate,30,available);
        };
        complete(1739,10882,53333);
        complete(1740,507766,6666);
        assert(budget.divisor==1);
        complete(adjacent?1741:1746,55725,23333);
        if (adjacent) {
            assert(budget.divisor==SPFileDisplayBudget::original);
        } else {
            assert(budget.divisor==1 && budget.deficitUs>490000 && !wait.pressured());
            auto recovery=budget;
            auto after=wait;
            for (uint64_t i=1747;i<1774;++i) {
                after.beginGroup(i);
                recovery.completed(after,12400,33333.,rate,30,53333);
                assert(recovery.divisor==1);
            }
            assert(recovery.deficitUs==0);
            // Repeated stalls must still trip cumulative overload even
            // if none of the jobs are adjacent.
            complete(1752,507766,6666);
            assert(budget.divisor==SPFileDisplayBudget::original);
        }
    }
}

int main() {
    assert(spFileRateAllowed({120, 1}, 24000./1001));
    assert(!spFileRateAllowed({121, 1}, 24));
    assert(!spFilePairAllowed({120, 1}, 50000));
    checkBudget();
    checkSlowPlayback();
    checkInterruptedGroups();
    for (int hz : {60, 120}) for (int n : {24, 25, 30, 24000, 30000})
        grid(n, n > 1000 ? 1001 : 1, hz);
    puts("File display grids, eighths, seek and cuts passed");
}
