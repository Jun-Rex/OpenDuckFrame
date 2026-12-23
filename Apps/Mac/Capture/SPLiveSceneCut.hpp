#pragma once

#include "SPFileSceneCut.hpp"

namespace sp {

// A flash mixes the image towards white, including its chroma. Estimate
// the mix from the darkest sample, which moves less than the mean on a
// pan. Require three quarters of the corrected palette to match, and
// avoid extrapolating through a fade with less than half the signal left.
inline bool spLiveSceneFlash(const SPFileSceneSignature &a, const SPFileSceneSignature &b, int white) {
    int headroomA = 0, headroomB = 0;
    for (int i = 0; i < a.count; ++i) {
        // A stationary subtitle backing or overlay does not brighten.
        if (a.cells[i].y == b.cells[i].y) continue;
        headroomA = std::max(headroomA, white - a.cells[i].y);
        headroomB = std::max(headroomB, white - b.cells[i].y);
    }
    const int high = std::max(headroomA, headroomB), low = std::min(headroomA, headroomB);
    if (low == high || 2*low < high) return false;
    const double gain = double(low) / high;
    const auto &darker = headroomA > headroomB ? a : b;
    const auto &brighter = headroomA > headroomB ? b : a;
    auto mix = [gain](int code, int target) {
        return uint8_t(std::lround(target + (code-target)*gain));
    };
    SPFileSceneSignature adjusted = darker;
    for (auto &p : adjusted.cells)
        p = {mix(p.y, white), mix(p.u, 128), mix(p.v, 128)};
    return 4 * spScenePaletteMoved(adjusted, brighter) <= a.count;
}

// Only run for a proposed extra cut. A pan or centred zoom can bring a
// different palette into view. Keep interpolating if aligning the grids
// removes at least a third of the difference in the overlapping picture.
inline bool spLiveSceneMotion(const SPFileSceneSignature &a, const SPFileSceneSignature &b) {
    constexpr int w = SPFileSceneSignature::columns, h = SPFileSceneSignature::rows;
    auto pan = [&](int dx, int dy) {
        int before = 0, after = 0, forward = 0, reverse = 0;
        for (int y = 0; y < h-dy; ++y) {
            for (int x = 0; x < w-dx; ++x) {
                const int i = y*w + x, j = i + dy*w + dx;
                before += a.cells[i].distance(b.cells[i]);
                after += a.cells[j].distance(b.cells[j]);
                forward += a.cells[i].distance(b.cells[j]);
                reverse += a.cells[j].distance(b.cells[i]);
            }
        }
        // A static border alone must not count as an improvement.
        return 3 * std::min(forward, reverse) < 2 * std::min(before, after);
    };
    for (int dx = 1; dx <= w/2; ++dx) if (pan(dx, 0)) return true;
    for (int dy = 1; dy <= h/2; ++dy) if (pan(0, dy)) return true;

    for (int zoom : {125, 150, 200}) {
        auto centred = [zoom](int i, int size) {
            return ((2*i + 1)*100 + size*(zoom-100)) / (2*zoom);
        };
        int original = 0, in = 0, out = 0;
        for (int y = 0; y < h; ++y) {
            for (int x = 0; x < w; ++x) {
                const int i = y*w + x, j = centred(y, h)*w + centred(x, w);
                original += a.cells[i].distance(b.cells[i]);
                in += a.cells[j].distance(b.cells[i]);
                out += a.cells[i].distance(b.cells[j]);
            }
        }
        if (3 * std::min(in, out) < 2 * original) return true;
    }
    return false;
}

// A change of sampling area (for example, the player controls appearing)
// isn't evidence of a cut. Compare only like-for-like video samples.
struct SPLiveVideoScene {
    SPFileSceneSignature signature;
    size_t inset = 0;
    int white = 235;
    int change = -1;  // changeFrom the frame before this one, for spSceneJump

    bool comparable(const SPLiveVideoScene &previous) const { return inset == previous.inset && white == previous.white; }
    int changeFrom(const SPLiveVideoScene &previous) const {
        return comparable(previous) ? spSceneDistance(previous.signature, signature) : -1;
    }

    bool cutFrom(const SPLiveVideoScene &previous) const {
        return comparable(previous) &&
               (spSceneJump(previous.signature, signature, previous.change) ||
                spFileSceneCut(previous.signature, signature)) &&
               !spLiveSceneFlash(previous.signature, signature, white) &&
               !spLiveSceneMotion(previous.signature, signature);
    }
};

// Probe both black bands together. Stop at the narrower edge and keep the
// grid chroma-aligned. A dark centre is ambiguous, so use the whole frame.
inline size_t spLiveLetterboxInset(const uint8_t *y, size_t pitch, size_t width,
                                   size_t height, int black) {
    auto dark = [&](size_t row) {
        const auto *top = y + row * pitch;
        const auto *bottom = y + (height - 1 - row) * pitch;
        for (int i = 0; i < 8; ++i) {
            const size_t x = (2*i + 1) * width / 16;
            if (top[x] > black || bottom[x] > black) return false;
        }
        return true;
    };
    size_t lo = 0, hi = height / 4;
    if (!dark(lo) || dark(hi)) return 0;
    while (hi - lo > 1) {
        const size_t mid = (lo + hi) / 2;
        if (dark(mid)) lo = mid;
        else hi = mid;
    }
    return hi & ~size_t{1};
}

// Called inside the live luma sampler's existing read lock.
inline SPLiveVideoScene spLiveVideoSceneLocked(CVPixelBufferRef frame) {
    const OSType format = CVPixelBufferGetPixelFormatType(frame);
    if ((format != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange &&
         format != kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) ||
        CVPixelBufferGetPlaneCount(frame) != 2) return {};
    const auto *y = static_cast<const uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(frame, 0));
    const size_t width = CVPixelBufferGetWidthOfPlane(frame, 0);
    const size_t height = CVPixelBufferGetHeightOfPlane(frame, 0);
    if (!y || !width || !height) return {};
    const bool limited = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    const auto inset = spLiveLetterboxInset(y, CVPixelBufferGetBytesPerRowOfPlane(frame, 0),
                                            width, height, limited ? 20 : 4);
    return {spSceneSignatureLocked(frame, inset), inset, limited ? 235 : 255};
}

} // namespace sp
