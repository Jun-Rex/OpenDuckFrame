#import "SPFileOutputPool.hpp"
#include <cassert>
#include <cstdio>

int main() { @autoreleasepool {
    SPFileOutputPool input, rgb, output;
    constexpr OSType video = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    constexpr OSType full = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
    CVPixelBufferRef previous = nullptr;
    for (unsigned i = 0; i < 32; ++i) {
        const OSType format = i < 16 ? video : full;
        const int width = i < 24 ? 160 : 192;
        CVPixelBufferRef src = input.createRaw(format, width, 96);
        CVPixelBufferRef work = rgb.createRaw(kCVPixelFormatType_32BGRA, width, 96);
        assert(src && work && CVPixelBufferGetIOSurface(work));
        assert(CVPixelBufferGetPixelFormatType(work) == kCVPixelFormatType_32BGRA);
        assert(CVPixelBufferGetWidth(work) == size_t(width));
        assert(!CVBufferHasAttachment(work, kCVImageBufferColorPrimariesKey));
        CVBufferSetAttachment(work, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2,
                              kCVAttachmentMode_ShouldPropagate);
        const auto matrix = i % 2 ? kCVImageBufferYCbCrMatrix_ITU_R_709_2 : kCVImageBufferYCbCrMatrix_ITU_R_601_4;
        CVBufferSetAttachment(src, kCVImageBufferYCbCrMatrixKey, matrix, kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(src, kCVImageBufferDisplayDimensionsKey, (__bridge CFDictionaryRef)@{},
                              kCVAttachmentMode_ShouldPropagate);
        CVPixelBufferRef frame = output.create(src, width * 2, 192);
        assert(frame && CVPixelBufferGetIOSurface(frame));
        assert(CVPixelBufferGetPixelFormatType(frame) == format);
        assert(CVPixelBufferGetWidth(frame) == size_t(2 * width) && CVPixelBufferGetHeight(frame) == 192);
        assert(!CVBufferHasAttachment(frame, kCVImageBufferDisplayDimensionsKey));
        assert(!CVBufferHasAttachment(frame, CFSTR("PreviousFrame")));
        CFTypeRef tag = CVBufferCopyAttachment(frame, kCVImageBufferYCbCrMatrixKey, nullptr);
        assert(tag && CFEqual(tag, matrix));
        CFRelease(tag);
        if (previous) {
            assert(CVPixelBufferGetIOSurface(frame) != CVPixelBufferGetIOSurface(previous));
            assert(CVBufferHasAttachment(previous, CFSTR("PreviousFrame")));
            CVPixelBufferRelease(previous);
        }
        CVBufferSetAttachment(frame, CFSTR("PreviousFrame"), kCFBooleanTrue, kCVAttachmentMode_ShouldNotPropagate);
        previous = frame;
        CVPixelBufferRelease(src);
        CVPixelBufferRelease(work);
    }
    CVPixelBufferRelease(previous);
    std::puts("File buffers passed: retained output, clean metadata, range and geometry changes");
} }
