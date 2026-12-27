#import "SPFileLowLatencyEngine.h"
#import "SPLowLatencyEngine.h"
#include <cstdio>
#include <unistd.h>

// Only this test binary links this stand-in. Exercise the real provider and
// NV12 conversion, including a session refusal at the first pair after commit.
static int attempts;
static bool reject;

static CVPixelBufferRef frame(int width, int height) {
    CVPixelBufferRef b = nullptr;
    if (CVPixelBufferCreate(nullptr, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            nullptr, &b) != kCVReturnSuccess) abort();
    CVBufferSetAttachment(b, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(b, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(b, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVPixelBufferLockBaseAddress(b, 0);
    for (size_t p = 0; p < 2; ++p)
        memset(CVPixelBufferGetBaseAddressOfPlane(b, p), p ? 128 : 48,
               CVPixelBufferGetBytesPerRowOfPlane(b, p) * CVPixelBufferGetHeightOfPlane(b, p));
    CVPixelBufferUnlockBaseAddress(b, 0);
    return b;
}

@implementation SPLowLatencyEngine
+ (BOOL)isSupported { return YES; }
- (BOOL)prepareFileWidth:(int)w height:(int)h error:(NSError **)error {
    _width = w; _height = h; _frames = 1;
    return YES;
}
- (BOOL)prepareWidth:(int)w height:(int)h frames:(NSInteger)n error:(NSError **)error {
    ++attempts;
    if (reject) return NO;
    _width = w; _height = h; _frames = n;
    return YES;
}
- (void)enableAdjacentFileInputReuse {}
- (void)invalidate {}
- (BOOL)submitPrevious:(CVPixelBufferRef)a current:(CVPixelBufferRef)b previousPTS:(CMTime)pa currentPTS:(CMTime)pb
               phases:(NSArray<NSNumber *> *)phases token:(uint64_t)token completion:(SPFRCPhasesCompletion)done {
    NSMutableArray *outputs = [NSMutableArray array];
    for (NSNumber *phase in phases) {
        if (_frames != 3 && phase.doubleValue != 0.5) return NO;
        [outputs addObject:[[SPOwnedPixelBuffer alloc] initWithBufferNoCopy:frame(_width, _height)]];
    }
    done(token, outputs, 0, nil);
    return YES;
}
@end

static bool check(bool planned) {
    SPFileLowLatencyEngine *provider = planned ? [[SPFileLowLatencyEngine alloc] initWithSourceFPS:24 pictures:5]
                                               : [SPFileLowLatencyEngine new];
    auto sample = frame(1920, 1080);
    dispatch_semaphore_t ready = dispatch_semaphore_create(0);
    reject = false;
    [provider prepareWithSample:sample completion:^(BOOL ok, NSString *) {
        if (!ok) abort();
        dispatch_semaphore_signal(ready);
    }];
    dispatch_semaphore_wait(ready, DISPATCH_TIME_FOREVER);
    attempts = 0;
    reject = true;
    bool pass = true;
    for (int i = 0; i < (planned ? 4 : 1); ++i) {
        if (i == 3) { reject = false; usleep(1100000); }
        NSArray *phases = planned && i != 1 ? @[@0.5] : @[@0.25, @0.75];
        __block BOOL valid = NO;
        if (![provider submitPrevious:sample current:sample previousPTSUs:i*41667 currentPTSUs:(i+1)*41667
                                 phases:phases token:i+1 completion:^(uint64_t token, NSArray<SPOwnedPixelBuffer *> *outputs,
                                                                       double, NSError *error) {
            valid = planned ? !error && outputs.count == phases.count : error && !outputs.count;
            for (SPOwnedPixelBuffer *output in outputs)
                valid &= CVPixelBufferGetWidth(output.buffer) == 1920 && CVPixelBufferGetHeight(output.buffer) == 1080;
            dispatch_semaphore_signal(ready);
        }]) abort();
        dispatch_semaphore_wait(ready, DISPATCH_TIME_FOREVER);
        int expected = planned && i < 3 ? 1440 : 1920;
        printf("planned=%d pair=%d valid=%d width=%.0f attempts=%d\n", planned, i, valid, provider.fileInferenceSize.width, attempts);
        // The generator retires a provider on the first error, so never manually retry one.
        if (!valid || provider.fileInferenceSize.width != expected || attempts != (i == 3 ? 2 : 1)) {
            pass = false; break;
        }
    }
    CVPixelBufferRelease(sample);
    [provider invalidate];
    return pass;
}

// Native-size 24 -> 60 also needs multiple phases. No new session should be
// required at the first submission, even if initialization now fails.
static bool nativeSize(BOOL onlyMidpoint) {
    auto *provider = [[SPFileLowLatencyEngine alloc] initWithSourceFPS:24 pictures:2.5];
    auto sample = frame(1920, 1080);
    dispatch_semaphore_t ready = dispatch_semaphore_create(0);
    reject = false;
    [provider prepareWithSample:sample completion:^(BOOL ok, NSString *) {
        if (!ok) abort();
        dispatch_semaphore_signal(ready);
    }];
    dispatch_semaphore_wait(ready, DISPATCH_TIME_FOREVER);
    attempts = 0;
    reject = true;
    NSArray *phases = onlyMidpoint ? @[@0.5] : @[@0.375, @0.75];
    __block BOOL valid = NO;
    if (![provider submitPrevious:sample current:sample previousPTSUs:0 currentPTSUs:41667
                           phases:phases token:10 completion:^(uint64_t, NSArray<SPOwnedPixelBuffer *> *outputs,
                                                                double, NSError *error) {
        valid = !error && outputs.count == phases.count;
        dispatch_semaphore_signal(ready);
    }]) abort();
    dispatch_semaphore_wait(ready, DISPATCH_TIME_FOREVER);
    CVPixelBufferRelease(sample);
    [provider invalidate];
    printf("native midpoint=%d valid=%d attempts=%d\n", onlyMidpoint, valid, attempts);
    return valid && attempts == (onlyMidpoint ? 1 : 0);
}

int main() { @autoreleasepool {
    alarm(15);
    return check(false) && check(true) && nativeSize(NO) && nativeSize(YES) ? 0 : 1;
} }
