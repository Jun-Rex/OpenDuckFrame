#import "SPAppleLowLatencySR.h"
#include <cassert>
#include <initializer_list>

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

// Fine lines and noise in every column, so a seam has nowhere to hide.
static CVPixelBufferRef texture(int x0, int width, int height) {
    CVPixelBufferRef frame = NULL;
    assert(CVPixelBufferCreate(NULL, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        (__bridge CFDictionaryRef)@{(id)kCVPixelBufferIOSurfacePropertiesKey:@{}}, &frame) == kCVReturnSuccess);
    CVBufferSetAttachment(frame, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVPixelBufferLockBaseAddress(frame, 0);
    for (int p = 0; p < 2; ++p) {
        uint8_t *base = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(frame, p);
        const size_t stride = CVPixelBufferGetBytesPerRowOfPlane(frame, p);
        for (int y = 0; y < (p ? height / 2 : height); ++y) for (int i = 0; i < width; ++i) {
            const uint32_t x = x0 + i, noise = ((x * 73856093u) ^ ((uint32_t)y * 19349663u)) * 2654435761u >> 27;
            base[y * stride + i] = p ? 112 + noise : ((x + 2 * y) % 37 < 3 ? 210 : (x * x / 512 + y) % 160 + 20 + noise / 2);
        }
    }
    CVPixelBufferUnlockBaseAddress(frame, 0);
    return frame;
}

// 1920×1080 takes two halves. One session across the seam shows what an undivided picture would be.
static void halves() {
    assert([SPAppleLowLatencySR sessionWidthForWidth:1280 height:720 scale:1.5] == 1280);
    const int session = [SPAppleLowLatencySR sessionWidthForWidth:1920 height:1080 scale:1.5];
    if (!session || session == 1920) { printf("1920x1080 needs no halves here: %d\n", session); return; }
    assert(NSEqualSizes([SPAppleLowLatencySR automaticOutputForWidth:1920 height:1080], NSMakeSize(2880, 1620)));
    assert(NSEqualSizes([SPAppleLowLatencySR automaticOutputForWidth:3840 height:2160], NSZeroSize));
    SPAppleLowLatencySR *engine = [SPAppleLowLatencySR new], *across = [SPAppleLowLatencySR new];
    NSError *error = nil;
    if (![engine prepareWidth:1920 height:1080 scale:1.5 error:&error] || ![across prepareWidth:1280 height:1080 scale:1.5 error:&error]) {
        NSLog(@"Halves unavailable: %@", error); abort();
    }
    assert(engine.secondsPerFrame > 0 && across.secondsPerFrame == 0);
    CVPixelBufferRef whole = texture(0, 1920, 1080), middle = texture(320, 1280, 1080);
    CVPixelBufferRef joined = scale(engine, whole, 1), reference = scale(across, middle, 1);
    assert(CVPixelBufferGetWidth(joined) == 2880 && CVPixelBufferGetHeight(joined) == 1620);
    assert(!CVBufferHasAttachment(joined, kCVImageBufferDisplayDimensionsKey));
    CVPixelBufferLockBaseAddress(joined, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(reference, kCVPixelBufferLock_ReadOnly);
    int worst = 0;
    for (int p = 0; p < 2; ++p) {
        const uint8_t *a = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(joined, p), *b = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(reference, p);
        const size_t as = CVPixelBufferGetBytesPerRowOfPlane(joined, p), bs = CVPixelBufferGetBytesPerRowOfPlane(reference, p);
        for (size_t y = 0; y < CVPixelBufferGetHeightOfPlane(joined, p); ++y)
            for (int x = 1440 - 300; x < 1440 + 300; ++x) worst = MAX(worst, abs(a[y * as + x] - b[y * bs + x - 480]));
    }
    CVPixelBufferUnlockBaseAddress(joined, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferUnlockBaseAddress(reference, kCVPixelBufferLock_ReadOnly);
    printf("1920x1080 in halves of %d: %.2f ms, largest difference at the seam %d\n", session, engine.secondsPerFrame * 1000, worst);
    assert(worst <= 1);
    for (CVPixelBufferRef buffer : {whole, middle, joined, reference}) CVPixelBufferRelease(buffer);
    [engine invalidate]; [across invalidate];
    // A retired engine prepares again at another size.
    assert([engine prepareWidth:1280 height:720 scale:1.5 error:&error] && engine.secondsPerFrame == 0);
    [engine invalidate];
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
    halves();
    puts("Apple low-latency SR output geometry, color, ownership and HDR gates passed");
}}
