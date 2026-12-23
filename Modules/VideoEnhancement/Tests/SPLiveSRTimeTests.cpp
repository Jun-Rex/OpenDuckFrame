#include "SPLiveSRTime.hpp"
#include <cassert>
#include <cstdio>

using namespace sp;

static void check(SPRational source, int64_t value, int32_t timescale) {
    const CMTime t = liveSRTime(source);
    assert(CMTIME_IS_NUMERIC(t) && t.value == value && t.timescale == timescale);
}

int main() {
    // Real 60 Hz capture timestamps. The first and third X4 phases cannot
    // be represented exactly as CMTime, but all four must be sent in order.
    SPRateRequest request;
    request.multiplier = 4;
    SPRateScheduler scheduler;
    scheduler.reset(request, 1, {1, 2});
    scheduler.push({spMake(4000000000, 1000000000), 1, 1});
    const auto result = scheduler.push({spMake(4016666667, 1000000000), 2, 1});
    assert(result.events.size() == 4);
    const auto &e = result.events;
    check(e[0].pts, 4004166667, 1000000000);
    check(e[1].pts, 8016666667, 2000000000);
    check(e[2].pts, 4012500000, 1000000000);
    check(e[3].pts, 4016666667, 1000000000);
    assert(e[0].pts.den == 4000000000 && e[2].pts.den == 4000000000);
    for (size_t i = 1; i < e.size(); ++i)
        assert(CMTimeCompare(liveSRTime(e[i-1].pts), liveSRTime(e[i].pts)) < 0);

    check({1001, 30000}, 1001, 30000);
    check({INT64_MAX, INT32_MAX}, INT64_MAX, INT32_MAX);
    check({2, 4000000000}, 1, 1000000000);
    check({-2, 4000000000}, -1, 1000000000);
    check({-1, 4000000000}, 0, 1000000000);
    check({INT64_MIN, 2147483648}, -4294967296000000000LL, 1000000000);
    check({INT64_MAX, 2147483648}, 4294967296000000000LL, 1000000000);
    assert(!CMTIME_IS_VALID(liveSRTime({1, 0})));
    assert(!CMTIME_IS_VALID(liveSRTime({1, -1})));
    std::puts("PASS live SR X4 nanosecond capture, exact PTS, rounding and bounds");
}
