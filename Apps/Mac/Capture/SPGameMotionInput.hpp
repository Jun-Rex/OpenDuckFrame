#pragma once

#include <CoreVideo/CoreVideo.h>
#include <algorithm>
#include <cstdint>
#include <dispatch/dispatch.h>
#include <vector>
#if defined(__aarch64__)
#include <arm_neon.h>
#endif

namespace sp::gameFit {

// The 3:2 fit maps two output centers to 1/4 and 7/4 in each
// three-pixel input group. The five weights sum to 16 and their
// first moment is 4. Reverse them for the second output. Apply the
// same filter to Cb and Cr separately; never mix adjacent channels.
#if defined(__aarch64__)
template<int shift = 0>
inline uint8x16_t sample(uint8x16_t a, uint8x16_t b, uint8x16_t c, uint8x16_t d, uint8x16_t e) {
    auto half = [](uint8x8_t a, uint8x8_t b, uint8x8_t c, uint8x8_t d, uint8x8_t e) {
        // The signed result is in [-510,4590], including the side lobes.
        auto n = vmull_u8(c,vdup_n_u8(10));
        n = vmlal_u8(n,b,vdup_n_u8(2-shift));
        n = vmlal_u8(n,d,vdup_n_u8(6+shift));
        return vqrshrun_n_s16(vreinterpretq_s16_u16(vsubq_u16(n,vaddl_u8(a,e))),4);
    };
    return vcombine_u8(half(vget_low_u8(a),vget_low_u8(b),vget_low_u8(c),vget_low_u8(d),vget_low_u8(e)),
                       half(vget_high_u8(a),vget_high_u8(b),vget_high_u8(c),vget_high_u8(d),vget_high_u8(e)));
}

template<bool uv, bool left>
inline void plane(const uint8_t *src, uint8_t *dst, size_t inPitch, size_t outPitch,
                  int height, int widthBytes, int first, int end, uint8_t *scratch) {
    constexpr int step = uv ? 2 : 1;
    // At left-sited chroma the centers are 1/8 of a chroma sample
    // earlier on the horizontal axis. The vertical phase is unchanged.
    constexpr int offset = uv && left ? 1 : 0;
    auto triples = [](const uint8_t *p) -> uint8x16x3_t {
        if constexpr (!uv) return vld3q_u8(p);
        auto v = vld3q_u16(reinterpret_cast<const uint16_t *>(p));
        return {vreinterpretq_u8_u16(v.val[0]),vreinterpretq_u8_u16(v.val[1]),vreinterpretq_u8_u16(v.val[2])};
    };
    auto horizontal = [&](uint8_t *row, uint8_t *output) {
        for (int k=0; k<step; ++k) {
            row[k-step] = row[k-2*step] = row[k];
            row[widthBytes+k] = row[widthBytes+k+step] = row[widthBytes+k-step];
        }
        for (int x=0; x<widthBytes/3; x+=16) {
            // The last vector may overlap its neighbor, but no read
            // or write reaches into the pixel buffer's row padding.
            int i = std::min(x,widthBytes/3-16);
            auto p = triples(row+i*3-step*2), q = triples(row+i*3), r = triples(row+i*3+step*2);
            auto l = sample<-offset>(p.val[0],p.val[1],q.val[0],q.val[1],q.val[2]);
            auto h = sample<offset>(r.val[2],r.val[1],q.val[2],q.val[1],q.val[0]);
            if constexpr (uv) {
                uint16x8x2_t pair = {vreinterpretq_u16_u8(l),vreinterpretq_u16_u8(h)};
                vst2q_u16(reinterpret_cast<uint16_t *>(output+i*2),pair);
            } else {
                uint8x16x2_t pair = {l,h};
                vst2q_u8(output+i*2,pair);
            }
        }
    };
    auto lo = scratch+4, hi = lo+widthBytes+8;
    for (int j=first; j<end; ++j) {
        auto row = [&](int offset) { return src + inPitch*std::clamp(j*3+offset,0,height-1); };
        for (int x=0; x<widthBytes; x+=16) {
            int i = std::min(x,widthBytes-16);
            auto a = vld1q_u8(row(0)+i), b = vld1q_u8(row(1)+i), c = vld1q_u8(row(2)+i);
            vst1q_u8(lo+i,sample(vld1q_u8(row(-2)+i),vld1q_u8(row(-1)+i),a,b,c));
            vst1q_u8(hi+i,sample(vld1q_u8(row(4)+i),vld1q_u8(row(3)+i),c,b,a));
        }
        horizontal(lo,dst+2*j*outPitch);
        horizontal(hi,dst+(2*j+1)*outPitch);
    }
}
#endif

// Only computes the private motion input. The originals and the
// full-resolution reconstruction stay at capture size.
inline bool resize(CVPixelBufferRef source, CVPixelBufferRef destination) {
#if defined(__aarch64__)
    if (!source || !destination) return false;
    const auto fmt = CVPixelBufferGetPixelFormatType(source);
    const size_t w = CVPixelBufferGetWidth(destination), h = CVPixelBufferGetHeight(destination);
    if ((fmt!=kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange &&
         fmt!=kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) ||
        CVPixelBufferGetPixelFormatType(destination)!=fmt || w<32 || !h || w%4 || h%4 ||
        CVPixelBufferGetWidth(source)*2!=w*3 || CVPixelBufferGetHeight(source)*2!=h*3) return false;
    const auto rect = CVImageBufferGetCleanRect(source);
    if (rect.origin.x || rect.origin.y || rect.size.width!=w*3/2 || rect.size.height!=h*3/2) return false;
    auto location = CVBufferCopyAttachment(source,kCVImageBufferChromaLocationTopFieldKey,nullptr);
    const bool left = location && CFEqual(location,kCVImageBufferChromaLocation_Left);
    const bool tagged = location != nullptr;
    const bool centered = !location || CFEqual(location,kCVImageBufferChromaLocation_Center);
    if (location) CFRelease(location);
    if ((!left && !centered) || CVBufferHasAttachment(source,kCVImageBufferChromaLocationBottomFieldKey)) return false;
    if (CVPixelBufferLockBaseAddress(source,kCVPixelBufferLock_ReadOnly)) return false;
    if (CVPixelBufferLockBaseAddress(destination,0)) {
        CVPixelBufferUnlockBaseAddress(source,kCVPixelBufferLock_ReadOnly);
        return false;
    }
    const int width = int(w*3/2), height = int(h*3/2);
    const size_t jobs = w*h >= (1u<<18) ? 4 : 1;
    const size_t bytes = 2*width+16;
    std::vector<uint8_t> rows(jobs*bytes);
    auto memory = rows.data();
    auto work = ^(size_t i) {
        auto convert = [&](int k, auto render) {
            const int groups = (height>>k)/3;
            render((const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(source,k),
                   (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(destination,k),
                   CVPixelBufferGetBytesPerRowOfPlane(source,k), CVPixelBufferGetBytesPerRowOfPlane(destination,k),
                   height>>k, width, i*groups/jobs, (i+1)*groups/jobs, memory+i*bytes);
        };
        convert(0,plane<false,false>);
        convert(1,left ? plane<true,true> : plane<true,false>);
    };
    if (jobs==1) work(0);
    else dispatch_apply(jobs,DISPATCH_APPLY_AUTO,work);
    CVPixelBufferUnlockBaseAddress(destination,0);
    CVPixelBufferUnlockBaseAddress(source,kCVPixelBufferLock_ReadOnly);
    if (tagged) {
        CVBufferSetAttachment(destination,kCVImageBufferChromaLocationTopFieldKey,
            left ? kCVImageBufferChromaLocation_Left : kCVImageBufferChromaLocation_Center,kCVAttachmentMode_ShouldPropagate);
    } else CVBufferRemoveAttachment(destination,kCVImageBufferChromaLocationTopFieldKey);
    return true;
#else
    (void)source;
    (void)destination;
    return false;
#endif
}

} // namespace sp::gameFit
