#include "../SPDisplayMatch.hpp"
#include "../SPGameCadence.hpp"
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
static void timeline(int source, int hz, double limit, int expected, bool motion) {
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
            ? spPushDisplayFrame(scheduler, rate, input, false, motion) : scheduler.push(input);
        assert(result.reject == SPScheduleReject::None);
        int previous = 0, phases = 0, originals = 0;
        for (const auto &event : result.events) {
            SPRational offset;
            assert(spSub(event.pts, clock.pts(0), offset));
            assert(spCmp(offset, {tick++, expected}) == 0);
            if (event.action == SPScheduleAction::Interpolate) {
                const auto phase = spNearestEighth(event.phase);
                SPRational into;
                assert(spSub(event.pts, clock.pts(i-1), into));
                const SPRational exact{into.num*source,into.den};
                assert(phase == spNearestEighth(exact));
                assert(spCmp(event.phase, motion ? exact : SPRational{phase,8}) == 0);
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

// Check every submitted position, including rational non-integral fills.
// A 3x pair has exact third timestamps, with only the VT samples rounded.
static void gameFill(int source, int display, int target, int expected, bool reduced = false) {
    SPRateScheduler scheduler;
    assert(scheduler.reset({}, 1, {1,2}));
    GameCadence game;
    SPRational last{-1,1};
    int originals = 0, synthetic = 0;
    uint64_t lastSource = 0;
    for (int i=0; i<=10*source; ++i) {
        auto result = game.push(scheduler, {{i,source},uint64_t(i+1),1}, display, target, reduced);
        assert(result.reject == SPScheduleReject::None);
        for (const auto &out : result.events) {
            assert(spCmp(out.pts,last)>0);
            last = out.pts;
            if (out.action == SPScheduleAction::PresentSource) {
                assert(out.sourceIdentity > lastSource);
                lastSource = out.sourceIdentity;
                ++originals;
            } else if (!game.originalsOnly) {
                assert(out.action == SPScheduleAction::Interpolate && out.phase.den>0 && 8%out.phase.den==0);
                const int pos = spNearestEighth(out.phase);
                assert(pos>=1 && pos<=7);
                if (expected==3*source) assert(pos==3 || pos==5);
                ++synthetic;
            }
        }
    }
    if (originals!=10*source+1 || synthetic!=10*(expected-source))
        std::fprintf(stderr,"%d fps on %d Hz, cap %d: %d originals + %d generated, wanted %d fps\n",
                     source,display,target,originals,synthetic,expected);
    assert(originals==10*source+1 && synthetic==10*(expected-source));
    assert(game.midpoint()==(expected==source*2));
    assert(game.forecastMultiplier()==(expected==source || expected%source ? 0 : expected/source));
    assert(game.originalsOnly==(expected==source));
    assert(std::abs(game.outputFPS()-expected)<.01 && game.burst() <= 4);
    if(expected==source) assert(!game.leadSeconds(1./source));
    else assert(game.workRate(source)==std::min(source,expected-source));
    if(game.grid()) assert(game.leadSeconds(1./source)>0);
}

// The exact time matters for an adaptive grid too. Keep the same
// original slots and an independently valid eighth for direct VT.
static void fractionalGamePhases(int source, int cap) {
    SPRateScheduler hardware, guided;
    assert(hardware.reset({},1,{1,2}) && guided.reset({},1,{1,2}));
    GameCadence vt, gpu;
    int finer=0;
    for (int i=0;i<=source*3;++i) {
        const SPScheduleInput input{{i,source},uint64_t(i+1),1};
        const auto a=vt.push(hardware,input,240,cap,false);
        const auto b=gpu.push(guided,input,240,cap,false,false,true);
        assert(a.reject==SPScheduleReject::None && b.reject==a.reject && a.events.size()==b.events.size());
        int previous=0;
        for (size_t j=0;j<a.events.size();++j) {
            const auto &x=a.events[j], &y=b.events[j];
            assert(x.action==y.action && !spCmp(x.pts,y.pts) && x.sourceIdentity==y.sourceIdentity);
            if (y.action!=SPScheduleAction::Interpolate) continue;
            SPRational offset{};
            assert(spSub(y.pts,{i-1,source},offset));
            assert(!spCmp(y.phase,{offset.num*source,offset.den}));
            const int eighth=spNearestEighth(y.phase);
            assert(eighth>previous && eighth<8 && !spCmp(x.phase,{eighth,8}));
            previous=eighth;
            if (spCmp(x.phase,y.phase)) ++finer;
        }
    }
    assert(finer>0);
}

// The forecast emitted at B must occupy precisely the first slot that VT
// would otherwise supply when C arrives. Quantization affects only VT input.
static void forecastSlots() {
    // A 28 ms group, leading frame in 12 ms, beats a 19 ms direct
    // group at 60 Hz, but not at 120 Hz. No early delivery, no credit.
    assert(gameGroupReadySeconds(.028,.012,60)==.012);
    assert(gameGroupReadySeconds(.028,.012,120)>.019);
    assert(gameGroupReadySeconds(.028,.020,60)==.020);
    assert(gameGroupReadySeconds(.028,0,60)==.028);
    assert(gameGroupReadySeconds(.028,.012,0)==.028);
    for (int m : {2,3,4}) for (bool adaptive : {false,true}) {
        const int source = 120 / m;
        const double interval = 1. / source;
        assert(std::abs(gameForecastLead(interval,m,false) - (m-1)/120.) < 1e-12);
        assert(std::abs(gameForecastLead(interval,m,true) - (m-2)/120.) < 1e-12);
        SPRateRequest rate;
        rate.multiplier = m;
        SPRateScheduler scheduler;
        assert(scheduler.reset(adaptive ? SPRateRequest{} : rate, 7, {1,2}));
        GameCadence game;
        SPRational reserved{};
        for (int i=0; i<=source; ++i) {
            SPScheduleInput input{{i,source},uint64_t(i+1),7};
            const auto result = adaptive ? game.push(scheduler,input,120,0,false)
                : spPushDisplayFrame(scheduler,rate,input,false);
            assert(result.reject==SPScheduleReject::None);
            assert(result.events.size()==size_t(i ? m : 1));
            if (!i) continue;
            if (adaptive) assert(game.forecastMultiplier()==m);
            if (i>1) assert(!spCmp(result.events.front().pts,reserved));
            for (int j=1; j<=m; ++j) {
                const auto &out = result.events[j-1];
                assert(!spCmp(out.pts,{(i-1)*m+j,120}));
                if (j==m) assert(out.action==SPScheduleAction::PresentSource && out.sourceIdentity==input.identity);
                else {
                    assert(out.action==SPScheduleAction::Interpolate);
                    assert(spNearestEighth(out.phase)==int(std::round(8.*j/m)));
                }
            }
            assert(gameForecastPTS({i-1,source},input.pts,m,reserved));
        }
    }
    SPRational out{};
    assert(gameForecastPTS({0,1},{1001,30000},4,out) && !spCmp(out,{5005,120000}));
    assert(gameForecastPTS({0,1},{1,20},3,out) && !spCmp(out,{1,15}));
    assert(gameForecastPTS({0,1},{1,15},4,out) && !spCmp(out,{1,12}));
    // Real captures represent 15 FPS with alternating rounded intervals.
    // A missed timestamp would submit the whole interpolation group instead.
    for (int m : {3,4}) for (int64_t scale : {1000000,1000000000}) for (int period : {1000,1001}) {
        const double display = 60000. / period;
        auto tick = [=](int n) { return spMake((scale*m*n*period+30000)/60000,scale); };
        for (int i=0; i<300; ++i) {
            auto a = tick(i), b = tick(i+1);
            assert(gameForecastPTS(a,b,m,out,display));
            SPRational step{}, span{};
            assert(spSub(out,b,step) && spMul(step,{m,1},step) && spSub(b,a,span));
            assert(!spCmp(step,span));
        }
    }
    assert(!gameForecastPTS({0,1},{50001,1000000},2,out,59.94));
    assert(!gameForecastPTS({0,1},{50001,1000000},3,out,60));
    assert(!gameForecastPTS({0,1},{50051,1000000},3,out,59.94));
    assert(!gameForecastPTS({0,1},{66668,1000000},4,out,60));
    assert(!gameForecastPTS({0,1},{66735,1000000},4,out,59.94));
    assert(!gameForecastPTS({0,1},{1,14},4,out));
    assert(!gameForecastPTS({0,1},{1,19},3,out));
    assert(!gameForecastPTS({1,60},{1,60},4,out));
    assert(!gameForecastPTS({1,60},{0,1},4,out));
    for (int m : {0,1,5}) assert(!gameForecastPTS({0,1},{1,60},m,out));
}

static void mixedRelief(bool limited, int percent) {
    GameMixedRelief budget;
    assert(!budget.begin(2,60,limited) && !budget.begin(3,60,limited) && !budget.begin(4,0,limited) && !budget.begin(4,100,false) && !budget.begin(4,101,true));
    assert(budget.begin(4,percent,limited) && !budget.begin(4,percent,limited));
    SPRateRequest request;
    request.multiplier=4;
    SPRateScheduler scheduler;
    assert(scheduler.reset(request, 1, {1,2}));
    int generated=0, predicted=0, credit=0;
    for (int i=0; i<=300; ++i) {
        auto result=scheduler.push({{i,15}, uint64_t(i+1),1});
        assert(result.reject==SPScheduleReject::None);
        auto &events=result.events;
        assert(events.back().action==SPScheduleAction::PresentSource);
        assert(!spCmp(events.back().pts,{i,15}));
        if (!i) continue;
        events.pop_back();
        credit+=percent;
        const bool covered=credit>=100;
        if (covered) {
            credit-=100;
            ++predicted;
            events.erase(events.begin());
        }
        budget.fit(events);
        assert(events.size()==(covered && !limited ? 2u : 1u));
        const int first=limited && covered ? 3 : 2;
        assert(!spCmp(events.front().phase,{first,4}) && !spCmp(events.front().pts,{(i-1)*4+first,60}));
        if (covered) assert(!spCmp(events.back().phase,{3,4}));
        generated+=int(events.size());
    }
    const uint64_t skipped = limited ? 600 - predicted : 240;
    assert(predicted==3*percent && generated==(limited ? 300 : 480) && budget.skipped==skipped);
    assert(generated+predicted+budget.skipped==900);
    assert(budget.begin(4,percent,true)==!limited);
    assert(!budget.begin(4,percent,false));
    budget.mode=GameMixedRelief::full;
    auto next=scheduler.push({{301,15},302,1});
    next.events.pop_back();
    budget.fit(next.events);
    assert(next.events.size()==3 && budget.skipped==skipped);
}

static void preserveTimelyTail() {
    for (bool limited : {false,true}) {
        for (int n : {0,7,8,20}) {
            GameMixedRelief budget;
            for (int i=0;i<n;++i) budget.observeTail(true);
            if (n<8) {
                assert(budget.begin(4,60,limited) && budget.mode!=GameMixedRelief::trailing);
                continue;
            }
            auto late=budget;
            late.observeTail(false);
            assert(late.begin(4,60,limited) && late.mode!=GameMixedRelief::trailing);
            auto allPredicted=budget;
            assert(allPredicted.begin(4,100,true) && allPredicted.mode==GameMixedRelief::single);
            assert(budget.begin(4,60,limited) && budget.mode==GameMixedRelief::trailing);
            SPRateRequest request; request.multiplier=4;
            SPRateScheduler scheduler;
            assert(scheduler.reset(request,1,{1,2}));
            scheduler.push({{0,15},1,1});
            for (int i=1;i<=10;++i) {
                auto events=scheduler.push({{i,15},uint64_t(i+1),1}).events;
                assert(events.size()==4 && events.back().action==SPScheduleAction::PresentSource);
                events.pop_back();
                if (i%2==0) events.erase(events.begin());
                budget.fit(events);
                assert(events.size()==2);
                for (int p=0;p<2;++p) {
                    assert(!spCmp(events[p].phase,{2+p,4}));
                    assert(!spCmp(events[p].pts,{4*(i-1)+2+p,60}));
                }
            }
            assert(budget.skipped==5);
            assert(budget.begin(4,60,true) && budget.mode==GameMixedRelief::single);
            budget.resume();
            assert(!budget.active() && !budget.readyPairs && budget.skipped==5);
        }
    }
}

static void switchGameRate() {
    SPRateScheduler scheduler;
    assert(scheduler.reset({}, 7, {1,2}));
    GameCadence game;
    int64_t t=0;
    uint64_t id=0;
    SPRational last{-1,1};
    for (int source : {30, 60, 90, 120, 30, 40, 48, 72, 25, 60}) {
        for (int i=0;i<source;++i) {
            t+=360000/source;
            const auto result=game.push(scheduler, {{t,360000},++id,7},120,0,false);
            assert(result.reject==SPScheduleReject::None);
            for(const auto &event : result.events) {
                assert(spCmp(event.pts,last)>0);
                last=event.pts;
            }
        }
        assert(std::abs(game.outputFPS()-std::min(4*source,120))<.01);
    }
    auto feed=[&](int64_t dt, bool reduce, double hz=120.) {
        t+=dt;
        return game.push(scheduler, {{t,360000},++id,7},hz,0,reduce);
    };
    assert(feed(0,false).reject==SPScheduleReject::DuplicatePTS);
    assert(game.push(scheduler, {{t+1,360000},id,6},120,0,false).reject==SPScheduleReject::GenerationMismatch);
    assert(feed(72000,false).events.size()==1); // pause, no burst
    for(int i=0;i<30;++i) assert(feed(12000,false).events.size()==4);
    assert(feed(12000,true).events.size()==2 && game.midpoint());
    assert(feed(12000,false).events.size()==4);
    assert(feed(12000,false,60).events.size()==2 && game.midpoint());
    assert(feed(12000,false,119.88).events.size()==4);
    assert(feed(12000,false,100).reject==SPScheduleReject::None && game.grid());
}

static void gameJitter() {
    SPRateScheduler scheduler;
    assert(scheduler.reset({}, 7, {1,2}));
    GameCadence game;
    // Match the probe's real 40 FPS signal, including its repeated jitter.
    for(int i=0; i<100; ++i) {
        auto result=game.push(scheduler, {{(i+1)*1500+i%4*48-72,60000},uint64_t(i+1),7},120,0,false);
        assert(result.reject==SPScheduleReject::None);
        if(i>=8) {
            assert(game.multiplier()==3 && std::abs(game.outputFPS()-120)<.01);
            assert(result.events.size()==3);
        }
    }
    // When level three is unavailable, never submit a non-midpoint.
    for(int i=100;i<200;++i) {
        auto result=game.push(scheduler, {{(i+1)*1500,60000},uint64_t(i+1),7},60,0,false,true);
        assert(result.reject==SPScheduleReject::None && !game.grid() && game.originalsOnly);
    }

    // A fixed grid may have placed the most recent original on a future
    // tick. A burst and a switch to an integer schedule must not backtrack.
    uint32_t seed=2;
    auto random=[&] { seed=1664525u*seed+1013904223u; return seed; };
    int fps=50;
    int64_t t=0;
    SPRational last{-1,1};
    game={};
    assert(scheduler.reset({}, 8, {1,2}));
    for(int i=0;i<12000;++i) {
        if(random()%31==0) fps=15+random()%210;
        const int gap=360000/fps+int(random()%1400)-700;
        t+=random()%120==0 ? 50000 : gap;
        auto result=game.push(scheduler, {{t,360000},uint64_t(i+1),8},120,90,false);
        assert(result.reject==SPScheduleReject::None && result.events.size()<=5);
        for(const auto &event : result.events) {
            assert(spCmp(event.pts,last)>0);
            last=event.pts;
        }
    }
}

static void spatialPreflight() {
    for (int fps : {24,25,30}) for (double hz : {59.94,60.0,120.0}) {
        SPLiveDisplayBudget plan;
        for (double sample : {0.0,1.0/fps,double(NAN),double(INFINITY)}) {
            plan.startSpatial(fps,hz,2.5,sample);
            assert(!plan.below.num);
        }
        plan.startSpatial(fps,hz,2,0.055);
        assert(!plan.below.num);
        plan.startSpatial(fps,hz,2.5,0.055);
        if (fps==30) { assert(!plan.below.num); continue; }
        assert(plan.below.num && !spCmp(plan.below,spDisplayTarget(fps,hz,2.5)));
        auto rate=spLiveDisplayRate(fps,hz,2.5,2,plan.below);
        assert(rate.kind==SPRateKind::FixedFPS && !spCmp(rate.fps,{2*fps,1}));
        assert(!plan.raise(9000,9,fps,hz,2.5));
        assert(plan.raise(10000,10,fps,hz,2.5));
        plan.startSpatial(fps,hz,2.5,0.055);
        assert(!plan.below.num); // a successful retry must not be immediately undone
        assert(plan.lower(14000,fps,spDisplayTarget(fps,hz,2.5)) && plan.quietSeconds==20);
    }
}

int main() {
    spatialPreflight();
    forecastSlots();
    gameJitter();
    mixedRelief(false,60);
    mixedRelief(true,60);
    mixedRelief(true,100);
    preserveTimelyTail();
    gameFill(15,60,0,60);
    gameFill(20,120,0,80);
    gameFill(30,120,0,120);
    gameFill(40,120,0,120);
    gameFill(48,144,0,144);
    gameFill(60,120,0,120);
    gameFill(90,120,0,120);
    gameFill(40,60,0,60);
    gameFill(120,120,0,120);
    gameFill(60,120,90,90);
    gameFill(15,60,45,45);
    gameFill(30,60,45,45);
    gameFill(24,60,48,48);
    gameFill(30,60,50,50);
    gameFill(40,120,72,72);
    gameFill(30,60,72,60);
    gameFill(120,240,239,239);
    gameFill(80,240,239,239);
    gameFill(60,240,239,239);
    gameFill(120,240,200,200);
    gameFill(40,120,35,40);
    gameFill(60,120,30,60);
    gameFill(30,60,120,60);
    gameFill(30,120,0,60,true);
    gameFill(90,120,0,120,true);
    fractionalGamePhases(30,45);
    fractionalGamePhases(30,50);
    fractionalGamePhases(40,72);
    fractionalGamePhases(24,60);
    fractionalGamePhases(60,239);
    switchGameRate();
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
                for (bool motion : {false,true})
                    timeline(sources[i], displays[j], k ? 5 : 2.5, expected[i][j][k], motion);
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
