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
               !spSceneMotion(previous.signature, signature);
    }
};

// Called inside the live luma sampler's existing read lock.
inline SPLiveVideoScene spLiveVideoSceneLocked(CVPixelBufferRef frame) {
    const OSType format = CVPixelBufferGetPixelFormatType(frame);
    if ((format != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange &&
         format != kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) ||
        CVPixelBufferGetPlaneCount(frame) != 2) return {};
    const bool limited = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    const auto inset = spSceneLetterboxInsetLocked(frame);
    return {spSceneSignatureLocked(frame, inset), inset, limited ? 235 : 255};
}

} // namespace sp
