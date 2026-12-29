#import "SPFrameBudgetGenerator.h"
#import "SPFileLowLatencyEngine.h"
#include "SPInterpolationRoutingPolicy.hpp"
#include "SPRuntimeGates.hpp"
#include <array>
#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <thread>
#include <vector>
#include <unistd.h>

using namespace sp;

@interface TimedLowLatency : SPFileLowLatencyEngine
@property int hz, sourceFPS;
@property unsigned multiPhaseJobs;
@property dispatch_group_t jobs;
@end

@implementation TimedLowLatency
- (BOOL)submitPrevious:(CVPixelBufferRef)a current:(CVPixelBufferRef)b
         previousPTSUs:(int64_t)pa currentPTSUs:(int64_t)pb phases:(NSArray<NSNumber *> *)phases
                 token:(uint64_t)token following:(SPFileFollowingFrame)lookup nextToken:(uint64_t)nextToken
            completion:(SPFRCPhasesCompletion)done {
    if (phases.count > 1) ++self.multiPhaseJobs;
    dispatch_group_enter(self.jobs);
    const int64_t start = spNowUs();
    BOOL accepted = [super submitPrevious:a current:b previousPTSUs:pa currentPTSUs:pb phases:phases token:token
        following:lookup nextToken:nextToken completion:^(uint64_t t, NSArray *outputs, double seconds, NSError *error) {
            const double ms = (spNowUs() - start) / 1000.;
            printf("hz=%d pair=%lld requested=%lu returned=%lu group_ms=%.3f vt_ms=%.3f over_period=%d\n",
                   self.hz, (pa*self.sourceFPS+500000)/1000000, phases.count, outputs.count, ms, seconds*1000, ms>1000./self.sourceFPS);
            if (error) fprintf(stderr, "%s\n", error.localizedDescription.UTF8String);
            done(t, outputs, seconds, error);
            dispatch_group_leave(self.jobs);
        }];
    if (!accepted) dispatch_group_leave(self.jobs);
    return accepted;
}
@end

static bool enabled(const char *name) {
    const char *value = getenv(name);
    return value && !strcmp(value, "1");
}

// Longer retry runs reverse at the same edge instead of leaving the frame.
static int offset(int i) {
    return 8 * (120 - std::abs(i % 240 - 120));
}

// Keep a fixed overlay on a textured scroll, without a flat border.
// The reference at each requested eighth is an independent slice.
static const uint8_t *scrollRow(int row, int displacement) {
    static const auto world=[] {
        std::vector<uint8_t> texture(2880*1080);
        for (unsigned y=0;y<1080;y++) for (unsigned x=0;x<2880;x++) {
            uint32_t v=(x/3)*0x9e3779b9u+(y/3)*0xc2b2ae35u;
            v=(v^(v>>16))*0x85ebca6bu;
            texture[y*2880+x]=uint8_t(40+((v^(v>>13))%144));
        }
        return texture;
    }();
    return world.data()+row*2880+960-displacement;
}

static CVPixelBufferRef picture(int i, bool ten = false, bool fullMotion = false) {
    CVPixelBufferRef b = nullptr;
    NSDictionary *attrs = @{(id)kCVPixelBufferIOSurfacePropertiesKey:@{}, (id)kCVPixelBufferMetalCompatibilityKey:@YES};
    const OSType format = ten ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    if (CVPixelBufferCreate(nullptr, 1920, 1080, format,
                            (__bridge CFDictionaryRef)attrs, &b) != kCVReturnSuccess) return nullptr;
    CVBufferSetAttachment(b, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(b, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(b, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVPixelBufferLockBaseAddress(b, 0);
    auto *y = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(b, 0);
    const auto pitch = CVPixelBufferGetBytesPerRowOfPlane(b, 0);
    if (ten) {
        // All four low-bit codes share the same upper byte. Losing them
        // would be invisible to an NV12-only check of a static region.
        for (int p = 0; p < 2; ++p) {
            auto *row = (uint16_t *)CVPixelBufferGetBaseAddressOfPlane(b, p);
            const size_t stride = CVPixelBufferGetBytesPerRowOfPlane(b, p) / 2;
            for (int r = 0; r < (1080 >> p); ++r, row += stride)
                for (int x = 0; x < 1920; ++x) row[x] = ((p ? 512 : 128) + (x & 3)) << 6;
        }
    } else {
        memset(y, 32, pitch*1080);
        memset(CVPixelBufferGetBaseAddressOfPlane(b, 1), 128, CVPixelBufferGetBytesPerRowOfPlane(b, 1)*540);
    }
    for (int r = 200; r < 880; ++r) for (int x = 0; x < 640; ++x) {
        const int column = 100 + offset(i) + x;
        const uint8_t code = ((x/12) ^ (r/12)) & 1 ? 212 : 74;
        if (ten) ((uint16_t *)(y + r*pitch))[column] = (code << 8) | ((column & 3) << 6);
        else y[r*pitch + column] = code;
    }
    if (fullMotion) {
        // Keep the overloaded-model fixture separate from the lossless
        // translation case. Opposite corners have independent chroma motion.
        auto *uv = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(b,1);
        size_t stride=CVPixelBufferGetBytesPerRowOfPlane(b,1);
        for (int j=0; j<16; ++j) {
            for (int x=0; x<32; ++x) {
                int value=104+((x+j+i)%48);
                if (ten) {
                    ((uint16_t *)(uv+(j+1)*stride))[x]=value<<8;
                    ((uint16_t *)(uv+(539-j)*stride))[1919-x]=(256-value)<<8;
                } else {
                    uv[(j+1)*stride+x]=value;
                    uv[(539-j)*stride+1919-x]=256-value;
                }
            }
        }
    }
    if (enabled("ODF_TEST_DETAIL_SCROLL")) {
        for (int r=0;r<1080;r++) {
            auto row=y+r*pitch;
            memcpy(row,scrollRow(r,offset(i)),1920);
            if (r>=32 && r<55) memset(row+55,228,257);
        }
    }
    CVPixelBufferUnlockBaseAddress(b, 0);
    return b;
}

static bool retainedRamp(CVPixelBufferRef b) {
    if (CVPixelBufferGetPixelFormatType(b) != kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
        CVPixelBufferGetWidth(b) != 1920 || CVPixelBufferGetHeight(b) != 1080 ||
        CVPixelBufferLockBaseAddress(b, kCVPixelBufferLock_ReadOnly)) return false;
    bool ok = true;
    for (int p = 0; p < 2; ++p) {
        const auto *row = (const uint16_t *)CVPixelBufferGetBaseAddressOfPlane(b, p);
        for (int x = 0; x < 1920; ++x)
            ok &= row[x] == ((p ? 512 : 128) + (x & 3)) << 6;
    }
    CVPixelBufferUnlockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
    return ok;
}

// Moving checkerboard edges must be as sharp as the submitted originals.
static bool sharpEdges(CVPixelBufferRef b, int displacement, bool ten) {
    if (CVPixelBufferGetWidth(b) != 1920 || CVPixelBufferGetHeight(b) != 1080 ||
        CVPixelBufferGetPixelFormatType(b) != (ten ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange :
                                                   kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) ||
        CVPixelBufferLockBaseAddress(b, kCVPixelBufferLock_ReadOnly)) return false;
    const auto *base = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(b, 0);
    const size_t pitch = CVPixelBufferGetBytesPerRowOfPlane(b, 0);
    bool ok = true;
    if (enabled("ODF_TEST_DETAIL_SCROLL")) {
        const auto uv=(const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(b,1);
        const auto stride=CVPixelBufferGetBytesPerRowOfPlane(b,1);
        uint8_t row[1920];
        for (int r=0;r<1080 && ok;r++) {
            memcpy(row,scrollRow(r,displacement),sizeof(row));
            if (r>=32 && r<55) memset(row+55,228,257);
            ok=!memcmp(base+r*pitch,row,sizeof(row));
        }
        memset(row,128,sizeof(row));
        for (int r=0;r<540 && ok;r++) ok=!memcmp(uv+r*stride,row,sizeof(row));
        CVPixelBufferUnlockBaseAddress(b,kCVPixelBufferLock_ReadOnly);
        return ok;
    }
    for (int r : {199, 200, 203, 204, 878, 879, 880}) {
        const auto *row = base + r*pitch;
        for (int x = 0; x < 1920; ++x) {
            const int local = x - 100 - displacement;
            const bool inside = r >= 200 && r < 880 && local >= 0 && local < 640;
            const int code = inside ? ((((local/12) ^ (r/12)) & 1) ? 212 : 74) : 32;
            if (ten) ok &= ((const uint16_t *)row)[x] == ((code << 8) | ((x & 3) << 6));
            else ok &= row[x] == code;
        }
    }
    CVPixelBufferUnlockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
    return ok;
}

static void pace(int64_t target) {
    // A single 200 ms startup sleep can wake 10 ms late on an Air.
    // Keep the same deadline and headroom, then finish with a short wait.
    const auto remaining = target - spNowUs();
    if (remaining > 20000)
        std::this_thread::sleep_for(std::chrono::microseconds(remaining - 15000));
    std::this_thread::sleep_for(std::chrono::microseconds(target - spNowUs()));
}

template <int pairs = 120, int fps = 24>
static bool probe(int requested, int hz) {
    TimedLowLatency *provider = [[TimedLowLatency alloc] initWithSourceFPS:fps pictures:double(requested)/fps];
    const bool ten = enabled("ODF_TEST_MAIN10_SDR");
    const bool smooth = enabled("ODF_TEST_SMOOTHNESS_FIRST");
    if (smooth) provider.preserveDetail = NO;
    if (!smooth && !provider.preserveDetail) return false;
    provider.hz = requested;
    provider.sourceFPS = fps;
    provider.jobs = dispatch_group_create();
    auto sample = picture(0); // The player also prepares the 8-bit model with NV12.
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
           requested, preparedSize.width, preparedSize.height, (spNowUs()-preparing)/1000.);
    std::atomic<int64_t> generation{1};
    std::atomic<bool> seek{false}, first{false}, running{true}, paused{false}, active{false};
    std::atomic<int> mode{SPFrameInterpolationModeDoubleRate};
    std::atomic<uint64_t> epoch{1}, late{0};
    std::atomic<double> display{double(hz)}, speed{1};
    SPFrameGeneratorLiveState live{&generation, &seek, &mode, &epoch, &first, &running, &paused,
                                    &display, &speed, &active, &late};
    const int target = pairs*hz/fps + 1;
    std::vector<bool> present(target);
    auto *seen = &present;
    std::array<std::atomic<uintptr_t>, pairs + 1> sources{};
    auto *originals = &sources;
    __block int rampErrors = 0, sourceErrors = 0, originalCount = 0;
    __block int held = 0, lateSlots = 0, offGrid = 0, generatedCount = 0;
    __block int64_t start = 0;
    SPFrameBudgetGenerator *g = [[SPFrameBudgetGenerator alloc] initWithDevice:MTLCreateSystemDefaultDevice()
        logId:21 liveState:live enqueue:^PushResult(CVPixelBufferRef b, int64_t pts, int64_t, BOOL synthetic,
            BOOL generated, CVPixelBufferRef, int64_t sourcePTS, uint64_t, uint64_t) {
            const int64_t due = start + 200000 + pts;
            const auto lag = spNowUs() - due;
            if (lag > 0) {
                ++lateSlots;
                fprintf(stderr,"late pts=%lld generated=%d delay_us=%lld\n",pts,generated,lag);
            }
            pace(due);
            if (!pts) printf("first_sink_wake_us=%lld\n",spNowUs()-due);
            const int k = int((pts*hz + 500000)/1000000);
            // Reduced 2x follows source timestamps, including VFR. Its midpoint
            // is half of the actual integer interval, not a fresh 48 Hz clock.
            auto sourceUs = [](int i) { return (1000000LL*i + fps/2)/fps; };
            const auto expected = requested == hz ? (1000000LL*k + hz/2)/hz
                : (sourceUs(k/2) + sourceUs((k+1)/2)) / 2;
            if (synthetic && !generated) ++held;
            else if (k < 0 || k >= target || expected != pts || (*seen)[k]) ++offGrid;
            else (*seen)[k] = true;
            generatedCount += generated;
            if (!synthetic) {
                const int index = int((sourcePTS*fps + 500000) / 1000000);
                if (index < 0 || index > pairs || (*originals)[index].exchange(0) != (uintptr_t)b ||
                    !sharpEdges(b, offset(index), ten)) ++sourceErrors;
                ++originalCount;
            }
            if (generated && !smooth && requested==hz && hz>48) {
                // Independent reference at the actual model phase. A fast
                // stream of repeated originals cannot satisfy this check.
                const int eighth = int((pts*fps*8 + 500000)/1000000);
                const int displacement = 960 - std::abs(eighth%1920-960);
                if (!sharpEdges(b, displacement, ten)) ++sourceErrors;
            }
            if (ten && !retainedRamp(b)) ++rampErrors;
            CVPixelBufferRelease(b);
            return PushResult::Pushed;
        } status:^(NSString *s, BOOL, int code) {
            if (code == int(SPInterpolationPolicyCode::EngineFailed)) fprintf(stderr, "%s\n", s.UTF8String);
        } queueDepth:^size_t{ return 8; }];
    SPFrameGeneratorMediaInfo info;
    info.videoWidth = 1920; info.videoHeight = 1080; info.videoFps = fps; info.frameIntervalUs = (1000000+fps/2)/fps;
    [g resetForNewMediaWithInfo:info];
    [g setPendingFileProvider:provider];
    if (![g configureFileCadenceMode:1 numerator:requested denominator:1]) return false;
    [g applyModeReset:SPFrameInterpolationModeDoubleRate];
    const double startingRate = g.reducedFileFPS;
    printf("requested=%d median_group_ms=%.3f starting_reduced_fps=%.3f\n",
           requested, provider.fileGroupSeconds * 1000., startingRate);
    start = spNowUs();
    for (int i = 0; i <= pairs; ++i) { @autoreleasepool {
        SPFrameGeneratorSubmitContext c;
        c.ptsUs = (1000000LL*i + fps/2)/fps; c.generation = 1;
        pace(start + c.ptsUs);
        auto frame = picture(i, ten, requested != hz);
        sources[i].store((uintptr_t)frame);
        if (!frame || [g submitSourceBuffer:frame context:c] != PushResult::Pushed) {
            if (frame) CVPixelBufferRelease(frame);
            break;
        }
    } }
    [g breakPairChain];
    while ([g pendingSourceFrameCount]) usleep(1000);
    dispatch_group_wait(provider.jobs, DISPATCH_TIME_FOREVER);
    const double reduced = g.reducedFileFPS;
    [g shutdown];
    const int missing = int(std::count(present.begin(), present.end(), false));
    const CGSize size = provider.fileInferenceSize;
    printf("precision=%d preserve_detail=%d originals=%d wrong_source=%d ramp_errors=%d reduced_fps=%.2f\n",
           ten ? 10 : 8, !smooth, originalCount, sourceErrors, rampErrors, reduced);
    printf("1080p %d->%d inference=%.0fx%.0f pairs=%d target_slots=%d generated=%d missing=%d held=%d off_grid_or_duplicate=%d late=%d\n",
           fps, hz, size.width, size.height, pairs, target, generatedCount, missing, held, offGrid, lateSlots);
    [provider invalidate];
    const bool native = CGSizeEqualToSize(size, CGSizeMake(1920, 1080));
    const bool exactDouble = hz != 48 || (originalCount == pairs + 1 && generatedCount == pairs);
    const bool startOK = requested == hz || (startingRate == hz && reduced == hz);
    const bool recoveryOK = !enabled("ODF_TEST_DETAIL_BUSY_RETRY") || provider.multiPhaseJobs == 1;
    return startOK && recoveryOK && (smooth || native) && !rampErrors && !sourceErrors && exactDouble &&
        CGSizeEqualToSize(preparedSize, size) && !missing && !held && !offGrid && !lateSlots;
}

int main() { @autoreleasepool {
    alarm(90);
    if (enabled("ODF_TEST_DETAIL_SCROLL") &&
        (enabled("ODF_TEST_MAIN10_SDR") ||
         enabled("ODF_TEST_DETAIL_BUSY_RETRY") || enabled("ODF_TEST_DETAIL_BUSY_START"))) return 2;
    if (enabled("ODF_TEST_DETAIL_2X")) return probe(48,48) ? 0 : 1;
    if (enabled("ODF_TEST_DETAIL_BUSY_RETRY")) return probe<360>(120,48) ? 0 : 1;
    if (enabled("ODF_TEST_DETAIL_BUSY_START")) return probe(120,48) ? 0 : 1;
    if (enabled("ODF_TEST_DETAIL_25")) return probe<125,25>(60,60) ? 0 : 1;
    const bool sixty = probe(60,60);
    const bool high = probe(120,120);
    return sixty && high ? 0 : 1;
} }
