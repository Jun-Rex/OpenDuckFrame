#import "SPFrameBudgetGenerator.h"
#include <cassert>
#include <cmath>
#include <cstdio>
#include <chrono>
#include <thread>
#include <vector>
#include <unistd.h>

using namespace sp;

static CVPixelBufferRef picture(int index, bool tenBit=false) {
    CVPixelBufferRef b = nullptr;
    NSDictionary *attrs = @{(id)kCVPixelBufferIOSurfacePropertiesKey:@{}};
    auto format=tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    assert(CVPixelBufferCreate(nullptr, 320, 192, format,
                               (__bridge CFDictionaryRef)attrs, &b) == kCVReturnSuccess);
    CVBufferSetAttachment(b, CFSTR("index"), (__bridge CFTypeRef)@(index), kCVAttachmentMode_ShouldPropagate);
    if (tenBit) {
        CVBufferSetAttachment(b,kCVImageBufferColorPrimariesKey,kCVImageBufferColorPrimaries_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(b,kCVImageBufferTransferFunctionKey,kCVImageBufferTransferFunction_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(b,kCVImageBufferYCbCrMatrixKey,kCVImageBufferYCbCrMatrix_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    }
    assert(CVPixelBufferLockBaseAddress(b, 0) == kCVReturnSuccess);
    for (int p = 0; p < 2; ++p) {
        const int code=p==0 ? 128 : (index<7 ? 78 : 174);
        void *base=CVPixelBufferGetBaseAddressOfPlane(b,p);
        const size_t bytes=CVPixelBufferGetBytesPerRowOfPlane(b,p)*CVPixelBufferGetHeightOfPlane(b,p);
        if (tenBit) {
            auto *samples=static_cast<uint16_t *>(base);
            for (size_t k=0; k<bytes/2; ++k) samples[k]=uint16_t((code<<8)|((k&3)<<6));
            // One 10-bit ramp within the same 8-bit code alternates
            // between 512 and 514. At 1/5 it must still read 512.
            if (!p) samples[0]=uint16_t((514-2*(index&1))<<6);
        } else memset(base,code,bytes);
    }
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
    SPOwnedPixelBuffer *hintedB, *hintedC;
    uint64_t hintedToken;
    int reused;
}
@property BOOL usesFileEighthPhases;
@property BOOL retainsFileMotionPhases;
@property int hints;
@property double fileGroupSeconds;
@property (copy) void (^onProbe)(dispatch_block_t);
@end

@implementation FileTestProvider
- (void)prepareWithSample:(CVPixelBufferRef)b completion:(void (^)(BOOL, NSString *))done { done(YES, @""); }
- (void)invalidate {}
- (uint64_t)fileMotionGuideBytes { return self.retainsFileMotionPhases ? 4096 : 0; }
- (BOOL)submitPrevious:(CVPixelBufferRef)a current:(CVPixelBufferRef)b
         previousPTSUs:(int64_t)pa currentPTSUs:(int64_t)pb phases:(NSArray<NSNumber *> *)phases
                 token:(uint64_t)token following:(SPFileFollowingFrame)lookup
             nextToken:(uint64_t)nextToken completion:(SPFRCPhasesCompletion)done {
    int64_t pc=0;
    assert(self.retainsFileMotionPhases && lookup && nextToken==token+1);
    assert(CVPixelBufferGetPixelFormatType(a)==kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
    if (hintedToken==token) {
        assert(hintedB.buffer==a && hintedC.buffer==b);
        ++reused;
    }
    if (SPOwnedPixelBuffer *following=lookup(&pc)) {
        assert(CVPixelBufferGetPixelFormatType(following.buffer)==CVPixelBufferGetPixelFormatType(a));
        hintedB=[[SPOwnedPixelBuffer alloc] initRetainingBuffer:b];
        hintedC=following;
        hintedToken=nextToken;
        const int c=sourceIndex(following.buffer);
        assert(c==sourceIndex(b)+1 && pc>pb && c!=7); // No hint across the cut.
        ++self.hints;
    }
    return [self submitPrevious:a current:b previousPTSUs:pa currentPTSUs:pb phases:phases token:token completion:done];
}
- (BOOL)submitPrevious:(CVPixelBufferRef)a current:(CVPixelBufferRef)b
         previousPTSUs:(int64_t)pa currentPTSUs:(int64_t)pb phases:(NSArray<NSNumber *> *)phases
                 token:(uint64_t)token completion:(SPFRCPhasesCompletion)done {
    assert(sourceIndex(a) + 1 == sourceIndex(b) && sourceIndex(b) != 7 && pa < pb);
    assert(phases.count && phases.count <= (self.usesFileEighthPhases ? 4 : 3));
    NSMutableArray *out = [NSMutableArray array];
    for (NSNumber *phase in phases) {
        const double p = phase.doubleValue;
        assert(p > 0 && p < 1 && (!self.usesFileEighthPhases || self.retainsFileMotionPhases || p * 8 == round(p * 8)));
        submitted.push_back(p);
        [out addObject:[[SPOwnedPixelBuffer alloc] initRetainingBuffer:a]];
    }
    if (phases.count > 1 && self.onProbe) {
        self.onProbe(^{ done(token, out, 0, nil); });
        self.onProbe = nil;
        return YES;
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

struct Output { int64_t pts, generation; int source; bool generated; int detail=-1; };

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

// Force the first multi-phase retry to finish at each of the five 25 -> 60
// alignments. Keep A in the emitter until the worker has submitted the probe.
// In the expiration case remove queue credit before the emitter can wait.
static void checkProbeBoundary(int alignment, bool expire) {
    const int turn = 245 + alignment;
    constexpr int firstIndex = 10; // Start after the color cut at index 7.
    const auto wait = [](dispatch_semaphore_t sem) {
        assert(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) == 0);
    };
    constexpr int64_t anchor = 12345678;
    std::atomic<int64_t> generation{1};
    std::atomic<bool> seek{false}, first{false}, running{true}, paused{false}, active{false};
    std::atomic<int> mode{SPFrameInterpolationModeDoubleRate};
    std::atomic<uint64_t> epoch{1}, late{0};
    // Ten seconds of wall time elapse on this pair, not the preceding one.
    std::atomic<double> display{60}, speed{(turn - 0.5) / 250.0};
    SPFrameGeneratorLiveState live{&generation, &seek, &mode, &epoch, &first, &running, &paused,
                                    &display, &speed, &active, &late};
    std::vector<Output> outputs;
    auto *slots = &outputs;
    std::atomic<size_t> depth{8};
    auto *credit = &depth;
    auto atA = dispatch_semaphore_create(0), releaseA = dispatch_semaphore_create(0);
    auto atB = dispatch_semaphore_create(0), submitted = dispatch_semaphore_create(0);
    SPFrameBudgetGenerator *g = [[SPFrameBudgetGenerator alloc] initWithDevice:MTLCreateSystemDefaultDevice()
        logId:21 liveState:live enqueue:^PushResult(CVPixelBufferRef b, int64_t pts, int64_t gen, BOOL synthetic,
            BOOL generated, CVPixelBufferRef, int64_t, uint64_t, uint64_t) {
            int index = sourceIndex(b) - firstIndex;
            slots->push_back({pts, gen, index, bool(generated)});
            CVPixelBufferRelease(b);
            if (!synthetic && index == turn - 1) {
                dispatch_semaphore_signal(atA);
                wait(releaseA);
            }
            if (!synthetic && index == turn) dispatch_semaphore_signal(atB);
            return PushResult::Pushed;
        } status:^(NSString *, BOOL, int){} queueDepth:^size_t{ return credit->load(); }];
    SPFrameGeneratorMediaInfo info;
    info.videoWidth = 320; info.videoHeight = 192; info.videoFps = 25; info.frameIntervalUs = 40000;
    [g resetForNewMediaWithInfo:info];
    FileTestProvider *provider = [FileTestProvider new];
    provider.usesFileEighthPhases = YES;
    provider.fileGroupSeconds = 0.080;
    __block dispatch_block_t complete = nil;
    provider.onProbe = ^(dispatch_block_t done) {
        complete = done;
        dispatch_semaphore_signal(submitted);
    };
    [g setPendingFileProvider:provider];
    assert([g configureFileCadenceMode:1 numerator:60 denominator:1]);
    [g applyModeReset:SPFrameInterpolationModeDoubleRate];
    assert(g.reducedFileFPS == 50);
    auto push = [&](int i) {
        SPFrameGeneratorSubmitContext c;
        c.generation = 1; c.ptsUs = anchor + i * 40000;
        assert([g submitSourceBuffer:picture(i + firstIndex) context:c] == PushResult::Pushed);
    };
    for (int i = 0; i < turn; ++i) push(i);
    wait(atA);
    push(turn);
    wait(submitted);
    if (expire) {
        depth = 1;
        dispatch_semaphore_signal(releaseA);
        wait(atB);
        depth = 8;
    }
    complete();
    complete = nil;
    if (!expire) {
        const auto limit = std::chrono::steady_clock::now() + std::chrono::seconds(2);
        while (g.reducedFileFPS && std::chrono::steady_clock::now() < limit) usleep(100);
        assert(g.reducedFileFPS == 0);
        dispatch_semaphore_signal(releaseA);
        wait(atB);
    }
    for (int i = turn + 1; i <= turn + 5; ++i) push(i);
    [g breakPairChain];
    while ([g pendingSourceFrameCount]) usleep(1000);
    assert(g.reducedFileFPS == (expire ? 50 : 0));
    [g shutdown];
    size_t k = 0;
    const int64_t seam = turn * 40000;
    for (int64_t t = 0; t <= seam; t += 20000) {
        assert(k < outputs.size() && outputs[k].pts == anchor + t);
        if (t == seam - 20000) assert(outputs[k].generated == !expire);
        if (t % 40000 == 0) assert(!outputs[k].generated && outputs[k].source == t / 40000);
        ++k;
    }
    // Preserve the fixed grid's original anchor. B covers any tick less
    // than half a display interval away. Retired probes stay at 2x instead.
    const auto nextTick = int64_t(std::ceil(seam * 60 / 1e6 + 0.5));
    for (int64_t i = expire ? turn * 2 + 1 : nextTick;; ++i) {
        int64_t t = expire ? i * 20000 : (i * 1000000 + 30) / 60;
        if (t > seam + 200000) break;
        assert(k < outputs.size() && outputs[k].pts == anchor + t);
        ++k;
    }
    assert(k == outputs.size());
}

static void checkFile(int n, int d, int hz, bool eighths, bool guided=false, bool tenBit=false) {
    constexpr int pairs = 205;
    auto lastPair = dispatch_semaphore_create(0);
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
            if (tenBit) {
                assert(CVPixelBufferGetPixelFormatType(b)==kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange);
                assert(CVPixelBufferLockBaseAddress(b,kCVPixelBufferLock_ReadOnly)==kCVReturnSuccess);
                const auto *y=static_cast<const uint16_t *>(CVPixelBufferGetBaseAddressOfPlane(b,0));
                slots->back().detail=y[0]>>6;
                for (int k=1; k<320; ++k) assert(y[k]==uint16_t((128<<8)|((k&3)<<6)));
                CVPixelBufferUnlockBaseAddress(b,kCVPixelBufferLock_ReadOnly);
            }
            if (guided && generated && sourceIndex(b)==pairs-1) dispatch_semaphore_signal(lastPair);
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
    provider.retainsFileMotionPhases = guided;
    [g setPendingFileProvider:provider];
    assert(!g.fileUsesDefaultDoubleRate);
    assert([g configureFileCadenceMode:1 numerator:hz denominator:1]);
    auto sourceUs = [&](int i) { return (1000000LL * i * d + n/2) / n; };
    for (int64_t anchor : {0LL, 12345678LL}) {
        if (anchor) { ++generation; ++epoch; }
        [g applyModeReset:SPFrameInterpolationModeDoubleRate];
        outputs.clear();
        provider->submitted.clear();
        // A rapid seek can expose one earlier keyframe, then decode
        // dozens of target frames before the UI accepts the landing.
        constexpr int64_t leadUs=833333;
        if (anchor) {
            seek=true;
            SPFrameGeneratorSubmitContext preview;
            preview.generation=generation; preview.ptsUs=anchor-leadUs; preview.catchUpActive=true;
            assert([g submitSourceBuffer:picture(-1,tenBit) context:preview]==PushResult::Pushed);
        }
        // Hold the first completion while the decoder supplies more real
        // neighbors. The provider must still receive only one job at a time.
        auto held=dispatch_semaphore_create(0);
        __block dispatch_block_t resume=nil;
        if (guided && !anchor) provider.onProbe=^(dispatch_block_t completion) {
            resume=completion;
            dispatch_semaphore_signal(held);
        };
        for (int i = 0; i <= pairs; ++i) {
            SPFrameGeneratorSubmitContext c;
            if (i==42) seek=false;
            c.catchUpActive=seek.load();
            c.reachedSeekTarget=seek.load();
            c.generation = generation; c.ptsUs = anchor + sourceUs(i);
            assert([g submitSourceBuffer:picture(i,tenBit) context:c] == PushResult::Pushed);
            if (i==12 && guided && !anchor) {
                assert(dispatch_semaphore_wait(held,dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC))==0);
                resume();
            }
        }
        if (guided && !anchor) {
            // No more arrivals and no end-of-file yet. Drain the reserved
            // last pair while there is still lead, without waiting for C.
            assert(dispatch_semaphore_wait(lastPair,dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC))==0);
            assert(provider.hints>0 && provider->reused>0);
        }
        [g breakPairChain];
        while ([g pendingSourceFrameCount]) usleep(1000);
        if (anchor) {
            assert(!outputs.empty() && outputs.front().pts==anchor-leadUs &&
                   !outputs.front().generated && outputs.front().source==-1);
            outputs.erase(outputs.begin());
        }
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
            if (tenBit && !slot.generated) assert(slot.detail==514-2*(slot.source&1));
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
                assert(fabs(provider->submitted[generated++] - (guided ? exact : phase)) < 1e-6);
                if (tenBit) {
                    const double position=guided ? exact : phase;
                    assert(slot.detail==512+std::lround(2*((a&1) ? position : 1-position)));
                }
            }
        }
        assert(k == outputs.size() && generated == provider->submitted.size());
    }
    [g shutdown];
    printf("%d/%d -> %d (%s) grid, original pair, seek and cut passed\n", n, d, hz, tenBit ? "motion P010" : guided ? "motion" : eighths ? "eighths" : "exact");
}

int main() { @autoreleasepool {
    alarm(60);
    for (int i = 0; i < 5; i++) checkProbeBoundary(i, false);
    checkProbeBoundary(2, true);
    puts("25 -> 60 recovery: all five alignments and expired probe passed");
    checkBusyRetry();
    for (bool originals : {false, true}) checkReduced(originals);
    for (int hz : {60, 120}) for (int n : {24, 25, 30, 24000, 30000})
        for (bool eighths : {true, false}) checkFile(n, n > 1000 ? 1001 : 1, hz, eighths);
    checkFile(24,1,60,true,true);
    checkFile(24,1,60,true,true,true);
    checkFile(24000,1001,120,true,true);
    return 0;
} }
