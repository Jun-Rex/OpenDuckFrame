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
                spFileEighthPhase(event);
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

int main() {
    assert(spFileRateAllowed({120, 1}, 24000./1001));
    assert(!spFileRateAllowed({121, 1}, 24));
    assert(!spFilePairAllowed({120, 1}, 50000));
    SPFileDisplayBudget budget;
    FileInferenceBudget wait;
    SPRateRequest rate;
    rate.kind = SPRateKind::FixedFPS;
    rate.fps = {120, 1};
    budget.anchorUs = 12345678;
    budget.completed(wait, 50000, 41667, rate);
    assert(budget.divisor == 1);
    budget.completed(wait, 50000, 41667, rate);
    assert(budget.divisor == 2);
    for (int k = 0; k < 120; ++k)
        assert(budget.keep(budget.anchorUs + (1000000LL*k+60)/120, rate.fps) == (k%2 == 0));
    budget.completed(wait, 18000, 41667, rate);
    assert(budget.divisor == 2);
    budget.completed(wait, 50000, 41667, rate);
    budget.completed(wait, 50000, 41667, rate);
    assert(budget.divisor == 0);
    for (int hz : {60, 120}) for (int n : {24, 25, 30, 24000, 30000})
        grid(n, n > 1000 ? 1001 : 1, hz);
    puts("File display grids, eighths, seek and cuts passed");
}
