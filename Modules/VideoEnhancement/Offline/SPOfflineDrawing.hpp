#pragma once
#import <CoreVideo/CoreVideo.h>
#include "../SPFileSceneCut.hpp"
#include <algorithm>
#include <cstdlib>
#include <cstring>

namespace sp::offline {
// The same points in every picture, without looking for black bars. An authored crop has its own fixed region.
inline sp::SPFileSceneSignature fixedSignature(CVPixelBufferRef picture) {
    sp::SPFileSceneSignature s;
    if (CVPixelBufferLockBaseAddress(picture, kCVPixelBufferLock_ReadOnly)) return s;
    s = sp::spSceneSignatureLocked(picture, 0);
    CVPixelBufferUnlockBaseAddress(picture, kCVPixelBufferLock_ReadOnly);
    return s;
}

// Cleaning keeps a picture as bright as it was. A system filter can report success and hand back an empty
// picture, which must not end up in the movie. Eight is the distance in 8-bit codes; real cleaning stays
// below one. Codes outside video range don't count.
inline bool changedBrightness(const sp::SPFileSceneSignature &before, const sp::SPFileSceneSignature &after) {
    auto luma = [](const sp::SPFileSceneSignature::Cell &cell) { return std::clamp<int>(cell.y, 16, 235); };
    int sum = 0;
    for (int i = 0; i < before.count; ++i) sum += luma(before.cells[i]) - luma(after.cells[i]);
    return !before.valid || !after.valid || std::abs(sum) > 8 * before.count;
}

template<int plane>
inline bool sameDrawingPlane(CVPixelBufferRef a, CVPixelBufferRef b, CGRect area) {
    constexpr int block = 8, limit = 24 * 4; // per 10-bit sample
    // In P010 two adjacent words are either two luma values or one Cb/Cr pair.
    // The even clean aperture spans the same number of words on both planes.
    const int left = area.origin.x, right = left + area.size.width;
    constexpr int subsample = plane == 0 ? 1 : 2;
    const int top = area.origin.y / subsample, bottom = top + area.size.height / subsample;
    const size_t strideA = CVPixelBufferGetBytesPerRowOfPlane(a, plane) / 2;
    const size_t strideB = CVPixelBufferGetBytesPerRowOfPlane(b, plane) / 2;
    auto pa = static_cast<const uint16_t *>(CVPixelBufferGetBaseAddressOfPlane(a, plane));
    auto pb = static_cast<const uint16_t *>(CVPixelBufferGetBaseAddressOfPlane(b, plane));
    if (!pa || !pb) return false;
    auto changed = [&](int x, int y, int width, int rows) {
        int yOrCb = 0, cr = 0;
        for (int j = 0; j < rows; ++j) {
            const auto u = pa + (y + j) * strideA + x, v = pb + (y + j) * strideB + x;
            for (int i = 0; i < width; i += subsample) {
                yOrCb += std::abs((u[i] >> 6) - (v[i] >> 6));
                if constexpr (plane == 1) cr += std::abs((u[i + 1] >> 6) - (v[i + 1] >> 6));
            }
        }
        // A flash may change just one chroma component, with no luma change.
        const int delta = std::max(yOrCb, cr);
        return delta >= limit * rows * (width / subsample);
    };
    constexpr int height = block / subsample;
    for (int y = top; y < bottom; y += height) {
        for (int x = left; x < right; x += block) {
            // Keep full tiles constant-sized for vectorization and clip the last row and column.
            if (x + block <= right && y + height <= bottom) {
                if (changed(x, y, block, height)) return false;
            } else if (changed(x, y, std::min(block, right - x), std::min(height, bottom - y))) return false;
        }
    }
    return true;
}

template<class Compare>
inline bool comparePictures(CVPixelBufferRef a, CVPixelBufferRef b, Compare compare) {
    if (CVPixelBufferLockBaseAddress(a, kCVPixelBufferLock_ReadOnly)) return false;
    if (CVPixelBufferLockBaseAddress(b, kCVPixelBufferLock_ReadOnly)) {
        CVPixelBufferUnlockBaseAddress(a, kCVPixelBufferLock_ReadOnly);
        return false;
    }
    const bool same = compare();
    CVPixelBufferUnlockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferUnlockBaseAddress(a, kCVPixelBufferLock_ReadOnly);
    return same;
}

// Even identical inputs pay for interpolation and get sharpened only on the intervening
// pictures. Compare every channel of the two converted RGBA-half inputs, excluding padding.
inline bool identicalInputs(CVPixelBufferRef a, CVPixelBufferRef b) {
    return comparePictures(a, b, [&] {
        const auto p = static_cast<const uint8_t *>(CVPixelBufferGetBaseAddress(a));
        const auto q = static_cast<const uint8_t *>(CVPixelBufferGetBaseAddress(b));
        if (!p || !q) return false;
        const auto sa = CVPixelBufferGetBytesPerRow(a), sb = CVPixelBufferGetBytesPerRow(b);
        const auto bytes = CVPixelBufferGetWidth(a) * 8, rows = CVPixelBufferGetHeight(a);
        auto equal = [&](size_t y) { return !std::memcmp(p + y * sa, q + y * sb, bytes); };
        // Reject motion quickly even with letterbox bars or a still background.
        if (!equal(rows / 2) || !equal(rows - 1)) return false;
        for (size_t y = 0; y < rows; y += 32) if (!equal(y)) return false;
        for (size_t y = 0; y < rows; ++y) if (!equal(y)) return false;
        return true;
    });
}

// Hand-drawn animation shows one drawing for two or three pictures. Compression makes the
// repeats differ slightly, while a moved line changes a small block a lot, however short it is.
// On clips compressed from clean to 320 kb/s, repeats stay under 24 levels of 255 in every
// 8x8 block and moved lines go over it. Slow drifts can stay under too. They are merged for
// a few pictures, and the pictures between are then generated along the same path.
inline bool sameDrawing(CVPixelBufferRef a, CVPixelBufferRef b, CGRect area) {
    return comparePictures(a, b, [&] {
        return sameDrawingPlane<0>(a, b, area) && sameDrawingPlane<1>(a, b, area);
    });
}
}
