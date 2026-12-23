#pragma once
#import <CoreVideo/CoreVideo.h>
#include <cstdlib>

namespace sp::offline {
// Hand-drawn animation shows one drawing for two or three pictures. Compression makes the
// repeats differ slightly, while a moved line changes a small block a lot, however short it is.
// On clips compressed from clean to 320 kb/s, repeats stay under 24 levels of 255 in every
// 8x8 block and moved lines go over it. Slow drifts can stay under too. They are merged for
// a few pictures, and the pictures between are then generated along the same path.
inline bool sameDrawing(CVPixelBufferRef a, CVPixelBufferRef b, CGRect area) {
    constexpr int block = 8, limit = 24 * 4 * block * block; // 10-bit codes
    if (CVPixelBufferLockBaseAddress(a, kCVPixelBufferLock_ReadOnly)) return false;
    if (CVPixelBufferLockBaseAddress(b, kCVPixelBufferLock_ReadOnly)) {
        CVPixelBufferUnlockBaseAddress(a, kCVPixelBufferLock_ReadOnly);
        return false;
    }
    const int left = area.origin.x, top = area.origin.y, columns = area.size.width / block, rows = area.size.height / block;
    const size_t strideA = CVPixelBufferGetBytesPerRowOfPlane(a, 0) / 2, strideB = CVPixelBufferGetBytesPerRowOfPlane(b, 0) / 2;
    auto pa = (const uint16_t *)CVPixelBufferGetBaseAddressOfPlane(a, 0) + top * strideA + left;
    auto pb = (const uint16_t *)CVPixelBufferGetBaseAddressOfPlane(b, 0) + top * strideB + left;
    bool same = pa && pb && columns && rows;
    for (int row = 0; same && row < rows; ++row, pa += block * strideA, pb += block * strideB)
        for (int column = 0; same && column < columns; ++column) {
            int sum = 0;
            for (int y = 0; y < block; ++y) {
                const uint16_t *u = pa + y * strideA + column * block, *v = pb + y * strideB + column * block;
                for (int x = 0; x < block; ++x) sum += std::abs((u[x] >> 6) - (v[x] >> 6));
            }
            same = sum < limit;
        }
    CVPixelBufferUnlockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferUnlockBaseAddress(a, kCVPixelBufferLock_ReadOnly);
    return same;
}
}
