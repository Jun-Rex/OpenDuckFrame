#import "SPFrameBudgetGenerator.h"
#include <cassert>
#include <cmath>
#include <cstdio>
#include <chrono>
#include <thread>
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
    std::atomic<int> slowGrid, slowMiddle;
    std::atomic<bool> busy;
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
    // Both take longer than a 24 FPS pair lasts.
    auto &slow = phases.count > 1 ? slowGrid : slowMiddle;
    if (busy || slow > 0) {
        if (slow > 0) --slow;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 48 * NSEC_PER_MSEC), dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0),
                       ^{ done(token, out, 0, nil); });
    } else done(token, out, 0, nil);
    return YES;
}
@end

struct Output { int64_t pts, generation; int source; bool generated; };

// 24 to 60 has no lower even rate. A Mac that is too slow for it doubles the movie, or plays the
// originals when even that is too much, and gets the grid back after ten seconds.
static void checkReduced(bool originals) {
    std::atomic<int64_t> generation{1};
    std::atomic<bool> seek{false}, first{false}, running{true}, paused{false}, active{false};
    std::atomic<int> mode{SPFrameInterpolationModeDoubleRate};
    std::atomic<uint64_t> epoch{1}, late{0};
    std::atomic<double> display{60}, speed{1};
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
    info.videoWidth = 320; info.videoHeight = 192; info.videoFps = 24; info.frameIntervalUs = 41667;
    [g resetForNewMediaWithInfo:info];
    FileTestProvider *provider = [FileTestProvider new];
    provider.usesFileEighthPhases = YES;
    provider->slowGrid = 2;
    provider->slowMiddle = originals ? 60 : 0;
    [g setPendingFileProvider:provider];
    assert([g configureFileCadenceMode:1 numerator:60 denominator:1]);
    [g applyModeReset:SPFrameInterpolationModeDoubleRate];
    auto sourceUs = [](int i) { return (1000000LL * i + 12) / 24; };
    constexpr int pairs = 700;
    for (int i = 0; i <= pairs; ++i) {
        SPFrameGeneratorSubmitContext c;
        c.generation = 1; c.ptsUs = sourceUs(i);
        assert([g submitSourceBuffer:picture(i) context:c] == PushResult::Pushed);
        if (i == 220) assert(g.reducedFileFPS == (originals ? 24 : 48));
        if (i == pairs) assert(g.reducedFileFPS == 0);
    }
    [g breakPairChain];
    while ([g pendingSourceFrameCount]) usleep(1000);
    for (size_t k = 1; k < outputs.size(); ++k) assert(outputs[k-1].pts < outputs[k].pts);
    // Well inside the reduced stretch, each original keeps its own time.
    size_t k = 0;
    while (outputs[k].pts < sourceUs(120)) ++k;
    for (int i = 120; i < 220; ++i) {
        assert(outputs[k].pts == sourceUs(i) && outputs[k].source == i && !outputs[k].generated);
        ++k;
        if (originals) continue;
        assert(outputs[k].pts == sourceUs(i) + (sourceUs(i+1) - sourceUs(i)) / 2 && outputs[k].source == i && outputs[k].generated);
        ++k;
    }
    // The grid is back: 60 even slots a second.
    while (outputs[k].pts < sourceUs(600)) ++k;
    for (int64_t tick = llround(outputs[k].pts * 60 / 1e6); k < outputs.size(); ++k, ++tick)
        assert(outputs[k].pts == (1000000LL * tick + 30) / 60);
    [g shutdown];
    printf("24 -> 60 on a slow engine: %s, then the grid again\n", originals ? "originals" : "48");
}

// Another app takes the engine from a movie at 120 until only the originals are left, and is still
// busy when the grid is tried again. Seconds of originals are queued by then. They have to stay.
static void checkBusyRetry() {
    std::atomic<int64_t> generation{1};
    std::atomic<bool> seek{false}, first{false}, running{true}, paused{false}, active{false};
    std::atomic<int> mode{SPFrameInterpolationModeDoubleRate};
    std::atomic<uint64_t> epoch{1}, late{0};
    std::atomic<double> display{120}, speed{1};
    SPFrameGeneratorLiveState live{&generation, &seek, &mode, &epoch, &first, &running, &paused,
                                    &display, &speed, &active, &late};
    std::vector<Output> outputs;
    auto *slots = &outputs;
    const auto start = std::chrono::steady_clock::now();
    SPFrameBudgetGenerator *g = [[SPFrameBudgetGenerator alloc] initWithDevice:MTLCreateSystemDefaultDevice()
        logId:21 liveState:live enqueue:^PushResult(CVPixelBufferRef b, int64_t pts, int64_t gen, BOOL,
            BOOL generated, CVPixelBufferRef, int64_t, uint64_t, uint64_t) {
            // Four times as fast as the movie plays, but no faster, so the decoder stays seconds ahead.
            std::this_thread::sleep_until(start + std::chrono::microseconds(pts / 4));
            slots->push_back({pts, gen, sourceIndex(b), bool(generated)});
            CVPixelBufferRelease(b);
            return PushResult::Pushed;
        } status:^(NSString *, BOOL, int){} queueDepth:^size_t{ return 8; }];
    SPFrameGeneratorMediaInfo info;
    info.videoWidth = 320; info.videoHeight = 192; info.videoFps = 24; info.frameIntervalUs = 41667;
    [g resetForNewMediaWithInfo:info];
    FileTestProvider *provider = [FileTestProvider new];
    provider.usesFileEighthPhases = YES;
    provider->busy = true;
    [g setPendingFileProvider:provider];
    assert([g configureFileCadenceMode:1 numerator:120 denominator:1]);
    [g applyModeReset:SPFrameInterpolationModeDoubleRate];
    int stage = 0;
    for (int i = 0; i <= 900; ++i) {
        SPFrameGeneratorSubmitContext c;
        c.generation = 1; c.ptsUs = (1000000LL * i + 12) / 24;
        assert([g submitSourceBuffer:picture(i) context:c] == PushResult::Pushed);
        const double now = g.reducedFileFPS;
        if ((stage == 0 && now == 24) || (stage == 1 && now == 0)) ++stage;
        if (stage == 2 && now == 60) { ++stage; provider->busy = false; }
    }
    [g breakPairChain];
    while ([g pendingSourceFrameCount]) usleep(1000);
    assert(stage == 3);
    for (size_t k = 1; k < outputs.size(); ++k) {
        const int64_t gap = outputs[k].pts - outputs[k-1].pts;
        assert(gap > 0 && gap <= 41668);
    }
    [g shutdown];
    puts("24 -> 120 beside a busy app: no original lost");
}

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
    assert(g.fileUsesDefaultDoubleRate);
    assert([g configureFileCadenceMode:1 numerator:60 denominator:1]);
    assert(!g.fileUsesDefaultDoubleRate);
    assert(![g configureFileCadenceMode:1 numerator:250 denominator:1]);
    assert(!g.fileUsesDefaultDoubleRate);
    assert([g configureFileCadenceMode:3 numerator:0 denominator:1]);
    assert(!g.fileUsesDefaultDoubleRate);
    assert([g configureFileCadenceMode:2 numerator:0 denominator:1]);
    assert(g.fileUsesDefaultDoubleRate);
    FileTestProvider *provider = [FileTestProvider new];
    provider.usesFileEighthPhases = eighths;
    [g setPendingFileProvider:provider];
    assert(!g.fileUsesDefaultDoubleRate);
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
    alarm(60);
    checkBusyRetry();
    for (bool originals : {false, true}) checkReduced(originals);
    for (int hz : {60, 120}) for (int n : {24, 25, 30, 24000, 30000})
        for (bool eighths : {true, false}) checkFile(n, n > 1000 ? 1001 : 1, hz, eighths);
    return 0;
} }
