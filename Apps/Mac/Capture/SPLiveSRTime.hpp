#pragma once
#include "SPRateSchedule.hpp"
#include <CoreMedia/CMTime.h>

namespace sp {
// A quarter phase between two nanosecond captures can require a 4 GHz
// denominator. Round only the CMTime supplied to SR, never the scheduling PTS.
inline CMTime liveSRTime(SPRational pts) {
    if (pts.den <= 0) return kCMTimeInvalid;
    if (pts.den <= INT32_MAX) return CMTimeMake(pts.num, (int32_t)pts.den);
    constexpr int32_t ns = 1000000000;
    const __int128 scaled = (__int128)pts.num * ns;
    const __int128 rounded = (scaled + (scaled < 0 ? -pts.den / 2 : pts.den / 2)) / pts.den;
    int64_t value;
    return spFit64(rounded, value) ? CMTimeMake(value, ns) : kCMTimeInvalid;
}
}
