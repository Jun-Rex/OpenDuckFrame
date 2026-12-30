#import "SPFileLowLatencyEngine.h"
#import "SPLowLatencyEngine.h"
#include <cstdio>
#include <unistd.h>

// Only this test binary links this stand-in. Exercise the real provider and
// NV12 conversion, including a session refusal at the first pair after commit.
static int attempts;
enum class Smaller { normal, refused, slower, timeout };
static Smaller smaller;
static bool reject, slowNative;
static dispatch_semaphore_t delayed;
static int measuredGroups;
static bool rejectWindow = false;
static int submittedWidth;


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
    if (reject || (smaller == Smaller::refused && w < 1920)) return NO;
    _width = w; _height = h; _frames = n;
    return YES;
}
- (void)enableAdjacentFileInputReuse {}
- (void)invalidate {}
- (BOOL)submitPrevious:(CVPixelBufferRef)a current:(CVPixelBufferRef)b previousPTS:(CMTime)pa currentPTS:(CMTime)pb
               phases:(NSArray<NSNumber *> *)phases token:(uint64_t)token completion:(SPFRCPhasesCompletion)done {
    submittedWidth = _width;
    if (token && rejectWindow && _width<1920) return NO;
    if (token == 0 && phases.count == 2) {
        ++measuredGroups;
        if (slowNative && _width == 1920) usleep(45000);
        if (smaller == Smaller::slower && _width < 1920) usleep(80000);
        if (smaller == Smaller::timeout && _width < 1920) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1100 * NSEC_PER_MSEC),
                           dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                done(token, nil, 0, nil);
                dispatch_semaphore_signal(delayed);
            });
            return YES;
        }
    }
    NSMutableArray *outputs = [NSMutableArray array];
    for (NSNumber *phase in phases) {
        if (_frames != 3 && phase.doubleValue != 0.5) return NO;
        [outputs addObject:[[SPOwnedPixelBuffer alloc] initWithBufferNoCopy:frame(_width, _height)]];
    }
    done(token, outputs, 0, nil);
    return YES;
}
@end

static bool check(bool planned, bool detail = false) {
    SPFileLowLatencyEngine *provider = planned ? [[SPFileLowLatencyEngine alloc] initWithSourceFPS:24 pictures:5]
                                               : [SPFileLowLatencyEngine new];
    if (!detail) provider.preserveDetail = NO;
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
        int expected = planned && !detail && i < 3 ? 1440 : 1920;
        printf("planned=%d pair=%d valid=%d width=%.0f attempts=%d\n", planned, i, valid, provider.fileInferenceSize.width, attempts);
        // The generator retires a provider on the first error, so never manually retry one.
        // With native detail the second pair already fits the prepared session.
        // Only the reduced plan needs to retry its rejected native resize.
        if (!valid || provider.fileInferenceSize.width != expected || attempts != (i == 3 && !detail ? 2 : 1)) {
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

// Only the generated pictures may run smaller. A refused smaller session
// must leave the working native one in place, including at first submission.
static bool fitted(Smaller choice, bool detail = false) {
    auto *provider = [[SPFileLowLatencyEngine alloc] initWithSourceFPS:24 pictures:2.5];
    if (!detail) provider.preserveDetail = NO;
    auto sample = frame(1920, 1080);
    dispatch_semaphore_t ready = dispatch_semaphore_create(0);
    // A thin caption and its chroma would disappear if we kept the smaller
    // synthetic stand-in (flat Y=48, UV=128) instead of restoring the source.
    CVPixelBufferLockBaseAddress(sample, 0);
    static_cast<uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(sample, 0))[900 * CVPixelBufferGetBytesPerRowOfPlane(sample, 0) + 600] = 214;
    static_cast<uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(sample, 1))[450 * CVPixelBufferGetBytesPerRowOfPlane(sample, 1) + 600] = 90;
    CVPixelBufferUnlockBaseAddress(sample, 0);
    reject = false; slowNative = true; smaller = choice; measuredGroups = 0;
    delayed = dispatch_semaphore_create(0);
    [provider prepareWithSample:sample completion:^(BOOL ok, NSString *) {
        if (!ok) abort();
        dispatch_semaphore_signal(ready);
    }];
    dispatch_semaphore_wait(ready, DISPATCH_TIME_FOREVER);
    const auto size = provider.fileInferenceSize;
    reject = true; attempts = 0;
    __block BOOL valid = NO;
    if (![provider submitPrevious:sample current:sample previousPTSUs:0 currentPTSUs:41667
                           phases:@[@0.375, @0.75] token:9 completion:^(uint64_t, NSArray<SPOwnedPixelBuffer *> *outputs,
                                                                  double, NSError *error) {
        valid = !error && outputs.count == 2;
        for (SPOwnedPixelBuffer *output in outputs) {
            auto out = output.buffer;
            valid &= CVPixelBufferGetWidth(out) == 1920 && CVPixelBufferGetHeight(out) == 1080 &&
                     CVPixelBufferGetPixelFormatType(out) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
            if (choice == Smaller::normal && valid) {
                CVPixelBufferLockBaseAddress(out, kCVPixelBufferLock_ReadOnly);
                valid &= static_cast<uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(out, 0))[900 * CVPixelBufferGetBytesPerRowOfPlane(out, 0) + 600] == 214;
                valid &= static_cast<uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(out, 1))[450 * CVPixelBufferGetBytesPerRowOfPlane(out, 1) + 600] == 90;
                CVPixelBufferUnlockBaseAddress(out, kCVPixelBufferLock_ReadOnly);
            }
        }
        dispatch_semaphore_signal(ready);
    }]) abort();
    dispatch_semaphore_wait(ready, DISPATCH_TIME_FOREVER);
    bool pass = (detail ? provider.fileGroupSeconds >= 0.045 : provider.fileGroupSeconds == 0)
        && valid && measuredGroups >= 4 && attempts == 0 && CGSizeEqualToSize(size, provider.fileInferenceSize) &&
        (detail || choice != Smaller::normal ? size.width == 1920 : (size.width <= 1280 && size.width > 0 && size.width * 9 == size.height * 16));
    if (choice == Smaller::timeout) {
        pass &= measuredGroups == 5;
        pass &= !dispatch_semaphore_wait(delayed, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
    }
    printf("slow native, smaller case=%d width=%.0f groups=%d valid=%d\n", int(choice), size.width, measuredGroups, pass);
    CVPixelBufferRelease(sample);
    [provider invalidate];
    return pass;
}

// A small change can use a different native session. Integrity and
// cancellation still belong to the same file provider and source pair.
static bool testRegion() {
    SPFileLowLatencyEngine *ll=[[SPFileLowLatencyEngine alloc] initWithSourceFPS:24 pictures:2.5];
    auto a=frame(1920,1080), b=frame(1920,1080), far=frame(1920,1080);
    reject=false; slowNative=false; smaller=Smaller::normal;
    auto change=[](CVPixelBufferRef image, int x, int y) {
        CVPixelBufferLockBaseAddress(image,0);
        ((uint8_t *)CVPixelBufferGetBaseAddressOfPlane(image,0))[y*CVPixelBufferGetBytesPerRowOfPlane(image,0)+x]=137;
        CVPixelBufferUnlockBaseAddress(image,0);
    };
    // No rigid translation. Two independent changes require full-frame inference.
    change(b,900,500);
    change(far,10,10); change(far,1900,1060);
    auto sem=dispatch_semaphore_create(0);
    [ll prepareWithSample:a completion:^(BOOL ok,NSString *) {
        if (!ok) abort();
        dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem,DISPATCH_TIME_FOREVER);
    int i=0;
    auto run=[&](CVPixelBufferRef next) {
        auto token=uint64_t(++i);
        __block BOOL ok=NO;
        BOOL accepted=[ll submitPrevious:a current:next previousPTSUs:i*41667 currentPTSUs:(i+1)*41667
                             phases:@[@0.375,@0.75] token:token completion:^(uint64_t t,NSArray<SPOwnedPixelBuffer*> *out,double,NSError *error) {
            ok=t==token && !error && out.count==2;
            for (SPOwnedPixelBuffer *image in out)
                ok &= CVPixelBufferGetWidth(image.buffer)==1920 && CVPixelBufferGetHeight(image.buffer)==1080;
            dispatch_semaphore_signal(sem);
        }];
        if (!accepted || dispatch_semaphore_wait(sem,dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC)) || !ok) abort();
        return submittedWidth;
    };
    auto enable=[&] {
        [ll setFileRegionAllowed:YES];
        for (int n=0; n<32 && !ll.fileRegionReady; ++n) run(b);
        return ll.fileRegionReady && submittedWidth<1920;
    };
    bool pass=run(b)==1920 && !ll.fileRegionReady && enable();
    pass &= [ll canProbeFileRegion:a current:b] && ![ll canProbeFileRegion:a current:far];
    pass &= run(far)==1920 && !ll.fileRegionReady;
    [ll setFileRegionAllowed:NO];
    pass &= run(b)==1920 && !ll.fileRegionReady && enable();
    rejectWindow=true;
    pass &= run(b)==1920 && !ll.fileRegionReady;
    pass &= run(b)==1920;
    rejectWindow=false;
    [ll invalidate];
    CVPixelBufferRelease(a); CVPixelBufferRelease(b); CVPixelBufferRelease(far);
    printf("Native window, motion growth, memory relief and same-pair fallback valid=%d\n",pass);
    return pass;
}

int main() { @autoreleasepool {
    alarm(15);
    return testRegion() && check(false) && check(true) && check(true, true) && nativeSize(NO) && nativeSize(YES) &&
        fitted(Smaller::normal, true) && fitted(Smaller::normal) && fitted(Smaller::refused) && fitted(Smaller::slower) && fitted(Smaller::timeout) ? 0 : 1;
} }
