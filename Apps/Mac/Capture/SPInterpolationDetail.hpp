#pragma once
#import <Accelerate/Accelerate.h>
#import <CoreVideo/CoreVideo.h>
#include <algorithm>
#include <cmath>
#include <vector>

namespace sp {
// Interpolation softens moving detail, so generated pictures would alternate with sharper
// originals. Add back what a small blur removes, more when inference ran at a smaller size.
// This runs before the repairs below, which copy original pixels and need no help.
inline bool restoreLumaDetail(CVPixelBufferRef generated, int inferenceWidth, std::vector<uint8_t> &scratch) {
    if (inferenceWidth <= 0 || CVPixelBufferLockBaseAddress(generated, 0) != kCVReturnSuccess) return false;
    const size_t width = CVPixelBufferGetWidthOfPlane(generated, 0), height = CVPixelBufferGetHeightOfPlane(generated, 0);
    vImage_Buffer luma = {CVPixelBufferGetBaseAddressOfPlane(generated, 0), height, width, CVPixelBufferGetBytesPerRowOfPlane(generated, 0)};
    scratch.resize(width * height);
    vImage_Buffer copy = {scratch.data(), height, width, width};
    const double reduction = double(width) / inferenceWidth;
    // Strength 16 / divisor: 0.4 at the original size.
    const int divisor = std::max(16, (int)lround(40 / (reduction * reduction)));
    const int16_t kernel[9] = {-1, -2, -1, -2, (int16_t)(divisor + 12), -2, -1, -2, -1};
    const bool ok = vImageCopyBuffer(&luma, &copy, 1, kvImageNoFlags) == kvImageNoError &&
        vImageConvolve_Planar8(&copy, &luma, NULL, 0, 0, kernel, 3, 3, divisor, 0, kvImageEdgeExtend) == kvImageNoError;
    CVPixelBufferUnlockBaseAddress(generated, 0);
    return ok;
}
}
