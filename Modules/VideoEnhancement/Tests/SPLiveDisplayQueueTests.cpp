#include "SPLiveDisplayQueue.h"
#include "SPLivePacing.hpp"
#include "SPDisplayMatch.hpp"
#include "SPGameCadence.hpp"
#include "SPPresentationBudget.hpp"
#include "SPAirDisplayPolicyB.hpp"
#include <cstdio>
#include <cstdlib>
#include <string>

static void require(bool condition, const char *message) {
    if (!condition) { std::fprintf(stderr, "%s\n", message); std::exit(1); }
}

struct PacingTrace {
    int missed = 0, longestRun = 0;
    double p95 = 0, longest = 0, averageDelay = 0, finalDelay = 0;
};

// Replay a deterministic X2 trace. Model service remains below the ordinary
// buffering floor; input wait, conversion and async delivery are the spike.
// This models deadline misses and display-slot quantization, not physical FPS.
static PacingTrace replay(double fps, int hz, bool automatic, bool spikes, bool adaptive) {
    const double interval = 1000 / fps, refresh = 1000.0 / hz;
    const double floor = automatic ? 140 : 80, cap = automatic ? 160 : 90;
    sp::LivePacing pacing;
    PacingTrace result;
    std::vector<double> gaps;
    std::vector<std::pair<double, double>> queued;
    double last = 0;
    int64_t previousTarget = 0;
    int run = 0;
    for (int i = 1; i <= 720; ++i) {
        const double host = i * interval;
        const int phase = i % 240;
        const bool burst = spikes && phase >= 60 && phase < 155;
        const int thermal = spikes && phase > 48 && phase < 169 ? 2 : 0;
        const double model = burst ? 38 : 12;
        const double age = burst ? (automatic ? 128 : 65) + (i * 17 % 9 - 4) : (automatic ? 45 : 23);
        while (!queued.empty() && queued.front().first + queued.front().second <= host) {
            pacing.recordReady(queued.front().first, queued.front().second);
            queued.erase(queued.begin());
        }
        const double legacy = std::max(floor, std::min(interval, 1000.0 / 30) / 2 + model + 16);
        const double delay = adaptive ? pacing.advance(host, floor, cap, interval / 2, model,
            16, interval / 2, int(queued.size()), thermal) : legacy;
        require(delay >= floor && delay <= cap, "adaptive delay escaped its time bounds");
        queued.emplace_back(host, age);
        result.averageDelay += delay / 720;
        result.finalDelay = delay;
        const int64_t delayNs = std::llround(delay * 1e6);
        pacing.freezeSource(std::llround(host * 1e6), delayNs);
        for (int j = 0; j < 2; ++j) {
            const double media = host - (j ? 0 : interval / 2);
            const auto mediaNs = std::llround(media * 1e6);
            const auto targetNs = pacing.targetHost(mediaNs, delayNs);
            require(targetNs > previousTarget, "target inverted before display quantization");
            previousTarget = targetNs;
            const double target = media + delay + (targetNs - mediaNs - delayNs) / 1e6;
            const double ready = host + (j ? 4 : age);
            if (!j && ready > target + 2) {
                ++result.missed;
                result.longestRun = std::max(result.longestRun, ++run);
                continue;
            }
            if (!j) run = 0;
            const double due = std::max(target, ready + 3);
            const double slot = std::max(std::ceil(due / refresh - 1e-9) * refresh, last + refresh);
            if (last > 0) gaps.push_back(slot - last);
            last = slot;
        }
    }
    std::sort(gaps.begin(), gaps.end());
    result.p95 = gaps[(gaps.size() - 1) * 95 / 100];
    result.longest = gaps.back();
    return result;
}

// Feed real scheduler PTS through a changing limit of 160 MiB, without the
// extra room for one pair. Test raw host deadlines before any display rounding.
static void testVariableRate(int width, int height, int multiplier, int videoHz, int uiHz) {
    using namespace sp;
    SPRateRequest request;
    request.multiplier = multiplier;
    SPRateScheduler scheduler;
    require(scheduler.reset(request, 1, {1, 2}), "variable rate setup");
    LivePacing pacing;
    const int slots = int(queueSlots(uint64_t(width) * height * 4, 160 << 20, 0, 60));
    const auto ns = [](SPRational pts) { return pts.num * 1000000000LL / pts.den; };
    int64_t last = 0, previous = 0;
    double interval = 1000. / videoHz;
    int rejected = 0;
    for (int i = 1; i <= videoHz + 24; ++i) {
        const int step = i - videoHz;
        const auto pts = step <= 0 ? spMake(i, videoHz) :
            (step <= 12 ? spMake(uiHz + step, uiHz) :
             spMake((uiHz + 12) * videoHz + (step - 12) * uiHz, videoHz * uiHz));
        const auto media = ns(pts);
        interval = (interval * 3 + (media - previous) / 1e6) / 4;
        previous = media;
        const double frame = interval / multiplier;
        const double cap = std::min(90., (slots - 2) * frame);
        const double delay = pacing.advance(media / 1e6, 80, cap, interval - frame, 8, 16, frame, 0, 0);
        require(delay <= cap, "variable frame rate exceeded the byte limit");
        const int64_t delayNs = std::llround(delay * 1e6);
        pacing.freezeSource(media, delayNs);
        const auto batch = scheduler.push({pts, uint64_t(i), 1});
        require(batch.reject == SPScheduleReject::None && !batch.events.empty(), "valid PTS rejected");
        if (step == 1) {
            const auto first = ns(batch.events.front().pts);
            require(first + delayNs < last, "fixture no longer reproduces reversed deadlines");
            require(pacing.targetHost(1000000000, delayNs) == last, "original lost its frozen deadline");
            if (width == 3840 && multiplier == 2)
                require(std::abs(pacing.targetHost(first, delayNs) - 1066145833) <= 2,
                        "4K midpoint not spread between frozen source targets");
        }
        for (const auto &event : batch.events) {
            const auto target = pacing.targetHost(ns(event.pts), delayNs);
            if (!target) {
                require(media + delayNs <= last, "an ordered frame was needlessly dropped");
                ++rejected;
                continue;
            }
            require(target > last && target <= media + delayNs, "target not ordered within pair");
            if (event.action == SPScheduleAction::PresentSource)
                require(target == media + delayNs, "source deadline shifted past cap");
            last = target;
        }
    }
    // The 120 Hz traces run out of space on the first or second UI frame.
    require(rejected == (uiHz == 120 ? 5 * multiplier : 0), "unexpected skipped source boundaries");
    pacing.reset();
    require(pacing.targetHost(10, 20) == 30, "new timeline retained previous targets");
}

static void testVideoScaleHolds() {
    struct Job { bool synthetic; sp::SPRational pts; uint64_t bytes; };
    Job source{false, {-1, 24}, 20}, phase{true, {-1, 48}, 20};
    // One active request and two waiting slots. Keep both A and B
    // when a replaceable older phase is the only obstacle.
    for (int multiplier : {2, 4}) {
        sp::SPRateRequest rate;
        rate.multiplier = multiplier;
        sp::SPRateScheduler scheduler;
        require(scheduler.reset(rate, 1, {1, 2}), "reset multiplier");
        scheduler.push({{0, 24}, 1, 1});
        sp::SPScheduleInput b{{1, 24}, 2, 1};
        b.sceneCutBefore = true;
        const auto events = scheduler.push(b).events;
        for (bool accepted : {false, true}) for (int backlog : {0, 1, 2, 3}) {
            std::vector<Job *> waiting;
            if (backlog >= 2) waiting.push_back(backlog == 3 ? &phase : &source);
            bool busy = backlog != 0;
            int retries = 0, originals = 0;
            for (const auto &event : events) {
                const uint64_t bytes = 20*(busy + waiting.size());
                if (event.action == sp::SPScheduleAction::Hold) {
                    if (accepted || retries || !sp::admitVideoScaleHold(waiting, event.pts, busy, 2,
                                                                        bytes, 20, 60, true)) continue;
                    ++retries;
                } else {
                    require(event.action == sp::SPScheduleAction::PresentSource &&
                            event.sourceIdentity == 2, "new shot original");
                    if (waiting.size() == 2) {
                        auto victim = sp::replaceableSRPhase(waiting, event.pts, bytes, 20, 60);
                        require(victim == 0 && waiting.front()->synthetic, "replace only the old phase");
                        waiting.erase(waiting.begin() + victim);
                    }
                    ++originals;
                }
                if (busy) waiting.push_back(&source);
                busy = true;
                require(waiting.size() <= 2, "held source displaced B");
            }
            require(originals == 1 && retries == (!accepted && backlog != 2), "prioritize original pictures");
        }
    }
    std::vector<Job *> waiting;
    require(!sp::admitVideoScaleHold(waiting, {1,48}, false, 2, 0, 31, 60, true), "leave bytes for B");
    require(!sp::admitVideoScaleHold(waiting, {1,48}, true, 2, 21, 20, 60, true), "include active bytes");
    waiting.push_back(&phase);
    require(!sp::admitVideoScaleHold(waiting, {1,48}, true, 2, 40, 20, 60, false), "preserve temporal history");
    require(!sp::admitVideoScaleHold(waiting, {1,48}, true, 2, 40, 21, 60, true), "A must fit before eviction");
}

static void testSourcePriority() {
    struct Job { bool synthetic; sp::SPRational pts; uint64_t bytes; };
    Job original{false, {4, 240}, 20}, early{true, {6, 240}, 30}, late{true, {7, 240}, 20};
    auto evict = [](std::vector<Job *> waiting, int cost) {
        return sp::replaceableSRPhase(waiting, {8, 240}, 70, cost, 80);
    };
    require(evict({&early, &late}, 20) == 1, "keep the midpoint over the last quarter");
    require(evict({&early, &late}, 35) == 0, "only the larger phase has room for this source");
    require(evict({&early, &late}, 41) < 0 && evict({&early, &late}, 81) < 0, "byte cap exceeded");
    require(evict({&original, &late}, 35) < 0, "original cannot be evicted");
    late.pts = {9, 240};
    require(evict({&original, &late}, 20) < 0, "older source cannot displace a future phase");
}

static void testPacing() {
    testSourcePriority();
    testVideoScaleHolds();
    sp::LivePacing burst;
    require(!burst.allowsFourFrameBurst(16.67, 3), "inactive pacing must not enlarge the queue");
    burst.advance(100, 80, 90, 12.5, 12, 8, 4.17, 0, 0);
    require(burst.allowsFourFrameBurst(16.67, 3), "4x cannot admit a short burst");
    require(burst.allowsFourFrameBurst(41.67, 8, 5) && !burst.allowsFourFrameBurst(41.67, 9, 5),
            "five-picture batch must account for the original as well as all four phases");
    require(!burst.allowsFourFrameBurst(16.67, 5), "scale throughput too low for an extra slot");
    burst.thermalState = 2;
    require(!burst.allowsFourFrameBurst(16.67, 3), "serious thermal pressure must close extra slot");
    burst.thermalState = 0;
    burst.readyP90ms = 35;
    require(!burst.allowsFourFrameBurst(16.67, 3), "tail too slow for extra slot");
    burst.readyP90ms = 20;
    burst.delayMs = 33;
    require(!burst.allowsFourFrameBurst(16.67, 3), "deadline would be missed");
    testVariableRate(3840, 2160, 2, 24, 60);
    testVariableRate(3840, 2160, 4, 20, 60);
    testVariableRate(2560, 1440, 4, 24, 120);
    testVariableRate(3200, 1800, 2, 30, 120);
    require(!sp::mergeReadyFrame(10500, 10000, 1000, true), "early wake discarded a viable frame");
    require(sp::mergeReadyFrame(10000, 10000, 1000, true), "expired backlog cannot drain");
    require(sp::mergeReadyFrame(10500, 10000, 1000, false), "legacy merge behavior changed");
    for (double fps : {24000.0 / 1001, 24., 25., 30.}) for (int hz : {60, 120}) {
        for (bool video : {false, true}) for (bool spikes : {false, true}) {
            const auto before = replay(fps, hz, video, spikes, false);
            const auto after = replay(fps, hz, video, spikes, true);
            require(after.finalDelay == (video ? 140 : 80), "budget did not recover after the load subsided");
            if (!spikes) {
                require(after.missed == 0 && after.averageDelay == before.averageDelay &&
                        after.p95 == before.p95 && after.longest == before.longest,
                        "steady playback acquired extra delay or jitter");
                continue;
            }
            require(after.missed < before.missed && after.longestRun < before.longestRun &&
                    after.p95 < before.p95, "burst handling did not improve deadline misses and p95 gaps");
            require(after.longest <= before.longest + 1e-6,
                    "buffer growth stretched the longest display gap");
            std::printf("sim %.3f Hz=%d auto=%d missed/720 %d->%d run %d->%d gap ms p95 %.2f->%.2f max %.2f->%.2f mean delay %.2f->%.2f\n",
                fps, hz, video, before.missed, after.missed, before.longestRun, after.longestRun,
                before.p95, after.p95, before.longest, after.longest, before.averageDelay, after.averageDelay);
        }
    }
    for (double prediction : {18., 30., 38.}) {
        sp::LivePacing pure;
        for (int i = 1; i <= 16; ++i) {
            pure.recordReady(i * 32, 12);
            pure.recordForecastReady(i * 32, prediction, 16);
            pure.recordForecastReady((i - 1) * 32, 120, 0); // stale
        }
        const double work = std::max(12., prediction - 16);
        require(pure.advance(544,0,90,0,25,18,16,0,0,false,0,true) == work + 20 &&
                pure.readyP90ms == work, "forecast spent the later deadline twice or hid a slow original");
        pure.reset();
        for (int i = 1; i <= 8; ++i) pure.recordForecastReady(i * 32, prediction, 16);
        require(pure.advance(288,0,90,0,25,18,16,0,0,false,0,true) == prediction + 20,
                "unseen source received deadline credit");
    }
    sp::LivePacing pacing;
    for (int i = 1; i <= 16; ++i) {
        pacing.recordReady(i * 40, 43);
        pacing.recordReady(i * 40, 95); // other phases of the same capture
    }
    auto step = [&](int now, int backlog, int thermal, double cap = 90) {
        return pacing.advance(now, 80, cap, 20, 10, 16, 10, backlog, thermal);
    };
    require(step(700, 0, 0) == 80 && pacing.readyP90ms == 43, "phase count polluted the tail latency");
    require(step(740, 2, 0) > 80, "backlog did not reserve headroom near the floor");
    const double held = pacing.delayMs;
    require(step(780, 0, 0) == held, "short lull caused oscillation");
    require(step(820, 2, 0, 62) == 62, "memory ceiling was not enforced");
    pacing.reset();
    require(!pacing.active && step(2000, 0, 3) == 80 && pacing.readyP90ms < 0, "source reset retained stale work or heat alone increased delay");
    for (int i = 1; i <= 8; ++i) pacing.recordReady(2000 + i * 40, 43);
    require(step(2400, 0, 3) > 80, "thermal pressure did not affect measured near-limit work");
    // A four-tick X4 interval must survive phase-to-host rounding. Even
    // when the next delay has changed, the previous source stays frozen.
    pacing.freezeSource(0, 200);
    pacing.freezeSource(101, 103);
    for (int phase = 0; phase <= 4; ++phase)
        require(pacing.targetHost(phase * 101 / 4, 99) == 200 + phase, "X4 tick rounding collapsed a phase");
    for (double age : {66., 70.}) {
        pacing.reset();
        require(step(100, 0, 0) == 80, "incorrect initial budget");
        for (int i = 1; i <= 16; ++i) pacing.recordReady(100 + i * 40, age);
        const double delay = pacing.advance(850, 80, 90, 20, 10, 16, 20, 0, 0);
        require(delay == (age == 66 ? 90 : 84), "larger step ignored the encoding guard");
    }
}

// Stable streams may spend less time buffered after warm-up. The same
// synthetic samples must leave explicit legacy X4 and general mode alone.
static void testVideoBuffer() {
    for (int rate : {24, 25, 30}) {
        const double interval = 1000. / rate;
        sp::LivePacing p;
        int64_t last = -1;
        double quiet = 0;
        for (int i = 0; i < 900; ++i) {
            const double t = 2000 + i * interval;
            const bool spike = i >= 300 && i < 360;
            if (i >= 5) p.recordReady(t - 5*interval, spike ? 108 : 49);
            const double before = p.delayMs;
            const double delay = p.advance(t, 80, 160, interval/2, 18, 16, interval/2,
                                           spike ? 2 : 0, spike ? 2 : 0, true);
            if (i < 28) require(delay == 140, "startup lost safety margin");
            if (i > 0) {
                require(delay >= before - .501, "abrupt video latency reduction");
                require(delay <= before + 10.001, "abrupt latency rise");
            }
            require(delay >= 80 && delay <= 160, "unbounded video buffer");
            if (i == 299) {
                quiet = delay;
                require(quiet <= 100 && quiet >= 49 + interval/2 + 16, "latency did not converge");
            }
            if (i == 359) require(delay >= 140, "sustained pressure ignored");
            const int64_t media = std::llround(t*1e6), delta = std::llround(delay*1e6);
            p.freezeSource(media, delta);
            if (i) {
                const auto mid = p.targetHost(media - std::llround(0.5*interval*1e6), delta);
                require(mid > last && mid < media+delta, "video retiming inverted a pair");
            }
            last = p.targetHost(media,delta);
        }
        require(p.delayMs == quiet, "a burst left a permanent latency penalty");
        // A covered window stops inference for ten seconds. The measured delay must survive it.
        const double end = 2000 + 899*interval;
        for (double t = end; t < end + 10000; t += interval) {
            p.hold(t);
            require(p.advance(t,80,160,interval/2,18,16,interval/2,0,0,true) == quiet, "a pause forgot the measured delay");
        }
        const auto restored=p.advance(60000,80,160,interval/2,18,16,interval/2,0,0,true);
        require(p.readyP90ms < 0 && restored <= quiet+2, "stale warm samples or instant buffering jump");
        p.reset();
        require(p.advance(61000,80,116,interval/2,18,16,interval/2,0,0,true)==116,
                "new epoch did not respect the original byte cap");
    }
}

// A late first capture must not delay the whole stream, and ordinary jitter must not move the clock.
static void testLateStart() {
    const int64_t ms = 1000000;
    for (int rate : {24, 30, 60}) for (int first : {0, 3, 56, 140}) {
        const int64_t interval = 1000 * ms / rate;
        sp::ArrivalSlack slack;
        int64_t anchor = first * ms, lastTarget = 0;
        for (int i = 0; i < 400; ++i) {
            const int64_t late = i ? (i * 7 % 5) * ms : first * ms;
            const int64_t media = i * interval, before = anchor;
            if (i) anchor += slack.observe(media + late - (media + anchor), interval, 4 * ms);
            require(anchor <= before && before - anchor <= interval / 8, "the clock jumped");
            require(!i || media + anchor > lastTarget + interval / 2, "the clock crowded the previous picture");
            lastTarget = media + anchor;
        }
        // Arrivals are 0 to 4 ms late, so nothing may end up before the latest of them.
        require(anchor <= 8 * ms, "a late start left permanent latency");
        require(first > 8 ? anchor >= 4 * ms : anchor == first * ms, "the clock left no room for jitter");
    }
    sp::ArrivalSlack slack;
    for (int i = 0; i < 15; ++i) require(slack.observe(-50 * ms, 16 * ms, 4 * ms) == 0, "moved before a full window");
    require(slack.observe(-50 * ms, 0, 4 * ms) == 0, "moved without a known interval");
    require(slack.observe(0, 16 * ms, 4 * ms) == 0, "ignored an arrival that needs the delay");
    slack.reset();
    for (int i=0; i<64; ++i)
        require(slack.observe((i%16 ? 12 : 3)*ms, 64*ms, 4*ms, true)==0,
                "sporadic late arrivals shifted a game clock");
    for (int i=0; i<16; ++i)
        require(slack.observe(10*ms,64*ms,4*ms)==0, "ordinary video followed late capture");
    require(slack.observe(10*ms,64*ms,4*ms,true)==8*ms, "burst did not reclaim the bounded offset");
    require(slack.observe(2*ms,64*ms,4*ms,true)==0, "burst counted the same offset twice");
}

static void testVideoArrivalLag() {
    sp::LivePacing p;
    int late = 0;
    for (int i = 0; i < 750; ++i) {
        const double media = 2000 + i * 40; // 25 FPS, 2×
        const double lag = i >= 250 && i < 450 ? 33 : 0;
        if (i >= 4) p.recordReady(media - 160 + lag, 40);
        const double delay = p.advance(media + lag, 80, 160, 20, 15, 16, 20, 0, 0, true, lag);
        if (i == 249 || i == 749) require(delay == 85, "clock offset left permanent latency");
        if (i == 449) require(delay >= 20 + lag + 40 + 16, "capture lag not budgeted");
        if (lag + 40 > delay - 20 + 2) ++late;
    }
    require(late <= 2, "stable capture offset lost a run of midpoints");
    // A separate UI update can make the last capture in one bucket a tick
    // later, without shifting the next movie frame.
    p.reset();
    for (int i = 0; i < 600; ++i) {
        const double lag = i % 6 == 0 ? 1000. / 60 : 0;
        const double now = 1500 + i * 1000. / 30 + lag;
        if (i >= 2) p.recordReady(now - 75, 57, 1000./60 + lag + 57);
        const double delay = p.advance(now, 80, 160, 1000./60, 17, 16, 1000./60, 0, 0, true, lag);
        require(delay >= 1000./60 + lag + 57 + 3, "transient capture consumed encoding guard");
        if (i >= 300) require(delay <= 105, "isolated late capture kept buffer inflated");
    }
    // Every third late capture also hits a slow job. This correlated cost
    // must be remembered even though only one job in eighteen is slow.
    p.reset();
    auto lag = [](int n) { return n < 900 && n % 6 == 0 ? 1000./60 : 0.; };
    auto work = [](int n) { return 40. + (n < 900 && n % 18 == 0 ? 1000./60 : 0.); };
    for (int i = 0; i < 1250; ++i) {
        const double media = 2000 + i * 40;
        const int prev = i - 3;
        if (prev >= 0) p.recordReady(media - 120 + lag(prev), work(prev), 20 + lag(prev) + work(prev));
        const double delay = p.advance(media + lag(i), 80, 160, 20, 15, 16, 20, 0, 0, true, lag(i));
        if (i >= 300 && i < 900)
            require(delay >= 20 + lag(i) + work(i) + 3, "repeating joint spike lost a midpoint");
    }
    require(p.delayMs == 85, "joint spike pinned a stale buffer");
    require(!p.videoWarningDue(500, true) && !p.videoWarningDue(550, false) &&
            !p.videoWarningDue(1500, true) && p.videoWarningDue(2500, true),
            "transient load flashed or sustained pressure suppressed");
    p.reset();
    require(!p.videoWarningDue(2700, true), "warning survived a clock reset");
}

static void testVideoDetail() {
    using Change = sp::DetailChange;
    sp::VideoDetailMonitor m;
    uint64_t planned=0,lost=0;
    double now=0;
    auto sample = [&](int work, int drops, bool light=false, int heat=0, double ready=50.) {
        planned += work; lost += drops; now += 1000;
        return m.observe(now,30,planned,lost,light,ready,140,heat);
    };
    require(sample(0,0)==Change::keep, "invalid first observation");
    for (int i=0;i<30;++i)
        require(sample(30,i%3 ? 5:0,false,3)==Change::keep, "short spike or heat caused a switch");
    for (int i=0;i<4;++i) require(sample(2,2)==Change::keep, "still scene caused a switch");
    require(sample(30,6)==Change::keep && sample(30,8)==Change::keep, "premature downgrade");
    now+=1500;
    require(sample(30,8)==Change::keep, "pressure survived a long idle gap");
    require(sample(30,4)==Change::keep && sample(30,4)==Change::keep &&
            sample(30,4)==Change::reduce, "sustained deadline misses not detected");
    m={};
    for (int i=0;i<32;++i) require(sample(30,0,true,2)==Change::keep, "upgraded while hot");
    for (int i=0;i<32;++i) require(sample(30,0,true,0,104)==Change::keep, "upgraded without slack");
    for (int i=0;i<29;++i) require(sample(30,0,true)==Change::keep, "premature promotion");
    require(sample(30,0,true)==Change::restore, "sustained headroom never prompted a quality check");
    // A 60 FPS game in 4K may wait 25 ms at most. A load spike must not cost its detail for good.
    for (const double ready : {8., 14.}) {
        m={};
        Change change=Change::keep;
        for (int i=0;i<=30;++i)
            change=m.observe(i*1000,60,i*60,0,true,ready,25,0,true,ready,true);
        require((change==Change::restore)==(ready<10), "game detail stuck or restored without room");
    }
}

static void testMatchedLoad() {
    using Change = sp::DetailChange;
    sp::VideoDetailRetry retry;
    retry.largerMs = 90000;
    require(retry.ready(3000, true), "successful downshift blocked a second reduction");
    retry.failed(3000, true);
    require(!retry.ready(17999, true) && retry.ready(18000, true), "failed reduction retried before 15 seconds");
    require(!retry.ready(18000, false), "failed reduction shortened the restoration cooldown");
    retry.failed(90000, false);
    require(retry.ready(90001, true) && !retry.ready(179999, false) && retry.ready(180000, false),
            "failed restoration blocked load shedding or retried too early");
    for (const double cost : {15.6, 16.7, 44.1, 60.2}) {
        sp::VideoDetailMonitor monitor;
        Change change = Change::keep;
        for (int i = 0; i <= 3; ++i)
            change = monitor.observe(i * 1000, 24, i * 96, 0, true, cost, 65, 0, true, cost);
        require((change == Change::reduce) == (cost > 1000.0 / 24), "wrong four-phase service budget");
    }
    require(sp::videoReductionPreset(1920 * 1080) == 900, "skipped intermediate detail");
    require(sp::videoReductionPreset(1600 * 900) == 720, "stuck at intermediate detail");
    require(sp::videoReductionPreset(1280 * 720) == 0, "must lower target at minimum detail");

    // 24 FPS, unscaled and already at minimum detail. Count only seconds of
    // moving video that could keep up. A rapid relapse delays the next retry.
    sp::SPLiveDisplayBudget budget;
    sp::VideoDetailMonitor monitor;
    int now = 0, planned = 0, missed = 0;
    auto rate = [&] { return sp::spLiveDisplayRate(24, 120, 5, 4, budget.below).fps; };
    auto play = [&](int seconds, int drops, int thermal = 0, bool moving = true) {
        for (int i = 0; i < seconds; ++i) {
            now += 1000;
            planned += moving ? int(rate().num) - 24 : 0;
            missed += drops;
            const auto change = monitor.observe(now, 24, planned, missed, budget.below.num, 12, 100, thermal, true, 10);
            if (change == Change::reduce ? budget.lower(now, 24, rate()) : budget.raise(now, monitor.spare, 24, 120, 5))
                monitor = {};
        }
        return rate().num;
    };
    require(play(3, 20) == 120 && play(1, 20) == 60 && play(4, 12) == 48, "wrong overload steps");
    require(play(12, 0, 2) == 48 && play(12, 0, 0, false) == 48, "heat or idle time counted as headroom");
    require(play(9, 0) == 48 && play(1, 1) == 48, "a missed picture must restart the quiet interval");
    require(play(9, 0) == 48 && play(1, 0) == 60 && play(11, 0) == 120, "failed to restore one step at a time");
    require(play(4, 20) == 60 && play(20, 0) == 60 && play(1, 0) == 120, "repeated overload did not back off");
    require(play(62, 0) == 120 && play(3, 20) == 60 && play(11, 0) == 120, "successful retry kept the long wait");
    require(!budget.lower(now, 30, {60, 1}), "already doubled output should stay at 60 FPS");
}

struct GameTrace {
    double delay = 0, peak = 0;
    int sourceMisses = 0, phaseMisses = 0, uneven = 0, changes = 0, crowded = 0;
};

// Run the same X2 pairs through scheduling, readiness, admission and display selection.
// A 120 Hz display with a one-tick submission horizon selects 3 ms before that deadline.
// `later` is the frame rate a heavy scene settles at after four seconds.
static GameTrace replayGame(int fps, bool game, bool pause, bool slower, int later = 0) {
    using namespace sp;
    SPRateScheduler scheduler;
    SPRateRequest rate;
    rate.multiplier = 2;
    require(scheduler.reset(rate, 1, {1, 2}), "game schedule");
    const double tick = 1000. / 120, selection = tick + presentationSelectionGuardNs(true, 0) / 1e6;
    struct Picture { DisplayQueueFrame frame; double ready; bool source; };
    std::vector<Picture> frames;
    LivePacing pacing;
    GameTrace result;
    double interval = 1000. / fps, previous = 0, previousAge = 0, lastDelay = 0, clock = 0;
    double model = LivePacing::initialModelSeconds(game, 0.006) * 1000;
    int64_t lastTarget = 0;
    for (int i = 1; clock < 8999; ++i) {
        const bool after = i >= fps * 4;
        const double jitter = fps == 40 ? (i % 4 - 1.5) * 0.8 : 0;
        clock += 1000. / (later && after ? later : fps);
        const double now = clock + jitter + (pause && after ? 100 : 0);
        const double delta = now - previous;
        const bool resumed = pacing.resumed(game, delta);
        const bool changed = game && (delta > LivePacing::slowMs) != (interval > LivePacing::slowMs);
        if (i > 1 && !resumed) interval = changed ? delta : (3 * interval + delta) / 4;
        if (i > 2) {
            pacing.recordReady(previous, previousAge);
            model = (model + previousAge) / 2;
        }
        const double frame = interval / 2;
        const double delay = pacing.advance(now, game ? 0 : 80, 90, std::min(game ? LivePacing::pauseMs / 2 : 25., frame), std::max(8., model),
            game ? selection : 16, frame, 0, 0, false, 0, game);
        if (now >= 2000) {
            result.peak = std::max(result.peak, delay);
            const bool ramp = slower && ((after && now < 5000) || (now >= 6000 && now < 7500));
            if (delay != lastDelay && !ramp && !(later && now < 5500)) ++result.changes;
            if (slower && now >= 6000) require(delay <= lastDelay, "load recovery reversed");
        }
        if (game && slower && i == fps * 4 + 1)
            require(delay >= frame + previousAge + selection, "slow completion did not rebuild game buffer");
        lastDelay = result.delay = delay;
        const double age = slower && after && i < fps * 6 ? 18 : 5 + (i * 7 % 5) * 0.5;
        auto media = std::llround(now * 1e6), budget = std::llround(delay * 1e6);
        pacing.freezeSource(media, budget, resumed ? std::llround(interval * 1e6) : 0);
        auto batch = scheduler.push({spMake(media, 1000000000), uint64_t(i), 1});
        require(batch.reject == SPScheduleReject::None, "game PTS rejected");
        for (const auto &event : batch.events) {
            auto pts = event.pts;
            auto target = pacing.targetHost(int64_t((__int128)pts.num * 1000000000 / pts.den), budget);
            require(target > lastTarget, "game target repeated or reversed");
            lastTarget = target;
            bool source = event.action == SPScheduleAction::PresentSource;
            frames.push_back({{pts, target, frames.size()+1, true, false, !source}, now + (source ? 1 : age), source});
        }
        previous = now;
        previousAge = age;
    }
    std::vector<DisplayQueueFrame> pending;
    spAirDisplayPolicyB::RefreshHistory history;
    SPRational lastPTS{};
    size_t next = 0;
    int lastSlot = 0;
    auto miss = [&](const Picture &p) {
        if (p.source) ++result.sourceMisses; else ++result.phaseMisses;
        require(!slower || p.ready < 5000, "miss more than a second after service step");
    };
    for (int slot = 1; slot <= 1150; ++slot) {
        const double display = slot * tick;
        const auto ns = std::llround(display * 1e6);
        history.observe(ns);
        while (next < frames.size()) {
            const auto &p = frames[next];
            if (std::max(p.ready, p.frame.logicalTargetNs / 1e6 - 16) > display - selection) break;
            if ((p.source || p.ready <= p.frame.logicalTargetNs / 1e6 + 2) &&
                admitDisplayFrame(pending, p.frame, lastSlot != 0, lastPTS) == DisplayAdmission::accepted)
                pending.push_back(p.frame);
            else miss(p);
            ++next;
        }
        auto pick = spAirDisplayPolicyB::decide(pending, ns, history.intervals, history.count, true, game).selected;
        if (pick == pending.size()) continue;
        for (size_t k = 0; k < pick; ++k) miss(frames[pending[k].frameID-1]);
        const auto &chosen = pending[pick];
        require(!lastSlot || spCmp(chosen.pts, lastPTS) > 0, "game duplicate or reversed presentation");
        if (lastSlot && (slot-lastSlot < 60/fps || slot-lastSlot > (60+fps-1)/fps)) ++result.uneven;
        if (later && lastSlot && slot * tick > 4500 && slot-lastSlot < 60/later - 1) ++result.crowded;
        lastPTS = chosen.pts;
        lastSlot = slot;
        pending.erase(pending.begin(), pending.begin() + pick + 1);
    }
    require(next == frames.size() && pending.empty() && lastSlot, "game replay incomplete");
    return result;
}

// A preceding burst saturated the latency ceiling. At 60->120, shrinking
// it gradually after a real pause would later put several midpoints on the
// same display tick. Keep the quiet-period and pipeline-pressure checks.
static void testGamePauseRecovery() {
    using namespace sp;
    constexpr double frame = 1000./120, interval = 2*frame;
    auto replay = [&](int quiet, double mediaGap, double hostGap, int queued, int thermal) {
        LivePacing p;
        double now = 1000;
        auto push = [&](double age, double gap, double host, int load) {
            p.recordReady(now-1, age);
            now += host;
            p.resumed(true,gap);
            return p.advance(now,0,90,frame,age,19.667,frame,load,thermal,false,0,true);
        };
        for (int i=0;i<18;i++) push(65,interval,interval,0);
        for (int i=0;i<quiet;i++) push(13,interval,16.8,0);
        require(p.delayMs == 90, "fixture did not reach the game buffer ceiling");
        const int64_t left = std::llround(now * 1e6), right = left + std::llround(mediaGap * 1e6);
        p.freezeSource(left,90000000);
        const auto next = push(13,mediaGap,hostGap,queued);
        const auto delay = std::llround(next * 1e6);
        p.freezeSource(right,delay,std::llround(interval * 1e6));
        const auto midpoint = p.targetHost((right+left)/2,delay);
        require(midpoint > left + 90000000 && midpoint < p.targetHost(right,delay),
                "resume displaced a frozen original");
        return next;
    };
    constexpr auto pause = 100+interval;
    const auto regular = replay(43,interval,interval,0,0);
    require(regular > 88 && regular < 90, "regular game recovery changed");
    require(replay(43,pause,pause,0,0)==44, "idle time was not used to unload the game queue");
    require(replay(43,pause,interval,0,0)==regular, "media timestamp jump spent an arrival gap");
    require(replay(43,interval,pause,0,0)==regular, "arrival delay spent a media gap");
    require(replay(43,pause,pause,1,0)==regular, "unloaded a busy queue");
    require(replay(20,pause,pause,0,0)==90, "skipped the quiet period");
    require(replay(43,pause,pause,0,2)==90, "skipped the thermal hold");
    const auto limited = replay(43,pause,60,0,0);
    require(limited>63 && limited<64, "recovery used more than the shared gap");
}

static void testGame() {
    testGamePauseRecovery();
    struct Scenario { int fps; bool pause, slower; };
    for (auto [fps, pause, slower] : {Scenario{60,false,false}, {40,false,false}, {30,false,false},
                                     {60,true,false}, {40,false,true}}) {
        auto normal = replayGame(fps, false, pause, slower);
        auto game = replayGame(fps, true, pause, slower);
        std::printf("X2 %d%s: %.1f -> %.1f ms (peak %.1f), source/phase misses %d/%d, uneven %d -> %d\n",
            fps, pause ? " pause" : slower ? " service step" : "", normal.delay, game.delay, game.peak,
            game.sourceMisses, game.phaseMisses, normal.uneven, game.uneven);
        require(game.delay < normal.delay / 2, "game buffer did not halve");
        require(!game.changes, "game delay oscillated after settling");
        require(game.sourceMisses <= normal.sourceMisses && game.phaseMisses <= normal.phaseMisses,
                "game dropped more pictures");
        require(game.uneven <= normal.uneven, "game added uneven intervals");
    }
    // A lasting drop below 20 FPS is the pace of the game, not a row of pauses. Added pictures stay between the others.
    for (int later : {18, 15, 12}) {
        const auto slow = replayGame(60, true, false, false, later);
        std::printf("X2 60 -> %d: %.1f ms (peak %.1f), source/phase misses %d/%d, crowded %d\n",
            later, slow.delay, slow.peak, slow.sourceMisses, slow.phaseMisses, slow.crowded);
        require(!slow.crowded && slow.phaseMisses <= 1 && !slow.sourceMisses, "slow game crowds its added pictures");
    }
}

// A 20 -> 60 capture trace needed over 90 ms for the first phase.
// Check timing math separately from whether the monitor actually shows it.
static void testAdaptiveGameLead() {
    using namespace sp;
    SPRateScheduler scheduler;
    require(scheduler.reset({},1,{1,2}), "adaptive schedule");
    GameCadence game;
    game.push(scheduler, {{0,20},1,1},60,0,false);
    auto pair=game.push(scheduler, {{1,20},2,1},60,0,false);
    require(game.burst()==3 && pair.events.size()==3, "adaptive triple missing phases");
    const double lead=game.leadSeconds(.05)*1000;
    const double cost=lead+1.61+47.01+36.33;
    auto budget=[&](double ceiling, double ready) {
        LivePacing pacing;
        for(int i=1;i<=8;++i) pacing.recordReady(i*50.,ready);
        return pacing.advance(450,0,ceiling,lead,ready,36.33,1000./60,0,0,false,1.61,true);
    };
    GameRelief relief;
    require(budget(90,47.01)<cost, "missing pressure in 20 -> 60 replay");
    relief.waitsLonger=true;
    const auto cap=relief.limitSeconds(.09)*1000;
    require(budget(cap,47.01)>=cost && budget(cap,47.01)<=120, "first phase could not fit game recovery");
    require(budget(cap,6)<90, "adaptive game delay became a floor");
}

static void testGameRecovery() {
    using namespace sp;
    // A 60 -> 120 Hz game settling after a late capture. The buffer shrinks
    // by 1.39 ms per pair, placing three due pictures in two refresh periods.
    constexpr int64_t now = 1000000000, tick = 8333500, step = 7638889;
    constexpr int64_t first = now - 16510000;
    spAirDisplayPolicyB::RefreshHistory history;
    history.observe(now - tick);
    history.observe(now);
    const std::vector<DisplayQueueFrame> batch{
        {{1,120}, first,          1, true, false, true},
        {{2,120}, first + step,   2, true, false, false},
        {{3,120}, first + 2*step, 3, true, false, true},
    };
    auto choose = [&](const auto &queue, int64_t slot, bool game) {
        return spAirDisplayPolicyB::decide(queue, slot, history.intervals, history.count, true, game).selected;
    };
    auto play = [&](bool game) {
        auto queue = batch;
        std::vector<uint64_t> shown;
        for (int64_t slot : {now, now + tick}) {
            const auto i = choose(queue, slot, game);
            require(i < queue.size(), "recovery wasted a display slot");
            shown.push_back(queue[i].frameID);
            queue.erase(queue.begin(), queue.begin() + i + 1);
        }
        return shown;
    };
    require(play(false) == std::vector<uint64_t>{1,3}, "ordinary display selection changed");
    require(play(true) == std::vector<uint64_t>{2,3}, "game lost an original between two due midpoints");
    auto changed = batch;
    changed.back().logicalTargetNs = now + 1;
    require(choose(changed, now, true) == 0, "a future picture displaced a game midpoint");
    changed.pop_back();
    require(choose(changed, now, true) == 0, "a missing successor displaced a game midpoint");
    changed = batch;
    changed[1].logicalTargetNs = now - tick + 1;
    require(choose(changed, now, true) == 0, "a viable game source displaced a midpoint");
    changed[1].logicalTargetNs = now - tick;
    require(choose(changed, now, true) == 1, "an original on the expiry boundary was lost");
    changed[1].redraw = true;
    require(choose(changed, now, true) == 0, "a redraw displaced a game midpoint");
    changed = batch;
    changed[1].logicalTargetNs = now - 2*tick;
    require(choose(changed, now, true) == 0, "an expired original displaced a game midpoint");
}

static void testGameNative() {
    using namespace sp;
    NativeCadenceGate gate;
    gate.configure(120, 0);
    int64_t now = 1000000000;
    int entries = 0, exits = 0;
    bool direct = false;
    for (int fps : {60, 120, 60}) {
        for (int i = 0; i < 2 * fps; ++i) {
            now += 1000000000 / fps;
            gate.observe(now, now, 1, 1920, 1080);
            const bool native = gate.query(now).active;
            const bool next = LivePacing::sourceOnly(true, native, false);
            require(!LivePacing::sourceOnly(false, native, false), "ordinary delay changed");
            if (next != direct) next ? ++entries : ++exits;
            direct = next;
        }
        require(direct == (fps == 120), "game native bypass stuck or absent");
    }
    require(entries == 1 && exits == 1, "game toggled near native refresh");
    std::puts("X2 60 -> 120 -> 60: one native bypass and one exit");
}

// A MacBook Air with M3 enhancing its whole 60 Hz display. Measured there: 47 ms of work on each pair of
// a 30 FPS game, and a picture must be ready 35 ms before the display shows it.
static void testGameOnBaseMac() {
    using namespace sp;
    const double tick = 1000. / 60, lead = tick, work = 47, display = 35;
    for (const double limit : {90., 116.7}) {
        LivePacing pacing;
        double delay = 0;
        for (int i = 0; i < 90; ++i) {
            const double now = 1000 + i * 2 * tick;
            if (i > 2) pacing.recordReady(now - 4 * tick, work);
            delay = pacing.advance(now, 0, limit, lead, work, display, tick, 0, 0, false, 0, true);
        }
        const bool fits = lead + work + display <= delay;
        require(fits == (limit > 100), "waiting longer must be what lets the pictures through");
        require((std::string(pacing.state) == "limited") == !fits, "a buffer that is too short went unnoticed");
        require(delay <= 102, "waited longer than the work needs");
    }
    // Converting a picture that comes too late only holds up the pictures behind it. Play each of them
    // against the display: whatever is turned away could only have been shown in the original's place.
    int shown = 0, spared = 0;
    for (int phase = 0; phase < 17; ++phase) for (int late = -40; late <= 40; ++late) {
        const double target = 200, next = target + tick, ready = target - display + late;
        std::vector<DisplayQueueFrame> queue{{{2, 60}, std::llround(next * 1e6), 2, true}};
        bool visible = false;
        for (double slot = target - tick + phase; slot < target + 4 * tick && !queue.empty(); slot += tick) {
            if (ready <= slot - display && queue.front().frameID == 2 && !visible && queue.size() == 1)
                queue.insert(queue.begin(), {{1, 60}, std::llround(target * 1e6), 1, true});
            const auto pick = chooseDisplayFrame(queue, std::llround(slot * 1e6));
            if (pick == queue.size()) continue;
            visible = queue[pick].frameID == 1;
            if (visible) break;
            queue.clear();
        }
        const bool kept = reachesScreen(std::llround(ready * 1e6), std::llround(display * 1e6), std::llround(next * 1e6));
        require(kept || !visible, "turned away a picture that would have been shown");
        shown += visible;
        spared += !kept;
    }
    require(shown > 0 && spared > 0, "display replay covered one side only");
    // The original behind a late picture leaves in time for the first refresh after its moment, at any
    // phase of the display. Waiting for the late one's own moment would cost it that turn.
    int missed = 0;
    for (const double lead : {36.3, 19.7}) for (int phase = 0; phase < 17; ++phase) {
        const double target = 200, next = target + tick, slot = next + phase * tick / 17;
        const int64_t until = waitUntil(std::llround(target * 1e6), std::llround(lead * 1e6), std::llround(next * 1e6));
        require(until <= std::llround(target * 1e6), "waited past the moment of the picture itself");
        require(until <= std::llround((slot - lead) * 1e6), "an original lost its turn to a picture that never came");
        missed += target > slot - lead;
        require(until == std::llround(target * 1e6) || until == std::llround((next - lead) * 1e6), "left earlier than needed");
    }
    require(missed > 0, "waiting longer would have been harmless");
    require(waitUntil(200, 0, 216) == 200, "changed the wait before the display was measured");
    // Reduced detail, a longer wait, then nothing but originals: the last step needs most pictures lost, and for seconds.
    for (const int lost : {3, 4, 15, 16}) {
        VideoDetailMonitor monitor;
        auto change = DetailChange::keep;
        for (int i = 0; i <= 3; ++i) change = monitor.observe(i * 1000, 30, i * 30, i * lost, true, 60, 90, 0, true, 20, true);
        require((change == DetailChange::reduce) == (lost >= 4), "wrong threshold for a lighter setting");
        require((monitor.hopeless >= 3) == (lost > 15), "gave up on a game that still gains pictures");
        monitor.observe(4000, 30, 120, 3 * lost, true, 60, 90, 0, true, 20, true);
        require(!monitor.hopeless, "one good second must count");
    }
    // Fewer pictures than the game itself makes ends it too, whatever got lost. That was 21 of 30 on the Air.
    for (const int onScreen : {21, 26, 28, 60}) {
        VideoDetailMonitor monitor;
        auto change = DetailChange::keep;
        for (int i = 0; i <= 3; ++i) change = monitor.observe(i * 1000, 30, i * 30, 0, true, 60, 90, 0, true, 20, true, 100 + i * 30, 50 + i * onScreen);
        require((monitor.hopeless >= 3 && change == DetailChange::reduce) == (onScreen < 27), "worse than no enhancement went unnoticed");
        // A display that reports no times says nothing about what it shows.
        monitor.observe(4000, 30, 120, 0, true, 60, 90, 0, true, 20, true);
        require(!monitor.hopeless, "judged a display without times");
        monitor.observe(5000, 30, 150, 0, true, 60, 90, 0, true, 20, true, 400, 0);
        require(!monitor.hopeless, "took the first count for one second");
    }
    // Three one-second windows with twenty accepted originals each.
    // Predictions can keep the total high while many inputs go missing.
    for (int scenario=0;scenario<5;++scenario) {
        VideoDetailMonitor monitor;
        uint64_t shown=50, originals=20;
        const int totals[3]={32,20,24}, sources[3]={11,11,12};
        auto change=DetailChange::keep;
        for (int i=0;i<=3;++i) {
            if (i) {
                shown+=totals[i-1];
                originals+=scenario==1 ? 18 : scenario==2 && i==2 ? 20 : sources[i-1];
            }
            const bool game=scenario!=4;
            change=monitor.observe(i*1000.,20,40*i,0,true,16,90,0,true,16,game,
                                   20*(i+1),shown,scenario==3 ? UINT64_MAX : originals);
        }
        require((monitor.originalLossWindows==2)==(scenario==0),
                "original warning did not require two consecutive timed windows");
        require((change==DetailChange::reduce && monitor.hopeless==3)==(scenario==0),
                "counting generated frames hid consecutive original losses");
    }
    // Try making room for the originals without changing the selected
    // game multiplier, the prediction target or the latency ceiling.
    {
        GameRelief game;
        game.protectOriginals(1000,1);
        require(!game.skipScale(1000),"a single late window stopped a game scaler");
        game.protectOriginals(2000,2);
        require(game.skipScale(2000) && !game.resting(2000) && !game.reduced &&
                game.limitSeconds(.09)==.09,"original protection changed interpolation or pacing");
        game.protectOriginals(3000,0);
        require(game.skipScale(31999) && !game.skipScale(32000),"game scaler did not retry");
        game.protectOriginals(35000,2);
        game.protectOriginals(42000,2);
        require(game.skipScale(101999) && !game.skipScale(102000),"retry ignored renewed loss");
        game.protectOriginals(105000,2);
        require(game.skipScale(224999) && !game.skipScale(225000),"short retries kept stalling the game");
        game.protectOriginals(228000,2);
        require(game.skipScale(347999) && !game.skipScale(348000),"retry interval exceeded two minutes");
        game.protectOriginals(410000,2);
        require(!game.skipScale(440000),"healthy running did not reset the retry interval");
        game.overloaded(411000,3);
        require(game.overloaded(414000,3) && game.skipScale(465000) && !game.skipScale(474000),
                "a break lost the scaler decision or kept it past recovery");
    }
    // When a real upscaling retry takes multiple refresh ticks and
    // misses its actual turn, do not stall the screen for two more seconds.
    {
        GameRelief game;
        game.scaledFrame(1200,60,70,90);
        require(!game.skipScale(1300),"slowed normal scaling on a single expensive frame");
        game.protectOriginals(2000,2);
        game.scaledFrame(32100,60,5,65);
        game.scaledFrame(32110,60,57,12);
        game.scaledFrame(32120,0,57,65);
        require(!game.skipScale(32200),"aborted a retry without physical timing evidence");
        game.scaledFrame(32300,60,57.9,67.6);
        require(game.skipScale(32301) && game.skipScale(92299) && !game.skipScale(92300),
                "stalled retry waited for another extended loss");
        game.scaledFrame(100000,60,100,100);
        require(!game.skipScale(100001),"an old retry changed new work");
    }
    // Losing predicted frames alone must not turn off a working scaler.
    // The game can also start missing originals after interpolation stops.
    {
        GameRelief game;
        game.overloaded(0,3);
        require(game.overloaded(1000,3) && !game.pauseScale, "resting disabled a healthy scaler");
        game.observeRest(1000,0,0,60);
        game.observeRest(2000,15,11,60);
        require(!game.pauseScale,"a single late group suspended scaling");
        game.observeRest(3000,30,26,60);
        game.observeRest(4000,45,37,60);
        require(!game.pauseScale,"a clean window retained earlier losses");
        game.observeRest(5000,60,48,60);
        require(game.pauseScale && game.originalLossWindows==2,"rest ignored sustained original loss");
        game.observeRest(6000,75,63,60);
        require(game.pauseScale && !game.originalLossWindows,"rest scaled too early or kept a stale warning");
        require(game.overloaded(62000,3) && !game.pauseScale,"a later rest inherited a previous scaler failure");
        game.observeRest(64000,80,20,60);
        game.observeRest(65000,170,80,60);
        game.observeRest(66000,260,140,60);
        require(!game.pauseScale,"charged a 90 FPS input to a 60 Hz screen");
        game.observeRest(67000,275,150,60);
        game.observeRest(70000,320,181,60);
        game.observeRest(71000,335,193,60);
        require(!game.pauseScale,"idle time was counted as consecutive loss");
        require(game.overloaded(190000,3,2) && game.pauseScale,"lost evidence at entry to rest");
    }
    // One longer wait comes first. A break after another failure is twice as long, up to 16 minutes,
    // but a game that ran well for longer than its last break starts over.
    GameRelief relief;
    require(relief.limitSeconds(.09) == .09 && !relief.overloaded(1000, 9), "gave up without a longer wait");
    require(relief.limitSeconds(.09) == .12 && !relief.overloaded(2000, 2) && !relief.resting(2000), "gave up too early");
    double at = 5000;
    for (const double minutes : {1, 2, 4, 8, 16, 16}) {
        require(relief.overloaded(at, 3) && relief.restMs == minutes * 60000, "wrong length of a break");
        require(relief.resting(at + relief.restMs - 1) && !relief.resting(at + relief.restMs), "a break did not end");
        at = relief.restUntilMs + 10000;
    }
    require(relief.overloaded(relief.restUntilMs + 17 * 60000, 3) && relief.restMs == 60000, "good play did not count");
    // A slow picture now and then must not keep the lighter setting for good. Steady losses must.
    for (const int lost : {1, 2}) {
        VideoDetailMonitor monitor;
        auto change = DetailChange::keep;
        for (int i = 0; i <= 30; ++i) change = monitor.observe(i * 1000, 60, i * 60, i * lost * 2, true, 8, 60, 0, true, 8, true);
        require((change == DetailChange::restore) == (lost == 1), "game detail returns at the wrong loss");
    }
    std::printf("base Mac: %d of %d late pictures could still be shown, %d spared the work\n", shown, 17 * 81, spared);
}

// A whole display is a large picture, and comparing doubles it. Whatever its size in bytes, the queue
// must last from one capture to the next plus the work on the pair and one display slot.
static void testLargeDisplay() {
    using namespace sp;
    constexpr uint64_t budget = 160 << 20;
    struct Picture { uint64_t width, height, planes; };
    for (auto [width, height, planes] : {Picture{2940, 1912, 2}, {3456, 2234, 1}, {3840, 2160, 1}, {3840, 2160, 2},
                                         {5120, 2160, 1}, {5120, 2880, 1}, {5120, 2880, 2}, {6016, 3384, 1}, {6016, 3384, 2}}) {
        const uint64_t bytes = width * height * 4 * planes;
        for (uint64_t memory : {8ull << 30, 16ull << 30, 64ull << 30}) {
            const auto at60 = queueSlots(bytes, budget, memory, 60), at120 = queueSlots(bytes, budget, memory, 120);
            require(std::max(at60, at120) * bytes <= std::max(budget, memory / 16), "queue took too much memory");
            // With 8 GB, comparing a whole 5K or 6K display shows few added pictures rather than take more.
            if (planes == 2 && width >= 5120 && memory <= 8ull << 30) continue;
            require(videoQueueSeconds(at60, 60) >= 1. / 30 + 0.025 + 0.016, "24 FPS film got no added pictures");
            // A game sends each picture 36 ms ahead of its moment on a 60 Hz display.
            require(videoQueueSeconds(at60, 60) >= 1. / 60 + 0.045 + 0.036, "30 FPS game got no added pictures");
            require(videoQueueSeconds(at120, 120) >= 1. / 120 + 0.012 + 0.012, "60 FPS game got no added pictures");
        }
        require(queueSlots(bytes, budget, 0, 60) == std::max<uint64_t>(budget / bytes, 3), "bytes alone changed");
    }
    require(queueSlots(1920 * 1080 * 4, budget, 16ull << 30, 60) == 20, "ordinary windows changed");
    constexpr uint64_t bytes = 3840ull * 2160 * 4;
    for (double fps : {116., 120.}) {
        const auto direct = queueSlots(bytes, budget, 16ull << 30, fps, .090);
        require((direct - 2) / fps >= .090, "raw pair queue clamps below its delay budget");
        const auto recovery = queueSlots(bytes, budget, 16ull << 30, fps, .120);
        require(videoQueueSeconds(recovery, fps) >= .120, "game recovery exceeds its queue");
        require(queueSlots(bytes * 2, budget, 8ull << 30, fps, .120) * bytes * 2 <= (8ull << 30) / 16,
                "recovery exceeded memory limit");
    }
}

static void testNativeSelection() {
    using namespace sp;
    using namespace spAirDisplayPolicyB;
    constexpr int64_t now = 1000000000;
    for (int hz : {60, 120}) {
        const int64_t period = now/hz, limit = period*135/100;
        RefreshHistory history;
        history.observe(now - period);
        history.observe(now);
        std::vector<DisplayQueueFrame> frames{
            {{1,hz}, now - limit + 1, 1, true, false, false},
            {{2,hz}, now - limit + period, 2, true, false, false}
        };
        auto choose = [&]() {
            return decide(frames, now+2*period, history.intervals, history.count, true, false, now).selected;
        };
        require(choose()==0, "native jitter displaced an eligible original");
        frames.front().logicalTargetNs--;
        require(choose()==1, "native selection accumulated a refresh of delay");
        require(decide(frames, now, history.intervals, history.count, true).selected==0,
                "timed playback lost its ordinary two-period window");
        frames.pop_back();
        require(choose()==0, "native selection waited for an unavailable successor");
    }
}

static void testGameRefreshJitter() {
    using namespace sp;
    using namespace spAirDisplayPolicyB;
    // Replay the eight final display-link deltas from a 120 Hz jitter
    // trace and the age of a superseded original from the same run.
    constexpr int64_t now = 1000000000;
    const std::array<int64_t, 8> deltas = {
        8333500, 12713209, 13338625, 5535666, 8333500, 8158625, 6293875, 8333500
    };
    RefreshHistory h;
    h.observe(now);
    for (auto delta : deltas) h.observe(h.lastDisplayNs+delta);
    std::vector<DisplayQueueFrame> frames{
        {{1,120}, now-15657000, 1, true, false, false},
        {{2,120}, now-7323667,  2, true, false, true},
        {{3,120}, now+1009666,  3, true, false, false},
        {{4,120}, now+9343000,  4, true, false, true}
    };
    auto game = [&](int hz) {
        return decide(frames, now, h.intervals, h.count, true, false, 0, minimumPeriodNs(hz));
    };
    const auto video = decide(frames, now, h.intervals, h.count, true);
    require(video.selected==1 && video.refreshPeriodNs==5535666, "video policy changed");
    require(game(0).selected==video.selected && game(-1).refreshPeriodNs==5535666, "guessed a screen limit");
    require(game(120).selected==0 && game(120).refreshPeriodNs==8333333, "jitter retired a viable game original");
    require(game(240).selected==1 && game(240).refreshPeriodNs==5535666, "slow observation forced to maximum Hz");
    auto cold=decide(frames,now,{},0,true,false,0,minimumPeriodNs(120));
    require(!cold.refreshPeriodNs && cold.branch==Branch::unknownRefreshPeriod, "invented a first interval");
    const DisplayQueueFrame next{{5,120},now+17676333,5,true,false,false};
    require(!canRetireHead(frames,next,now,h,minimumPeriodNs(120)), "admission discarded a viable original");
    frames.front().logicalTargetNs=now-2*minimumPeriodNs(120);
    require(game(120).selected==1 && canRetireHead(frames,next,now,h,minimumPeriodNs(120)),
            "two-period cutoff stopped expiring stale originals");
}

// When the CPU is ahead of the display, an overdue generated picture
// must not lock out a newer actual capture. Replay a 30 -> 60 queue.
static void testGameOriginalAdmission() {
    using namespace sp;
    using namespace spAirDisplayPolicyB;
    const int64_t now=1000000000;
    auto pic=[&](int i, int us, bool added) {
        return DisplayQueueFrame{{i,60},now+1000*us,uint64_t(i),true,false,added};
    };
    std::vector<DisplayQueueFrame> q{pic(1,-24500,false),pic(2,-7800,true),
                                     pic(3,8900,false),pic(4,25500,true)};
    auto source=pic(5,42200,false);
    RefreshHistory h;
    h.observe(now-16666667); h.observe(now);
    require(admitDisplayFrame(q,source,false,{})==DisplayAdmission::full, "admission fixture must be full");
    require(!canRetireHead(q,source,now,h), "head is still an eligible original");
    require(replaceableGamePhase(q,source,now)==1, "blocked a new source behind an overdue phase");
    require(replaceableGamePhase(q,source,now-7800001)==q.size(), "evicted a future phase");
    require(replaceableGamePhase(q,source,source.logicalTargetNs)==q.size(), "late replacement");
    for (int i=0;i<4;++i) {
        auto work=q;
        work[i].redraw=true;
        require(replaceableGamePhase(work,source,now)==q.size(), "evicted across a redraw");
        work[i].redraw=false; work[i].counts=false;
        require(replaceableGamePhase(work,source,now)==q.size(), "evicted unmeasured work");
    }
    auto incoming=source;
    incoming.synthetic=true;
    require(replaceableGamePhase(q,incoming,now)==q.size(), "admitted one phase over another");
    incoming=source; incoming.redraw=true;
    require(replaceableGamePhase(q,incoming,now)==q.size(), "redraw took a queue slot");
    incoming=source; incoming.counts=false;
    require(replaceableGamePhase(q,incoming,now)==q.size(), "unscored view evicted a phase");
    incoming=source; incoming.pts=q.back().pts;
    require(replaceableGamePhase(q,incoming,now)==q.size(), "non-advancing source");
    incoming=source; incoming.logicalTargetNs=q.back().logicalTargetNs;
    require(replaceableGamePhase(q,incoming,now)==q.size(), "non-advancing deadline");
    q[1].synthetic=false;
    require(replaceableGamePhase(q,source,now)==q.size(), "evicted a viable original");
    q[0].synthetic=true;
    require(replaceableGamePhase(q,source,now)==0, "missed an overdue head phase");
    q.pop_back();
    require(replaceableGamePhase(q,source,now)==q.size(), "displaced with spare capacity");
}

static void testGameSourceBacklog() {
    using namespace sp;
    using namespace spAirDisplayPolicyB;
    constexpr int64_t now=1000000000;
    auto pic=[&](int i) { return DisplayQueueFrame{{i,20},now-202100000+(i-1)*50000000,i+1u,true,false,false}; };
    std::vector<DisplayQueueFrame> pending{pic(1),pic(2),pic(3),pic(4)};
    auto incoming=pic(5);
    require(canRefreshGameSources(pending,incoming,now),"a 200ms backlog blocked the current game source");
    require(!canRefreshGameSources(pending,incoming,now-3000000),"future capture displaced due work");
    require(!canRefreshGameSources(pending,pic(4),now),"repeated capture admitted");
    for (auto &p:pending) {
        p.redraw=true;
        require(!canRefreshGameSources(pending,incoming,now),"redraw ignored");
        p.redraw=false; p.synthetic=true;
        require(!canRefreshGameSources(pending,incoming,now),"mixed queue treated as plain source");
        p.synthetic=false;
    }
    for (int id=5;id<=18;++id) {
        auto next=pic(id);
        require(canRefreshGameSources(pending,next,next.logicalTargetNs),"lost a newer original during the stall");
        pending.erase(pending.begin());
        pending.push_back(next);
        require(chooseDisplayFrame(pending,next.logicalTargetNs)==3,"resumed with old input");
    }
}

static void testDisplayInterruption() {
    using namespace sp;
    using namespace spAirDisplayPolicyB;
    const int64_t tick = 8333333;
    RefreshHistory history;
    history.observe(tick);
    history.observe(2 * tick);
    auto picture = [](int n) {
        return DisplayQueueFrame{{n,116}, n * 1000000000LL / 116, uint64_t(n), true, false, n % 2 == 1};
    };
    std::vector<DisplayQueueFrame> frames{picture(1), picture(2), picture(3), picture(4)};
    auto next = picture(5);
    const int64_t expiry = frames.front().logicalTargetNs + 2 * tick;
    require(!canRetireHead(frames, next, expiry - 1, history), "expired a viable picture");
    require(!canRetireHead(frames, next, expiry, {}), "guessed an unknown refresh period");
    require(!canRetireHead(frames, picture(2), expiry, history), "made room for an old frame");
    next.redraw = true;
    require(!canRetireHead(frames, next, expiry, history), "redraw evicted a timed frame");
    next.redraw = false;
    auto sparse = frames;
    for (size_t i=1; i<sparse.size(); ++i) sparse[i] = picture(int(i + 4));
    require(!canRetireHead(sparse, picture(9), expiry, history), "lost the only eligible frame");
    frames.front().redraw = true;
    require(!canRetireHead(frames, next, expiry, history), "removed a pending redraw");
    frames.front().redraw = false;

    // Continue submitting 58 Hz pairs through a 550 ms display-link stall.
    // The queue stays bounded and the first resumed slot uses recent input.
    constexpr int64_t resume = 550000000, prepare = 20667000;
    for (int i=5; picture(i).logicalTargetNs - prepare < resume; ++i) {
        const auto item = picture(i);
        const auto now = item.logicalTargetNs - prepare;
        require(admitDisplayFrame(frames, item, false, {}) == DisplayAdmission::full, "capacity changed");
        if (!canRetireHead(frames, item, now, history)) continue;
        frames.erase(frames.begin());
        frames.push_back(item);
    }
    const auto first = decide(frames, resume, history.intervals, history.count, true);
    require(first.selected < frames.size(), "recovery has no eligible picture");
    const auto age = resume - frames[first.selected].logicalTargetNs;
    require(age >= 0 && age < 2*tick, "recovery displayed a stale backlog");
}

static void testBurstSelection() {
    using namespace sp;
    using namespace spAirDisplayPolicyB;
    constexpr int64_t tick = 16666666, now = 4000000000LL;
    GameBurstSelection burst;
    RefreshHistory history;
    history.observe(now - tick);
    history.observe(now);
    auto run = [&](const auto &frames, int64_t display, int64_t selection, bool enabled = true,
                   int64_t jitter = 0) {
        auto d = decide(frames, display, history.intervals, history.count, enabled);
        burst.apply(d, frames, display, selection, selection - tick + jitter);
        return d.selected;
    };
    // A display target 36 ms after selection superseded an original only
    // 7 ms old with a not-yet-due prediction. Skip the prediction on the
    // following tick, rather than shifting any subsequent target.
    const auto selection = now - 36220000;
    std::vector<DisplayQueueFrame> frames{
        {{1,60}, now - 43350000, 1, true, false, false},
        {{2,60}, now - 43350000 + tick, 2, true, false, true},
        {{3,60}, now - 43350000 + 2*tick, 3, true, false, true},
    };
    require(decide(frames, now, history.intervals, history.count, true).selected == 1, "control drifted");
    require(run(frames, now, selection) == 0, "burst prediction displaced a just-ready source");
    require(run(frames, now, selection, false) == 2, "disabled policy changed");
    // A 30 -> 60 pair with only the next prediction ready. The original
    // is 4.50 ms old at selection, despite a nominal lateness of 40.70 ms.
    {
        GameBurstSelection pair;
        std::vector<DisplayQueueFrame> queue{
            {{2,60}, now-40699875, 1, true, false, false},
            {{3,60}, now-40699875+tick, 2, true, false, true}};
        auto d=decide(queue,now,history.intervals,history.count,true,true);
        require(d.selected==1, "pair control drifted");
        pair.apply(d,queue,now,now-36200000,now-47000000);
        require(d.selected==0, "forecast displaced the just-due original at 2x");
        queue.erase(queue.begin());
        queue.push_back({{4,60},now-40699875+2*tick,3,true,false,false});
        d=decide(queue,now+tick,history.intervals,history.count,true,true);
        pair.apply(d,queue,now+tick,now+tick-36200000,now+tick-41000000);
        require(d.selected==1, "stale prediction displaced the next original");
    }
    // The previous group was just over one tick late on every slot.
    // Drop only the old midpoint when its real successor is already due,
    // after a complete window of early handoffs. A burst still needs proof
    // of its continuation and cannot use this shorter pair threshold.
    for (bool burstMode : {false,true}) for (int jitter : {200000,2500000}) {
        GameBurstSelection steady;
        for (int i=0;i<8;++i) {
            const int64_t display=now+i*tick, logical=display-tick-jitter;
            const bool mid=i%2==1;
            std::vector<DisplayQueueFrame> queue{
                {{i+1,60},logical,1,true,false,mid},{{i+2,60},logical+tick,2,true,false,!mid}};
            auto d=decide(queue,display,history.intervals,history.count,true,!burstMode);
            steady.apply(d,queue,display,display-41000000,display-41000000-tick,burstMode);
            require(d.selected==size_t(!burstMode && jitter==2500000 && i==7), "2x carried a full extra tick or moved a burst early");
        }
    }
    // CA may select a drawable just before the original's logical target.
    // The original is already in the queue and due by the frozen display.
    const auto sourceTarget = frames.front().logicalTargetNs;
    require(run(frames, now, sourceTarget - 140000) == 0,
            "early selection replaced a due source with its following prediction");
    require(run(frames, now, sourceTarget + tick) == 1, "a stale source escaped its deadline");
    frames[1].redraw = true;
    require(run(frames, now, selection) == 1, "a redraw was treated as a prediction");
    frames[1].redraw = false;
    require(run(frames, now, selection + tick) == 1, "source preference retained expired work");
    frames.front().redraw = true;
    require(run(frames, now, selection) == 1, "redraw was treated as a source");
    frames.erase(frames.begin());
    require(run(frames, now + tick, selection + tick) == 1, "protection prolonged a stale prediction");
    frames[1].synthetic = false;
    auto slot = [&](int i, int64_t jitter = 0) {
        auto queue = frames;
        for (auto &item : queue) item.logicalTargetNs += i*tick;
        return run(queue, now + i*tick, selection + i*tick, true, jitter);
    };
    burst = {};
    for (int i = 0; i < 7; ++i)
        require(slot(i) == 0, "advanced without two ready groups");
    require(slot(7, 1) == 0, "late phase did not block an advance");
    for (int i = 8; i < 15; ++i)
        require(slot(i) == 0, "reused stale readiness evidence");
    for (int i = 16; i < 23; ++i)
        require(slot(i) == 0, "missed display callback did not reset readiness");
    require(slot(23) == 1, "late pair did not drain before a due source");
    // After two early groups, a first phase needing another capture can
    // still be missing. Keep the last visible phase until it has a successor.
    {
        GameBurstSelection mixed;
        for (int i=0;i<11;i++) {
            auto queue=frames;
            for (auto &item:queue) item.logicalTargetNs+=i*tick;
            if (i>=8) queue.push_back({{4,60},queue.back().logicalTargetNs+(i==8?2:1)*tick,4,true,i==9,true});
            auto d=decide(queue,now+i*tick,history.intervals,history.count,true);
            mixed.apply(d,queue,now+i*tick,selection+i*tick,selection+(i-1)*tick,true);
            require(d.selected==size_t(i==10),"advanced without a timely next picture or missed a safe recovery");
        }
    }
    require(slot(24) == 0, "consecutive pairs lost a phase");
    for (int i = 25; i < 31; ++i)
        require(slot(i) == 0, "consecutive groups lost a phase");
    frames[1].logicalTargetNs = now + 1;
    require(slot(31) == 0, "burst advanced an original early");
}

int main() {
    testBurstSelection();
    testNativeSelection();
    testGameRefreshJitter();
    testGameOriginalAdmission();
    testGameSourceBacklog();
    testDisplayInterruption();
    testLargeDisplay();
    testGameOnBaseMac();
    testGameNative();
    testAdaptiveGameLead();
    testGameRecovery();
    testGame();
    testMatchedLoad();
    testVideoBuffer();
    testLateStart();
    testVideoArrivalLag();
    testVideoDetail();
    require(sp::videoQueueSeconds(4, 60) == 2.0/60, "small queue retains its safety margin");
    require(sp::videoQueueSeconds(5, 60) == 5.0/60, "five slots allow a fast verified X2 engine");
    require(sp::videoQueueSeconds(7, 60) == 7.0/60, "seven slots include input and display lead");
    using namespace sp;
    testPacing();
    {
        spAirDisplayPolicyB::GameSelectionReserve reserve;
        const int64_t period = 8333333, start = 5000000000;
        require(!reserve.observe(start, period, false), "ordinary callback keeps the existing guard");
        require(!reserve.observe(start+5000000, period, false), "a short interval alone is harmless");
        const auto early = reserve.observe(start+10000000, period, true);
        require(early == 6000000 && period - early < 3000000, "selection must precede the next close callback");
        require(reserve.observe(start+15000000, period, false)==early, "cluster retains reserve");
        require(reserve.observe(start+1010000000, period, false)==early, "last tight pair extends reserve");
        require(reserve.observe(start+1015000000, period, false)==early, "renewed tight pair retains reserve");
        require(!reserve.observe(start+2015000000, period, false), "return to default after a quiet second");
        require(reserve.observe(start+2025000000, period, true)==early, "new burst after recovery");
        require(!reserve.observe(start+2035000000, period*2, false), "changed display retires reserve");
        require(!reserve.observe(start+2045000000, 0, true), "no reserve on unknown or non-game mode");
        require(reserve.observe(start+2055000000, period/2, true) <= period/2, "reserve bounded by physical period");
    }
    require(presentationSelectionGuardNs(true, 1000000) == 3000000, "Apple low latency needs encoding room");
    require(presentationSelectionGuardNs(false, 1000000) == 1000000, "Other presentation modes keep their guard");
    require(presentationSelectionGuardNs(true, 4000000) == 4000000, "Larger explicit guards must survive");
    std::vector<DisplayQueueFrame> pending;
    const int64_t tick = 8333333;
    auto add = [&](int phase, int64_t target, uint64_t id) {
        DisplayQueueFrame frame{{phase, 120}, target, id, true};
        require(admitDisplayFrame(pending, frame, false, {}) == DisplayAdmission::accepted, "admission failed");
        pending.insert(pending.begin() + displayFrameInsertionIndex(pending, frame), frame);
    };
    // Completion/frame-ID order does not define media order.
    add(3, tick * 3, 1); add(1, tick, 5); add(2, tick * 2, 4);
    require(pending[0].frameID == 5 && pending[1].frameID == 4, "PTS order lost");
    require(chooseDisplayFrame(pending, tick - 1) == pending.size(), "frame displayed before frozen target");
    require(chooseDisplayFrame(pending, tick) == 0, "exact target was not eligible");
    require(chooseDisplayFrame(pending, tick + 2000000) == 0, "prepare lead discarded a still-future phase");
    require(chooseDisplayFrame(pending, tick * 3) == 2, "missed slots retained an old eligible backlog");
    pending.erase(pending.begin());
    require(chooseDisplayFrame(pending, tick * 2) == 0 && pending[0].pts.num == 2, "phase consumed twice or skipped");
    require(admitDisplayFrame(pending, {{2,120},tick*2,100,true}, false,{}) == DisplayAdmission::duplicatePTS,
            "duplicate PTS accepted");
    require(admitDisplayFrame(pending, {{1,120},tick,101,true}, true,{1,120}) == DisplayAdmission::stalePTS,
            "submitted watermark did not reject old PTS");
    require(admitDisplayFrame(pending, {{1,120},0,0,false}, true,{3,120}) == DisplayAdmission::stalePTS,
            "uncounted preview bypassed media ordering");
    require(admitDisplayFrame(pending, {{3,120},tick*3,0,false,true}, true,{3,120}) == DisplayAdmission::accepted,
            "redraw of the submitted frame was rejected");
    require(admitDisplayFrame(pending, {{4,120},tick*4,0,false,true}, true,{3,120}) == DisplayAdmission::redrawNotCurrent,
            "view-mode redraw early-displayed a future admitted buffer");
    require(admitDisplayFrame(pending, {{1,0},0,102,true}, false,{}) == DisplayAdmission::invalidPTS,
            "invalid PTS accepted");
    add(4,tick*4,2); add(5,tick*5,3);
    require(pending.size() == displayQueueCapacity, "queue capacity fixture wrong");
    require(admitDisplayFrame(pending, {{6,120},tick*6,99,true}, false,{}) == DisplayAdmission::full,
            "full pending queue was not rejected");
    // The prospective scheduled time remains distinct from the frozen target:
    // a slot can be eligible but still miss the original target+2ms definition.
    int64_t scheduled = pending[0].logicalTargetNs + 3000000;
    require(chooseDisplayFrame(pending, scheduled) == 0, "eligible delayed frame disappeared");
    require(scheduled > pending[0].logicalTargetNs + 2000000, "late scheduled slot was relabelled on time");
    pending[0].logicalTargetNs = tick * 10;
    require(chooseDisplayFrame(pending, tick * 5) == pending.size(), "later PTS overtook a future head frame");
    // Absolute media time, not callback-relative time or source-PTS rebasing.
    const int64_t absolute = 1139402000000000LL;
    DisplaySlotContext context{7, 5, 4, 11};
    DisplaySlotWindow slot{42, context, absolute + 8000000, absolute + 25000000};
    require(displayPreparationLeadNs(slot) == 19000000, "prepare lead used callback-to-display horizon");
    auto lowLatency = slot;
    lowLatency.selectionGuardNs = presentationSelectionGuardNs(true, 1000000);
    require(displayPreparationLeadNs(lowLatency) >= 17000000 + lowLatency.selectionGuardNs + 1000000,
            "low latency handoff arrives after the display selects its frame");
    require(displaySlotDecision(slot,42,context,absolute) == DisplaySlotDecision::waiting, "selected at callback instead of near deadline");
    std::vector<DisplayQueueFrame> arriving;
    arriving.push_back({{10,120},absolute+17000000,1,true});
    // This frame is delivered after the callback, within its live submit window.
    arriving.push_back({{11,120},absolute+25000000,2,true});
    const int64_t selectionTime = slot.deadlineNs - displaySelectionGuardNs;
    require(displaySlotDecision(slot,42,context,selectionTime-1) == DisplaySlotDecision::waiting, "late-ready frame consumed before decision guard");
    require(displaySlotDecision(slot,42,context,selectionTime) == DisplaySlotDecision::ready &&
            chooseDisplayFrame(arriving,slot.displayNs) == 1, "callback cutoff lost a frame ready before deadline");
    require(displaySlotDecision(slot,42,context,absolute+8000000) == DisplaySlotDecision::expired, "expired deadline could claim submission success");
    require(!canReplaceDisplaySlot(slot,context,absolute+7000000), "new update displaced a viable old slot");
    require(canReplaceDisplaySlot(slot,context,absolute+8000000), "expired drawable ticket was retained");
    auto retired = context; retired.clockEpoch++;
    require(displaySlotDecision(slot,42,retired,absolute+7000000) == DisplaySlotDecision::retired, "old clock consumed a deferred drawable");
    require(canReplaceDisplaySlot(slot,retired,absolute+1000000), "retired clock blocked new ticket");
    slot.token = 43; slot.context = retired;
    require(displaySlotDecision(slot,42,retired,absolute+7000000) == DisplaySlotDecision::staleToken, "old timer consumed a replacement slot");
    require(!canArmDisplaySlot(slot,42,retired), "a delayed old arm overwrote the replacement slot timer");
    require(canArmDisplaySlot(slot,43,retired), "current token could not arm its timer");
    require(!canArmDisplaySlot(slot,43,context), "retired clock rearmed a current-context timer");
    for (int boundary = 0; boundary < 3; ++boundary) {
        auto changed = retired;
        if (boundary == 0) changed.generation++;
        else if (boundary == 1) changed.config++;
        else changed.measurementEpoch++;
        require(displaySlotDecision(slot,43,changed,absolute+7000000) == DisplaySlotDecision::retired, "context change did not retire the pending ticket");
    }
    // An interpolated frame and the following original may both become due
    // within one refresh. Keep each while it is within the bounded lag window.
    spAirDisplayPolicyB::RefreshHistory refresh;
    refresh.observe(absolute); refresh.observe(absolute + 16666667);
    std::vector<DisplayQueueFrame> temporal={{{1,60},absolute+10000000,101,true},
                                            {{2,60},absolute+18000000,102,true}};
    auto bounded=spAirDisplayPolicyB::decide(temporal,absolute+20000000,refresh.intervals,refresh.count,true);
    require(bounded.selected==0 && bounded.branch==spAirDisplayPolicyB::Branch::boundedLag,"a viable midpoint was superseded by its original");
    temporal.erase(temporal.begin());
    auto following=spAirDisplayPolicyB::decide(temporal,absolute+36666667,refresh.intervals,refresh.count,true);
    require(following.selected==0,"the following original could not use the next slot");
    temporal={{{1,60},absolute-50000000,101,true},{{2,60},absolute-40000000,102,true}};
    auto stale=spAirDisplayPolicyB::decide(temporal,absolute,refresh.intervals,refresh.count,true);
    require(stale.selected==1 && stale.branch==spAirDisplayPolicyB::Branch::allStaleLatest,"bounded output accumulated expired frames");
    auto unchanged=spAirDisplayPolicyB::decide(temporal,absolute,refresh.intervals,refresh.count,false);
    require(unchanged.selected==chooseDisplayFrame(temporal,absolute),"disabled policy changed legacy latest-frame selection");
    temporal={{{1,60},absolute+1,101,true}};
    require(spAirDisplayPolicyB::decide(temporal,absolute,refresh.intervals,refresh.count,true).selected==temporal.size(),"a future frame was selected early");
    std::puts("display-link pending queue and bounded temporal assertions passed (CPU only)");
    return 0;
}
