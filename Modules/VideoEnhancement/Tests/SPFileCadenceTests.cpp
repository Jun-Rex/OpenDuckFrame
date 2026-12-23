#include "SPFileCadence.hpp"
#include <cstdio>
using namespace sp;
int main() {
    int errors = 0;
    auto check = [&](bool ok, const char *what) { if (!ok) { std::fprintf(stderr, "FAIL %s\n", what); ++errors; } };
    for (int multiplier : {2, 3, 4}) {
        SPFileCadence c; SPRateRequest r; r.kind = SPRateKind::Multiplier; r.multiplier = multiplier;
        check(c.reset(r, 1), "multiplier reset");
        auto a = c.push(0, 11, 1); auto b = c.push(40000, 12, 1);
        check(a.events.size() == 1 && b.events.size() == (size_t)multiplier, "multiplier count");
        for (int i = 1; i < multiplier && (size_t)(i-1) < b.events.size(); ++i) {
            const auto &e = b.events[i-1];
            check(e.action == SPScheduleAction::Interpolate && e.frameA == 11 && e.frameB == 12 &&
                  spCmp(e.phase, spMake(i, multiplier)) == 0 && e.ptsUs == (40000LL*i + multiplier/2)/multiplier,
                  "original pair, phase and PTS");
        }
    }
    SPFileCadence c; SPRateRequest fixed; fixed.kind = SPRateKind::FixedFPS; fixed.fps = spMake(60000,1001);
    check(c.reset(fixed, 7), "fixed reset");
    std::vector<SPFileCadenceEvent> all;
    for (int i = 0; i <= 24; ++i) {
        auto r = c.push((1000000LL*i + 12)/24, 100+i, 7);
        check(r.reject == SPScheduleReject::None, "fixed accepted");
        all.insert(all.end(), r.events.begin(), r.events.end());
    }
    check(all.size() == 60, "fixed 60000/1001 count in one second");
    for (size_t i = 0; i < all.size(); ++i)
        check(all[i].ptsUs == (int64_t)(((__int128)i*1001*1000000 + 30000)/60000), "fixed rational clock");

    // Compare each decoded pair to an independently rounded output grid. A tick
    // at B must be delivered with B even if the file ends before C arrives.
    auto checkGrid = [&](int source, int sourceDen, int target, int targetDen) {
        SPFileCadence clock;
        SPRateRequest rate;
        rate.kind = SPRateKind::FixedFPS;
        rate.fps = spMake(target, targetDen);
        if (!clock.reset(rate, 12)) return false;
        int64_t tick = 0, previous = -1;
        auto targetUs = [&]() { return (tick * 1000000 * targetDen + target / 2) / target; };
        for (int64_t i = 0; i <= 1800; ++i) {
            const int64_t now = (i * 1000000 * sourceDen + source / 2) / source;
            const uint64_t id = 500 + i;
            const auto r = clock.push(now, id, 12);
            if (r.reject != SPScheduleReject::None) return false;
            int phases = 0;
            for (const auto &e : r.events) {
                if (e.ptsUs != targetUs() || e.ptsUs <= previous || e.ptsUs > now) return false;
                if (e.ptsUs == now) {
                    if (e.action != SPScheduleAction::PresentSource || e.sourceIdentity != id ||
                        e.frameA != id || e.frameB != 0) return false;
                } else {
                    if (e.action != SPScheduleAction::Interpolate || e.frameA != id - 1 ||
                        e.frameB != id || ++phases > 3) return false;
                }
                ++tick;
            }
            if (targetUs() <= now) return false;
            previous = now;
        }
        return true;
    };
    check(checkGrid(24, 1, 60, 1), "24 to 60");
    check(checkGrid(25, 1, 60, 1), "25 to 60");
    check(checkGrid(30, 1, 90, 1), "30 to 90 within pair budget");
    check(checkGrid(60, 1, 60, 1), "60 to 60 source only");
    check(checkGrid(24000, 1001, 60000, 1001), "NTSC film to 59.94");
    check(checkGrid(30000, 1001, 60000, 1001), "NTSC 29.97 to 59.94");
    check(checkGrid(24000, 1001, 60, 1), "NTSC film to 60");
    check(checkGrid(24, 1, 60000, 1001), "24 to 59.94");

    SPFileCadence edge;
    SPRateRequest rate; rate.kind = SPRateKind::FixedFPS; rate.fps = spMake(60, 1);
    edge.reset(rate, 2); edge.push(0, 1, 2);
    edge.noteBoundary();
    auto jump = edge.push(33333, 2, 2);
    check(jump.events.size() == 2 && jump.events[0].skipReason == SPScheduleSkipReason::Boundary &&
          jump.events[1].action == SPScheduleAction::PresentSource && jump.events[1].sourceIdentity == 2,
          "boundary holds intermediate tick but includes the final rounded source");
    SPRateScheduler exact;
    exact.reset(rate, 2, spMake(1, 2));
    exact.push({spMake(0, 1), 1, 2});
    check(exact.push({spMake(33333, 1000000), 2, 2}).events.size() == 1,
          "the shared scheduler still compares exact timestamps by default");
    edge.reset(rate, 3); edge.push(1000000, 1, 3);
    auto gap = edge.push(1533333, 2, 3);
    check(gap.events.size() == 32 && gap.events.front().skipReason == SPScheduleSkipReason::Gap &&
          gap.events.back().action == SPScheduleAction::PresentSource && gap.events.back().ptsUs == 1533333,
          "a gap retains its holds and ends at the new source");
    rate.fps = spMake(128, 1);
    edge.reset(rate, 3); edge.push(-15625, 3, 3);
    auto negative = edge.push(-7813, 4, 3, true);
    check(negative.events.size() == 1 && negative.events[0].action == SPScheduleAction::PresentSource &&
          negative.events[0].ptsUs == -7813 && negative.events[0].sourceIdentity == 4, "negative half tick at cut");
    edge.reset(rate, 4); edge.push(0, 5, 4);
    check(edge.push(7812, 6, 4).events.empty(), "a one-microsecond difference is not a match");
    auto positive = edge.push(15625, 7, 4);
    check(positive.events.size() == 2 && positive.events[0].action == SPScheduleAction::Interpolate &&
          positive.events[0].ptsUs == 7813, "positive half tick stays inside the correct pair");

    auto stale = c.push(1041667, 125, 6); check(stale.reject == SPScheduleReject::GenerationMismatch, "old generation rejected");
    SPRateRequest x; x.multiplier = 2; check(c.reset(x, 8), "seek reset");
    c.push(3000000, 1, 8); auto cut = c.push(3040000, 2, 8, true);
    check(cut.events.size() == 2 && cut.events[0].action == SPScheduleAction::Hold && cut.events[0].skipReason == SPScheduleSkipReason::SceneCut, "cut holds source");
    c.noteBoundary(); auto boundary = c.push(3080000, 3, 8);
    check(boundary.events.size() == 2 && boundary.events[0].skipReason == SPScheduleSkipReason::Boundary, "boundary clears pair");
    c.cancel(); check(c.push(3120000, 4, 8).reject == SPScheduleReject::Cancelled, "cancel");
    std::printf("file cadence: %s (%d failures)\n", errors ? "FAIL" : "PASS", errors);
    return errors ? 1 : 0;
}
