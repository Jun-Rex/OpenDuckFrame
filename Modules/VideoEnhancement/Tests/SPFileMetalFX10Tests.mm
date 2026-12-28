#import "SPFileMetalFXScaler.h"
#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <set>

static void check(bool ok, const char *reason) {
    if (!ok) { fprintf(stderr, "MetalFX: %s\n", reason); std::exit(1); }
}

static constexpr int width = 320, height = 192;
static CVPixelBufferRef picture(OSType format) {
    CVPixelBufferRef p = NULL;
    NSDictionary *attrs = @{(id)kCVPixelBufferIOSurfacePropertiesKey:@{}, (id)kCVPixelBufferMetalCompatibilityKey:@YES};
    check(CVPixelBufferCreate(NULL, width, height, format, (__bridge CFDictionaryRef)attrs, &p) == kCVReturnSuccess, "source buffer");
    CVBufferSetAttachment(p, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(p, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldNotPropagate);
    CVBufferSetAttachment(p, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    check(!CVPixelBufferLockBaseAddress(p, 0), "lock source");
    const bool nv12 = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    for (int plane = 0; plane < 2; ++plane) {
        auto *base = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(p, plane);
        for (int y = 0; y < height >> plane; ++y) {
            auto *row = base + y * CVPixelBufferGetBytesPerRowOfPlane(p, plane);
            for (int x = 0; x < width; ++x) {
                // Sixteen successive ten-bit levels. Truncating to NV12 collapses them into just four.
                int code = plane == 0 ? 480 + x / 20 : (y < height/4 ? 512 : (x % 2 ? 620 : 420));
                if (nv12) row[x] = code >> 2;
                else ((uint16_t *)row)[x] = code << 6;
            }
        }
    }
    check(!CVPixelBufferUnlockBaseAddress(p, 0), "unlock source");
    return p;
}

static CVPixelBufferRef run(SPFileMetalFXScaler *scaler, CVPixelBufferRef p, bool reject = false) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block CVPixelBufferRef output = NULL;
    __block NSError *error = nil;
    check([scaler submit:p ptsUs:42000 completion:^(CVPixelBufferRef result, NSError *failure) {
        error = failure; output = result; dispatch_semaphore_signal(done);
    }], "frame rejected before validation");
    check(!dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC)), "processing timeout");
    if (!reject && error) fprintf(stderr, "%s\n", error.localizedDescription.UTF8String);
    check(reject ? (!output && error) : (output && !error), "unexpected validation result");
    return output;
}

static void inspect(CVPixelBufferRef p, OSType expected) {
    check(CVPixelBufferGetWidth(p) == 2*width && CVPixelBufferGetHeight(p) == 2*height, "automatic resolution");
    check(CVPixelBufferGetPixelFormatType(p) == expected, "depth or range changed");
    const struct { CFStringRef key, expected; } tags[] = {
        {kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2},
        {kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2},
        {kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2},
    };
    for (auto pair : tags) {
        CFTypeRef tag = CVBufferCopyAttachment(p, pair.key, NULL);
        check(tag && CFEqual(tag, pair.expected), "709 tag missing");
        CFRelease(tag);
    }
    if (expected == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) return;
    check(!CVPixelBufferLockBaseAddress(p, kCVPixelBufferLock_ReadOnly), "lock output");
    auto row = [&](int plane, int y) {
        return (const uint16_t *)((const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(p, plane) +
                                   y * CVPixelBufferGetBytesPerRowOfPlane(p, plane));
    };
    for (int plane = 0; plane < 2; ++plane) {
        for (int y = 0; y < (2*height >> plane); ++y) {
            auto *samples = row(plane, y);
            for (int x = 0; x < 2*width; ++x) check(!(samples[x] & 63), "P010 padding");
        }
    }
    std::set<int> levels;
    int maxError = 0;
    for (int i = 0; i < 16; ++i) {
        const int code = row(0, height/2)[i*40+20] >> 6;
        levels.insert(code);
        maxError = std::max(maxError, std::abs(code - 480 - i));
    }
    const auto *uv = row(1, 3*height/4) + width;
    const int cb = uv[0] >> 6, cr = uv[1] >> 6;
    printf("P010 %s: distinct luma levels %zu/16, peak error %d, Cb/Cr %d/%d\n",
           expected == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ? "video" : "full",
           levels.size(), maxError, cb, cr);
    check(levels.size() >= 12 && maxError <= 2, "ten-bit levels lost");
    check(std::abs(cb-420) <= 3 && std::abs(cr-620) <= 3, "chroma mismatch");
    check(!CVPixelBufferUnlockBaseAddress(p, kCVPixelBufferLock_ReadOnly), "unlock output");
}

int main() { @autoreleasepool {
    const OSType video = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange;
    const OSType full = kCVPixelFormatType_420YpCbCr10BiPlanarFullRange;
    const OSType nv12 = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    check(NSEqualSizes([SPFileMetalFXScaler automaticOutputForWidth:2560 height:1440], NSMakeSize(3840,2160)), "4K cap");
    check(NSEqualSizes([SPFileMetalFXScaler automaticOutputForWidth:3840 height:2160], NSZeroSize), "4K automatic no gain");
    auto device = MTLCreateSystemDefaultDevice();
    auto make = [&](int w, int h) {
        return [[SPFileMetalFXScaler alloc] initWithDevice:device sourceWidth:width sourceHeight:height
                     outputWidth:w outputHeight:h sourceFormat:video error:nullptr];
    };
    check(!make(640, 350) && !make(640, 0) && !make(300, 180) && !make(960, 576), "invalid dimensions");
    auto *scaler = make(0, 0);
    check(scaler && [scaler acceptsNativeFile10Bit], "automatic ten-bit configuration");
    CVPixelBufferRef held = NULL;
    for (OSType format : {video, nv12, full, video}) {
        CVPixelBufferRef p = picture(format);
        CVPixelBufferRef result = run(scaler, p);
        inspect(result, format);
        if (!held) held = result;
        else CVPixelBufferRelease(result);
        CVPixelBufferRelease(p);
    }
    inspect(held, video);
    CVPixelBufferRelease(held);
    CVPixelBufferRef bad = picture(video);
    CVBufferSetAttachment(bad, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, kCVAttachmentMode_ShouldPropagate);
    run(scaler, bad, true);
    CVBufferRemoveAttachment(bad, kCVImageBufferTransferFunctionKey);
    run(scaler, bad, true);
    CVBufferSetAttachment(bad, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(bad, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_601_4, kCVAttachmentMode_ShouldPropagate);
    run(scaler, bad, true);
    CVPixelBufferRelease(bad);
    CVPixelBufferRef good = picture(full);
    CVPixelBufferRef recovered = run(scaler, good);
    inspect(recovered, full);
    CVPixelBufferRelease(recovered);
    CVPixelBufferRelease(good);
    puts("PASS MetalFX SDR mixed NV12/P010, profile checks, format, retention and bounds");
    return 0;
}}
