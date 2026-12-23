#import "SPAppleLowLatencySR.h"
#include <cassert>

static CVPixelBufferRef scale(SPAppleLowLatencySR *engine, CVPixelBufferRef source, int index) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block CVPixelBufferRef result = NULL;
    BOOL accepted = [engine submitSource:source pts:CMTimeMake(index, 60) token:index
        completion:^(uint64_t token, CVPixelBufferRef output, double, NSError *error) {
            assert(token == (uint64_t)index && !error && output);
            result = output;
            dispatch_semaphore_signal(done);
        }];
    assert(accepted);
    assert(!dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)));
    return result;
}

static int luma(CVPixelBufferRef frame) {
    CVPixelBufferLockBaseAddress(frame, kCVPixelBufferLock_ReadOnly);
    int value = ((uint8_t *)CVPixelBufferGetBaseAddressOfPlane(frame, 0))[100];
    CVPixelBufferUnlockBaseAddress(frame, kCVPixelBufferLock_ReadOnly);
    return value;
}

int main() { @autoreleasepool {
    SPAppleLowLatencySR *engine = [SPAppleLowLatencySR new];
    NSError *error = nil;
    if (![engine prepareWidth:1280 height:720 scale:1.5 error:&error]) {
        NSLog(@"Apple low-latency SR unavailable: %@", error); return 2;
    }
    NSDictionary *attrs = @{(id)kCVPixelBufferIOSurfacePropertiesKey:@{}, (id)kCVPixelBufferMetalCompatibilityKey:@YES};
    NSDictionary *display = @{(id)kCVImageBufferDisplayWidthKey:@1280, (id)kCVImageBufferDisplayHeightKey:@720};
    CVPixelBufferRef held = NULL;
    for (int i = 0; i < 6; ++i) { @autoreleasepool {
        CVPixelBufferRef source = NULL;
        // Exercise both the IOSurface fast path and a required copy.
        assert(CVPixelBufferCreate(NULL, 1280, 720, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            i % 2 ? NULL : (__bridge CFDictionaryRef)attrs, &source) == kCVReturnSuccess);
        CFStringRef matrix = i % 2 ? kCVImageBufferYCbCrMatrix_ITU_R_601_4 : kCVImageBufferYCbCrMatrix_ITU_R_709_2;
        CVBufferSetAttachment(source, kCVImageBufferYCbCrMatrixKey, matrix, kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(source, kCVImageBufferDisplayDimensionsKey, (__bridge CFDictionaryRef)display, kCVAttachmentMode_ShouldPropagate);
        int expected = i ? 200 : 32;
        CVPixelBufferLockBaseAddress(source, 0);
        for (int p = 0; p < 2; ++p) {
            memset(CVPixelBufferGetBaseAddressOfPlane(source, p), p ? 128 : expected,
                   CVPixelBufferGetBytesPerRowOfPlane(source, p) * CVPixelBufferGetHeightOfPlane(source, p));
        }
        CVPixelBufferUnlockBaseAddress(source, 0);
        CVPixelBufferRef output = scale(engine, source, i);
        assert(CVPixelBufferGetWidth(output) == 1920 && CVPixelBufferGetHeight(output) == 1080);
        assert(!CVBufferHasAttachment(output, kCVImageBufferDisplayDimensionsKey));
        assert(CVBufferHasAttachment(source, kCVImageBufferDisplayDimensionsKey));
        CFTypeRef actual = CVBufferCopyAttachment(output, kCVImageBufferYCbCrMatrixKey, NULL);
        assert(actual && CFEqual(matrix, actual));
        CFRelease(actual);
        assert(abs(luma(output) - expected) <= 4);
        if (!held) held = output;
        else {
            assert(CVPixelBufferGetIOSurface(held) != CVPixelBufferGetIOSurface(output));
            assert(abs(luma(held) - 32) <= 4);
            CVPixelBufferRelease(output);
        }
        CVBufferSetAttachment(source, kCVImageBufferTransferFunctionKey, i % 2 ? kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ :
                              kCVImageBufferTransferFunction_ITU_R_2100_HLG, kCVAttachmentMode_ShouldPropagate);
        BOOL accepted = [engine submitSource:source pts:CMTimeMake(i + 1, 60) token:9
            completion:^(uint64_t, CVPixelBufferRef, double, NSError *) { abort(); }];
        assert(!accepted);
        CVPixelBufferRelease(source);
    }}
    CVPixelBufferRelease(held);
    [engine invalidate];
    puts("Apple low-latency SR output geometry, color, ownership and HDR gates passed");
}}
