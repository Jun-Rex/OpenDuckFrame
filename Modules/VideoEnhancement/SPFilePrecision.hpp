#pragma once
#include <arm_neon.h>
#include <cmath>

#include "SPFileSDRInput.hpp"

namespace sp {

// Apple's low-latency interpolator accepts NV12. Recover sub-code detail
// only where an original supports the generated sample. This is not native
// 10-bit inference. Converting the result back to NV12 is lossless with
// respect to the model output, including at a cut or an occlusion.
class FilePrecision {
    SPFileOutputPool pool_;

    struct Mapping {
        CVPixelBufferRef buffer;
        CVPixelBufferLockFlags mode;
        explicit Mapping(CVPixelBufferRef b, CVPixelBufferLockFlags flags = kCVPixelBufferLock_ReadOnly)
            : buffer(b), mode(flags) {
            if (CVPixelBufferLockBaseAddress(b, mode)) buffer = nullptr;
        }
        ~Mapping() { if (buffer) CVPixelBufferUnlockBaseAddress(buffer, mode); }
        Mapping(const Mapping &) = delete;
        Mapping &operator=(const Mapping &) = delete;
    };

    static bool restore(CVPixelBufferRef a, CVPixelBufferRef b, CVPixelBufferRef image,
                        CVPixelBufferRef out, double phase) {
        Mapping first(a), second(b), inferred(image), output(out, 0);
        if (!first.buffer || !second.buffer || !inferred.buffer || !output.buffer) return false;
        const size_t width = CVPixelBufferGetWidth(a);
        // Only use a blend when both high bytes match the model.
        // Then the signed difference is in [-3,3]. Round it once per
        // phase, resolving half steps toward the higher sample.
        int8_t change[8]={};
        for (int d=-3; d<=3; ++d) change[d+3]=int8_t(std::floor(.5+d*phase));
        const auto table=vld1_s8(change);
        const auto *lookup=change;
        for (size_t plane = 0; plane < 2; ++plane) {
            const auto *sourceA = static_cast<const uint16_t *>(CVPixelBufferGetBaseAddressOfPlane(a,plane));
            const auto *sourceB = static_cast<const uint16_t *>(CVPixelBufferGetBaseAddressOfPlane(b,plane));
            const auto *samples = static_cast<const uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(image,plane));
            auto *dst = static_cast<uint16_t *>(CVPixelBufferGetBaseAddressOfPlane(out,plane));
            if (!sourceA || !sourceB || !samples || !dst) return false;
            const size_t sa = CVPixelBufferGetBytesPerRowOfPlane(a,plane)/2;
            const size_t sb = CVPixelBufferGetBytesPerRowOfPlane(b,plane)/2;
            const size_t si = CVPixelBufferGetBytesPerRowOfPlane(image,plane);
            const size_t so = CVPixelBufferGetBytesPerRowOfPlane(out,plane)/2;
            if (si < width || so < width) return false;
            // A chroma row also contains width samples, in Cb/Cr order.
            const size_t rows = CVPixelBufferGetHeightOfPlane(a,plane);
            auto process=[&](auto combine) {
                fileSampleRows(width,rows,^(size_t y) {
                    const auto *pa=sourceA+y*sa, *pb=sourceB+y*sb;
                    const auto *model=samples+y*si;
                    auto *target=dst+y*so;
                    size_t x=0;
                    for (; x+8<=width; x+=8) {
                        const auto u=vshrq_n_u16(vld1q_u16(pa+x),6);
                        const auto v=vshrq_n_u16(vld1q_u16(pb+x),6);
                        const auto code=vmovl_u8(vld1_u8(model+x));
                        const auto aMatch=vceqq_u16(vshrq_n_u16(u,2),code);
                        const auto bMatch=vceqq_u16(vshrq_n_u16(v,2),code);
                        const auto low=vdupq_n_u16(3);
                        const auto blend=combine(u,v);
                        // A moving edge may reveal a third level between the
                        // originals. Carry a stationary sub-code through that
                        // change only when both endpoints agree on both bits.
                        const auto same=vceqq_u16(vandq_u16(veorq_u16(u,v),low),vdupq_n_u16(0));
                        const auto residual=vandq_u16(vbicq_u16(same,vceqq_u16(u,v)),vandq_u16(u,low));
                        const auto reconstructed=vorrq_u16(vshlq_n_u16(code,2),residual);
                        const auto sample=vbslq_u16(aMatch, vbslq_u16(bMatch,blend,u),vbslq_u16(bMatch,v,reconstructed));
                        vst1q_u16(target+x,vshlq_n_u16(sample,6));
                    }
                    for (; x<width; ++x) {
                        const uint16_t u=pa[x]>>6, v=pb[x]>>6, code=model[x];
                        const bool fromA=(u>>2)==code, fromB=(v>>2)==code;
                        const uint16_t blend=fromA && fromB ? u + lookup[3+v-u] : u;
                        const uint16_t common=(u!=v && !((u^v)&3)) ? (u&3) : 0;
                        const uint16_t sample=fromA ? blend : (fromB ? v : ((code<<2)|common));
                        target[x]=sample<<6;
                    }
                });
            };
            if (phase==.5) process([](auto u,auto v){ return vrhaddq_u16(u,v); });
            else process([table](auto u,auto v){
                const auto index=vadd_s8(vreinterpret_s8_u8(vmovn_u16(vsubq_u16(v,u))),vdup_n_s8(3));
                return vreinterpretq_u16_s16(vaddw_s8(vreinterpretq_s16_u16(u),vtbl1_s8(table,index)));
            });
        }
        return true;
    }

public:
    // Serialized by the file generator's work queue. All inputs are borrowed.
    CVPixelBufferRef copyAtPhase(CVPixelBufferRef a, CVPixelBufferRef b, CVPixelBufferRef image, double phase) {
        if (!image || !(phase>0 && phase<1) || !FileSDRInput::accepts10Bit(a) ||
            !FileSDRInput::accepts10Bit(b)) return nullptr;
        const size_t w=CVPixelBufferGetWidth(a), h=CVPixelBufferGetHeight(a);
        const auto format=CVPixelBufferGetPixelFormatType(a);
        const OSType modelFormat=format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
        if (CVPixelBufferGetPixelFormatType(b)!=format || CVPixelBufferGetPixelFormatType(image)!=modelFormat ||
            CVPixelBufferGetWidth(b)!=w || CVPixelBufferGetHeight(b)!=h ||
            CVPixelBufferGetWidth(image)!=w || CVPixelBufferGetHeight(image)!=h ||
            CVPixelBufferGetPlaneCount(image)!=2 || CVPixelBufferGetHeightOfPlane(image,0)!=h ||
            CVPixelBufferGetHeightOfPlane(image,1)!=h/2) return nullptr;
        CVPixelBufferRef out=pool_.createRaw(format,int(w),int(h));
        if (!out) return nullptr;
        if (!restore(a,b,image,out,phase)) { CVPixelBufferRelease(out); return nullptr; }
        SPFileOutputPool::copyImageTags(a,out);
        return out;
    }
};

} // namespace sp
