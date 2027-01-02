#import "SPFRCEngine.h"
#include <atomic>
#include <memory>
#include "SPPlaybackBars.hpp"

using sp::picture::BarRect;

@interface SPFrameBudgetMetal (Picture)
- (BOOL)encodePicture:(CVPixelBufferRef)frame toRGBA:(CVPixelBufferRef)rgba origin:(CGPoint)origin
        commandBuffer:(id<MTLCommandBuffer>)cb owners:(NSMutableArray *)owners;
- (BOOL)encodePictureRGBA:(CVPixelBufferRef)rgba toFrame:(CVPixelBufferRef)frame origin:(CGPoint)origin
                  source:(CVPixelBufferRef)source visible:(CGRect)visible
            commandBuffer:(id<MTLCommandBuffer>)cb owners:(NSMutableArray *)owners;
@end
#import "SPMotionFrameCompatibility.hpp"
#import "SPRuntimeGates.hpp"
#import "SPFRCContinuity.hpp"
#import "SPFRCLevels.hpp"

#import <CoreMedia/CoreMedia.h>
#import <VideoToolbox/VideoToolbox.h>
#import <os/signpost.h>

#include <algorithm>
#include <mutex>
#include <vector>

static NSError *SPFRCError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"dev.openduckframe.FRCEngine" code:code
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @""}];
}

static os_log_t SPFRCTrace(void) {
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ log = os_log_create("app.chuanflow.throughput", "FRC"); });
    return log;
}

// Display metadata stays immutable. Reconstruction has already consumed any EL.
static void SPFRCCopyStaticAttachments(CVPixelBufferRef source, CVPixelBufferRef destination, bool reconstructed) {
    // Each engine owns its output pool and fixed reconstruction mode. Ordinary
    // engines never attach DV data, so their outputs need no DV pool cleanup.
    if (reconstructed) sp::spMotionCopyDoviMetadata(source, destination);
    for (size_t i = 0; i < sp::kMotionStaticImageAttachmentKeyCount; ++i) {
        CFStringRef key = sp::kMotionStaticImageAttachmentKeys[i];
        CVAttachmentMode mode = kCVAttachmentMode_ShouldNotPropagate;
        CFTypeRef value = CVBufferCopyAttachment(source, key, &mode);
        if (!value) { CVBufferRemoveAttachment(destination, key); continue; }
        CVBufferSetAttachment(destination, key, value, mode);
        CFRelease(value);
    }
    if (reconstructed) {
        CVBufferSetAttachment(destination, kSPDoviReconstructedFrame, kCFBooleanTrue, kCVAttachmentMode_ShouldNotPropagate);
        CVBufferSetAttachment(destination, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(destination, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(destination, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(destination, kCVImageBufferChromaLocationTopFieldKey, kCVImageBufferChromaLocation_Center, kCVAttachmentMode_ShouldPropagate);
        CVBufferRemoveAttachment(destination, kCVImageBufferChromaLocationBottomFieldKey);
        CVBufferRemoveAttachment(destination, kCVImageBufferCGColorSpaceKey);
        CVBufferRemoveAttachment(destination, kCVImageBufferICCProfileKey);
        CVBufferRemoveAttachment(destination, kCVImageBufferGammaLevelKey);
    }
}

struct SPFRCSession {
    BarRect requested, area;
    id processor = nil;
    CVPixelBufferRef rgbaA = nullptr;
    CVPixelBufferRef rgbaB = nullptr;
    CVPixelBufferRef rgbaOut = nullptr;
    CVPixelBufferRef phaseRGBA[3] = {};
    ~SPFRCSession() {
        if (@available(macOS 15.4, *)) {
            VTFrameProcessor *proc = processor;
            if (proc) dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{ [proc endSession]; });
        }
        for (auto b : {rgbaA,rgbaB,rgbaOut,phaseRGBA[0],phaseRGBA[1],phaseRGBA[2]})
            if (b) CVPixelBufferRelease(b);
    }
};

struct SPFRCSlot {
    std::shared_ptr<SPFRCSession> session, ready;
    sp::picture::PicturePair picture{};
    BOOL busy = NO;
    BOOL retiring = NO;
    CVPixelBufferRef sourceA = nullptr;
    CVPixelBufferRef sourceB = nullptr;
    CVPixelBufferRef cachedB = nullptr;
    uint64_t cachedID = 0, cachedGeneration = 0, cachedClockEpoch = 0;
    CMTime cachedPTS = kCMTimeInvalid;
    uint64_t pendingID = 0, pendingGeneration = 0, pendingClockEpoch = 0;
    BOOL liveContinuity = NO;
    uint64_t token = 0;
    SPFRCPairLevels levels; // how bright the last pair of this session was
    BOOL remade = NO;
    int64_t startUs = 0;
    int64_t expectedFinishUs = 0;
    SPFRCEngineCompletion completion = nil;
    SPFRCPhasesCompletion phasesCompletion = nil;
    BOOL phaseMode = NO;
    BOOL sequential = NO;
    BOOL hasReference = NO;
    uint64_t pictureEpoch = 0;
    int phaseCount = 0;
    CMTime ptsA = kCMTimeInvalid;
    CMTime ptsB = kCMTimeInvalid;
    float phaseValues[3] = {};
    int64_t frcStartUs = 0;
    double convertGpuSec = 0.0;
    int64_t r8InputDoneUs = 0, r8ProcessQueueUs = 0, r8VTDoneUs = 0, r8OutputStartUs = 0, r8OutputDoneUs = 0;
    double r8InputGPUms = 0, r8OutputGPUms = 0;
    uint64_t r8FrameA = 0, r8FrameB = 0, r8Generation = 0, r8ClockEpoch = 0;
    unsigned r9SlotID = 0;
    int r9ContinuityReason = 0;
};

@implementation SPOwnedPixelBuffer {
    CVPixelBufferRef _buffer;
}

- (instancetype)initWithBufferNoCopy:(CVPixelBufferRef)buffer {
    if (!(self = [super init])) {
        if (buffer) CVPixelBufferRelease(buffer);
        return nil;
    }
    _buffer = buffer;
    return self;
}

- (instancetype)initRetainingBuffer:(CVPixelBufferRef)buffer {
    if (buffer) CVPixelBufferRetain(buffer);
    return [self initWithBufferNoCopy:buffer];
}

- (void)dealloc {
    if (_buffer) CVPixelBufferRelease(_buffer);
}

- (CVPixelBufferRef)buffer { return _buffer; }

@end

@implementation SPFRCEngine {
    SPFrameBudgetMetal *_metal;
    dispatch_queue_t _q;
    std::mutex _mtx;
    std::vector<SPFRCSlot> _slots;
    CVPixelBufferPoolRef _outputPool;
    NSDictionary *_outputAux;
    BOOL _invalidated;
    double _latencyEwma;
    double _frcCoreEwma;
    double _convertGpuEwma;
    uint64_t _completed, _failed;
    uint64_t _randomModes, _sequentialModes, _continuityResets;
    int64_t _windowStartUs;
    uint64_t _windowPairs;
    SPFRCQuality _quality;
    sp::picture::PlaybackBars _bars;
    BarRect _requested;
    uint64_t _pictureEpoch, _generation, _clockEpoch;
    BOOL _preparing;
}

static std::atomic<int> gFRCAvailability{-1};

+ (BOOL)isAvailable {
    const int v = gFRCAvailability.load(std::memory_order_acquire);
    if (v >= 0) return v != 0;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        BOOL available = NO;
        if (@available(macOS 15.4, *)) {
            available = VTFrameRateConversionConfiguration.isSupported;
        }
        gFRCAvailability.store(available ? 1 : 0, std::memory_order_release);
    });
    return gFRCAvailability.load(std::memory_order_acquire) != 0;
}

+ (int)availabilityIfResolved {
    return gFRCAvailability.load(std::memory_order_acquire);
}

+ (void)resolveAvailabilityAsync {
    if (gFRCAvailability.load(std::memory_order_acquire) >= 0) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ (void)[SPFRCEngine isAvailable]; });
}

- (nullable instancetype)initWithMetal:(SPFrameBudgetMetal *)metal
                              sessions:(unsigned)sessions
                        outputCapacity:(NSUInteger)outputCapacity
                                 error:(NSError **)error {
    return [self initWithMetal:metal sessions:sessions outputCapacity:outputCapacity
                       quality:SPFRCQualityNormal sample:nullptr error:error];
}

- (nullable instancetype)initWithMetal:(SPFrameBudgetMetal *)metal
                              sessions:(unsigned)sessions
                        outputCapacity:(NSUInteger)outputCapacity
                               quality:(SPFRCQuality)quality
                                 error:(NSError **)error {
    return [self initWithMetal:metal sessions:sessions outputCapacity:outputCapacity
                       quality:quality sample:nullptr error:error];
}

- (nullable instancetype)initWithMetal:(SPFrameBudgetMetal *)metal
                              sessions:(unsigned)sessions
                        outputCapacity:(NSUInteger)outputCapacity
                               quality:(SPFRCQuality)quality
                                sample:(nullable CVPixelBufferRef)sample
                                 error:(NSError **)error {
    if (!(self = [super init])) return nil;
    _quality = quality == SPFRCQualityHigh ? SPFRCQualityHigh : SPFRCQualityNormal;
    if (!self.class.isAvailable) {
        if (error) *error = SPFRCError(1, @"VTFrameRateConversion unavailable");
        return nil;
    }
    _metal = metal;
    _requested={0,0,int(metal.width),int(metal.height)};
    if (@available(macOS 15.4, *)) {
        if (sample && sp::picture::extent(sample)==_requested)
            _requested=sp::picture::supported(_bars.sample(sample),_requested,VTFrameRateConversionConfiguration.class);
    }
    _q = dispatch_queue_create("dev.openduckframe.frc-engine",
                               dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    const uint64_t pixels = (uint64_t)metal.width * metal.height;
    _latencyEwma = pixels >= 6000000ULL ? 0.165 : (pixels >= 1800000ULL ? 0.055 : 0.030);
    NSDictionary *poolAttrs = @{
        (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(metal.outputPixelFormat),
        (__bridge NSString *)kCVPixelBufferWidthKey: @(metal.width),
        (__bridge NSString *)kCVPixelBufferHeightKey: @(metal.height),
        (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (__bridge NSString *)kCVPixelBufferMetalCompatibilityKey: @YES,
    };

    NSDictionary *poolOpts = @{(__bridge NSString *)kCVPixelBufferPoolMaximumBufferAgeKey: @2.0};
    if (CVPixelBufferPoolCreate(kCFAllocatorDefault, (__bridge CFDictionaryRef)poolOpts,
                                (__bridge CFDictionaryRef)poolAttrs, &_outputPool) != kCVReturnSuccess) {
        if (error) *error = SPFRCError(2, @"output pool");
        return nil;
    }
    _outputAux = @{(__bridge NSString *)kCVPixelBufferPoolAllocationThresholdKey: @(MAX((NSUInteger)4, outputCapacity))};
    _windowStartUs = spNowUs();
    if (![self setSessionCount:MAX(1u, MIN(8u, sessions)) error:error]) {
        [self invalidate];
        return nil;
    }
    return self;
}

- (void)dealloc {
    [self invalidate];
    if (spDebug()) NSLog(@"[FRC] 引擎释放（完成 %llu 失败 %llu）", (unsigned long long)_completed, (unsigned long long)_failed);
    if (_outputPool) { CFRelease(_outputPool); _outputPool = nullptr; }
}

- (SPFrameBudgetMetal *)metal { return _metal; }

- (unsigned)sessionCount {
    std::lock_guard<std::mutex> lock(_mtx);
    unsigned n = 0;
    for (auto &s : _slots) if (!s.retiring) n++;
    return n;
}

- (unsigned)busyCount {
    std::lock_guard<std::mutex> lock(_mtx);
    unsigned n = 0;
    for (auto &s : _slots) if (s.busy) n++;
    return n;
}

- (double)latencyEstimateSec {
    std::lock_guard<std::mutex> lock(_mtx);
    return _latencyEwma;
}
- (double)frcCoreEstimateSec { std::lock_guard<std::mutex> lock(_mtx); return _frcCoreEwma; }
- (double)conversionGPUEstimateSec { std::lock_guard<std::mutex> lock(_mtx); return _convertGpuEwma; }

- (void)noteConvertGPUSeconds:(double)sec forToken:(uint64_t)token {
    std::lock_guard<std::mutex> lock(_mtx);
    for (auto &s : _slots) if (s.busy && s.token == token) { s.convertGpuSec += sec; break; }
}

- (void)r8Stage:(uint64_t)token stage:(int)stage gpuMs:(double)gpuMs {
    if (!self.diagnosticHandler) return;
    std::lock_guard<std::mutex> lock(_mtx);
    for (auto &s : _slots) if (s.busy && s.token == token) {
        int64_t now = spNowUs();
        switch (stage) {
            case 1: s.r8InputDoneUs=now; s.r8InputGPUms=gpuMs; break;
            case 2: s.r8ProcessQueueUs=now; break;
            case 3: s.r8VTDoneUs=now; break;
            case 4: s.r8OutputStartUs=now; break;
            case 5: s.r8OutputDoneUs=now; s.r8OutputGPUms=gpuMs; break;
        }
        break;
    }
}

- (uint64_t)completedPairs { std::lock_guard<std::mutex> lock(_mtx); return _completed; }
- (uint64_t)failedPairs { std::lock_guard<std::mutex> lock(_mtx); return _failed; }

- (void)resetThroughputWindow {
    std::lock_guard<std::mutex> lock(_mtx);
    _windowStartUs = spNowUs();
    _windowPairs = 0;
}

- (double)throughputWindowPairsPerSecond {
    std::lock_guard<std::mutex> lock(_mtx);
    const double elapsed = (spNowUs() - _windowStartUs) / 1e6;
    return elapsed > 0.05 ? (double)_windowPairs / elapsed : 0.0;
}

- (uint64_t)throughputWindowPairs { std::lock_guard<std::mutex> lock(_mtx); return _windowPairs; }

#pragma mark - Sessions

static CVPixelBufferRef SPFRCCreateRGBA(uint32_t w, uint32_t h) {
    NSDictionary *attrs = @{
        (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (__bridge NSString *)kCVPixelBufferMetalCompatibilityKey: @YES,
    };
    CVPixelBufferRef b = nullptr;
    if (CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_64RGBAHalf,
                            (__bridge CFDictionaryRef)attrs, &b) != kCVReturnSuccess) return nullptr;
    return b;
}

- (BOOL)openSession:(SPFRCSession &)slot area:(BarRect)area error:(NSError **)error {
    slot.requested=area;
    if (@available(macOS 15.4, *)) {
        BarRect full{0,0,int(_metal.width),int(_metal.height)};
        // Some runtimes report an unsupported crop only at session start.
        // Remember the requested rectangle so it is not retried every pair.
        NSError *cause=nil;
        if ([self startSession:slot area:area error:&cause]) return YES;
        if (area!=full && (([cause.domain isEqual:VTFrameProcessorErrorDomain] &&
            cause.code==VTFrameProcessorUnsupportedResolution) ||
            ([cause.domain isEqual:@"dev.openduckframe.FRCEngine"] && cause.code==3)))
            return [self startSession:slot area:full error:error];
        if (error) *error=cause;
        return NO;
    }
    if (error) *error = SPFRCError(1, @"VTFrameRateConversion unavailable");
    return NO;
}

- (BOOL)startSession:(SPFRCSession &)slot area:(BarRect)area error:(NSError **)error {
    slot.area=area;
    if (@available(macOS 15.4, *)) {
        const VTFrameRateConversionConfigurationQualityPrioritization quality =
            _quality == SPFRCQualityHigh
                ? VTFrameRateConversionConfigurationQualityPrioritizationQuality
                : VTFrameRateConversionConfigurationQualityPrioritizationNormal;
        VTFrameRateConversionConfiguration *cfg = [[VTFrameRateConversionConfiguration alloc]
            initWithFrameWidth:area.width() frameHeight:area.height() usePrecomputedFlow:NO
            qualityPrioritization:quality
            revision:VTFrameRateConversionConfigurationRevision1];
        if (!cfg) {
            if (error) *error = SPFRCError(3, @"FRC configuration rejected");
            return NO;
        }
        VTFrameProcessor *proc = [[VTFrameProcessor alloc] init];
        NSError *e = nil;
        if (![proc startSessionWithConfiguration:cfg error:&e]) {
            if (error) *error = e ?: SPFRCError(4, @"FRC session");
            return NO;
        }
        slot.processor = proc;
        slot.rgbaA = SPFRCCreateRGBA(area.width(), area.height());
        slot.rgbaB = SPFRCCreateRGBA(area.width(), area.height());
        slot.rgbaOut = SPFRCCreateRGBA(area.width(), area.height());
        if (!slot.rgbaA || !slot.rgbaB || !slot.rgbaOut) {
            if (error) *error = SPFRCError(5, @"RGBA buffers");
            return NO;
        }
        return YES;
    }
    if (error) *error = SPFRCError(1, @"VTFrameRateConversion unavailable");
    return NO;
}

- (void)closeSlot:(SPFRCSlot &)slot {
    if (slot.cachedB) CVPixelBufferRelease(slot.cachedB);
}

- (void)installReadyLocked:(SPFRCSlot &)slot {
    if (!slot.ready || slot.busy || slot.retiring) return;
    if (slot.ready->requested!=_requested) { slot.ready.reset(); return; }
    if (slot.cachedB) { CVPixelBufferRelease(slot.cachedB); slot.cachedB=nullptr; ++_continuityResets; }
    slot.session=std::move(slot.ready);
    slot.levels={};
    slot.hasReference=NO;
}

- (void)resetPicturesLocked {
    ++_pictureEpoch;
    _bars.resetPictureTracking();
    for (auto &s : _slots) {
        s.ready.reset();
        if (s.cachedB) { CVPixelBufferRelease(s.cachedB); s.cachedB=nullptr; ++_continuityResets; }
        s.hasReference=NO;
    }
}

- (void)resetPictureTracking {
    std::lock_guard<std::mutex> lock(_mtx);
    [self resetPicturesLocked];
}

// The planner can own multiple independent VT lanes. Prepare one replacement
// at a time. A busy lane retains its old references until its last callback.
- (void)trackLocked:(SPFRCSlot &)slot a:(CVPixelBufferRef)a b:(CVPixelBufferRef)b
               ptsA:(CMTime)ta ptsB:(CMTime)tb generation:(uint64_t)generation clock:(uint64_t)clock {
    if (_generation!=generation || _clockEpoch!=clock) {
        [self resetPicturesLocked];
        _generation=generation; _clockEpoch=clock;
    }
    auto full=sp::picture::extent(a);
    slot.pictureEpoch=_pictureEpoch;
    slot.picture=_bars.pair(a,b,ta,tb);
    if (@available(macOS 15.4, *))
        slot.picture.session=sp::picture::supported(slot.picture.session,full,VTFrameRateConversionConfiguration.class);
    _requested=slot.picture.session;
    if (slot.session->requested==_requested || _preparing) return;
    for (auto &s : _slots) if (s.ready) return;
    _preparing=YES;
    auto old=slot.session;
    auto area=_requested;
    auto epoch=_pictureEpoch;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
        {
            std::lock_guard<std::mutex> lock(self->_mtx);
            if (epoch!=self->_pictureEpoch || area!=self->_requested) { self->_preparing=NO; return; }
        }
        auto next=std::make_shared<SPFRCSession>();
        BOOL ok=[self openSession:*next area:area error:nullptr];
        std::lock_guard<std::mutex> lock(self->_mtx);
        self->_preparing=NO;
        if (!ok || self->_invalidated || epoch!=self->_pictureEpoch || area!=self->_requested) return;
        for (auto &s : self->_slots) if (s.session==old && !s.retiring) {
            s.ready=next;
            [self installReadyLocked:s];
            break;
        }
    });
}

- (BOOL)setSessionCount:(unsigned)sessions error:(NSError **)error {
    sessions = MAX(1u, MIN(8u, sessions));

    std::vector<SPFRCSlot> added;
    unsigned current;
    BarRect requested;
    {
        std::lock_guard<std::mutex> lock(_mtx);
        if (_invalidated) return NO;
        requested = _requested;
        current = 0;
        for (auto &s : _slots) if (!s.retiring) current++;
    }
    if (sessions > current) {
        const int64_t t0 = spNowUs();
        BarRect full{0,0,int(_metal.width),int(_metal.height)};
        auto prepare = [&](BarRect area, NSError **failure) {
            for (unsigned i = current; i < sessions; ++i) {
                auto &slot=added.emplace_back();
                slot.session=std::make_shared<SPFRCSession>();
                slot.session->requested=requested;
                if (![self startSession:*slot.session area:area error:failure]) return false;
            }
            return true;
        };
        // Keep every lane at one size. A full-frame fallback still masks the requested bars.
        if (requested==full || !prepare(requested,nullptr)) {
            added.clear();
            if (!prepare(full,error)) return NO;
        }
        {
            std::lock_guard<std::mutex> lock(_mtx);
            if (!_invalidated) {
                for (auto &s : _slots) if (s.retiring && !added.empty()) { s.retiring = NO; added.pop_back(); }
                for (auto &s : added) _slots.push_back(std::move(s));
            }
        }
        if (spDebug()) NSLog(@"[FRC] 会话数 %u→%u（建会话 %.0fms）", current, sessions, (spNowUs() - t0) / 1e3);
        return YES;
    }
    std::vector<SPFRCSlot> toClose;
    {
        std::lock_guard<std::mutex> lock(_mtx);
        unsigned keep = sessions;
        for (size_t i = 0; i < _slots.size(); ++i) {
            SPFRCSlot &s = _slots[i];
            if (s.retiring) continue;
            if (keep > 0) { keep--; continue; }
            if (s.busy) { s.retiring = YES; continue; }
            toClose.push_back(s);
            _slots.erase(_slots.begin() + (long)i);
            --i;
        }
    }
    for (auto &s : toClose) [self closeSlot:s];
    if (spDebug()) NSLog(@"[FRC] 会话数 %u→%u", current, sessions);
    return YES;
}

- (void)invalidate {
    std::vector<SPFRCSlot> toClose;
    {
        std::lock_guard<std::mutex> lock(_mtx);
        if (_invalidated) return;
        _invalidated = YES;
        [self resetPicturesLocked];
        for (size_t i = 0; i < _slots.size(); ++i) {
            if (_slots[i].busy) { _slots[i].retiring = YES; continue; }
            toClose.push_back(_slots[i]);
            _slots.erase(_slots.begin() + (long)i);
            --i;
        }
    }
    for (auto &s : toClose) [self closeSlot:s];
}

- (void)flushIdleOutputBuffers {
    if (_outputPool) CVPixelBufferPoolFlush(_outputPool, kCVPixelBufferPoolFlushExcessBuffers);
}

- (void)copySlotBusyRemaining:(double *)out count:(unsigned)count {
    std::lock_guard<std::mutex> lock(_mtx);
    const int64_t now = spNowUs();
    unsigned n = 0;
    for (auto &s : _slots) {
        if (s.retiring || n >= count) continue;
        out[n++] = s.busy ? MAX(0.0, (s.expectedFinishUs - now) / 1e6) : 0.0;
    }
    for (; n < count; ++n) out[n] = 0.0;
}

#pragma mark - Submission

- (BOOL)submitPairWithFrameA:(CVPixelBufferRef)frameA
                      frameB:(CVPixelBufferRef)frameB
                       token:(uint64_t)token
                  completion:(SPFRCEngineCompletion)completion {
    return [self submitPairWithFrameA:frameA frameB:frameB ptsA:CMTimeMake(0, 48000)
                              ptsB:CMTimeMake(2002, 48000) token:token completion:completion];
}

- (BOOL)submitPairWithFrameA:(CVPixelBufferRef)frameA
                      frameB:(CVPixelBufferRef)frameB
                        ptsA:(CMTime)ptsA
                        ptsB:(CMTime)ptsB
                       token:(uint64_t)token
                  completion:(SPFRCEngineCompletion)completion {
    if (!frameA || !frameB || !completion) return NO;
    if (!CMTIME_IS_NUMERIC(ptsA) || !CMTIME_IS_NUMERIC(ptsB) || CMTimeCompare(ptsA, ptsB) >= 0) return NO;
    size_t idx = SIZE_MAX;
    {
        std::lock_guard<std::mutex> lock(_mtx);
        if (_invalidated) return NO;
        for (size_t i = 0; i < _slots.size(); ++i) {
            if (!_slots[i].busy && !_slots[i].retiring) { idx = i; break; }
        }
        if (idx == SIZE_MAX) return NO;
        SPFRCSlot &s = _slots[idx];
        if (s.cachedB) { CVPixelBufferRelease(s.cachedB); s.cachedB = nullptr; _continuityResets++; }
        [self trackLocked:s a:frameA b:frameB ptsA:ptsA ptsB:ptsB generation:0 clock:0];
        s.liveContinuity = NO;
        s.busy = YES;
        s.token = token;
        s.remade = NO;
        s.startUs = spNowUs();
        s.expectedFinishUs = s.startUs + (int64_t)(_latencyEwma * 1e6);
        s.completion = completion;
        s.phasesCompletion = nil;
        s.phaseMode = NO;
        s.phaseCount = 0;
        s.sequential = NO;
        s.ptsA = ptsA;
        s.ptsB = ptsB;
        s.sourceA = CVPixelBufferRetain(frameA);
        s.sourceB = CVPixelBufferRetain(frameB);
    }
    [self encodeInput:token];
    return YES;
}

- (void)encodeInput:(uint64_t)token {
    SPFRCSlot slot;
    if (![self lookupToken:token slot:&slot]) return;
    auto &session=*slot.session;
    if (slot.phaseMode && ![self ensurePhaseBuffers:session]) {
        [self completeToken:token output:nullptr error:SPFRCError(5, @"RGBA buffers")];
        return;
    }
    [_metal adoptColorMatrixFromFrame:slot.sourceA];
    NSMutableArray *owners = [NSMutableArray array];
    id<MTLCommandBuffer> cb = [_metal.commandQueue commandBuffer];
    auto origin=CGPointMake(session.area.left,session.area.top);
    BOOL skipA=slot.liveContinuity && slot.sequential;
    if ((!skipA && ![_metal encodePicture:slot.sourceA toRGBA:session.rgbaA origin:origin commandBuffer:cb owners:owners]) ||
        ![_metal encodePicture:slot.sourceB toRGBA:session.rgbaB origin:origin commandBuffer:cb owners:owners]) {
        [self completeToken:token output:nullptr error:SPFRCError(6, @"input conversion encode")];
        return;
    }
    BOOL phaseMode=slot.phaseMode;
    [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
        (void)owners;
        if (done.status != MTLCommandBufferStatusCompleted) {
            [self completeToken:token output:nullptr error:SPFRCError(7, @"input conversion GPU")];
            return;
        }
        [self noteConvertGPUSeconds:(done.GPUEndTime - done.GPUStartTime) forToken:token];
        if (phaseMode) [self r8Stage:token stage:1 gpuMs:(done.GPUEndTime - done.GPUStartTime) * 1000.0];
        dispatch_async(self->_q, ^{ [self processToken:token]; });
    }];
    [cb commit];
}

- (BOOL)lookupToken:(uint64_t)token slot:(SPFRCSlot *)out {
    std::lock_guard<std::mutex> lock(_mtx);
    for (auto &s : _slots) {
        if (s.busy && s.token == token) { *out = s; return YES; }
    }
    return NO;
}

- (void)processToken:(uint64_t)token {
    SPFRCSlot slot;
    if (![self lookupToken:token slot:&slot]) return;
    if (slot.phaseMode) {
        [self processPhaseToken:token];
        return;
    }
    if (@available(macOS 15.4, *)) {
        VTFrameProcessorFrame *fa = [[VTFrameProcessorFrame alloc] initWithBuffer:slot.session->rgbaA
                                                            presentationTimeStamp:slot.ptsA];
        VTFrameProcessorFrame *fb = [[VTFrameProcessorFrame alloc] initWithBuffer:slot.session->rgbaB
                                                            presentationTimeStamp:slot.ptsB];
        CMTime delta = CMTimeConvertScale(CMTimeSubtract(slot.ptsB, slot.ptsA), 1000000000,
                                           kCMTimeRoundingMethod_RoundHalfAwayFromZero);
        VTFrameProcessorFrame *fo = [[VTFrameProcessorFrame alloc] initWithBuffer:slot.session->rgbaOut
                                                            presentationTimeStamp:CMTimeAdd(slot.ptsA, CMTimeMultiplyByFloat64(delta, 0.5))];
        VTFrameRateConversionParameters *params = fa && fb && fo ? [[VTFrameRateConversionParameters alloc]
            initWithSourceFrame:fa nextFrame:fb opticalFlow:nil interpolationPhase:@[@0.5f]
            submissionMode:VTFrameRateConversionParametersSubmissionModeRandom
            destinationFrames:@[fo]] : nil;
        if (!params) {
            [self completeToken:token output:nullptr error:SPFRCError(8, @"FRC parameters")];
            return;
        }
        {
            std::lock_guard<std::mutex> lock(_mtx);
            for (auto &s : _slots) if (s.busy && s.token == token) { s.frcStartUs = spNowUs(); break; }
        }
        SPFRCEngine *s = self;
        const BOOL trace = [[[NSProcessInfo processInfo] environment][@"CHUANFLOW_THROUGHPUT_TRACE"] isEqualToString:@"1"];
        const os_signpost_id_t signpost = trace ? os_signpost_id_generate(SPFRCTrace()) : OS_SIGNPOST_ID_INVALID;
        if (trace) os_signpost_interval_begin(SPFRCTrace(), signpost, "FRC VT", "mode=%{public}s", slot.sequential ? "sequential" : "random");
        [(VTFrameProcessor *)slot.session->processor processWithParameters:params
                                               completionHandler:^(id<VTFrameProcessorParameters> p, NSError *err) {
            (void)p;
            if (trace) os_signpost_interval_end(SPFRCTrace(), signpost, "FRC VT");
            const int64_t doneUs = spNowUs();
            dispatch_async(s->_q, ^{
                {
                    std::lock_guard<std::mutex> lock(s->_mtx);
                    for (auto &sl : s->_slots) {
                        if (!sl.busy || sl.token != token || sl.frcStartUs == 0) continue;
                        const double core = (doneUs - sl.frcStartUs) / 1e6;
                        s->_frcCoreEwma = s->_frcCoreEwma <= 0.0 ? core : 0.75 * s->_frcCoreEwma + 0.25 * core;
                        break;
                    }
                }
                if (err) [s completeToken:token output:nullptr error:err];
                else [s validateOutputForToken:token];
            });
        }];
        return;
    }
    [self completeToken:token output:nullptr error:SPFRCError(1, @"unavailable")];
}

- (void)validateOutputForToken:(uint64_t)token {
    SPFRCSlot slot;
    if (![self lookupToken:token slot:&slot]) return;
    const auto pair = slot.remade ? slot.levels : SPFRCPairLevels{spFRCLevels(slot.session->rgbaA), spFRCLevels(slot.session->rgbaB)};
    SPFRCAction action = SPFRCAction::accept;
    for (int i = 0; i < (slot.phaseMode ? slot.phaseCount : 1); ++i) {
        auto made = spFRCLevels(slot.phaseMode ? slot.session->phaseRGBA[i] : slot.session->rgbaOut);
        action = spFRCCheck(made, slot.phaseMode ? slot.phaseValues[i] : 0.5, pair, slot.levels, slot.remade);
        if (action != SPFRCAction::accept) break;
    }
    if (!slot.remade) {
        std::lock_guard<std::mutex> lock(_mtx);
        for (auto &s : _slots) if (s.busy && s.token == token) {
            s.levels = pair;
            s.remade = action == SPFRCAction::retry;
            break;
        }
    }
    if (action == SPFRCAction::retry) [self processToken:token];
    else if (action == SPFRCAction::fail)
        [self completeToken:token output:nullptr error:SPFRCError(13, @"Invalid FRC output after retry")];
    else if (slot.phaseMode) [self convertPhaseToken:token];
    else [self convertBackToken:token];
}

- (BOOL)encodeOutput:(CVPixelBufferRef)frame slot:(const SPFRCSlot &)slot index:(int)i
        commandBuffer:(id<MTLCommandBuffer>)cb owners:(NSMutableArray *)owners {
    auto area=slot.session->area;
    double phase=slot.phaseMode ? slot.phaseValues[i] : .5;
    auto visible=area.intersect(slot.picture.visible(phase));
    auto rgba=slot.phaseMode ? slot.session->phaseRGBA[i] : slot.session->rgbaOut;
    return [_metal encodePictureRGBA:rgba toFrame:frame origin:CGPointMake(area.left,area.top)
        source:phase<=.5 ? slot.sourceA : slot.sourceB
        visible:CGRectMake(visible.left,visible.top,visible.width(),visible.height())
        commandBuffer:cb owners:owners];
}

- (void)convertBackToken:(uint64_t)token {
    SPFRCSlot slot;
    if (![self lookupToken:token slot:&slot]) return;
    CVPixelBufferRef out = nullptr;
    const CVReturn r = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(
        kCFAllocatorDefault, _outputPool, (__bridge CFDictionaryRef)_outputAux, &out);
    if (r != kCVReturnSuccess || !out) {
        [self completeToken:token output:nullptr
                      error:SPFRCError(r == kCVReturnWouldExceedAllocationThreshold ? 9 : 10,
                                       r == kCVReturnWouldExceedAllocationThreshold ? @"output pool exhausted" : @"output alloc")];
        return;
    }
    NSMutableArray *owners = [NSMutableArray array];
    id<MTLCommandBuffer> cb = [_metal.commandQueue commandBuffer];
    if (![self encodeOutput:out slot:slot index:0 commandBuffer:cb owners:owners]) {
        CVPixelBufferRelease(out);
        [self completeToken:token output:nullptr error:SPFRCError(11, @"output conversion encode")];
        return;
    }
    SPFRCCopyStaticAttachments(slot.sourceA, out, _metal.doviReconstruction);
    SPFRCEngine *s = self;
    [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
        (void)owners;
        if (done.status != MTLCommandBufferStatusCompleted) {
            CVPixelBufferRelease(out);
            [s completeToken:token output:nullptr error:SPFRCError(12, @"output conversion GPU")];
            return;
        }
        [s noteConvertGPUSeconds:(done.GPUEndTime - done.GPUStartTime) forToken:token];
        if (!s->_metal.doviReconstruction && !s->_metal.planarInput && !sp::picture::compose(out,slot.sourceA,slot.session->area.intersect(slot.picture.a))) {
            CVPixelBufferRelease(out);
            [s completeToken:token output:nullptr error:SPFRCError(12, @"FRC picture restore")];
            return;
        }
        [s completeToken:token output:out error:nil];
    }];
    [cb commit];
}

- (void)completeToken:(uint64_t)token output:(CVPixelBufferRef)output error:(NSError *)error {
    SPFRCEngineCompletion completion = nil;
    SPFRCPhasesCompletion phasesCompletion = nil;
    CVPixelBufferRef sourceA = nullptr;
    CVPixelBufferRef sourceB = nullptr;
    double latency = 0.0;
    SPFRCSlot retired;
    BOOL closeRetired = NO;
    {
        std::lock_guard<std::mutex> lock(_mtx);
        size_t idx = SIZE_MAX;
        for (size_t i = 0; i < _slots.size(); ++i) {
            if (_slots[i].busy && _slots[i].token == token) { idx = i; break; }
        }
        if (idx == SIZE_MAX) {
            if (output) CVPixelBufferRelease(output);
            return;
        }
        SPFRCSlot &s = _slots[idx];
        latency = (spNowUs() - s.startUs) / 1e6;
        completion = s.completion;
        phasesCompletion = s.phasesCompletion;
        sourceA = s.sourceA;
        sourceB = s.sourceB;
        s.sourceB = nullptr;
        if (s.cachedB) { CVPixelBufferRelease(s.cachedB); s.cachedB = nullptr; _continuityResets++; }
        s.completion = nil;
        s.phasesCompletion = nil;
        s.phaseMode = NO;
        s.phaseCount = 0;
        s.sourceA = nullptr;
        s.busy = NO;
        s.hasReference = !error && s.pictureEpoch==_pictureEpoch;
        [self installReadyLocked:s];
        s.token = 0;
        const double convert = s.convertGpuSec;
        s.convertGpuSec = 0.0;
        s.frcStartUs = 0;
        if (!error) {
            _completed++;
            _windowPairs++;
            _latencyEwma = _latencyEwma <= 0.0 ? latency : (0.75 * _latencyEwma + 0.25 * latency);
            if (convert > 0.0) _convertGpuEwma = _convertGpuEwma <= 0.0 ? convert : (0.75 * _convertGpuEwma + 0.25 * convert);
        } else {
            _failed++;
        }
        if (s.retiring) {
            retired = s;
            closeRetired = YES;
            _slots.erase(_slots.begin() + (long)idx);
        }
    }
    if (closeRetired) [self closeSlot:retired];
    if (sourceA) CVPixelBufferRelease(sourceA);
    if (sourceB) CVPixelBufferRelease(sourceB);
    if (phasesCompletion) {
        if (output) CVPixelBufferRelease(output);
        phasesCompletion(token, nil, latency, error);
    } else if (completion) completion(token, output, latency, error);
    else if (output) CVPixelBufferRelease(output);
}

- (BOOL)ensurePhaseBuffers:(SPFRCSession &)slot {
    for (int i = 0; i < 3; ++i) {
        if (slot.phaseRGBA[i]) continue;
        slot.phaseRGBA[i] = SPFRCCreateRGBA(slot.area.width(), slot.area.height());
        if (!slot.phaseRGBA[i]) return NO;
    }
    return YES;
}

- (BOOL)submitPhasesWithFrameA:(CVPixelBufferRef)frameA
                        frameB:(CVPixelBufferRef)frameB
                        phases:(NSArray<NSNumber *> *)phases
                    sequential:(BOOL)sequential
                         token:(uint64_t)token
                    completion:(SPFRCPhasesCompletion)completion {
    return [self submitPhasesWithFrameA:frameA frameB:frameB ptsA:CMTimeMake(0, 48000)
                                  ptsB:CMTimeMake(2002, 48000) phases:phases sequential:sequential token:token completion:completion];
}

- (NSDictionary<NSString *, NSNumber *> *)continuityDiagnostics {
    std::lock_guard<std::mutex> lock(_mtx);
    return @{ @"random": @(_randomModes), @"sequential": @(_sequentialModes), @"resets": @(_continuityResets) };
}

- (BOOL)submitPhasesWithFrameA:(CVPixelBufferRef)frameA
                        frameB:(CVPixelBufferRef)frameB
                          ptsA:(CMTime)ptsA
                          ptsB:(CMTime)ptsB
                        phases:(NSArray<NSNumber *> *)phases
                    sequential:(BOOL)sequential
                         token:(uint64_t)token
                    completion:(SPFRCPhasesCompletion)completion {
    // Preserve the original API: the caller owns this session-order claim.
    return [self submitPhasesInternalA:frameA frameB:frameB ptsA:ptsA ptsB:ptsB
        frameIDA:0 frameIDB:0 generation:0 clockEpoch:0 legacyMode:sequential ? 1 : 0
        phases:phases token:token completion:completion];
}

- (BOOL)submitLivePhasesWithFrameA:(CVPixelBufferRef)frameA frameB:(CVPixelBufferRef)frameB
                              ptsA:(CMTime)ptsA ptsB:(CMTime)ptsB
                           frameIDA:(uint64_t)frameIDA frameIDB:(uint64_t)frameIDB
                         generation:(uint64_t)generation clockEpoch:(uint64_t)clockEpoch
                             phases:(NSArray<NSNumber *> *)phases token:(uint64_t)token
                         completion:(SPFRCPhasesCompletion)completion {
    return [self submitPhasesInternalA:frameA frameB:frameB ptsA:ptsA ptsB:ptsB
        frameIDA:frameIDA frameIDB:frameIDB generation:generation clockEpoch:clockEpoch legacyMode:-1
        phases:phases token:token completion:completion];
}

- (BOOL)submitPhasesInternalA:(CVPixelBufferRef)frameA frameB:(CVPixelBufferRef)frameB
                         ptsA:(CMTime)ptsA ptsB:(CMTime)ptsB
                      frameIDA:(uint64_t)frameIDA frameIDB:(uint64_t)frameIDB
                    generation:(uint64_t)generation clockEpoch:(uint64_t)clockEpoch
                    legacyMode:(int)legacyMode phases:(NSArray<NSNumber *> *)phases
                         token:(uint64_t)token completion:(SPFRCPhasesCompletion)completion {
    if (!frameA || !frameB || !completion || phases.count < 1 || phases.count > 3) return NO;
    if (!CMTIME_IS_NUMERIC(ptsA) || !CMTIME_IS_NUMERIC(ptsB) || CMTimeCompare(ptsA, ptsB) >= 0) return NO;
    float values[3] = {};
    for (NSUInteger i = 0; i < phases.count; ++i) {
        const float phase = phases[i].floatValue;
        if (!(phase > 0.f && phase < 1.f)) return NO;
        for (NSUInteger j = 0; j < i; ++j) {
            float delta = values[j] - phase;
            if (delta < 0.f) delta = -delta;
            if (delta < 1e-4f) return NO;
        }
        values[i] = phase;
    }
    size_t idx = SIZE_MAX;
    {
        std::lock_guard<std::mutex> lock(_mtx);
        if (_invalidated) return NO;
        for (size_t i = 0; i < _slots.size(); ++i) {
            if (!_slots[i].busy && !_slots[i].retiring) { idx = i; break; }
        }
        if (idx == SIZE_MAX) return NO;
        SPFRCSlot &s = _slots[idx];
        [self trackLocked:s a:frameA b:frameB ptsA:ptsA ptsB:ptsB generation:generation clock:clockEpoch];
        s.busy = YES;
        s.token = token;
        s.remade = NO;
        s.startUs = spNowUs();
        s.r8InputDoneUs=0; s.r8ProcessQueueUs=0; s.r8VTDoneUs=0; s.r8OutputStartUs=0; s.r8OutputDoneUs=0;
        s.r8InputGPUms=0; s.r8OutputGPUms=0;
        s.r8FrameA=frameIDA; s.r8FrameB=frameIDB; s.r8Generation=generation; s.r8ClockEpoch=clockEpoch;
        s.expectedFinishUs = s.startUs + (int64_t)(_latencyEwma * 1e6);
        s.completion = nil;
        s.phasesCompletion = completion;
        s.phaseMode = YES;
        s.liveContinuity = legacyMode < 0 && frameIDA != 0 && frameIDB != 0 && frameIDA != frameIDB &&
            [[[NSProcessInfo processInfo] environment][@"CHUANFLOW_FRC_CONTINUOUS"] isEqualToString:@"1"];
        BOOL ptsEqual = CMTIME_IS_NUMERIC(s.cachedPTS) && CMTimeCompare(s.cachedPTS, ptsA) == 0;
        s.r9SlotID = (unsigned)idx;
        s.r9ContinuityReason = !s.liveContinuity ? 1 : (!s.cachedB ? 2 : (s.cachedB != frameA ? 3 :
            (s.cachedID != frameIDA ? 4 : (s.cachedGeneration != generation ? 5 :
            (s.cachedClockEpoch != clockEpoch ? 6 : (!ptsEqual ? 7 : 0))))));
        s.sequential = s.hasReference && spFRCSelectSequential(legacyMode, spFRCContinues(s.liveContinuity, s.cachedB, frameA, s.cachedID, frameIDA, frameIDB,
            s.cachedGeneration, generation, s.cachedClockEpoch, clockEpoch, ptsEqual));
        if (s.liveContinuity && s.sequential) {
            // Preserve the actual previous next-frame buffer as the new source.
            std::swap(s.session->rgbaA, s.session->rgbaB);
        } else {
            if (s.cachedB) { CVPixelBufferRelease(s.cachedB); s.cachedB = nullptr; _continuityResets++; }
        }
        s.pendingID = frameIDB; s.pendingGeneration = generation; s.pendingClockEpoch = clockEpoch;
        s.ptsA = ptsA;
        s.ptsB = ptsB;
        s.phaseCount = (int)phases.count;
        for (int i = 0; i < s.phaseCount; ++i) s.phaseValues[i] = values[i];
        s.sourceA = CVPixelBufferRetain(frameA);
        s.sourceB = CVPixelBufferRetain(frameB);
    }
    [self encodeInput:token];
    return YES;
}

- (void)processPhaseToken:(uint64_t)token {
    [self r8Stage:token stage:2 gpuMs:0];
    SPFRCSlot slot;
    if (![self lookupToken:token slot:&slot]) return;
    if (@available(macOS 15.4, *)) {
        if (slot.phaseCount < 1 || slot.phaseCount > 3) {
            [self completeToken:token output:nullptr error:SPFRCError(8, @"phase count")];
            return;
        }
        VTFrameProcessorFrame *fa = [[VTFrameProcessorFrame alloc] initWithBuffer:slot.session->rgbaA
                                                            presentationTimeStamp:slot.ptsA];
        VTFrameProcessorFrame *fb = [[VTFrameProcessorFrame alloc] initWithBuffer:slot.session->rgbaB
                                                            presentationTimeStamp:slot.ptsB];
        NSMutableArray<NSNumber *> *phases = [NSMutableArray array];
        NSMutableArray<VTFrameProcessorFrame *> *destinations = [NSMutableArray array];
        for (int i = 0; i < slot.phaseCount; ++i) {
            CMTime delta = CMTimeConvertScale(CMTimeSubtract(slot.ptsB, slot.ptsA), 1000000000,
                                               kCMTimeRoundingMethod_RoundHalfAwayFromZero);
            CMTime outputPTS = CMTimeAdd(slot.ptsA, CMTimeMultiplyByFloat64(delta, slot.phaseValues[i]));
            VTFrameProcessorFrame *fo = [[VTFrameProcessorFrame alloc] initWithBuffer:slot.session->phaseRGBA[i]
                                                                presentationTimeStamp:outputPTS];
            if (!fo) {
                [self completeToken:token output:nullptr error:SPFRCError(8, @"phase destination")];
                return;
            }
            [destinations addObject:fo];
            [phases addObject:@(slot.phaseValues[i])];
        }
        const bool sequential = slot.sequential && !slot.remade;
        const VTFrameRateConversionParametersSubmissionMode mode = sequential
            ? VTFrameRateConversionParametersSubmissionModeSequential
            : VTFrameRateConversionParametersSubmissionModeRandom;
        VTFrameRateConversionParameters *params = fa && fb ? [[VTFrameRateConversionParameters alloc]
            initWithSourceFrame:fa nextFrame:fb opticalFlow:nil interpolationPhase:phases
            submissionMode:mode destinationFrames:destinations] : nil;
        if (!params) {
            [self completeToken:token output:nullptr error:SPFRCError(8, @"FRC phase parameters")];
            return;
        }
        {
            std::lock_guard<std::mutex> lock(_mtx);
            for (auto &s : _slots) if (s.busy && s.token == token) {
                s.frcStartUs = spNowUs();
                if (sequential) _sequentialModes++; else _randomModes++;
                break;
            }
        }
        SPFRCEngine *s = self;
        const BOOL trace = [[[NSProcessInfo processInfo] environment][@"CHUANFLOW_THROUGHPUT_TRACE"] isEqualToString:@"1"];
        const os_signpost_id_t signpost = trace ? os_signpost_id_generate(SPFRCTrace()) : OS_SIGNPOST_ID_INVALID;
        if (trace) os_signpost_interval_begin(SPFRCTrace(), signpost, "FRC VT", "mode=%{public}s", sequential ? "sequential" : "random");
        [(VTFrameProcessor *)slot.session->processor processWithParameters:params
                                               completionHandler:^(id<VTFrameProcessorParameters> p, NSError *err) {
            (void)p;
            if (trace) os_signpost_interval_end(SPFRCTrace(), signpost, "FRC VT");
            const int64_t doneUs = spNowUs();
            [s r8Stage:token stage:3 gpuMs:0];
            dispatch_async(s->_q, ^{
                {
                    std::lock_guard<std::mutex> lock(s->_mtx);
                    for (auto &sl : s->_slots) {
                        if (!sl.busy || sl.token != token || sl.frcStartUs == 0) continue;
                        const double core = (doneUs - sl.frcStartUs) / 1e6;
                        s->_frcCoreEwma = s->_frcCoreEwma <= 0.0 ? core : 0.75 * s->_frcCoreEwma + 0.25 * core;
                        break;
                    }
                }
                if (err) [s completeToken:token output:nullptr error:err];
                else [s validateOutputForToken:token];
            });
        }];
        return;
    }
    [self completeToken:token output:nullptr error:SPFRCError(1, @"unavailable")];
}

- (void)convertPhaseToken:(uint64_t)token {
    [self r8Stage:token stage:4 gpuMs:0];
    SPFRCSlot slot;
    if (![self lookupToken:token slot:&slot]) return;
    NSMutableArray<SPOwnedPixelBuffer *> *boxes = [NSMutableArray array];
    NSMutableArray *owners = [NSMutableArray array];
    id<MTLCommandBuffer> cb = [_metal.commandQueue commandBuffer];
    for (int i = 0; i < slot.phaseCount; ++i) {
        CVPixelBufferRef out = nullptr;
        const CVReturn r = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(
            kCFAllocatorDefault, _outputPool, (__bridge CFDictionaryRef)_outputAux, &out);
        if (r != kCVReturnSuccess || !out) {
            [self completeToken:token output:nullptr
                          error:SPFRCError(r == kCVReturnWouldExceedAllocationThreshold ? 9 : 10,
                                           r == kCVReturnWouldExceedAllocationThreshold ? @"output pool exhausted" : @"output alloc")];
            return;
        }
        if (![self encodeOutput:out slot:slot index:i commandBuffer:cb owners:owners]) {
            CVPixelBufferRelease(out);
            [self completeToken:token output:nullptr error:SPFRCError(11, @"output conversion encode")];
            return;
        }
        SPFRCCopyStaticAttachments(slot.sourceA, out, _metal.doviReconstruction);
        [boxes addObject:[[SPOwnedPixelBuffer alloc] initWithBufferNoCopy:out]];
    }
    SPFRCEngine *s = self;
    [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
        (void)owners;
        if (done.status != MTLCommandBufferStatusCompleted) {
            [s completeToken:token output:nullptr error:SPFRCError(12, @"output conversion GPU")];
            return;
        }
        [s noteConvertGPUSeconds:(done.GPUEndTime - done.GPUStartTime) forToken:token];
        [s r8Stage:token stage:5 gpuMs:(done.GPUEndTime - done.GPUStartTime) * 1000.0];
        for (int i=0;i<slot.phaseCount;++i) {
            auto phase=slot.phaseValues[i];
            auto visible=slot.session->area.intersect(slot.picture.visible(phase));
            if (!s->_metal.doviReconstruction && !s->_metal.planarInput && !sp::picture::compose(boxes[i].buffer,phase<=.5 ? slot.sourceA : slot.sourceB,visible)) {
                [s completeToken:token output:nullptr error:SPFRCError(12, @"FRC picture restore")];
                return;
            }
        }
        [s completePhaseToken:token outputs:boxes error:nil];
    }];
    [cb commit];
}

- (void)completePhaseToken:(uint64_t)token
                   outputs:(NSArray<SPOwnedPixelBuffer *> *)outputs
                     error:(NSError *)error {
    SPFRCPhasesCompletion completion = nil;
    CVPixelBufferRef sourceA = nullptr;
    CVPixelBufferRef sourceB = nullptr;
    double latency = 0.0;
    SPFRCSlot retired;
    BOOL closeRetired = NO;
    NSDictionary *r8Event = nil;
    {
        std::lock_guard<std::mutex> lock(_mtx);
        size_t idx = SIZE_MAX;
        for (size_t i = 0; i < _slots.size(); ++i) {
            if (_slots[i].busy && _slots[i].token == token) { idx = i; break; }
        }
        if (idx == SIZE_MAX) return;
        SPFRCSlot &s = _slots[idx];
        int64_t finishUs = spNowUs();
        latency = (finishUs - s.startUs) / 1e6;
        if (self.diagnosticHandler) r8Event = @{
            @"id": @(token), @"frameA": @(s.r8FrameA), @"frameB": @(s.r8FrameB),
            @"generation": @(s.r8Generation), @"clockEpoch": @(s.r8ClockEpoch),
            @"slotID": @(s.r9SlotID), @"submissionMode": s.sequential ? @"sequential" : @"random",
            @"continuityReason": (@[@"matched",@"disabled_or_legacy",@"no_history",@"buffer_mismatch",@"frame_id_mismatch",@"generation_mismatch",@"clock_mismatch",@"pts_mismatch"])[s.r9ContinuityReason],
            @"ptsAValue": @(s.ptsA.value), @"ptsAScale": @(s.ptsA.timescale),
            @"ptsBValue": @(s.ptsB.value), @"ptsBScale": @(s.ptsB.timescale),
            @"submitUs": @(s.startUs), @"inputCompleteUs": @(s.r8InputDoneUs),
            @"processQueueUs": @(s.r8ProcessQueueUs), @"vtStartUs": @(s.frcStartUs),
            @"vtCallbackUs": @(s.r8VTDoneUs), @"outputStartUs": @(s.r8OutputStartUs),
            @"outputCompleteUs": @(s.r8OutputDoneUs), @"finishUs": @(finishUs),
            @"inputGPUms": @(s.r8InputGPUms), @"outputGPUms": @(s.r8OutputGPUms),
            @"timingScope": @"uptime microseconds; GPU times are GPU intervals; VT is submit-to-callback wall time, not GPU execution time" };
        completion = s.phasesCompletion;
        sourceA = s.sourceA;
        sourceB = s.sourceB;
        s.sourceB = nullptr;
        if (s.cachedB) { CVPixelBufferRelease(s.cachedB); s.cachedB = nullptr; }
        if (!error && s.pictureEpoch==_pictureEpoch && s.liveContinuity && !_invalidated) {
            s.cachedB = sourceB; sourceB = nullptr;
            s.cachedID = s.pendingID; s.cachedPTS = s.ptsB;
            s.cachedGeneration = s.pendingGeneration; s.cachedClockEpoch = s.pendingClockEpoch;
        } else if (s.liveContinuity) { _continuityResets++; }
        s.completion = nil;
        s.phasesCompletion = nil;
        s.phaseMode = NO;
        s.phaseCount = 0;
        s.sourceA = nullptr;
        s.busy = NO;
        s.hasReference = !error && s.pictureEpoch==_pictureEpoch;
        [self installReadyLocked:s];
        s.token = 0;
        const double convert = s.convertGpuSec;
        s.convertGpuSec = 0.0;
        s.frcStartUs = 0;
        if (!error) {
            _completed++;
            _windowPairs++;
            _latencyEwma = _latencyEwma <= 0.0 ? latency : (0.75 * _latencyEwma + 0.25 * latency);
            if (convert > 0.0) _convertGpuEwma = _convertGpuEwma <= 0.0 ? convert : (0.75 * _convertGpuEwma + 0.25 * convert);
        } else {
            _failed++;
        }
        if (s.retiring) {
            retired = s;
            closeRetired = YES;
            _slots.erase(_slots.begin() + (long)idx);
        }
    }
    if (closeRetired) [self closeSlot:retired];
    if (sourceA) CVPixelBufferRelease(sourceA);
    if (sourceB) CVPixelBufferRelease(sourceB);
    if (r8Event && self.diagnosticHandler) self.diagnosticHandler(r8Event);
    if (completion) completion(token, error ? nil : outputs, latency, error);
}

@end
