#import "SPFrameBudgetGenerator.h"
#import "SPFileSceneCut.hpp"
#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <mutex>
#include <unistd.h>
#include <vector>

using namespace sp;

static void check(bool condition, const char *name) {
    if (!condition) { std::fprintf(stderr, "FAIL: %s\n", name); std::exit(1); }
}

static CVPixelBufferRef picture(bool second, int shift = 0, int flash = 0, bool dark = false) {
    CVPixelBufferRef buffer = nullptr;
    NSDictionary *props = @{(id)kCVPixelBufferIOSurfacePropertiesKey: @{}};
    check(CVPixelBufferCreate(nullptr, 320, 192, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                              (__bridge CFDictionaryRef)props, &buffer) == kCVReturnSuccess, "create frame");
    check(CVPixelBufferLockBaseAddress(buffer, 0) == kCVReturnSuccess, "lock frame");
    auto *base = static_cast<uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(buffer, 0));
    auto *uv = static_cast<uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(buffer, 1));
    for (int y = 0; y < 192; ++y) {
        for (int x = 0; x < 320; ++x) {
            const int column = (x + shift) % 320;
            const int v = second ? 120 + (column/9 + y/8) % 7 * 16 : 25 + (column/16 + y/11) % 4 * 32;
            base[x] = dark ? 16 + v/10 : std::min(235, v + flash);
        }
        base += CVPixelBufferGetBytesPerRowOfPlane(buffer, 0);
    }
    for (int y = 0; y < 96; ++y) {
        for (int x = 0; x < 320; x += 2) {
            uv[x] = dark ? 128 : second ? 76 : 166;
            uv[x+1] = dark ? 128 : second ? 169 : 78;
        }
        uv += CVPixelBufferGetBytesPerRowOfPlane(buffer, 1);
    }
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    return buffer;
}

// The mullions repeat exactly once per sampling cell. Center-only sampling
// alternates between all mullions and all panes during a continuous pan.
static void testPeriodicPan(bool vertical) {
    constexpr int width = 960, height = 560, period = 40;
    CVPixelBufferRef buffer = nullptr;
    check(CVPixelBufferCreate(nullptr, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                              nullptr, &buffer) == kCVReturnSuccess, "create window grid");
    SPFileSceneSignature previous;
    for (int shift = 0; shift <= period; shift += 2) {
        check(CVPixelBufferLockBaseAddress(buffer, 0) == kCVReturnSuccess, "lock window grid");
        auto *base = static_cast<uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(buffer, 0));
        auto *uv = static_cast<uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(buffer, 1));
        const size_t pitch = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0);
        const size_t uvPitch = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1);
        for (int y = 0; y < height; y += 2) {
            for (int x = 0; x < width; x += 2) {
                const int pos = ((vertical ? y : x) + shift) % period;
                const bool pane = pos < 18 || pos >= 22;
                const int band = ((vertical ? x : y) / 32) % 2;
                base[x] = base[x+1] = base[x+pitch] = base[x+pitch+1] = pane ? 165 + 35*band : 64 - 25*band;
                uv[x] = pane ? 160 : 128;
                uv[x+1] = pane ? 100 : 128;
            }
            base += 2*pitch;
            uv += uvPitch;
        }
        CVPixelBufferUnlockBaseAddress(buffer, 0);
        auto current = spFileSceneSignature(buffer);
        check(current.valid && !spFileSceneCut(previous, current), "periodic pan");
        previous = current;
    }
    CVPixelBufferRelease(buffer);
}

static void testClassifier() {
    testPeriodicPan(false);
    testPeriodicPan(true);
    auto sample = [](bool second, int shift, int flash, bool dark = false) {
        auto frame = picture(second, shift, flash, dark);
        auto scene = spFileSceneSignature(frame);
        CVPixelBufferRelease(frame);
        check(scene.valid, "NV12 signature");
        return scene;
    };
    const auto a = sample(false, 0, 0);
    check(spFileSceneCut(a, sample(true, 0, 0)), "hard cut");
    for (int shift : {12, 36, 84, 125}) {
        check(!spFileSceneCut(a, sample(false, shift, 0)), "pan");
        check(!spFileSceneCut(a, sample(false, shift, 85)), "pan with flash");
    }
    for (int light : {32, 90, 160, 230}) check(!spFileSceneCut(a, sample(false, 0, light)), "flash");
    check(!spFileSceneCut(sample(false, 0, 0, true), sample(true, 0, 0, true)), "dark noise");
    check(!spFileSceneCut(a, {}), "unavailable scene");

    // Flat animation cards with a sudden hue change and equal luminance.
    SPFileSceneSignature cool, warm;
    cool.valid = warm.valid = true;
    for (int i = 0; i < cool.count; ++i) {
        cool.cells[i] = {128, 174, 86};
        warm.cells[i] = {128, 82, 170};
    }
    check(spFileSceneCut(cool, warm) && spFileSceneCut(warm, cool), "equal-luma color cut");
    auto flash = cool, subtitles = cool, fade = cool;
    for (int i = 0; i < cool.count; ++i) {
        flash.cells[i].y = 220;
        if (i >= 12 * cool.columns) subtitles.cells[i] = {230, 128, 128};
        fade.cells[i] = {128, 128, 128};
    }
    check(!spFileSceneCut(cool, flash), "flat flash");
    check(!spFileSceneCut(cool, subtitles), "subtitle band");
    check(!spFileSceneCut(cool, fade), "flat desaturation");
}

// A copy provider records exactly which originals the production scheduler
// submitted. Its results are only test tokens, not measurements of inference.
@interface SceneProvider : NSObject <SPFileFrameProvider>
@property BOOL temporal;
@property BOOL crossed;
@property NSUInteger calls;
@end

static constexpr int64_t cutUs = 125000;
@implementation SceneProvider
- (void)prepareWithSample:(CVPixelBufferRef)sample completion:(void (^)(BOOL, NSString *))completion {
    completion(YES, @"");
}
- (BOOL)requiresPrecedingSource { return self.temporal; }
- (BOOL)submitPreceding:(CVPixelBufferRef)p previous:(CVPixelBufferRef)a current:(CVPixelBufferRef)b
         precedingPTSUs:(int64_t)pp previousPTSUs:(int64_t)pa currentPTSUs:(int64_t)pb
                 phases:(NSArray<NSNumber *> *)phases token:(uint64_t)token completion:(SPFRCPhasesCompletion)done {
    if (pp < cutUs && pb >= cutUs) self.crossed = YES;
    return [self submitPrevious:a current:b previousPTSUs:pa currentPTSUs:pb phases:phases token:token completion:done];
}
- (BOOL)submitPrevious:(CVPixelBufferRef)a current:(CVPixelBufferRef)b
          previousPTSUs:(int64_t)pa currentPTSUs:(int64_t)pb
                 phases:(NSArray<NSNumber *> *)phases token:(uint64_t)token completion:(SPFRCPhasesCompletion)done {
    if (pa < cutUs && pb >= cutUs) self.crossed = YES;
    self.calls++;
    NSMutableArray *outputs = [NSMutableArray array];
    for (NSUInteger i = 0; i < phases.count; ++i)
        [outputs addObject:[[SPOwnedPixelBuffer alloc] initRetainingBuffer:a]];
    if (pa == 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_MSEC),
                       dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            done(token, outputs, 0.003, nil);
        });
    } else done(token, outputs, 0, nil);
    return YES;
}
- (void)invalidate {}
@end

struct Slot { int64_t pts, base; bool synthetic, generated, heldOriginal; };

static void testRoute(bool fixed, bool temporal, bool bypass) {
    std::atomic<int64_t> generation{1};
    std::atomic<bool> seek{false}, first{false}, running{true}, paused{false}, active{false};
    std::atomic<int> mode{SPFrameInterpolationModeDoubleRate};
    std::atomic<uint64_t> epoch{1}, late{0};
    std::atomic<double> hz{60}, speed{1};
    SPFrameGeneratorLiveState live{&generation, &seek, &mode, &epoch, &first, &running, &paused,
                                    &hz, &speed, &active, &late};
    std::vector<Slot> emitted;
    std::mutex guard;
    auto *slots = &emitted;
    auto *lock = &guard;
    dispatch_semaphore_t firstOriginal = dispatch_semaphore_create(0);
    SPFrameBudgetGenerator *generator = [[SPFrameBudgetGenerator alloc] initWithDevice:MTLCreateSystemDefaultDevice()
        logId:1234 liveState:live enqueue:^PushResult(CVPixelBufferRef b, int64_t pts, int64_t gen, BOOL synth,
            BOOL generated, CVPixelBufferRef source, int64_t sourcePTS, uint64_t policy, uint64_t interrupt) {
            std::lock_guard<std::mutex> lk(*lock);
            slots->push_back({pts, sourcePTS, bool(synth), bool(generated), source == b});
            if (!synth && pts == 0) dispatch_semaphore_signal(firstOriginal);
            CVPixelBufferRelease(b);
            return PushResult::Pushed;
        } status:^(NSString *, BOOL, int){} queueDepth:^size_t{
            std::lock_guard<std::mutex> lk(*lock);
            return fixed ? 8 : std::min<size_t>(8, slots->size());
        }];
    SPFrameGeneratorMediaInfo info;
    info.videoWidth = 320; info.videoHeight = 192; info.videoFps = 24; info.frameIntervalUs = 41667;
    [generator resetForNewMediaWithInfo:info];
    SceneProvider *provider = [SceneProvider new];
    provider.temporal = temporal;
    [generator setPendingFileProvider:provider];
    check([generator configureFileCadenceMode:fixed ? 1 : 2 numerator:60 denominator:1], "configure");
    [generator applyModeReset:SPFrameInterpolationModeDoubleRate];
    for (int i = 0; i < 7; ++i) {
        SPFrameGeneratorSubmitContext ctx;
        ctx.ptsUs = (1000000LL*i + 12)/24; ctx.generation = 1;
        ctx.scanUnknown = bypass && i == 3;
        check([generator submitSourceBuffer:picture(i >= 3, i*4) context:ctx] == PushResult::Pushed, "submit");
        if (i == 0) {
            // Withhold the next decoded frame. An already scheduled original
            // does not depend on the pair. Later output must still be unique.
            check(dispatch_semaphore_wait(firstOriginal, dispatch_time(DISPATCH_TIME_NOW, 500*NSEC_PER_MSEC)) == 0,
                  "scheduled original delayed by missing lookahead");
        }
    }
    [generator breakPairChain];
    while ([generator pendingSourceFrameCount]) usleep(1000);
    const double coverage = [generator coverageRatio];
    [generator shutdown];
    check(!provider.crossed && provider.calls > 0, "no provider request straddles the cut");
    check(emitted.size() == (bypass ? 11 : fixed ? 16 : 13), "source and intermediate slot count");
    if (!fixed && !temporal) check(emitted[1].generated, "lost a timely first midpoint at depth one");
    int holds = 0, generated = 0, originals = 0;
    for (size_t i = 0; i < emitted.size(); ++i) {
        const Slot &e = emitted[i];
        if (i) check(e.pts > emitted[i-1].pts, "strict PTS order");
        if (fixed) check(e.pts == (int64_t(i) * 1000000 + 30)/60, "fixed PTS grid");
        if (e.pts > 83333 && e.pts < cutUs) {
            check(e.synthetic && !e.generated && e.heldOriginal && e.base == 83333, "cut holds original A");
            ++holds;
        }
        if (!e.synthetic) {
            if (!fixed) check(e.pts == (1000000LL*originals + 12)/24, "original source order");
            ++originals;
        }
        if (e.generated) ++generated;
    }
    check(originals == (fixed ? 4 : 7), "all scheduled originals preserved");
    check(holds == (bypass ? 0 : fixed ? 2 : 1), "all expected cut slots held");
    if (!fixed && !bypass) check(std::abs(coverage - generated / 6.) < 1e-6, "coverage excludes holds");
}

int main() { @autoreleasepool {
    alarm(10); // A bypass must not wait indefinitely for the next decoded frame.
    testClassifier();
    testRoute(false, false, true);
    testRoute(false, false, false);
    testRoute(false, true, false);
    testRoute(true, false, false);
    alarm(0);
    std::puts("File scene, clock, history and bypass tests passed");
    return 0;
} }
