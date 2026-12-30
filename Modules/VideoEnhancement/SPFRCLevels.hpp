#pragma once
#include <CoreVideo/CoreVideo.h>
#include <simd/simd.h>
#include <algorithm>
#include <cmath>

// VideoToolbox's frame rate conversion evens out the brightness of the two pictures of a pair before looking
// for motion, and puts it back into the pictures it makes. While the GPU is busy, the first of those can get
// what belongs to the pair the session worked on before, and flashes. The cause is in the system: how the
// pictures are handed over makes no difference. Asked again, the session knows this pair and gets it right.
struct SPFRCLevels {
    simd_double3 mean = {}, spread = {}; // red, green and blue; spread is the standard deviation

    bool valid() const {
        // A NaN or infinity in any sampled half survives the per-channel sum.
        return std::isfinite(mean.x) && std::isfinite(mean.y) && std::isfinite(mean.z);
    }
};

struct SPFRCPairLevels {
    SPFRCLevels a, b; // nothing before a session's first pair

    SPFRCLevels at(double phase) const {
        return {simd_mix(a.mean, b.mean, phase), simd_mix(a.spread, b.spread, phase)};
    }
};

// About 130,000 pixels of a 64RGBAHalf picture, whatever its size.
inline SPFRCLevels spFRCLevels(CVPixelBufferRef picture) {
    const size_t width = CVPixelBufferGetWidth(picture), height = CVPixelBufferGetHeight(picture);
    const size_t step = std::max<size_t>(1, height / 270);
    simd_double3 mean = {}, power = {};
    size_t count = 0;
    if (CVPixelBufferLockBaseAddress(picture, kCVPixelBufferLock_ReadOnly)) return {{NAN, NAN, NAN}, {}};
    for (size_t y = 0; y < height; y += step) {
        auto row = (const simd_half4 *)((const char *)CVPixelBufferGetBaseAddress(picture) +
                                        y * CVPixelBufferGetBytesPerRow(picture));
        simd_float3 sum = {}, square = {};
        for (size_t x = 0; x < width; x += step, ++count) {
            const simd_float3 value = simd_float(row[x]).xyz;
            sum += value;
            square += value * value;
        }
        mean += simd_double(sum);
        power += simd_double(square);
    }
    CVPixelBufferUnlockBaseAddress(picture, kCVPixelBufferLock_ReadOnly);
    mean /= std::max<size_t>(1, count);
    power /= std::max<size_t>(1, count);
    return {mean, simd::sqrt(simd_max(power - mean * mean, 0))};
}

enum class SPFRCAction { accept, retry, fail };

// A successful callback can still carry non-finite RGB in the first destination.
// Encoding it clamps both chroma channels to their minimum and flashes green.
// Check all destinations again after the one random-access retry.
inline SPFRCAction spFRCCheck(const SPFRCLevels &made, double phase, const SPFRCPairLevels &pair,
                             const SPFRCPairLevels &previous, bool retried) {
    if (!made.valid()) return retried ? SPFRCAction::fail : SPFRCAction::retry;
    if (retried) return SPFRCAction::accept;
    const SPFRCLevels right = pair.at(phase), wrong = previous.at(phase);
    if (!right.valid() || !wrong.valid()) return SPFRCAction::accept;
    // The brightness is exactly the other one. The contrast is somewhere between the two.
    const simd_double3 between = simd_clamp(made.spread, simd_min(right.spread, wrong.spread),
                                            simd_max(right.spread, wrong.spread));
    const double off = simd_reduce_add(simd_abs(made.mean - right.mean) + simd_abs(made.spread - right.spread));
    const double left = simd_reduce_add(simd_abs(made.mean - wrong.mean) + simd_abs(made.spread - between));
    // In all three colors together, half a step of an 8-bit picture. Less doesn't show.
    return off - left > 0.002 ? SPFRCAction::retry : SPFRCAction::accept;
}
