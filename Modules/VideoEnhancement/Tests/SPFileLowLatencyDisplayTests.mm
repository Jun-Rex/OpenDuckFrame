#import "SPFrameBudgetGenerator.h"
#import "SPFileLowLatencyEngine.h"
#include "SPInterpolationRoutingPolicy.hpp"
#include "SPRuntimeGates.hpp"
#include <algorithm>
#include <cstdio>
#include <thread>
#include <vector>
#include <unistd.h>

using namespace sp;

@interface TimedLowLatency : SPFileLowLatencyEngine
@property int hz;
@property dispatch_group_t jobs;
@end

@implementation TimedLowLatency
- (BOOL)submitPrevious:(CVPixelBufferRef)a current:(CVPixelBufferRef)b
         previousPTSUs:(int64_t)pa currentPTSUs:(int64_t)pb phases:(NSArray<NSNumber *> *)phases
                 token:(uint64_t)token completion:(SPFRCPhasesCompletion)done {
    dispatch_group_enter(self.jobs);
    const int64_t start = spNowUs();
    BOOL accepted = [super submitPrevious:a current:b previousPTSUs:pa currentPTSUs:pb phases:phases token:token
        completion:^(uint64_t t, NSArray *outputs, double seconds, NSError *error) {
            const double ms = (spNowUs() - start) / 1000.;
            printf("hz=%d pair=%lld requested=%lu returned=%lu group_ms=%.3f vt_ms=%.3f over_period=%d\n",
                   self.hz, (pa*24+500000)/1000000, phases.count, outputs.count, ms, seconds*1000, ms>1000./24);
            if (error) fprintf(stderr, "%s\n", error.localizedDescription.UTF8String);
            done(t, outputs, seconds, error);
            dispatch_group_leave(self.jobs);
        }];
    if (!accepted) dispatch_group_leave(self.jobs);
    return accepted;
}
@end

static CVPixelBufferRef picture(int i) {
    CVPixelBufferRef b = nullptr;
    NSDictionary *attrs = @{(id)kCVPixelBufferIOSurfacePropertiesKey:@{}, (id)kCVPixelBufferMetalCompatibilityKey:@YES};
    if (CVPixelBufferCreate(nullptr, 1920, 1080, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            (__bridge CFDictionaryRef)attrs, &b) != kCVReturnSuccess) return nullptr;
    CVBufferSetAttachment(b, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(b, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(b, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVPixelBufferLockBaseAddress(b, 0);
    auto *y = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(b, 0);
    const auto pitch = CVPixelBufferGetBytesPerRowOfPlane(b, 0);
    memset(y, 32, pitch*1080);
    memset(CVPixelBufferGetBaseAddressOfPlane(b, 1), 128, CVPixelBufferGetBytesPerRowOfPlane(b, 1)*540);
    for (int r = 200; r < 880; ++r) for (int x = 0; x < 640; ++x)
        y[r*pitch + 100 + i*8 + x] = ((x/12) ^ (r/12)) & 1 ? 212 : 74;
    CVPixelBufferUnlockBaseAddress(b, 0);
    return b;
}

static void pace(int64_t target) {
    std::this_thread::sleep_for(std::chrono::microseconds(target - spNowUs()));
}

static bool probe(int hz) {
    TimedLowLatency *provider = [[TimedLowLatency alloc] initWithSourceFPS:24 pictures:hz/24.0];
    provider.hz = hz;
    provider.jobs = dispatch_group_create();
    auto sample = picture(0);
    if (!sample) { fprintf(stderr, "1080p IOSurface unavailable\n"); return false; }
    dispatch_semaphore_t prepared = dispatch_semaphore_create(0);
    __block BOOL ready = NO;
    const int64_t preparing = spNowUs();
    [provider prepareWithSample:sample completion:^(BOOL ok, NSString *message) {
        ready = ok;
        if (!ok) fprintf(stderr, "preflight: %s\n", message.UTF8String);
        dispatch_semaphore_signal(prepared);
    }];
    CVPixelBufferRelease(sample);
    dispatch_semaphore_wait(prepared, DISPATCH_TIME_FOREVER);
    if (!ready) return false;
    const CGSize preparedSize = provider.fileInferenceSize;
    printf("preflight hz=%d inference=%.0fx%.0f elapsed_ms=%.3f\n",
           hz, preparedSize.width, preparedSize.height, (spNowUs()-preparing)/1000.);
    std::atomic<int64_t> generation{1};
    std::atomic<bool> seek{false}, first{false}, running{true}, paused{false}, active{false};
    std::atomic<int> mode{SPFrameInterpolationModeDoubleRate};
    std::atomic<uint64_t> epoch{1}, late{0};
    std::atomic<double> display{double(hz)}, speed{1};
    SPFrameGeneratorLiveState live{&generation, &seek, &mode, &epoch, &first, &running, &paused,
                                    &display, &speed, &active, &late};
    constexpr int pairs = 120;
    const int target = pairs*hz/24 + 1;
    std::vector<bool> present(target);
    auto *seen = &present;
    __block int held = 0, lateSlots = 0, offGrid = 0, generatedCount = 0;
    __block int64_t start = 0;
    SPFrameBudgetGenerator *g = [[SPFrameBudgetGenerator alloc] initWithDevice:MTLCreateSystemDefaultDevice()
        logId:21 liveState:live enqueue:^PushResult(CVPixelBufferRef b, int64_t pts, int64_t, BOOL synthetic,
            BOOL generated, CVPixelBufferRef, int64_t, uint64_t, uint64_t) {
            const int64_t due = start + 200000 + pts;
            lateSlots += spNowUs() > due;
            pace(due);
            const int k = int((pts*hz + 500000)/1000000);
            if (synthetic && !generated) ++held;
            else if (k < 0 || k >= target || (1000000LL*k + hz/2)/hz != pts || (*seen)[k]) ++offGrid;
            else (*seen)[k] = true;
            generatedCount += generated;
            CVPixelBufferRelease(b);
            return PushResult::Pushed;
        } status:^(NSString *s, BOOL, int code) {
            if (code == int(SPInterpolationPolicyCode::EngineFailed)) fprintf(stderr, "%s\n", s.UTF8String);
        } queueDepth:^size_t{ return 8; }];
    SPFrameGeneratorMediaInfo info;
    info.videoWidth = 1920; info.videoHeight = 1080; info.videoFps = 24; info.frameIntervalUs = 41667;
    [g resetForNewMediaWithInfo:info];
    [g setPendingFileProvider:provider];
    if (![g configureFileCadenceMode:1 numerator:hz denominator:1]) return false;
    [g applyModeReset:SPFrameInterpolationModeDoubleRate];
    start = spNowUs();
    for (int i = 0; i <= pairs; ++i) { @autoreleasepool {
        SPFrameGeneratorSubmitContext c;
        c.ptsUs = (1000000LL*i + 12)/24; c.generation = 1;
        pace(start + c.ptsUs);
        auto frame = picture(i);
        if (!frame || [g submitSourceBuffer:frame context:c] != PushResult::Pushed) {
            if (frame) CVPixelBufferRelease(frame);
            break;
        }
    } }
    [g breakPairChain];
    while ([g pendingSourceFrameCount]) usleep(1000);
    dispatch_group_wait(provider.jobs, DISPATCH_TIME_FOREVER);
    [g shutdown];
    const int missing = int(std::count(present.begin(), present.end(), false));
    const CGSize size = provider.fileInferenceSize;
    printf("1080p 24->%d inference=%.0fx%.0f pairs=%d target_slots=%d generated=%d missing=%d held=%d off_grid_or_duplicate=%d late=%d\n",
           hz, size.width, size.height, pairs, target, generatedCount, missing, held, offGrid, lateSlots);
    [provider invalidate];
    return CGSizeEqualToSize(preparedSize, size) && !missing && !held && !offGrid && !lateSlots;
}

int main() { @autoreleasepool {
    alarm(90);
    const bool sixty = probe(60);
    const bool high = probe(120);
    return sixty && high ? 0 : 1;
} }
