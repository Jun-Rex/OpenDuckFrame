#pragma once
#include "SPFileOutputPool.hpp"
#include "SPDoviFrame.h"
#include <cstdint>
#include <dispatch/dispatch.h>
#include <arm_neon.h>
#include <mutex>

namespace sp {

// Each worker reads immutable source planes and owns whole output rows.
// Keep small images on the caller and finish before unlocking the buffers.
inline void fileSampleRows(size_t width, size_t rows, void (^render)(size_t)) {
    if (width*rows < (1u<<20)) {
        for (size_t y=0; y<rows; ++y) render(y);
        return;
    }
    dispatch_apply(4,DISPATCH_APPLY_AUTO,^(size_t i) {
        for (size_t y=i*rows/4; y<(i+1)*rows/4; ++y) render(y);
    });
}

// Adapt SDR inputs for file engines that only accept 8-bit images. Decoding
// and native P010 enhancement keep the original buffer at full precision.
class FileSDRInput {
    SPFileOutputPool pool_;
    std::mutex poolLock_;

    static bool tagged(CVPixelBufferRef source, CFStringRef key, CFStringRef expected) {
        CFTypeRef value = CVBufferCopyAttachment(source, key, nullptr);
        if (!value) return false;
        const bool matches = CFEqual(value, expected);
        CFRelease(value);
        return matches;
    }

    static bool isSDR709(CVPixelBufferRef source) {
        if (!tagged(source, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2) ||
            !tagged(source, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2) ||
            !tagged(source, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2)) return false;
        for (auto key : {kCVImageBufferMasteringDisplayColorVolumeKey, kCVImageBufferContentLightLevelInfoKey,
                         kCVImageBufferAmbientViewingEnvironmentKey, kSPDoviFrameMetadata, kSPDoviEnhancementFrame,
                         kSPDoviMissingEnhancement, kSPDoviReconstructedFrame, kSPDoviPictureMetadata})
            if (CVBufferHasAttachment(source, key)) return false;
        return true;
    }

    static bool pack(CVPixelBufferRef source, CVPixelBufferRef target, size_t width, size_t height) {
        for (size_t plane = 0; plane < 2; ++plane) {
            const size_t rows = height >> plane;
            const auto *in = static_cast<const uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(source, plane));
            auto *out = static_cast<uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(target, plane));
            const size_t srcStride = CVPixelBufferGetBytesPerRowOfPlane(source, plane);
            const size_t dstStride = CVPixelBufferGetBytesPerRowOfPlane(target, plane);
            if (!in || !out || dstStride < width) return false;
            // x420 and xf20 store Y and interleaved CbCr in the high bits of
            // little-endian words. Both planes have width samples per row.
            fileSampleRows(width,rows,^(size_t y) {
                auto *dst=out+y*dstStride;
                const auto *src=in+y*srcStride;
                size_t x=0;
                for (; x+16<=width; x+=16)
                    vst1q_u8(dst+x,vld2q_u8(src+2*x).val[1]);
                for (; x<width; ++x) dst[x]=src[2*x+1];
            });
        }
        return true;
    }

public:
    static bool is10Bit(CVPixelBufferRef source) {
        if (!source) return false;
        const OSType fmt = CVPixelBufferGetPixelFormatType(source);
        return fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
               fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange;
    }

    static bool accepts10Bit(CVPixelBufferRef source) {
        if (!is10Bit(source)) return false;
        const size_t w = CVPixelBufferGetWidth(source), h = CVPixelBufferGetHeight(source);
        if (!w || !h || ((w|h)&1) || w > INT32_MAX || h > INT32_MAX ||
            CVPixelBufferGetPlaneCount(source) != 2) return false;
        for (size_t plane = 0; plane < 2; ++plane)
            if (CVPixelBufferGetWidthOfPlane(source, plane) != (w >> plane) ||
                CVPixelBufferGetHeightOfPlane(source, plane) != (h >> plane) ||
                CVPixelBufferGetBytesPerRowOfPlane(source, plane) < 2*w) return false;
        return isSDR709(source);
    }

    // +1 on success. Color metadata is never inferred from the container.
    CVPixelBufferRef copy(CVPixelBufferRef source) {
        if (!source) return nullptr;
        const OSType fmt = CVPixelBufferGetPixelFormatType(source);
        if (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
            fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) return CVPixelBufferRetain(source);
        const size_t w = CVPixelBufferGetWidth(source), h = CVPixelBufferGetHeight(source);
        if (!accepts10Bit(source)) return nullptr;
        const OSType dstFmt = fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
        CVPixelBufferRef target;
        {
            std::lock_guard<std::mutex> lock(poolLock_);
            target = pool_.createRaw(dstFmt, static_cast<int>(w), static_cast<int>(h));
        }
        if (!target) return nullptr;
        bool ok = false;
        if (CVPixelBufferLockBaseAddress(source, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess) {
            if (CVPixelBufferLockBaseAddress(target, 0) == kCVReturnSuccess) {
                ok = pack(source, target, w, h);
                CVPixelBufferUnlockBaseAddress(target, 0);
            }
            CVPixelBufferUnlockBaseAddress(source, kCVPixelBufferLock_ReadOnly);
        }
        if (!ok) { CVPixelBufferRelease(target); return nullptr; }
        SPFileOutputPool::copyImageTags(source, target);
        return target;
    }
};

} // namespace sp
