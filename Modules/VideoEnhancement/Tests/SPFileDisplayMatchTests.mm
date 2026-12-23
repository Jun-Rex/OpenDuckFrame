#import "SPFrameBudgetGenerator.h"
#include <cassert>
#include <cmath>
#include <cstdio>
#include <vector>
#include <unistd.h>

using namespace sp;

static CVPixelBufferRef picture(int index) {
    CVPixelBufferRef b = nullptr;
    NSDictionary *attrs = @{(id)kCVPixelBufferIOSurfacePropertiesKey:@{}};
    assert(CVPixelBufferCreate(nullptr, 320, 192, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                               (__bridge CFDictionaryRef)attrs, &b) == kCVReturnSuccess);
    CVBufferSetAttachment(b, CFSTR("index"), (__bridge CFTypeRef)@(index), kCVAttachmentMode_ShouldNotPropagate);
    assert(CVPixelBufferLockBaseAddress(b, 0) == kCVReturnSuccess);
    for (int p = 0; p < 2; ++p)
        memset(CVPixelBufferGetBaseAddressOfPlane(b, p), p == 0 ? 128 : (index < 7 ? 78 : 174),
               CVPixelBufferGetBytesPerRowOfPlane(b, p) * CVPixelBufferGetHeightOfPlane(b, p));
    CVPixelBufferUnlockBaseAddress(b, 0);
    return b;
}

static int sourceIndex(CVPixelBufferRef b) {
    return [CFBridgingRelease(CVBufferCopyAttachment(b, CFSTR("index"), nullptr)) intValue];
}

@interface FileTestProvider : NSObject <SPFileFrameProvider> {
@public
    std::vector<double> submitted;
}
@property BOOL usesFileEighthPhases;
@end

@implementation FileTestProvider
- (void)prepareWithSample:(CVPixelBufferRef)b completion:(void (^)(BOOL, NSString *))done { done(YES, @""); }
- (void)invalidate {}
- (BOOL)submitPrevious:(CVPixelBufferRef)a current:(CVPixelBufferRef)b
         previousPTSUs:(int64_t)pa currentPTSUs:(int64_t)pb phases:(NSArray<NSNumber *> *)phases
                 token:(uint64_t)token completion:(SPFRCPhasesCompletion)done {
    assert(sourceIndex(a) + 1 == sourceIndex(b) && sourceIndex(b) != 7 && pa < pb);
    assert(phases.count && phases.count <= (self.usesFileEighthPhases ? 4 : 3));
    NSMutableArray *out = [NSMutableArray array];
    for (NSNumber *phase in phases) {
        const double p = phase.doubleValue;
        assert(p > 0 && p < 1 && (!self.usesFileEighthPhases || p * 8 == round(p * 8)));
        submitted.push_back(p);
        [out addObject:[[SPOwnedPixelBuffer alloc] initRetainingBuffer:a]];
    }
    done(token, out, 0, nil);
    return YES;
}
@end

struct Output { int64_t pts, generation; int source; bool generated; };

static void checkFile(int n, int d, int hz, bool eighths) {
    std::atomic<int64_t> generation{1};
    std::atomic<bool> seek{false}, first{false}, running{true}, paused{false}, active{false};
    std::atomic<int> mode{SPFrameInterpolationModeDoubleRate};
    std::atomic<uint64_t> epoch{1}, late{0};
    std::atomic<double> display{double(hz)}, speed{1};
    SPFrameGeneratorLiveState live{&generation, &seek, &mode, &epoch, &first, &running, &paused,
                                    &display, &speed, &active, &late};
    std::vector<Output> outputs;
    auto *slots = &outputs;
    SPFrameBudgetGenerator *g = [[SPFrameBudgetGenerator alloc] initWithDevice:MTLCreateSystemDefaultDevice()
        logId:21 liveState:live enqueue:^PushResult(CVPixelBufferRef b, int64_t pts, int64_t gen, BOOL,
            BOOL generated, CVPixelBufferRef, int64_t, uint64_t, uint64_t) {
            slots->push_back({pts, gen, sourceIndex(b), bool(generated)});
            CVPixelBufferRelease(b);
            return PushResult::Pushed;
        } status:^(NSString *, BOOL, int){} queueDepth:^size_t{ return 8; }];
    SPFrameGeneratorMediaInfo info;
    info.videoWidth = 320; info.videoHeight = 192; info.videoFps = double(n)/d;
    info.frameIntervalUs = llround(1e6 / info.videoFps);
    [g resetForNewMediaWithInfo:info];
    FileTestProvider *provider = [FileTestProvider new];
    provider.usesFileEighthPhases = eighths;
    [g setPendingFileProvider:provider];
    assert([g configureFileCadenceMode:1 numerator:hz denominator:1]);
    auto sourceUs = [&](int i) { return (1000000LL * i * d + n/2) / n; };
    for (int64_t anchor : {0LL, 12345678LL}) {
        if (anchor) { ++generation; ++epoch; }
        [g applyModeReset:SPFrameInterpolationModeDoubleRate];
        outputs.clear();
        provider->submitted.clear();
        constexpr int pairs = 205;
        for (int i = 0; i <= pairs; ++i) {
            SPFrameGeneratorSubmitContext c;
            c.generation = generation; c.ptsUs = anchor + sourceUs(i);
            assert([g submitSourceBuffer:picture(i) context:c] == PushResult::Pushed);
        }
        [g breakPairChain];
        while ([g pendingSourceFrameCount]) usleep(1000);
        int a = 0;
        size_t generated = 0;
        size_t k = 0;
        for (; ; ++k) {
            const int64_t t = (1000000LL*k + hz/2)/hz;
            if (t > sourceUs(pairs)) break;
            assert(k < outputs.size());
            const auto &slot = outputs[k];
            assert(slot.pts == anchor + t && slot.generation == generation);
            while (a < pairs && t >= sourceUs(a+1)) ++a;
            if (t == sourceUs(a) || a == 6) {
                assert(!slot.generated && slot.source == a);
                continue;
            }
            const double exact = (1e6*k/hz - sourceUs(a)) / (sourceUs(a+1)-sourceUs(a));
            const double phase = eighths ? round(exact * 8) / 8 : exact;
            if (phase == 0 || phase == 1) {
                assert(!slot.generated && slot.source == a + int(phase));
            } else {
                assert(slot.generated && slot.source == a && generated < provider->submitted.size());
                assert(fabs(provider->submitted[generated++] - phase) < 1e-6);
            }
        }
        assert(k == outputs.size() && generated == provider->submitted.size());
    }
    [g shutdown];
    printf("%d/%d -> %d (%s) grid, original pair, seek and cut passed\n", n, d, hz, eighths ? "eighths" : "exact");
}

int main() { @autoreleasepool {
    alarm(30);
    for (int hz : {60, 120}) for (int n : {24, 25, 30, 24000, 30000})
        for (bool eighths : {true, false}) checkFile(n, n > 1000 ? 1001 : 1, hz, eighths);
    return 0;
} }
