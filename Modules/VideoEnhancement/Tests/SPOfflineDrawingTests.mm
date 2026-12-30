#import "../Offline/SPOfflineDrawing.hpp"
#include <algorithm>
#include <cassert>
#include <cstdio>
using namespace sp::offline;

int main() {
    // The two-pixel border is outside the clean aperture. Each final tile is
    // only two pixels wide or high, so it has just one chroma column or row.
    const CGRect crop = CGRectMake(2, 2, 26, 26);
    auto picture = [] {
        CVPixelBufferRef frame = nullptr;
        assert(!CVPixelBufferCreate(nullptr, 30, 30, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, nullptr, &frame));
        return frame;
    };
    auto first = picture(), next = picture();
    auto fill = [](CVPixelBufferRef frame, int code) {
        assert(!CVPixelBufferLockBaseAddress(frame, 0));
        for (int plane = 0; plane < 2; ++plane) {
            auto p = static_cast<uint16_t *>(CVPixelBufferGetBaseAddressOfPlane(frame, plane));
            auto stride = CVPixelBufferGetBytesPerRowOfPlane(frame, plane) / 2;
            std::fill_n(p, stride * CVPixelBufferGetHeightOfPlane(frame, plane), code << 6);
        }
        CVPixelBufferUnlockBaseAddress(frame, 0);
    };
    fill(first, 512);
    fill(next, 512 + 15);
    assert(sameDrawing(first, next, crop)); // small changes from compression
    for (int channel : {1, 2, 0}) {
        const int plane = channel != 0;
        auto patch = [&](int x, int y, int side) {
            fill(next, 512);
            assert(!CVPixelBufferLockBaseAddress(next, 0));
            auto p = static_cast<uint16_t *>(CVPixelBufferGetBaseAddressOfPlane(next, plane));
            auto stride = CVPixelBufferGetBytesPerRowOfPlane(next, plane) / 2;
            for (int j = y; j < y + side; j += 1 + plane)
                for (int i = x; i < x + side; i += 1 + plane)
                    p[(j >> plane) * stride + i + (channel == 2)] = 640 << 6;
            CVPixelBufferUnlockBaseAddress(next, 0);
            return sameDrawing(first, next, crop);
        };
        assert(!patch(10, 10, 8));
        assert(!patch(26, 26, 2));
        assert(patch(28, 28, 2));
    }
    CVPixelBufferRelease(first);
    CVPixelBufferRelease(next);
    puts("P010 drawing comparison passed.");
}
