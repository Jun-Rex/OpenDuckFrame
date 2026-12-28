#pragma once

// File providers bypass the FRC motion probe. Sample a small, fixed grid of
// original NV12 or P010 pixels once per decoded frame, without retaining its surface.
#include <CoreVideo/CoreVideo.h>
#include <algorithm>
#include <cmath>
#include <cstdint>

namespace sp {
struct SPFileSceneSignature {
    static constexpr int columns = 24, rows = 14, count = columns * rows;
    struct Cell {
        uint8_t y, u, v;
        int distance(const Cell &q) const {
            return std::abs(y-q.y) + std::abs(u-q.u) + std::abs(v-q.v);
        }
        // 32-code buckets, with neutral chroma inside a bucket, not on its edge.
        int bucket(int offset) const {
            return std::clamp(y + offset, 0, 255) / 32 + 8 * ((u + 16) / 32 + 9 * ((v + 16) / 32));
        }
    };
    Cell cells[count]{};
    bool valid = false;
};

// The caller owns the pixel buffer read lock. inset is the even number of luma
// rows omitted at each edge for analysis only, never for the output.
inline SPFileSceneSignature spSceneSignatureLocked(CVPixelBufferRef frame, size_t inset) {
    SPFileSceneSignature s;
    const size_t width = CVPixelBufferGetWidthOfPlane(frame, 0) / 2;
    const size_t rows = CVPixelBufferGetHeightOfPlane(frame, 0) / 2;
    if (width < s.columns || inset > rows || rows - inset < s.rows) return s;
    const size_t height = rows - inset;
    const auto *luma = static_cast<const uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(frame, 0));
    const auto *color = static_cast<const uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(frame, 1));
    const size_t yPitch = CVPixelBufferGetBytesPerRowOfPlane(frame, 0);
    const size_t uvPitch = CVPixelBufferGetBytesPerRowOfPlane(frame, 1);
    const OSType fmt = CVPixelBufferGetPixelFormatType(frame);
    const size_t step = (fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                         fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange) ? 2 : 1;
    if (luma && color && yPitch >= width*2*step && uvPitch >= width*2*step) {
        // P010 holds the same eight most significant bits in the high byte.
        luma += step-1; color += step-1;
        for (int j = 0; j < s.rows; ++j) {
            for (int i = 0; i < s.columns; ++i) {
                // Stagger samples with a fixed golden-ratio hash to reduce
                // aliasing on repeated edges. Compare the same points over time.
                const uint32_t phase = (j*s.columns + i + 1) * 0x9e3779b9u;
                const size_t y = inset/2 + (j*256 + ((phase >> 16) & 255)) * height / (256*s.rows);
                const size_t x = step * 2 * ((i*256 + (phase >> 24)) * width / (256*s.columns));
                const uint8_t *top = luma + 2*y*yPitch, *bottom = top + yPitch;
                const uint8_t *uv = color + y*uvPitch;
                const int sum = top[x] + top[x+step] + bottom[x] + bottom[x+step];
                s.cells[j*s.columns+i] = {uint8_t((sum + 2) / 4), uv[x], uv[x+step]};
            }
        }
        s.valid = true;
    }
    return s;
}

inline SPFileSceneSignature spFileSceneSignature(CVPixelBufferRef frame) {
    const OSType format = CVPixelBufferGetPixelFormatType(frame);
    if ((format != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange &&
         format != kCVPixelFormatType_420YpCbCr8BiPlanarFullRange &&
         format != kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange &&
         format != kCVPixelFormatType_420YpCbCr10BiPlanarFullRange) ||
        CVPixelBufferGetPlaneCount(frame) != 2 ||
        CVPixelBufferLockBaseAddress(frame, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return {};
    const auto s = spSceneSignatureLocked(frame, 0);
    CVPixelBufferUnlockBaseAddress(frame, kCVPixelBufferLock_ReadOnly);
    return s;
}

// Number of samples that cannot be matched in the other colour histogram.
inline int spScenePaletteMoved(const SPFileSceneSignature &a, const SPFileSceneSignature &b,
                               int offsetA = 0, int offsetB = 0) {
    int16_t bins[8 * 9 * 9]{};
    for (int i = 0; i < a.count; ++i) {
        ++bins[a.cells[i].bucket(offsetA)];
        --bins[b.cells[i].bucket(offsetB)];
    }
    int moved = 0;
    for (int delta : bins) if (delta > 0) moved += delta;
    return moved;
}

inline bool spFileSceneCut(const SPFileSceneSignature &a, const SPFileSceneSignature &b) {
    if (!a.valid || !b.valid) return false;
    constexpr int n = SPFileSceneSignature::count;
    int changed = 0, distance = 0;
    for (int i = 0; i < n; ++i) {
        const int d = a.cells[i].distance(b.cells[i]);
        changed += d >= 32;
        distance += d;
    }
    // Local motion, subtitles and noise shouldn't pay for the second pass.
    if (changed * 2 < n || distance < 40*n) return false;

    int x = 0, y = 0, xx = 0, yy = 0, xy = 0;
    for (int i = 0; i < n; ++i) {
        const auto p = a.cells[i], q = b.cells[i];
        x += p.y; y += q.y;
        xx += p.y*p.y; yy += q.y*q.y; xy += p.y*q.y;
    }
    // A flash generally preserves scene structure, even when brightness jumps.
    // Avoid classifying dark noise and near-uniform fades as a hard cut.
    const double vx = double(n)*xx - double(x)*x, vy = double(n)*yy - double(y)*y;
    if (x < 40*n && y < 40*n) return false;
    if (vx < 25*n*n || vy < 25*n*n) {
        // Flat animation cards can cut between opposite hues at unchanged
        // brightness. Require strong opposing mean chroma (neutral is 128)
        // in both pictures. A flash or a fade to gray should still pass.
        if (vx >= 25*n*n || vy >= 25*n*n || std::abs(x-y) > 8*n) return false;
        int64_t au = 0, av = 0, bu = 0, bv = 0;
        for (int i = 0; i < n; ++i) {
            au += a.cells[i].u - 128; av += a.cells[i].v - 128;
            bu += b.cells[i].u - 128; bv += b.cells[i].v - 128;
        }
        return au*bu + av*bv < -40LL * 40 * n * n;
    }
    if (double(n)*xy - double(x)*y >= 0.4 * std::sqrt(vx * vy)) return false;

    // Pans preserve the color mix. A flash during a pan can obscure that
    // match until the darker distribution is shifted to the brighter one.
    if (spScenePaletteMoved(a, b) < n/3) return false;
    // A clipped highlight changes the mean more than the median.
    auto median = [](const SPFileSceneSignature &s) {
        uint8_t levels[n];
        for (int i = 0; i < n; ++i) levels[i] = s.cells[i].y;
        std::nth_element(levels, levels + n/2, levels + n);
        return levels[n/2];
    };
    const int shift = median(b) - median(a);
    return !shift || spScenePaletteMoved(a, b, std::max(shift, 0), std::max(-shift, 0)) >= n/3;
}

// Negative when there is no pair to compare.
inline int spSceneDistance(const SPFileSceneSignature &a, const SPFileSceneSignature &b) {
    if (!a.valid || !b.valid) return -1;
    int distance = 0;
    for (int i = 0; i < a.count; ++i) distance += a.cells[i].distance(b.cells[i]);
    return distance;
}

// A cut between two shots of the same scene keeps the color mix, which looks
// like a pan to the classifier above, and a cut to black has no structure to
// compare. Both still stand out from the change just before them (previous,
// from spSceneDistance). In sustained motion they don't, and the first pair of
// a sequence has nothing to stand out from.
inline bool spSceneJump(const SPFileSceneSignature &a, const SPFileSceneSignature &b, int previous) {
    constexpr int n = SPFileSceneSignature::count;
    if (!a.valid || !b.valid || previous < 0) return false;
    int changed = 0, distance = 0, x = 0, y = 0, xx = 0, yy = 0, xy = 0;
    for (int i = 0; i < n; ++i) {
        const auto p = a.cells[i], q = b.cells[i];
        const int d = p.distance(q);
        changed += d >= 32;
        distance += d;
        x += p.y; y += q.y;
        xx += p.y*p.y; yy += q.y*q.y; xy += p.y*q.y;
    }
    if (changed * 2 < n || distance < 40*n || distance < 2*previous) return false;
    const double vx = double(n)*xx - double(x)*x, vy = double(n)*yy - double(y)*y;
    if (vx < 25*n*n && vy < 25*n*n) return false;  // two flat pictures, e.g. a flash
    return double(n)*xy - double(x)*y <= 0.6 * std::sqrt(vx * vy);
}

// Consecutive decoded frames of one movie. Call push once per frame in
// display order. It returns true when a new shot starts at that frame.
class SPFileSceneTracker {
public:
    bool push(const SPFileSceneSignature &next) {
        const bool cut = spSceneJump(_last, next, _distance) || spFileSceneCut(_last, next);
        _distance = spSceneDistance(_last, next);
        _last = next;
        return cut;
    }

private:
    SPFileSceneSignature _last;
    int _distance = -1;
};
} // namespace sp
