#pragma once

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
                        CVPixelBufferRef out, unsigned eighths) {
        Mapping first(a), second(b), inferred(image), output(out, 0);
        if (!first.buffer || !second.buffer || !inferred.buffer || !output.buffer) return false;
        const size_t width = CVPixelBufferGetWidth(a);
        for (size_t plane = 0; plane < 2; ++plane) {
            const auto *pa = static_cast<const uint16_t *>(CVPixelBufferGetBaseAddressOfPlane(a,plane));
            const auto *pb = static_cast<const uint16_t *>(CVPixelBufferGetBaseAddressOfPlane(b,plane));
            const auto *model = static_cast<const uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(image,plane));
            auto *target = static_cast<uint16_t *>(CVPixelBufferGetBaseAddressOfPlane(out,plane));
            if (!pa || !pb || !model || !target) return false;
            const size_t sa = CVPixelBufferGetBytesPerRowOfPlane(a,plane)/2;
            const size_t sb = CVPixelBufferGetBytesPerRowOfPlane(b,plane)/2;
            const size_t si = CVPixelBufferGetBytesPerRowOfPlane(image,plane);
            const size_t so = CVPixelBufferGetBytesPerRowOfPlane(out,plane)/2;
            if (si < width || so < width) return false;
            // A chroma row also contains width samples, in Cb/Cr order.
            const size_t rows = CVPixelBufferGetHeightOfPlane(a,plane);
            for (size_t y=0; y<rows; ++y) {
                for (size_t x=0; x<width; ++x) {
                    const uint16_t u=pa[x]>>6, v=pb[x]>>6, code=model[x];
                    const bool fromA=(u>>2)==code, fromB=(v>>2)==code;
                    const uint16_t blend=((8-eighths)*u + eighths*v + 4)>>3;
                    const uint16_t sample=fromA ? (fromB ? blend : u) : (fromB ? v : (code<<2));
                    target[x]=sample<<6;
                }
                pa+=sa; pb+=sb; model+=si; target+=so;
            }
        }
        return true;
    }

public:
    // Serialized by the file generator's work queue. All inputs are borrowed.
    CVPixelBufferRef copy(CVPixelBufferRef a, CVPixelBufferRef b, CVPixelBufferRef image, unsigned eighths) {
        if (!image || !eighths || eighths >= 8 || !FileSDRInput::accepts10Bit(a) ||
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
        if (!restore(a,b,image,out,eighths)) { CVPixelBufferRelease(out); return nullptr; }
        SPFileOutputPool::copyImageTags(a,out);
        return out;
    }
};

} // namespace sp
