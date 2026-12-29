#pragma once
#import <Accelerate/Accelerate.h>
#import <CoreVideo/CoreVideo.h>
#include <algorithm>
#include <cmath>
#include <vector>

#include <arm_neon.h>
#include <dispatch/dispatch.h>
namespace sp {
// Common fitted case. Match the divisor-16 vImage kernel exactly,
// including nearest rounding, saturation and the extended boundary.
inline void restoreFittedLuma(vImage_Buffer luma, const uint8_t *src) {
    const size_t w=luma.width, h=luma.height;
    auto row=^(size_t y) {
        const auto *b=src+y*w, *a=y?b-w:b, *c=y+1<h?b+w:b;
        auto *dest=static_cast<uint8_t *>(luma.data)+y*luma.rowBytes;
        auto edge=[&](size_t x) {
            size_t l=x?x-1:0,r=std::min(x+1,w-1);
            int value=28*b[x]-a[l]-a[r]-c[l]-c[r]-2*(a[x]+c[x]+b[l]+b[r]);
            dest[x]=uint8_t(std::clamp((value+8)>>4,0,255));
        };
        edge(0);
        size_t x=1;
        for (;x+8<w;x+=8) {
            auto u=vaddl_u8(vld1_u8(a+x-1),vld1_u8(c+x-1));
            auto v=vaddl_u8(vld1_u8(a+x+1),vld1_u8(c+x+1));
            auto vertical=vaddl_u8(vld1_u8(a+x),vld1_u8(c+x));
            auto horizontal=vaddl_u8(vld1_u8(b+x-1),vld1_u8(b+x+1));
            auto sum=vaddq_u16(vaddq_u16(u,v),vshlq_n_u16(vaddq_u16(vertical,horizontal),1));
            auto mid=vmull_u8(vld1_u8(b+x),vdup_n_u8(28));
            auto diff=vreinterpretq_s16_u16(vsubq_u16(mid,sum));
            vst1_u8(dest+x,vqrshrun_n_s16(diff,4));
        }
        for(;x<w;++x) edge(x);
    };
    dispatch_apply(4,DISPATCH_APPLY_AUTO,^(size_t i){
        for (size_t y=i*h/4;y<(i+1)*h/4;++y)row(y);
    });
}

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
    bool ok = vImageCopyBuffer(&luma, &copy, 1, kvImageNoFlags) == kvImageNoError;
    if (ok && divisor==16 && width*height>=(1u<<20)) restoreFittedLuma(luma,scratch.data());
    else if (ok) ok = vImageConvolve_Planar8(&copy, &luma, NULL, 0, 0, kernel, 3, 3, divisor, 0, kvImageEdgeExtend) == kvImageNoError;
    CVPixelBufferUnlockBaseAddress(generated, 0);
    return ok;
}
}
