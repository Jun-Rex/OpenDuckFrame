#pragma once

#include <CoreVideo/CoreVideo.h>
#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>

namespace sp {

// A forecast from A-B can still be queued when C arrives. Check the scene
// displacement from B to C against the global pan measured from A to B.
// Borrow the two original captures for this call only. Never wait for C.
inline bool gameTurnContradicted(CVPixelBufferRef previous, CVPixelBufferRef current,
                                 double dx, double dy) {
    const double span = std::max(std::abs(dx), std::abs(dy));
    if (!previous || !current || previous == current || !std::isfinite(dx) || !std::isfinite(dy) ||
        span < 3 || span > 64) return false;
    const auto format = CVPixelBufferGetPixelFormatType(previous);
    const bool bgra = format == kCVPixelFormatType_32BGRA;
    if (!bgra && format != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange &&
        format != kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) return false;
    const size_t w = CVPixelBufferGetWidth(previous), h = CVPixelBufferGetHeight(previous);
    // Only extend the search for a fast pan. Preserve the old sampling
    // density and bounded cost on smaller captures and ordinary turns.
    const int radius = span > 32 ? 64 : 32;
    const size_t minimum = size_t(2 * radius + 32);
    if (w < minimum || h < minimum || w != CVPixelBufferGetWidth(current) ||
        h != CVPixelBufferGetHeight(current) || format != CVPixelBufferGetPixelFormatType(current)) return false;

    auto lock = [](CVPixelBufferRef b) { return CVPixelBufferLockBaseAddress(b, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess; };
    auto unlock = [](CVPixelBufferRef b) { CVPixelBufferUnlockBaseAddress(b, kCVPixelBufferLock_ReadOnly); };
    if (!lock(previous)) return false;
    if (!lock(current)) { unlock(previous); return false; }
    auto base = [=](CVPixelBufferRef b) {
        return static_cast<const uint8_t *>(bgra ? CVPixelBufferGetBaseAddress(b) : CVPixelBufferGetBaseAddressOfPlane(b,0));
    };
    auto stride = [=](CVPixelBufferRef b) -> ptrdiff_t {
        return bgra ? CVPixelBufferGetBytesPerRow(b) : CVPixelBufferGetBytesPerRowOfPlane(b,0);
    };
    auto luma = [=](const uint8_t *p) { return bgra ? (19*p[0]+183*p[1]+54*p[2]) >> 8 : int(*p); };
    const auto a = base(previous), b = base(current);
    const auto s = stride(previous), t = stride(current);
    if (!a || !b) { unlock(current); unlock(previous); return false; }

    constexpr int count = 64;
    const int step = bgra ? 4 : 1;
    int reference[count];
    const uint8_t *samples[count];
    for (int i=0; i<count; ++i) {
        const auto x = (radius + (2*(i%8)+1)*(w-2*radius)/16)*step;
        const auto y = radius + (2*(i/8)+1)*(h-2*radius)/16;
        reference[i] = luma(a + y*s + x);
        samples[i] = b + y*t + x;
    }
    auto support = [&](int x, int y) {
        const auto delta = y*t + x*step;
        // A broadly supported offset can be a moderate exposure shift.
        // Require agreement to within two luma codes on either side.
        int votes[49] = {};
        for (int i=0; i<count; ++i) {
            const unsigned index = luma(samples[i] + delta) - reference[i] + 24;
            if (index < 49) ++votes[index];
        }
        int best = 0, sum = votes[0] + votes[1] + votes[2] + votes[3];
        for (int i=4; i<49; ++i) {
            sum += votes[i];
            best = std::max(best,sum);
            sum -= votes[i-4];
        }
        return best;
    };
    auto contradicted = [&] {
        // A strong match at the old velocity ends the common case.
        int same = support(std::lround(dx), std::lround(dy));
        if (same >= 48) return false;
        const int still = support(0,0);
        int other = still;
        // Speed changes along the old direction are not turns. Check the
        // full range of integer speeds before acting on a competing match.
        for (int speed=1; speed<=radius; ++speed) {
            const int x = std::lround(dx*speed/span), y = std::lround(dy*speed/span);
            same = std::max(same,support(x,y));
            if (same > 54) return false;
            other = std::max({other,support(-x,-y),support(-y,x),support(y,-x)});
        }
        // Require five eighths of the grid and a quarter-grid lead over
        // any plausible pan in the original direction.
        // A near-perfect still (at least 58 of 64) may also match the
        // one-pixel shift inside broad surfaces. Keep a ten-vote margin.
        const int needed = std::max(40,same+16);
        if (other >= needed || (still >= 58 && still >= same+10)) return true;
        // Sample either side of the normal. Normalize after rotation so
        // each dominant-axis displacement is checked exactly once per ray.
        for (double tilt : {-.125,.125,-.25,.25}) {
            const double u=dx+tilt*dy, v=dy-tilt*dx;
            const double maxShift=std::max(std::abs(u),std::abs(v));
            for (int speed=3; speed<=radius; ++speed) {
                const int x = std::lround(u*speed/maxShift);
                const int y = std::lround(v*speed/maxShift);
                if (support(-y,x)>=needed || support(y,-x)>=needed) return true;
            }
        }
        return false;
    };
    const bool result = contradicted();
    unlock(current);
    unlock(previous);
    return result;
}

} // namespace sp
