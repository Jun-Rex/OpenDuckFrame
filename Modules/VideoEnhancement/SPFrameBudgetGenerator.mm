#import "SPFrameBudgetGenerator.h"
#import <IOSurface/IOSurface.h>
#import "SPFRCEngine.h"
#import "SPFrameBudgetMetal.h"
#import "SPFrameBudgetPlanner.hpp"
#import "SPInterpolationRoutingPolicy.hpp"
#import "SPMotionFrameCompatibility.hpp"
#import "SPRuntimeGates.hpp"
#import "SPFrameBudgetGeneratorRate.hpp"
#import "SPFileSceneCut.hpp"
#include "SPFileSDRInput.hpp"
#include "SPFilePrecision.hpp"

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <condition_variable>
#include <cstdlib>
#include <deque>
#include <mutex>
#include <memory>
#include <pthread.h>
#include <thread>
#include <vector>

#include <mach/mach.h>
#include <sys/sysctl.h>

extern "C" {
#include <libavutil/avutil.h>
}

#define SPLOG(fmt, ...) NSLog(@"[c%u]" fmt, self->_logId, ##__VA_ARGS__)

using namespace sp;

// A seek may reuse the same provider. It must retire pending geometry even
// when the next pair has the same timestamps as the last one.
@interface NSObject (SPPictureTracking)
- (void)resetPictureTracking;
@end

static bool SPDefaultFileDoubleRate(const SPRateRequest &rate, bool hasProvider) {
    return !hasProvider && rate.kind == SPRateKind::Multiplier && rate.multiplier == 2;
}

struct SPBudgetPreviousSource {
    CVPixelBufferRef buffer; int64_t ptsUs;
    SPBudgetPreviousSource(CVPixelBufferRef b,int64_t pts):buffer(CVPixelBufferRetain(b)),ptsUs(pts) {}
    ~SPBudgetPreviousSource(){CVPixelBufferRelease(buffer);}
};
// At most two adjacent SDR conversions. A sequence number names one
// decoded entry for the lifetime of the generator, even across seeks.
struct SPFileConvertedInput {
    uint64_t seq=0;
    uint32_t seed=0;
    SPOwnedPixelBuffer *image=nil;
};

struct SPBudgetEntry {
    std::shared_ptr<SPBudgetPreviousSource> preceding;
    CVPixelBufferRef buffer = nullptr;
    int64_t ptsUs = 0;
    int64_t generation = 0;
    uint64_t epoch = 0;
    uint64_t interruptGeneration = 0;
    uint64_t seq = 0;
    bool eligible = true;
    bool chainEnd = false;
    id<MTLTexture> probeTex = nil;
    bool probeCommitted = false;
    id<MTLBuffer> blockResults = nil;

    SPBudgetPair pair;
    int64_t deltaUs = 0;
    CVPixelBufferRef synth = nullptr;
    // File cadence adaptation: output schedule is attached to the original
    // pair and never uses a previously generated frame as model input.
    bool scheduledSource = true;
    int64_t sourceSlotUs = 0;
    bool sourceEmitted = false;
    bool usesFileCadence = false;
    bool offGrid = false; // plays at its own time, so an even part of the grid would skip it
    std::vector<SPFileCadenceEvent> scheduledBetween;
    std::vector<CVPixelBufferRef> generatedBetween;
    int64_t submitUs = 0;
};

// FRC and ODF-VFI accept three phases, low latency four. Even an NTSC
// interval with six ticks fits in two calls on the same original pair.
typedef BOOL (^SPFilePhaseSubmit)(NSArray<NSNumber *> *, SPFRCPhasesCompletion);
static BOOL spSubmitFileGroup(NSArray<NSNumber *> *phases, NSUInteger limit,
                              SPFilePhaseSubmit submit, SPFRCPhasesCompletion done) {
    if (phases.count <= limit) return submit(phases, done);
    NSArray *tail = [phases subarrayWithRange:NSMakeRange(limit, phases.count - limit)];
    return submit([phases subarrayWithRange:NSMakeRange(0, limit)],
        ^(uint64_t token, NSArray *first, double seconds, NSError *error) {
            if (error || first.count != limit) { done(token, nil, seconds, error); return; }
            BOOL accepted = submit(tail, ^(uint64_t returned, NSArray *last, double elapsed, NSError *failure) {
                NSArray *all = !failure && last.count == tail.count ? [first arrayByAddingObjectsFromArray:last] : nil;
                done(returned, all, seconds + elapsed, failure);
            });
            if (!accepted) done(token, nil, seconds, [NSError errorWithDomain:@"OpenDuckFrame.FileProvider" code:1 userInfo:nil]);
        });
}

struct SPBudgetReturned {
    CVPixelBufferRef buffer = nullptr;
    int64_t ptsUs = 0;
    int64_t generation = 0;
};

static double spBudgetBufferSecondsRequested(bool *forced) {
    double seconds = 5.0;
    *forced = false;
#if !SP_APP_STORE

#endif
    return seconds;
}

static uint64_t spBudgetPhysicalMemory(void) {
#if !SP_APP_STORE

#endif
    return NSProcessInfo.processInfo.physicalMemory;
}

static uint64_t spBudgetBytesPerFrame(uint32_t width, uint32_t height, OSType format) {

    const bool eightBit = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                          format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
                          format == kCVPixelFormatType_420YpCbCr8Planar ||
                          format == kCVPixelFormatType_420YpCbCr8PlanarFullRange;
    const uint64_t px = (uint64_t)width * height;
    return eightBit ? px * 3 / 2 : px * 3;
}

static inline int64_t spBudgetRunwayUs(size_t depth, int64_t outputIntervalUs) {
    return depth > 1 ? (int64_t)(depth - 1) * outputIntervalUs : 0;
}

static double spPhysFootprintGB(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return 0.0;
    return (double)info.phys_footprint / 1073741824.0;
}

static unsigned spBudgetFixedSessions(void) {
#if !SP_APP_STORE

#endif
    return 0;
}

static NSString *spBudgetCalibDefaultsKey(uint32_t width, uint32_t height) {
    const uint64_t px = (uint64_t)width * height;
    const char *bucket = px >= 6000000ULL ? "4k" : (px >= 1800000ULL ? "1080" : "sd");
    char model[64] = "unknown";
    size_t len = sizeof(model) - 1;
    if (sysctlbyname("hw.model", model, &len, nullptr, 0) != 0) strlcpy(model, "unknown", sizeof(model));
    const NSOperatingSystemVersion os = NSProcessInfo.processInfo.operatingSystemVersion;
    return [NSString stringWithFormat:@"dev.openduckframe.frc.calib.%s.%s.%ld.%ld", bucket, model,
            (long)os.majorVersion, (long)os.minorVersion];
}

enum SPBudgetCalibMode { SPBudgetCalibNone = 0, SPBudgetCalibFull = 1, SPBudgetCalibVerify = 2, SPBudgetCalibHill = 3 };

struct SPBudgetEmitStat { uint8_t covered = 0; uint8_t toggled = 0; float benefit = 0.0f; };

@implementation SPFrameBudgetGenerator {
    id<MTLDevice> _device;
    unsigned _logId;
    SPFrameGeneratorLiveState _live;
    SPFrameGeneratorMediaInfo _media;
    SPFrameGeneratorEnqueue _enqueue;
    SPFrameGeneratorStatus _status;
    SPFrameGeneratorQueueDepth _queueDepth;
    SPFrameGeneratorCounters _counters;
    double _bufferSeconds;
    double _bufferSecondsRequested;
    bool _bufferForced;
    uint64_t _bytesPerFrame;
    uint64_t _doviEnhancementBytes; // retained FEL surface; monotonic within a media session
    size_t _ringCapacityBase;
    SPBudgetMemoryPressure _memoryPressure;
    dispatch_source_t _memorySource;
    unsigned _memoryCap;
    unsigned _memoryDesiredSessions;
    bool _memoryFits;
    double _memoryRequiredGB;

    std::mutex _mtx;
    std::condition_variable _cv;
    std::deque<SPBudgetEntry> _ring;
    SPRateRequest _pendingFileRate;
    SPRateRequest _activeFileRate;
    SPFileCadence _fileCadence;
    SPFileSceneTracker _fileScene;
    bool _fileCadenceStarted;
    bool _cadenceLimitReported;
    size_t _ringCapacity;
    uint64_t _seq;
    std::deque<SPBudgetReturned> _returned;
    std::atomic<bool> _returnedNonEmpty;
    std::vector<id<MTLTexture>> _probePool;
    std::vector<id<MTLBuffer>> _blockPool;
    bool _chainEnded;
    bool _filledOnce;

    std::thread _emitter;
    bool _emitterStarted;
    bool _emitterQuit;
    bool _emitterPaused;
    bool _emitterBusy;
    bool _shutdownDone;
    bool _observersStarted;

    dispatch_queue_t _work;
    SPFrameBudgetMetal *_metal;
    SPFRCEngine *_engine;
    id<SPFileFrameProvider> _pendingFileProvider, _activeFileProvider;
    sp::FileSDRInput _fileProviderInput;
    std::array<SPFileConvertedInput,2> _fileInputs;
    sp::FilePrecision _filePrecision;
    bool _fileProviderBusy, _fileProviderFailed, _pendingFileTail;
    uint64_t _fileSequenceEnd;
    FileInferenceBudget _fileWait;
    SPFileDisplayBudget _fileDisplay;
    bool _fileEighths, _fileMotionPhases, _fileTenBitSource, _fileMidpointAhead;
    int64_t _fileJobStartUs;
    double _fileJobPeriodUs;
    bool _fileJobProbing;
    int _engineState;
    uint64_t _engineEpoch;
    uint64_t _engineBuildSeq;
    uint32_t _engineWidth, _engineHeight;
    OSType _engineFormat;

    uint64_t _pairsMissed;
    std::deque<uint8_t> _coverageWindow;
    uint32_t _coverageWindowCovered, _coverageWindowMissed;
    std::deque<SPBudgetEmitStat> _emitWindow;
    double _emitBenefitSum, _emitBenefitCoveredSum;
    uint32_t _emitToggles;
    int _emitLastCovered;
    float _emitLastBenefit;
    double _tickUsEwma, _tickUsMax;
    double _probeGpuUsEwma;
    uint64_t _kpiLateSeen, _kpiMissedSeen;
    size_t _lastSelectedSegments, _lastRejectedSegments, _lastPlanned;
    int64_t _lastStatusUs, _lastLogUs;
    int _publishedCode; BOOL _publishedActive;
    NSString *_lastStatusText;
    bool _lastSubmitPolicyActive;

    unsigned _fixedSessions;
    bool _calibrating;
    unsigned _calibTrial;
    uint64_t _calibSaturated;
    int64_t _calibStartUs;
    bool _calibWindowOpen;
    int64_t _calibGen;
    NSString *_calibKey;
    unsigned _calibratedSessions;
    int _calibMode;                 // SPBudgetCalibMode
    std::vector<unsigned> _calibQueue;
    std::vector<SPBudgetCalibSample> _calibSamples;
    double _calibPersistedTp;
    double _calibLatencySec;
    int64_t _calibWarmUntilUs;
    int64_t _driftSinceUs;
    int64_t _hillLastUs;
    bool _recalibRequested;

    id _thermalObserver;
    unsigned _thermalCap;
    unsigned _pressureCap;
    int64_t _pressureHoldUntilUs;
    int64_t _pressureQuietSinceUs;
    uint64_t _lateDropsSeen;
    unsigned _pressureBurstStreak;
    bool _calibDisturbed;
    int64_t _governorLastUs;
}

+ (BOOL)isAvailable { return SPFRCEngine.isAvailable; }
+ (int)availabilityIfResolved { return [SPFRCEngine availabilityIfResolved]; }
+ (void)resolveAvailabilityAsync { [SPFRCEngine resolveAvailabilityAsync]; }

- (instancetype)initWithDevice:(id<MTLDevice>)device
                          logId:(unsigned)logId
                      liveState:(const SPFrameGeneratorLiveState &)liveState
                        enqueue:(SPFrameGeneratorEnqueue)enqueue
                         status:(SPFrameGeneratorStatus)status
                     queueDepth:(SPFrameGeneratorQueueDepth)queueDepth {
    if (!(self = [super init])) return nil;
    _device = device;
    _logId = logId;
    _live = liveState;
    _enqueue = [enqueue copy];
    _status = [status copy];
    _queueDepth = [queueDepth copy];
    _bufferSecondsRequested = spBudgetBufferSecondsRequested(&_bufferForced);
    _bufferSeconds = _bufferSecondsRequested;
    _ringCapacity = _ringCapacityBase = 120;
    _memoryDesiredSessions = 3;
    _memoryFits = true;
    _emitLastCovered = -1;
    _work = dispatch_queue_create("dev.openduckframe.frame-budget",
                                  dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    _fixedSessions = spBudgetFixedSessions();
    _publishedCode = -1;
    return self;
}

- (void)startObserversIfNeeded {
    if (_observersStarted) return;
    _observersStarted = true;

    __weak SPFrameBudgetGenerator *weakSelf = self;
    auto applyThermal = ^(NSProcessInfoThermalState state) {
        SPFrameBudgetGenerator *s = weakSelf;
        if (!s) return;
        unsigned cap = 0;
        if (state == NSProcessInfoThermalStateSerious) cap = 2;
        else if (state == NSProcessInfoThermalStateCritical) cap = 1;
        dispatch_async(s->_work, ^{
            {
                std::lock_guard<std::mutex> lock(s->_mtx);
                if (s->_thermalCap == cap) return;
                if (s->_thermalCap > 0 && cap == 0) s->_recalibRequested = true;
                s->_thermalCap = cap;
            }
            if (spDebug()) NSLog(@"[c%u][Budget] 热状态 %ld → 路数封顶 %u", s->_logId, (long)state, cap);
            [s tick];
        });
    };
    applyThermal(NSProcessInfo.processInfo.thermalState);
    _thermalObserver = [[NSNotificationCenter defaultCenter]
        addObserverForName:NSProcessInfoThermalStateDidChangeNotification object:nil queue:nil
                usingBlock:^(NSNotification *note) { (void)note; applyThermal(NSProcessInfo.processInfo.thermalState); }];

    _memorySource = dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE, 0,
                                           DISPATCH_MEMORYPRESSURE_NORMAL | DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL,
                                           _work);
    if (_memorySource) {
        dispatch_source_t src = _memorySource;
        dispatch_source_set_event_handler(_memorySource, ^{
            SPFrameBudgetGenerator *s = weakSelf;
            if (!s) return;
            const unsigned long flags = dispatch_source_get_data(src);
            SPBudgetMemoryPressure level = SPBudgetMemoryPressure::Normal;
            if (flags & DISPATCH_MEMORYPRESSURE_CRITICAL) level = SPBudgetMemoryPressure::Critical;
            else if (flags & DISPATCH_MEMORYPRESSURE_WARN) level = SPBudgetMemoryPressure::Warn;
            [s applyMemoryPressure:level];
        });
        dispatch_resume(_memorySource);
    }
}

- (void)applyMemoryPressure:(SPBudgetMemoryPressure)level {
    size_t before, after;
    SPFRCEngine *engine = nil;
    {
        std::lock_guard<std::mutex> lock(_mtx);
        if (_memoryPressure == level) return;
        const unsigned wasCap = _memoryCap;
        _memoryPressure = level;
        if (level!=SPBudgetMemoryPressure::Normal) _fileInputs={};
        before = _ringCapacity;
        [self applyRingCapacityLocked];
        after = _ringCapacity;
        if (wasCap > 0 && _memoryCap == 0) _recalibRequested = true;
        if (level != SPBudgetMemoryPressure::Normal) engine = _engine;
    }
    _cv.notify_all();

    [engine flushIdleOutputBuffers];
    if (spDebug()) SPLOG(@"[Budget] 内存压力 %d → 环容量 %zu→%zu（%.1fs）路数封顶 %u 足迹 %.2fGB",
                         (int)level, before, after, _bufferSeconds, _memoryCap, spPhysFootprintGB());
    [self tick];
}

- (void)applyRingCapacityLocked {
    const double fps = _media.videoFps > 1.0 ? _media.videoFps : 24.0;
    SPBudgetMemoryPolicy policy;
    policy.requestedSeconds = _bufferSecondsRequested;
    if ([_activeFileProvider respondsToSelector:@selector(fileMotionGuideBytes)])
        policy.baseBytes += [_activeFileProvider fileMotionGuideBytes];
    double base = _bufferSecondsRequested, now = _bufferSecondsRequested;
    unsigned cap = 0;
    _memoryFits = true;
    bool regionAllowed = false;
    _fileMidpointAhead=false;
    if (_bufferForced) {
        if (_memoryPressure == SPBudgetMemoryPressure::Warn) now *= policy.warnFactor;
        else if (_memoryPressure == SPBudgetMemoryPressure::Critical) { now = std::min(now, policy.minSeconds); cap = 1; }
    } else {
        const uint64_t phys = spBudgetPhysicalMemory();
        const uint64_t px = (uint64_t)std::max(_media.videoWidth, 1) * (uint64_t)std::max(_media.videoHeight, 1);
        const CGSize size = [_activeFileProvider respondsToSelector:@selector(fileInferenceSize)]
            ? [_activeFileProvider fileInferenceSize] : CGSizeZero;
        const bool fileNV12 = size.width > 0 && size.height > 0 && size.width <= _media.videoWidth && size.height <= _media.videoHeight;
        const unsigned pictures = _activeFileRate.kind == SPRateKind::FixedFPS
            ? (unsigned)std::ceil(double(_activeFileRate.fps.num) / _activeFileRate.fps.den / fps)
            : _activeFileRate.multiplier;
        const bool pipeline = _fileEighths && (_fileMotionPhases || pictures==2) &&
            [_activeFileProvider respondsToSelector:@selector(submitPrevious:current:previousPTSUs:currentPTSUs:phases:token:following:nextToken:completion:)];
        auto allocate = [&](SPBudgetMemoryPressure pressure) {
            if (fileNV12)
                return spFileNV12Plan(phys, _media.videoWidth, _media.videoHeight,
                                      (uint64_t)size.width * (uint64_t)size.height, fps, pressure, policy, _fileTenBitSource,
                                      pictures, _activeFileRate.kind == SPRateKind::FixedFPS, pipeline);
            return spBudgetAllocate(phys, _bytesPerFrame, px, fps, _memoryDesiredSessions, pressure, policy);
        };
        const SPBudgetMemoryPlan normal = allocate(SPBudgetMemoryPressure::Normal);
        _fileDisplay.limitToDoubleForMemory(_fileWait, normal.fileDoubleLimit);
        const SPBudgetMemoryPlan plan = _memoryPressure == SPBudgetMemoryPressure::Normal ? normal : allocate(_memoryPressure);
        base = normal.seconds;
        now = plan.seconds;
        _memoryFits = normal.fits;
        _memoryRequiredGB = normal.requiredGB;
        regionAllowed = plan.fileRegionFits && !normal.fileDoubleLimit;
        _fileMidpointAhead = _fileEighths && !_fileMotionPhases && plan.fileMidpointFits && !normal.fileDoubleLimit;
        if ((!fileNV12 && plan.sessions < _memoryDesiredSessions) || _memoryPressure == SPBudgetMemoryPressure::Critical)
            cap = plan.sessions;
    }
    if ([_activeFileProvider respondsToSelector:@selector(setFileRegionAllowed:)])
        [_activeFileProvider setFileRegionAllowed:regionAllowed];
    if ((_memoryPressure!=SPBudgetMemoryPressure::Normal || !_memoryFits || _fileDisplay.memoryLimited) &&
        [_activeFileProvider respondsToSelector:@selector(releaseFileMotionGuide)])
        [_activeFileProvider releaseFileMotionGuide];
    _memoryCap = cap;
    _bufferSeconds = now;
    _ringCapacityBase = std::max<size_t>(8, (size_t)std::ceil(base * fps));
    _ringCapacity = std::max<size_t>(8, (size_t)std::ceil(now * fps));
}

- (unsigned)hardSessionCapLocked {
    unsigned cap = _thermalCap;
    if (_memoryCap > 0) cap = cap > 0 ? std::min(cap, _memoryCap) : _memoryCap;
    return cap;
}

- (BOOL)memoryAllowsSessionsLocked:(unsigned)n {
    if (_bufferForced || n == 0) return YES;
    const double fps = _media.videoFps > 1.0 ? _media.videoFps : 24.0;
    const uint64_t px = (uint64_t)std::max(_media.videoWidth, 1) * (uint64_t)std::max(_media.videoHeight, 1);
    SPBudgetMemoryPolicy policy;
    policy.requestedSeconds = _bufferSecondsRequested;
    const SPBudgetMemoryPlan plan = spBudgetAllocate(spBudgetPhysicalMemory(), _bytesPerFrame, px, fps, n,
                                                     _memoryPressure, policy);
    return plan.fits && plan.sessions >= n && plan.seconds + 1e-6 >= _bufferSeconds;
}

- (BOOL)sessionsAdmissibleLocked:(unsigned)n {
    const unsigned hard = [self hardSessionCapLocked];
    if (hard > 0 && n > hard) return NO;
    return [self memoryAllowsSessionsLocked:n];
}

- (void)shutdown {
    {
        std::lock_guard<std::mutex> lock(_mtx);
        if (_shutdownDone) return;
        _shutdownDone = true;
    }
    if (_thermalObserver) { [[NSNotificationCenter defaultCenter] removeObserver:_thermalObserver]; _thermalObserver = nil; }
    if (_memorySource) { dispatch_source_cancel(_memorySource); _memorySource = nil; }
    [self destroyEngine];
    [self discardReturnedFrames];
    {
        std::lock_guard<std::mutex> lock(_mtx);
        _emitterQuit = true;
    }
    _cv.notify_all();
    if (_emitterStarted && _emitter.joinable()) _emitter.join();
    dispatch_sync(_work, ^{});
}

- (void)dealloc {
    [self shutdown];
}

- (SPFrameGeneratorCounters *)counters { return &_counters; }

- (BOOL)configureFileCadenceMode:(NSInteger)mode numerator:(int64_t)numerator denominator:(int64_t)denominator {
    SPRateRequest request;
    if (mode == 1) {
        if (numerator <= 0 || denominator <= 0 || (__int128)numerator > (__int128)240 * denominator) return NO;
        request.kind = SPRateKind::FixedFPS;
        request.fps = spMake(numerator, denominator);
    } else if (mode >= 2 && mode <= 4) {
        request.kind = SPRateKind::Multiplier;
        request.multiplier = (int)mode;
    } else return NO;
    std::lock_guard<std::mutex> lock(_mtx);
    if (request.kind == SPRateKind::FixedFPS && !spFileRateAllowed(request.fps, _media.videoFps)) return NO;
    _pendingFileRate = request;
    return YES;
}
- (BOOL)fileUsesDefaultDoubleRate {
    std::lock_guard<std::mutex> lock(_mtx);
    return SPDefaultFileDoubleRate(_pendingFileRate, _pendingFileProvider != nil);
}
- (double)fileCadenceMultiplier {
    std::lock_guard<std::mutex> lock(_mtx);
    if (_activeFileRate.kind == SPRateKind::FixedFPS && _media.videoFps > 0)
        return double(_activeFileRate.fps.num) / _activeFileRate.fps.den / _media.videoFps;
    return _activeFileRate.multiplier;
}
- (double)reducedFileFPS {
    std::lock_guard<std::mutex> lock(_mtx);
    return _fileDisplay.reducedFPS(_activeFileRate, _media.videoFps);
}
- (size_t)pendingSourceFrameCount {
    std::lock_guard<std::mutex> lock(_mtx);

    return _ring.size() + _returned.size() + (_emitterBusy ? 1 : 0);
}
- (double)coverageRatio {
    std::lock_guard<std::mutex> lock(_mtx);
    if (_coverageWindow.empty()) return 0.0;
    return (double)_coverageWindowCovered / (double)_coverageWindow.size();
}
- (double)missedRatio {
    std::lock_guard<std::mutex> lock(_mtx);
    return _coverageWindow.empty() ? -1 : (double)_coverageWindowMissed / (double)_coverageWindow.size();
}

- (void)resetForNewMediaWithInfo:(const SPFrameGeneratorMediaInfo &)info {
    [self quiesceEmitterFlushingRingReturning:NO];
    [self discardReturnedFrames];
    _media = info;
    _counters.reset();
    {
        std::lock_guard<std::mutex> lock(_mtx);
        _engineEpoch++;
        _fileWait.reset();
        _fileDisplay = {};
        _fileCadenceStarted = false;
        _cadenceLimitReported = false;
        _fileTenBitSource = false;
        _bytesPerFrame = spBudgetBytesPerFrame((uint32_t)std::max(info.videoWidth, 1), (uint32_t)std::max(info.videoHeight, 1), 0);
        _doviEnhancementBytes = 0;
        [self applyRingCapacityLocked];
        _chainEnded = false;
        _filledOnce = false;
        _pairsMissed = 0;
        [self clearCoverageLocked];
        _emitLastCovered = -1;
        _emitLastBenefit = 0.0f;
        _kpiMissedSeen = 0;
        _publishedCode = -1;
        _publishedActive = NO;
        _lastSubmitPolicyActive = false;
        _emitterPaused = false;
    }
    _cv.notify_all();
    if (spDebug()) SPLOG(@"[Budget] 新媒体 %dx%d %.3ffps 前瞻 %.1fs（上限 %.1fs，物理内存 %.0fGB，每帧 %.1fMB）→ 环容量 %zu 路数上限 %u 装得下=%d（最低需 %.1fGB）",
                         info.videoWidth, info.videoHeight, info.videoFps, _bufferSeconds, _bufferSecondsRequested,
                         spBudgetPhysicalMemory() / 1073741824.0, _bytesPerFrame / 1048576.0, _ringCapacity, _memoryCap,
                         (int)_memoryFits, _memoryRequiredGB);
}

- (void)clearCoverageLocked {
    _coverageWindow.clear();
    _coverageWindowCovered = _coverageWindowMissed = 0;
    _emitWindow.clear();
    _emitBenefitSum = _emitBenefitCoveredSum = 0.0;
    _emitToggles = 0;
}

#pragma mark - Status

- (void)publishStatus:(NSString *)status active:(BOOL)active code:(int)code {
    if (_status) _status(status, active, code);
}

#pragma mark - Ring resources

- (BOOL)ringNearlyFullLocked {
    return _ring.size() >= (size_t)std::ceil(0.9 * (double)_ringCapacity);
}

static inline bool spBudgetEntryMatches(const SPBudgetEntry &e, uint32_t width, uint32_t height, OSType format) {
    return e.buffer && CVPixelBufferGetWidth(e.buffer) == width && CVPixelBufferGetHeight(e.buffer) == height &&
           CVPixelBufferGetPixelFormatType(e.buffer) == format;
}

- (bool)entryMatchesEngineLocked:(const SPBudgetEntry &)e {
    return spBudgetEntryMatches(e, _engineWidth, _engineHeight, _engineFormat);
}

- (void)recycleEntryResourcesLocked:(SPBudgetEntry &)e {
    if (e.probeTex) { if (_probePool.size() < _ringCapacity + 4) _probePool.push_back(e.probeTex); e.probeTex = nil; }
    if (e.blockResults) { if (_blockPool.size() < _ringCapacity + 4) _blockPool.push_back(e.blockResults); e.blockResults = nil; }
}

- (void)releaseEntryLocked:(SPBudgetEntry &)e returning:(BOOL)returning {
    if (e.synth) {
        _counters.dropped.fetch_add(1);
        CVPixelBufferRelease(e.synth);
        e.synth = nullptr;
    }
    for (CVPixelBufferRef b : e.generatedBetween) {
        if (b) { _counters.dropped.fetch_add(1); CVPixelBufferRelease(b); }
    }
    e.generatedBetween.clear();
    if (e.buffer) {
        if (returning && !e.sourceEmitted) { _returned.push_back({e.buffer, e.ptsUs, e.generation}); _returnedNonEmpty.store(true, std::memory_order_release); }
        else CVPixelBufferRelease(e.buffer);
        e.buffer = nullptr;
    }
    [self recycleEntryResourcesLocked:e];
}

#pragma mark - Returned-frame mailbox

- (BOOL)hasReturnedFrames {

    return _returnedNonEmpty.load(std::memory_order_acquire);
}

- (void)drainReturnedFramesWithHandler:(void (^)(CVPixelBufferRef, int64_t, int64_t))handler {
    while (true) {
        SPBudgetReturned f;
        {
            std::lock_guard<std::mutex> lock(_mtx);
            if (_returned.empty()) { _returnedNonEmpty.store(false, std::memory_order_release); return; }
            f = _returned.front();
            _returned.pop_front();
            if (_returned.empty()) _returnedNonEmpty.store(false, std::memory_order_release);
        }
        handler(f.buffer, f.ptsUs, f.generation);
    }
}

- (void)discardReturnedFrames {
    std::lock_guard<std::mutex> lock(_mtx);
    for (auto &f : _returned) if (f.buffer) CVPixelBufferRelease(f.buffer);
    _returned.clear();
    _returnedNonEmpty.store(false, std::memory_order_release);
}

#pragma mark - Emission worker

- (void)ensureEmitterStarted {
    if (_emitterStarted) return;
    _emitterStarted = true;

    _emitter = std::thread([self] {
        pthread_setname_np("dev.openduckframe.frame-budget-emit");
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
        [self emitterLoop];
    });
}

- (void)applyFileBudgetLocked:(SPBudgetEntry &)entry {
    if (_fileDisplay.divisor == 1 || !entry.usesFileCadence) return;
    if (_fileDisplay.divisor < 1) {
        entry.offGrid = true;
        entry.scheduledSource = true;
        entry.sourceSlotUs = entry.ptsUs;
        entry.scheduledBetween.clear();
        // Only a pair the engine accepts has an interval.
        if (_fileDisplay.divisor == SPFileDisplayBudget::doubled && entry.eligible && entry.deltaUs > 0 && !entry.pair.cut) {
            SPFileCadenceEvent middle;
            middle.ptsUs = entry.ptsUs + entry.deltaUs / 2;
            middle.action = SPScheduleAction::Interpolate;
            middle.frameA = entry.seq;
            middle.frameB = entry.seq + 1;
            middle.phase = {1, 2};
            entry.scheduledBetween.push_back(middle);
            entry.pair.eligible = true;
            entry.pair.state = SPBudgetPairState::Idle;
        }
    } else {
        if (!entry.offGrid) entry.scheduledSource &= _fileDisplay.keep(entry.sourceSlotUs, _activeFileRate.fps);
        auto &slots = entry.scheduledBetween;
        slots.erase(std::remove_if(slots.begin(), slots.end(), [&](const auto &event) {
            return !_fileDisplay.keep(event.ptsUs, _activeFileRate.fps);
        }), slots.end());
    }
    if (entry.scheduledBetween.empty()) {
        entry.pair.eligible = false;
        entry.pair.state = SPBudgetPairState::Skipped;
    }
}

- (void)recordFileGroupLocked:(int64_t)elapsedUs period:(double)periodUs {
    const int previous = _fileDisplay.divisor;
    int64_t availableUs = 0;
    double readyUs = 0;
    if (_activeFileRate.kind == SPRateKind::FixedFPS && _queueDepth &&
        (previous == 1 || previous == SPFileDisplayBudget::doubled) &&
        !_thermalCap && !_live.paused->load() && !_live.seekPending->load()) {
        double slotUs = (1e6 * _activeFileRate.fps.den / _activeFileRate.fps.num)
            / std::max(_live.playbackRate->load(), 0.01);
        // The queue can still contain some faster slots from a probe.
        if (previous == SPFileDisplayBudget::doubled) slotUs = std::min(slotUs,periodUs/2);
        availableUs = _fileWait.waitUs(_queueDepth(), periodUs, slotUs, false);
        // These images are complete and still in the generator, separate
        // from the sink. Decoded originals and scheduled holds never count.
        if (availableUs>0 && (_fileMotionPhases || _fileMidpointAhead) && _memoryPressure==SPBudgetMemoryPressure::Normal) {
            const auto generation=_live.generation->load();
            const auto epoch=_live.policyEpoch->load();
            for (const auto &entry:_ring) {
                if (entry.pair.state!=SPBudgetPairState::Ready || entry.pair.cut || entry.chainEnd ||
                    entry.offGrid!=(previous==SPFileDisplayBudget::doubled) ||
                    entry.generation!=generation || entry.epoch!=epoch) break;
                readyUs+=entry.generatedBetween.size()*slotUs;
            }
        }
    }
    _fileDisplay.completed(_fileWait, elapsedUs, periodUs, _activeFileRate, _media.videoFps, availableUs,readyUs);
    if (previous == _fileDisplay.divisor) return;
    [self clearCoverageLocked];
    // Decode can be seconds ahead. Retire only work that has not started.
    for (auto &entry : _ring) {
        if (entry.pair.state != SPBudgetPairState::InFlight && entry.pair.state != SPBudgetPairState::Ready)
            [self applyFileBudgetLocked:entry];
    }
}

- (int64_t)boundedWaitUsForEntry:(const SPBudgetEntry &)e {
    const size_t depth = _queueDepth ? _queueDepth() : 0;
    const bool firstPair = depth == 1 && _activeFileProvider && e.sourceEmitted &&
        _activeFileRate.kind == SPRateKind::Multiplier && _activeFileRate.multiplier == 2 &&
        _coverageWindow.empty() && !_thermalCap && !_live.paused->load() && !_live.seekPending->load();
    if (depth < 2 && !firstPair) return 0;
    const double rate = std::max(_live.playbackRate->load(), 0.01);
    const double sourceInterval = FileInferenceBudget::sourcePeriod(_media.frameIntervalUs,
                                                                     _activeFileProvider ? e.deltaUs : 0);
    const double outputInterval = _activeFileRate.kind == SPRateKind::FixedFPS && _fileDisplay.divisor > 0
        ? (1000000.0 * _activeFileRate.fps.den / _activeFileRate.fps.num) / rate
        : sourceInterval / (std::max(_activeFileRate.multiplier, 2) * rate);
    if (firstPair) {
        const int64_t elapsed = e.submitUs > 0 ? spNowUs() - e.submitUs : 0;
        return FileInferenceBudget::startupWaitUs(outputInterval, elapsed);
    }
    if (_activeFileProvider) {
        return _fileWait.waitUs(depth, sourceInterval / rate, outputInterval, _thermalCap != 0);
    }
    const int64_t runway = spBudgetRunwayUs(depth, (int64_t)llround(outputInterval)) - 10000;
    const double latency = _engine ? _engine.latencyEstimateSec : 0.15;
    const int64_t remaining = e.submitUs + (int64_t)(latency * 1e6) - spNowUs() + 15000;
    return std::max<int64_t>(0, std::min<int64_t>({runway, remaining, 150000}));
}

- (void)emitterLoop {
    std::unique_lock<std::mutex> lk(_mtx);
    while (true) {
        _cv.wait(lk, [&] { return _emitterQuit || (!_emitterPaused && !_ring.empty()); });
        if (_emitterQuit) break;
        _emitterBusy = true;
        const int64_t liveGen = _live.generation->load();
        if (_ring.front().generation != liveGen) {

            SPBudgetEntry e = std::move(_ring.front());
            _ring.pop_front();
            [self releaseEntryLocked:e returning:NO];
            _emitterBusy = false;
            _cv.notify_all();
            continue;
        }
        // This original has its own timestamp even if the next frame is
        // delayed. Retain the ring's copy for inference and comparison; reset
        // must not reinject an original already owned by the output queue.
        if (_activeFileProvider && _ring.front().usesFileCadence && _ring.front().scheduledSource &&
            !_ring.front().sourceEmitted && !_ring.front().chainEnd &&
            (_ring.size() == 1 || _ring.front().pair.eligible)) {
            const auto &head = _ring.front();
            CVPixelBufferRef original = CVPixelBufferRetain(head.buffer);
            const int64_t pts = head.ptsUs, slot = head.sourceSlotUs, generation = head.generation;
            const uint64_t epoch = head.epoch, interrupt = head.interruptGeneration;
            lk.unlock();
            const PushResult result = _enqueue(original, slot, generation, NO, NO, slot != pts ? original : NULL, pts, epoch, interrupt);
            if (result != PushResult::Pushed) CVPixelBufferRelease(original);
            lk.lock();
            if (result == PushResult::Pushed) _ring.front().sourceEmitted = true;
            else {
                if (result == PushResult::Interrupted) _emitterPaused = true;
                else {
                    SPBudgetEntry closed = std::move(_ring.front()); _ring.pop_front();
                    [self releaseEntryLocked:closed returning:NO];
                }
                _emitterBusy = false; _cv.notify_all(); continue;
            }
        }
        // A file cadence needs the next original to know which timestamps
        // belong between this frame and the next. Flush, seek and end-of-file
        // wake this wait without manufacturing another source frame.
        if (_ring.front().usesFileCadence && _ring.size() == 1 && !_ring.front().chainEnd && !_live.paused->load()) {
            _cv.wait_for(lk, std::chrono::milliseconds(100), [&] {
                return _emitterQuit || _emitterPaused || _ring.empty() || _ring.size() > 1 ||
                    _ring.front().chainEnd || _live.paused->load() || _live.generation->load() != liveGen;
            });
            if (_emitterQuit) break;
            if (_emitterPaused || _ring.empty() || _live.generation->load() != liveGen) {
                _emitterBusy = false;
                _cv.notify_all();
                continue;
            }
            if (_ring.size() == 1 && !_ring.front().chainEnd && !_live.paused->load()) {
                _emitterBusy = false;
                _cv.notify_all();
                continue;
            }
        }
        CVPixelBufferRef synth = nullptr;
        bool covered = false, missed = false;
        {
            SPBudgetEntry &head = _ring.front();
            const bool hasPair = _ring.size() >= 2 && head.pair.eligible && !head.chainEnd;
            if (hasPair) {
                const bool waitingForFile = _activeFileProvider &&
                    (head.pair.state == SPBudgetPairState::Idle || head.pair.state == SPBudgetPairState::InFlight);
                if (waitingForFile || head.pair.state == SPBudgetPairState::InFlight) {
                    const int64_t waitUs = [self boundedWaitUsForEntry:head];
                    if (waitUs > 0) {
                        const uint64_t seq = head.seq;
                        _cv.wait_for(lk, std::chrono::microseconds(waitUs), [&] {
                            return _emitterQuit || _emitterPaused || _ring.empty() || _ring.front().seq != seq ||
                                   (waitingForFile ? (!_activeFileProvider ||
                                       (_ring.front().pair.state != SPBudgetPairState::Idle &&
                                        _ring.front().pair.state != SPBudgetPairState::InFlight)) :
                                       _ring.front().pair.state != SPBudgetPairState::InFlight);
                        });
                        if (_emitterQuit) break;
                        if (_emitterPaused || _ring.empty() || _ring.front().seq != seq) {
                            _emitterBusy = false;
                            _cv.notify_all();
                            continue;
                        }
                    }
                }
                SPBudgetEntry &h = _ring.front();
                if (h.pair.state == SPBudgetPairState::Ready && (h.synth || !h.generatedBetween.empty())) {
                    covered = true;
                    if (h.synth) { synth = h.synth; h.synth = nullptr; }
                } else {
                    if (h.pair.state == SPBudgetPairState::Planned || h.pair.state == SPBudgetPairState::InFlight ||
                        (waitingForFile && h.pair.state == SPBudgetPairState::Idle)) { missed = true; _pairsMissed++; }
                    h.pair.state = SPBudgetPairState::Skipped;
                }
                _coverageWindow.push_back(covered ? 1 : missed ? 2 : 0);
                if (covered) _coverageWindowCovered++;
                if (missed) _coverageWindowMissed++;
                SPBudgetEmitStat st;
                st.covered = covered ? 1 : 0;
                st.benefit = h.pair.probed && !h.pair.cut ? h.pair.benefit : 0.0f;

                st.toggled = _emitLastCovered >= 0 && (_emitLastCovered != (int)st.covered) &&
                             st.benefit > 0.0f && _emitLastBenefit > 0.0f ? 1 : 0;
                _emitLastCovered = (int)st.covered;
                _emitLastBenefit = st.benefit;
                _emitWindow.push_back(st);
                _emitBenefitSum += st.benefit;
                if (st.covered) _emitBenefitCoveredSum += st.benefit;
                _emitToggles += st.toggled;
                if (_coverageWindow.size() > 240) {
                    if (_coverageWindow.front() == 1) _coverageWindowCovered--;
                    if (_coverageWindow.front() == 2) _coverageWindowMissed--;
                    _coverageWindow.pop_front();
                    const SPBudgetEmitStat &old = _emitWindow.front();
                    _emitBenefitSum -= old.benefit;
                    if (old.covered) _emitBenefitCoveredSum -= old.benefit;
                    _emitToggles -= old.toggled;
                    _emitWindow.pop_front();
                }
            }
        }
        SPBudgetEntry e = std::move(_ring.front());
        _ring.pop_front();
        // If decoding paused with just A and B left, start that pair
        // before the emitter needs it, even without another submission.
        if (_pendingFileTail && _ring.size()<=3) {
            _pendingFileTail=false;
            dispatch_async(_work, ^{ [self tick]; });
        }
        [self recycleEntryResourcesLocked:e];
        if (e.synth) { CVPixelBufferRelease(e.synth); e.synth = nullptr; }
        _cv.notify_all();
        lk.unlock();

        if (e.usesFileCadence) {
            CVPixelBufferRef base = CVPixelBufferRetain(e.buffer);
            if (e.sourceEmitted) { CVPixelBufferRelease(e.buffer); e.buffer = nullptr; }
            PushResult sourceResult = PushResult::Pushed;
            if (e.scheduledSource && !e.sourceEmitted) {
                const BOOL shifted = e.sourceSlotUs != e.ptsUs;
                sourceResult = _enqueue(e.buffer, e.sourceSlotUs, e.generation, NO, NO, shifted ? base : NULL,
                                        e.ptsUs, e.epoch, e.interruptGeneration);
                if (sourceResult == PushResult::Pushed) e.buffer = nullptr;
            }
            if (sourceResult == PushResult::Pushed) {
                size_t generatedIndex = 0;
                for (const auto &event : e.scheduledBetween) {
                    CVPixelBufferRef output = nullptr;
                    BOOL generated = NO;
                    if (event.action == SPScheduleAction::Interpolate && generatedIndex < e.generatedBetween.size()) {
                        output = e.generatedBetween[generatedIndex];
                        e.generatedBetween[generatedIndex++] = nullptr;
                        generated = output != nullptr;
                    }
                    if (!output) output = CVPixelBufferRetain(base);
                    const PushResult result = _enqueue(output, event.ptsUs, e.generation, YES, generated, base, e.ptsUs, e.epoch, e.interruptGeneration);
                    if (result != PushResult::Pushed) {
                        if (generated) _counters.dropped.fetch_add(1);
                        CVPixelBufferRelease(output);
                        if (result == PushResult::Interrupted) {
                            lk.lock();
                            // If this source was not itself a fixed-rate tick,
                            // preserve it for the new route instead of dropping it.
                            if (e.buffer) {
                                _returned.push_back({e.buffer, e.ptsUs, e.generation});
                                _returnedNonEmpty.store(true, std::memory_order_release);
                                e.buffer = nullptr;
                            }
                            _emitterPaused = true;
                            lk.unlock();
                        }
                        break;
                    }
                }
            } else if (sourceResult == PushResult::Interrupted) {
                lk.lock();
                _returned.push_back({e.buffer, e.ptsUs, e.generation});
                _returnedNonEmpty.store(true, std::memory_order_release);
                e.buffer = nullptr;
                _emitterPaused = true;
                lk.unlock();
            }
            if (e.buffer) CVPixelBufferRelease(e.buffer);
            CVPixelBufferRelease(base);
            for (CVPixelBufferRef output : e.generatedBetween) {
                if (output) { _counters.dropped.fetch_add(1); CVPixelBufferRelease(output); }
            }
            lk.lock();
            _emitterBusy = false;
            _cv.notify_all();
            continue;
        }

        // Keep the exact pair-A source alive for this synthesized output even
        // after enqueue transfers the original frame's ownership.
        CVPixelBufferRef original = synth ? CVPixelBufferRetain(e.buffer) : NULL;
        const PushResult r = _enqueue(e.buffer, e.ptsUs, e.generation, NO, NO, NULL, e.ptsUs, e.epoch, e.interruptGeneration);
        if (r == PushResult::Pushed) {
            e.buffer = nullptr;
            if (!e.pair.eligible) _counters.bypassed.fetch_add(1);
            if (synth) {
                const PushResult r2 = _enqueue(synth, e.ptsUs + e.deltaUs / 2, e.generation, YES, YES, original, e.ptsUs, e.epoch, e.interruptGeneration);
                if (r2 != PushResult::Pushed) { _counters.dropped.fetch_add(1); CVPixelBufferRelease(synth); }
                synth = nullptr;
            }
        } else if (r == PushResult::Interrupted) {

            lk.lock();
            _returned.push_back({e.buffer, e.ptsUs, e.generation});
            _returnedNonEmpty.store(true, std::memory_order_release);
            e.buffer = nullptr;
            _emitterPaused = true;
            lk.unlock();
            if (synth) { _counters.dropped.fetch_add(1); CVPixelBufferRelease(synth); synth = nullptr; }
        } else {
            if (e.buffer) { CVPixelBufferRelease(e.buffer); e.buffer = nullptr; }
            if (synth) { _counters.dropped.fetch_add(1); CVPixelBufferRelease(synth); synth = nullptr; }
        }
        if (original) CVPixelBufferRelease(original);
        lk.lock();
        _emitterBusy = false;
        _cv.notify_all();
    }
}

- (void)quiesceEmitterFlushingRingReturning:(BOOL)returning {
    std::unique_lock<std::mutex> lk(_mtx);
    _emitterPaused = true;
    [_engine resetPictureTracking];
    if ([_activeFileProvider respondsToSelector:@selector(resetPictureTracking)])
        [(id)_activeFileProvider resetPictureTracking];
    _fileInputs={};
    _cv.notify_all();
    _cv.wait(lk, [&] { return !_emitterBusy; });
    const int64_t liveGen = _live.generation->load();
    while (!_ring.empty()) {
        SPBudgetEntry e = std::move(_ring.front());
        _ring.pop_front();
        [self releaseEntryLocked:e returning:(returning && e.generation == liveGen)];
    }
    _cv.notify_all();
}

- (void)breakPairChain {
    std::lock_guard<std::mutex> lock(_mtx);
    if (!_ring.empty()) _ring.back().chainEnd = true;
    _chainEnded = true;
    if (_pendingFileTail) {
        _pendingFileTail=false;
        dispatch_async(_work, ^{ [self tick]; });
    }
    _cv.notify_all();
}

- (void)setPendingFileProvider:(id<SPFileFrameProvider>)provider {
    std::lock_guard<std::mutex> lock(_mtx);
    _pendingFileProvider = provider;
}

- (void)applyModeReset:(SPFrameInterpolationMode)mode {
    {

        std::lock_guard<std::mutex> lock(_mtx);
        _activeFileRate = _pendingFileRate;
        _fileWait.reset();
        _fileDisplay = {};
        _fileCadenceStarted = false;
        _cadenceLimitReported = false;
        if (!_emitterStarted && _engineState == 0 && _ring.empty() && _returned.empty() && !_emitterBusy && _pendingFileProvider == _activeFileProvider && mode != SPFrameInterpolationModeOff) {
            _emitterPaused = false;
            return;
        }
    }
    [self quiesceEmitterFlushingRingReturning:YES];
    id<SPFileFrameProvider> oldProvider = nil, nextProvider = nil;
    BOOL providerChanged = NO;
    {
        std::lock_guard<std::mutex> lock(_mtx);
        oldProvider = _activeFileProvider;
        nextProvider = mode == SPFrameInterpolationModeOff ? nil : _pendingFileProvider;
        providerChanged = oldProvider != nextProvider;
        _activeFileProvider = nextProvider;
        _fileEighths = [nextProvider respondsToSelector:@selector(usesFileEighthPhases)] && [nextProvider usesFileEighthPhases];
        _pendingFileTail=false;
        _fileMotionPhases = _fileEighths && [nextProvider respondsToSelector:@selector(retainsFileMotionPhases)] &&
                            [nextProvider retainsFileMotionPhases];
        if (providerChanged) {
            _fileTenBitSource = false;
            _fileProviderFailed = false;
        }
        // The same provider may be reused with a different phase count.
        if (providerChanged || nextProvider) [self applyRingCapacityLocked];
        if (providerChanged && _fileEighths && [nextProvider respondsToSelector:@selector(fileGroupSeconds)])
            _fileDisplay.start(_activeFileRate, _media.videoFps, _live.playbackRate->load(),
                               [nextProvider fileGroupSeconds]);
    }
    if (mode == SPFrameInterpolationModeOff || providerChanged) [self destroyEngine];
    if (oldProvider && oldProvider != nextProvider) [oldProvider invalidate];
    std::lock_guard<std::mutex> lock(_mtx);
    _emitterPaused = false;
    _cv.notify_all();
}

- (void)destroyEngine {
    [self quiesceEmitterFlushingRingReturning:YES];
    SPFRCEngine *engine = nil;
    {
        std::lock_guard<std::mutex> lock(_mtx);
        engine = _engine;
        _engine = nil;
        _metal = nil;
        _engineState = 0;
        _engineEpoch++;
        _probePool.clear();
        _blockPool.clear();
        _calibrating = false;
    }
    if (engine) {
        if (spDebug()) SPLOG(@"[Budget] 引擎销毁：完成 %llu 失败 %llu 延迟 %.0fms 路 %u",
                             (unsigned long long)engine.completedPairs, (unsigned long long)engine.failedPairs,
                             engine.latencyEstimateSec * 1e3, engine.sessionCount);

        [engine invalidate];
    }
    if (_live.activeValue) _live.activeValue->store(false);
    {
        std::lock_guard<std::mutex> lock(_mtx);
        _emitterPaused = false;
        _publishedActive = NO;
    }
    _cv.notify_all();
}

#pragma mark - Engine setup on the work queue

- (void)ensureEngineForWidth:(uint32_t)width height:(uint32_t)height format:(OSType)format
                      sample:(CVPixelBufferRef)sample {
    uint64_t epoch = 0, buildSeq = 0;
    BOOL reconstructDovi = NO;
    SPFRCEngine *old = nil;
    {
        std::lock_guard<std::mutex> lock(_mtx);
        if (_engineState == 1) return;

        if (_engineState != 0 && _engineWidth == width && _engineHeight == height && _engineFormat == format) return;
        _engineState = 1;
        _engineWidth = width; _engineHeight = height; _engineFormat = format;
        epoch = _engineEpoch;
        reconstructDovi = _media.dynamicHDRRequiresMetadata;
        buildSeq = ++_engineBuildSeq;
        old = _engine; _engine = nil; _metal = nil;
        _probePool.clear(); _blockPool.clear();

        for (auto &e : _ring) {
            if (spBudgetEntryMatches(e, width, height, format)) continue;
            e.eligible = false;
            e.pair.eligible = false;
            e.pair.probed = false;
            e.pair.state = SPBudgetPairState::Skipped;
            e.probeTex = nil;
            e.probeCommitted = false;
            e.blockResults = nil;
        }
    }
    [self publishStatus:NSLocalizedString(@"memc.status.budget.preparing", nil) active:NO
                   code:static_cast<int>(SPInterpolationPolicyCode::Preparing)];
    auto source = [[SPOwnedPixelBuffer alloc] initRetainingBuffer:sample];
    dispatch_async(_work, ^{
        if (old) [old invalidate];
        const int64_t t0 = spNowUs();
        NSError *error = nil;
        SPFrameBudgetMetal *metal = [[SPFrameBudgetMetal alloc] initWithDevice:self->_device library:nil
                                                                          width:width height:height
                                                                    pixelFormat:format error:&error];
        if (metal && reconstructDovi && ![metal enableDoviReconstructionWithError:&error]) metal = nil;
        SPFRCEngine *engine = nil;
        unsigned sessions = self->_fixedSessions;
        NSString *key = spBudgetCalibDefaultsKey(width, height);
        int calibMode = SPBudgetCalibNone;
        double persistedTp = 0.0;
        if (sessions == 0) {
            NSDictionary *saved = [[NSUserDefaults standardUserDefaults] dictionaryForKey:key];
            const NSInteger n = [saved[@"sessions"] integerValue];
            if (n >= 1 && n <= 8) {

                sessions = (unsigned)n;
                persistedTp = [saved[@"pairsPerSec"] doubleValue];
                calibMode = SPBudgetCalibVerify;
            } else {
                sessions = 3;
                calibMode = SPBudgetCalibFull;
            }
        }
        size_t outputCapacity = 0;
        BOOL stale = NO;

        auto discardStale = ^{
            std::lock_guard<std::mutex> lock(self->_mtx);
            if (self->_engineState == 1 && self->_engineBuildSeq == buildSeq) self->_engineState = 0;
        };
        {
            std::lock_guard<std::mutex> lock(self->_mtx);
            if (self->_engineEpoch != epoch) {
                stale = YES;
            } else {
                self->_bytesPerFrame = spBudgetBytesPerFrame(width, height,
                    reconstructDovi ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : format) + self->_doviEnhancementBytes;
                self->_memoryDesiredSessions = sessions;
                [self applyRingCapacityLocked];
                if (self->_memoryCap > 0 && sessions > self->_memoryCap) {
                    if (spDebug()) NSLog(@"[c%u][Budget] 内存分配：路数 %u→%u（前瞻 %.1fs）", self->_logId, sessions, self->_memoryCap, self->_bufferSeconds);
                    sessions = self->_memoryCap;
                }
                outputCapacity = self->_ringCapacityBase + 16;
            }
        }
        if (stale) {
            discardStale();
            if (spDebug()) SPLOG(@"[Budget] 引擎建立作废（建立期间换片/销毁）%ux%u", width, height);
            return;
        }
        self->_cv.notify_all();
        if (metal) {

            engine = [[SPFRCEngine alloc] initWithMetal:metal sessions:sessions
                                         outputCapacity:outputCapacity quality:SPFRCQualityNormal
                                                 sample:source.buffer error:&error];
        }
        {
            std::lock_guard<std::mutex> lock(self->_mtx);
            if (self->_engineEpoch != epoch) {

                stale = YES;
            } else if (engine) {
                self->_metal = metal;
                self->_engine = engine;
                self->_engineState = 2;
                self->_calibKey = key;
                self->_pressureCap = 0; self->_pressureHoldUntilUs = 0; self->_pressureQuietSinceUs = spNowUs();
                self->_lateDropsSeen = self->_live.lateDrops ? self->_live.lateDrops->load() : 0;
                self->_driftSinceUs = 0; self->_recalibRequested = false; self->_calibLatencySec = 0.0;
                [self beginCalibrationLocked:calibMode sessions:sessions persistedTp:persistedTp warmSec:8.0];
                [engine resetThroughputWindow];
            } else {
                self->_engineState = 3;
            }
        }
        if (stale) {
            if (engine) [engine invalidate];
            discardStale();
            if (spDebug()) SPLOG(@"[Budget] 引擎建立结果作废（建立期间已销毁）%ux%u", width, height);
            return;
        }
        if (engine) {
            if (spDebug()) SPLOG(@"[Budget] 引擎就绪 %ux%u 路=%u 标定模式=%d 探针 %ux%u/%u 建立 %.0fms",
                                 width, height, sessions, calibMode, metal.probeWidth, metal.probeHeight,
                                 metal.probeFactor, (spNowUs() - t0) / 1e3);
            [self probeRingAfterEngineReady];
            [self tick];
        } else {
            SPLOG(@"[Budget] 引擎建立失败 %ux%u: %@", width, height, error.localizedDescription);
            [self publishStatus:[NSString stringWithFormat:NSLocalizedString(@"memc.status.budget.engineFailedFmt", nil),
                                                           error.localizedDescription ?: @"?"]
                         active:NO code:static_cast<int>(SPInterpolationPolicyCode::EngineFailed)];
        }
    });
}

#pragma mark - Decode-thread submission

- (PushResult)submitSourceBuffer:(CVPixelBufferRef)buffer
                         context:(const SPFrameGeneratorSubmitContext &)ctx {
    if (!buffer) return PushResult::Closed;
    const int64_t ptsUs = ctx.ptsUs;
    const int64_t generation = ctx.generation;
    const SPFrameInterpolationMode mode = (SPFrameInterpolationMode)_live.requestedMode->load();
    const uint64_t policyEpoch = _live.policyEpoch->load();
    const OSType format = CVPixelBufferGetPixelFormatType(buffer);
    const uint32_t width = (uint32_t)CVPixelBufferGetWidth(buffer);
    const uint32_t height = (uint32_t)CVPixelBufferGetHeight(buffer);

    SPInterpolationRoutingContext rc;
    rc.requested = mode != SPFrameInterpolationModeOff;
    bool fileProviderSelected;
    {
        std::lock_guard<std::mutex> lock(_mtx);
        fileProviderSelected = _activeFileProvider != nil;
        rc.enforceDisplayLimit = SPDefaultFileDoubleRate(_activeFileRate, fileProviderSelected);
    }
    rc.apiAvailable = rc.requested && (fileProviderSelected || SPFRCEngine.isAvailable);
    const bool adaptFileInput = fileProviderSelected && !_media.dynamicHDRUnsafe && !_media.dynamicHDRRequiresMetadata &&
        sp::FileSDRInput::accepts10Bit(buffer);
    rc.dynamicHDRUnsafe = _media.dynamicHDRUnsafe || (fileProviderSelected && !adaptFileInput &&
        format != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange && format != kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) ||
        (_media.dynamicHDRRequiresMetadata && !spMotionDoviFrameEligible(buffer));
    rc.interlaced = _media.interlaced || ctx.interlaced;
    rc.scanUnknown = ctx.scanUnknown;
    rc.playbackRate = _live.playbackRate->load();
    rc.videoFPS = _media.videoFps;
    rc.displayMaximumFPS = _live.displayMaximumFPS->load();
    rc.width = width; rc.height = height;
    rc.supportedPixelFormat = spMotionPixelFormatIsSupported(format) && CVPixelBufferGetPlaneCount(buffer) >= 2;
    rc.supportedChromaSiting = rc.supportedPixelFormat && spMotionFrameHasSupportedChromaSiting(buffer);
    rc.hasIOSurface = rc.supportedChromaSiting && CVPixelBufferGetIOSurface(buffer) != nullptr;
    const SPInterpolationPolicyCode policy = spEvaluateInterpolationRouting(rc);
    bool policyActive = spInterpolationPolicyIsActive(policy);
    bool memoryShort = false;
    if (policyActive) {
        std::lock_guard<std::mutex> lock(_mtx);
        if (adaptFileInput && !_fileTenBitSource) {
            _fileTenBitSource = true;
            [self applyRingCapacityLocked];
        }
        if (_media.dynamicHDRRequiresMetadata) {
            if (auto el = spDoviEnhancementFrame(buffer)) {
                uint64_t bytes=0;
                for (size_t p=0;p<CVPixelBufferGetPlaneCount(el);++p)
                    bytes += CVPixelBufferGetBytesPerRowOfPlane(el,p) * CVPixelBufferGetHeightOfPlane(el,p);
                if (bytes > _doviEnhancementBytes) {
                    _doviEnhancementBytes = bytes;
                    _bytesPerFrame = spBudgetBytesPerFrame(width,height,kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange) + bytes;
                    [self applyRingCapacityLocked];
                }
            }
        }
        memoryShort = !_memoryFits;
    }
    if (memoryShort) {

        policyActive = false;
        const int code = static_cast<int>(SPInterpolationPolicyCode::MemoryLimit);
        bool publish = false;
        double need = 0.0;
        {
            std::lock_guard<std::mutex> lock(_mtx);
            need = _memoryRequiredGB;
            if (_publishedCode != code || _publishedActive) { _publishedCode = code; _publishedActive = NO; publish = true; }
        }
        if (publish) {
            NSString *text = [NSString stringWithFormat:NSLocalizedString(@"memc.status.budget.memoryFmt", nil), need];
            { std::lock_guard<std::mutex> lock(_mtx); _lastStatusText = text; }
            [self publishStatus:text active:NO code:code];
        }
    } else if (!policyActive) {
        const int code = static_cast<int>(policy);
        bool publish = false;
        {
            std::lock_guard<std::mutex> lock(_mtx);
            if (_publishedCode != code || _publishedActive) {
                _publishedCode = code; _publishedActive = NO;
                publish = true;
            }
        }

        if (publish) {
            NSString *text = nil;
            if (policy == SPInterpolationPolicyCode::DisplayCadence) {
                text = [NSString stringWithFormat:NSLocalizedString(@"memc.status.displayCadenceFmt", nil),
                        rc.displayMaximumFPS, _media.videoFps * 2.0 * rc.playbackRate];
            } else {
                text = SPFrameGeneratorLocalizedPolicyStatus(code);
            }
            { std::lock_guard<std::mutex> lock(_mtx); _lastStatusText = text; }
            if (text) [self publishStatus:text active:NO code:code];
        }
    }
    const bool currentGeneration = generation == _live.generation->load();
    // A keyframe preview and the precise destination are not a pair.
    // Decode can run well ahead of presentation after a rapid scrub.
    // Re-arm the file grid at the target itself, not at a later callback.
    const bool atTarget = fileProviderSelected && ctx.reachedSeekTarget;
    const bool transient = !currentGeneration || (!atTarget && (_live.seekPending->load() || ctx.catchUpActive));
    const bool eligible = policyActive && !transient;
    { std::lock_guard<std::mutex> lock(_mtx); _lastSubmitPolicyActive = policyActive; }
    if (!policyActive || (fileProviderSelected && currentGeneration && transient)) {
        std::unique_lock<std::mutex> lk(_mtx);
        // This frame bypasses the ring. End the preceding file pair chain
        // before waiting, or the emitter waits forever for this very frame.
        if (!_ring.empty() && _ring.back().usesFileCadence && _ring.back().generation == generation) {
            _ring.back().chainEnd = true;
            if (fileProviderSelected && (_fileMotionPhases || _fileMidpointAhead) && !policyActive)
                _fileSequenceEnd=_ring.back().seq;
            _cv.notify_all();
        }
        _cv.wait(lk, [&] {
            return (_ring.empty() && !_emitterBusy) || !_live.running->load() ||
                   _emitterPaused || _live.generation->load() != generation;
        });
        if (!_live.running->load()) return PushResult::Closed;
        if (!_ring.empty() || _emitterBusy) return PushResult::Interrupted;
        if (fileProviderSelected && (_fileMotionPhases || _fileMidpointAhead) && !_fileProviderBusy &&
            generation==_live.generation->load() && !policyActive)
            _fileDisplay.endSequence(_fileWait);
        lk.unlock();
        const PushResult r = _enqueue(buffer, ptsUs, generation, NO, NO, NULL, ptsUs, policyEpoch, ctx.interruptGeneration);
        if (r == PushResult::Pushed) _counters.bypassed.fetch_add(1);
        return r;
    }
    [self startObserversIfNeeded];
    [self ensureEmitterStarted];
    if (eligible && !fileProviderSelected) [self ensureEngineForWidth:width height:height format:format sample:buffer];
    if (eligible && fileProviderSelected) {
        std::lock_guard<std::mutex> lock(_mtx);
        _engineWidth=width; _engineHeight=height; _engineFormat=format; _engineState=2;
    }

    SPBudgetEntry entry;
    entry.buffer = buffer;
    entry.ptsUs = ptsUs;
    entry.sourceSlotUs = ptsUs;
    entry.generation = generation;
    entry.epoch = policyEpoch;
    entry.interruptGeneration = ctx.interruptGeneration;
    entry.eligible = eligible;
    entry.pair.eligible = false;
    entry.pair.state = SPBudgetPairState::Skipped;

    // Never map a decoded surface while holding the emission lock.
    const auto scene = eligible && fileProviderSelected ? spFileSceneSignature(buffer) : SPFileSceneSignature{};
    // The cold preflight measures a full-image model. On a rigid pan the
    // original pair itself may supply every phase at original resolution.
    // Inspect the first real pair outside the emission lock. Its identity and
    // compatibility must still match after we wait for room in the ring.
    uint64_t translatedFrom = 0;
    if (eligible && fileProviderSelected) {
        id<SPFileFrameProvider> provider = nil;
        CVPixelBufferRef previous = nullptr;
        uint64_t seq = 0;
        {
            std::lock_guard<std::mutex> lock(_mtx);
            if (_fileDisplay.canStartFromOriginals() && !_thermalCap && _ring.size() == 1 &&
                _ring.back().eligible && _ring.back().generation == generation && _ring.back().epoch == policyEpoch &&
                [_activeFileProvider respondsToSelector:@selector(canTranslateFileFrame:current:)]) {
                provider = _activeFileProvider;
                previous = CVPixelBufferRetain(_ring.back().buffer);
                seq = _ring.back().seq;
            }
        }
        if (previous) {
            auto a = _fileProviderInput.copy(previous);
            auto b = _fileProviderInput.copy(buffer);
            if (a && b && [provider canTranslateFileFrame:a current:b]) translatedFrom = seq;
            if (a) CVPixelBufferRelease(a);
            if (b) CVPixelBufferRelease(b);
            CVPixelBufferRelease(previous);
        }
    }
    SPFrameBudgetMetal *metal = nil;
    id<MTLTexture> prevProbe = nil;
    bool probePrev = false;
    std::unique_lock<std::mutex> lk(_mtx);
    _cv.wait(lk, [&] {
        return _ring.size() < _ringCapacity || !_live.running->load() || _emitterPaused ||
               _live.generation->load() != generation;
    });
    if (!_live.running->load()) return PushResult::Closed;
    if (_ring.size() >= _ringCapacity) return PushResult::Interrupted;
    entry.seq = ++_seq;
    if (_ring.empty()) _fileScene = {};  // a new sequence, or the same frames submitted again
    const bool newShot = fileProviderSelected && _fileScene.push(scene);
    if (_engineState == 2) metal = _metal;

    bool pairCanSynthesize = false;
    bool cutBefore = false;
    bool reportCadenceLimit = false;
    if (!_ring.empty()) {
        SPBudgetEntry &prev = _ring.back();
        const bool hasPTS = ptsUs != AV_NOPTS_VALUE && prev.ptsUs != AV_NOPTS_VALUE;
        const int64_t delta = hasPTS ? ptsUs - prev.ptsUs : 0;
        const int64_t maxGap = std::max<int64_t>(100000, _media.frameIntervalUs * 3);
        const bool validTiming = hasPTS && delta > 1 && delta <= maxGap;
        const double panelMax = _live.displayMaximumFPS->load();
        const int64_t minOut = panelMax > 1.0 ? (int64_t)llround(1000000.0 / panelMax) : 16667;
        const double midWall = validTiming ? (double)delta / (2.0 * std::max(rc.playbackRate, 0.01)) : 0.0;
        const bool cadenceOK = validTiming && (!rc.enforceDisplayLimit || midWall + 1000.0 >= (double)minOut);
        const bool compatible = prev.eligible && eligible && !prev.chainEnd && prev.generation == generation &&
            CVPixelBufferGetWidth(prev.buffer) == width && CVPixelBufferGetHeight(prev.buffer) == height &&
            CVPixelBufferGetPixelFormatType(prev.buffer) == format &&
            spMotionPairCompatibility(prev.buffer, buffer, _media.dynamicHDRRequiresMetadata) ==
                SPMotionPairCompatibility::Compatible;
        if (compatible && validTiming && cadenceOK) {
            cutBefore = newShot;
            if (!cutBefore && fileProviderSelected && _activeFileProvider &&
                [_activeFileProvider respondsToSelector:@selector(requiresPrecedingSource)] &&
                [_activeFileProvider requiresPrecedingSource] && prev.epoch==entry.epoch)
                entry.preceding=std::make_shared<SPBudgetPreviousSource>(prev.buffer,prev.ptsUs);
            pairCanSynthesize = true;
            prev.pair = SPBudgetPair{};
            prev.pair.eligible = true;
            prev.pair.cut = cutBefore;
            prev.deltaUs = delta;
            if (!cutBefore && translatedFrom == prev.seq && !_thermalCap && _fileDisplay.canStartFromOriginals())
                _fileDisplay.divisor = 1;
            if (_fileDisplay.played(_fileWait, delta / std::max(rc.playbackRate, 0.01))) [self clearCoverageLocked];
            probePrev = metal != nil && prev.probeTex != nil && prev.probeCommitted;
            prevProbe = prev.probeTex;
        } else {
            prev.pair.eligible = false;
            prev.pair.state = SPBudgetPairState::Skipped;
        }
    }

    if (!rc.enforceDisplayLimit) {
        if (!_fileCadenceStarted || _ring.empty()) {
            _fileDisplay.anchorUs = ptsUs;
            _fileCadenceStarted = _fileCadence.reset(_activeFileRate, (uint64_t)generation);
        } else if (!pairCanSynthesize) {
            _fileCadence.noteBoundary();
        }
        entry.usesFileCadence = true;
        entry.scheduledSource = false;
        SPFileCadenceResult schedule = _fileCadence.push(ptsUs, entry.seq, (uint64_t)generation, cutBefore);
        if (schedule.reject != SPScheduleReject::None) {
            // Discontinuous or missing timestamps start a fresh chain. Never
            // bind a scheduled output to a frame from a prior seek.
            _fileDisplay.anchorUs = ptsUs;
            _fileCadenceStarted = _fileCadence.reset(_activeFileRate, (uint64_t)generation);
            schedule = _fileCadence.push(ptsUs, entry.seq, (uint64_t)generation);
        }
        if (schedule.reject != SPScheduleReject::None) {
            entry.scheduledSource = true;
            _fileCadenceStarted = false;
        } else {
            for (auto &event : schedule.events) {
                if (_fileEighths) spFileEighthPhase(event, _fileMotionPhases);
                if (event.action == SPScheduleAction::PresentSource) {
                    auto &source = event.sourceIdentity == entry.seq ? entry : _ring.back();
                    // An original on the reduced timeline already has its own
                    // slot, even if an eighth rounds back to it after recovery.
                    if (source.offGrid) continue;
                    source.scheduledSource = true;
                    source.sourceSlotUs = event.ptsUs;
                } else if (!_ring.empty() && event.frameA == _ring.back().seq) {
                    auto &previous = _ring.back();
                    // The last off-grid original occupies the nearest tick.
                    // Keep the original grid anchor for all subsequent ticks.
                    if (previous.offGrid && _fileDisplay.divisor > 0) {
                        const auto rate = _activeFileRate.fps;
                        const auto halfSlot = std::llround(500000. * _fileDisplay.divisor * rate.den / rate.num);
                        if (event.ptsUs - previous.ptsUs < halfSlot) continue;
                    }
                    previous.scheduledBetween.push_back(event);
                }
            }
            if (!_ring.empty()) {
                SPBudgetEntry &prev = _ring.back();
                [self applyFileBudgetLocked:prev];
                size_t phases = 0;
                for (const auto &event : prev.scheduledBetween)
                    if (event.action == SPScheduleAction::Interpolate) ++phases;
                // A 23.976 pair can contain six 120 Hz ticks as the grids drift.
                const bool overLimit = phases > 3 && !spFilePairAllowed(_activeFileRate.fps, prev.deltaUs);
                if (phases == 0 || overLimit) {
                    // Count a scheduled cut as uncovered, not as a model result.
                    prev.pair.eligible = cutBefore && !prev.scheduledBetween.empty();
                    prev.pair.state = SPBudgetPairState::Skipped;
                    if (overLimit && !_cadenceLimitReported) {
                        _cadenceLimitReported = true;
                        reportCadenceLimit = true;
                    }
                }
            }
        }
    }

    [self applyFileBudgetLocked:entry];
    const bool probe = eligible && metal && !_live.firstFramePending->load();
    if (probe) {
        if (!_probePool.empty()) { entry.probeTex = _probePool.back(); _probePool.pop_back(); }
        else entry.probeTex = [metal newProbeTexture];
        if (probePrev) {
            if (!_blockPool.empty()) { entry.blockResults = _blockPool.back(); _blockPool.pop_back(); }
            else entry.blockResults = [metal newBlockResultBuffer];
        }
    }
    id<MTLTexture> probeTex = entry.probeTex;
    id<MTLBuffer> blockResults = entry.blockResults;
    const uint64_t seq = entry.seq;

    if (probe && probeTex) CVPixelBufferRetain(buffer);
    _ring.push_back(std::move(entry));
    const bool ringNearlyFull = [self ringNearlyFullLocked];
    _cv.notify_all();
    lk.unlock();
    if (reportCadenceLimit)
        [self publishStatus:@"这一段目标帧率超过原帧率的 5 倍，已暂时保持原画面；可降低目标帧率。" active:YES code:static_cast<int>(SPInterpolationPolicyCode::Active)];

    if (probe && probeTex) {
        NSMutableArray *owners = [NSMutableArray array];
        [owners addObject:CFBridgingRelease(buffer)];
        id<MTLCommandBuffer> cb = [metal.commandQueue commandBuffer];
        BOOL ok = [metal encodeDownsampleOfFrame:buffer into:probeTex commandBuffer:cb owners:owners];
        if (ok && probePrev && blockResults) {
            [metal encodeBlockMatchFrom:prevProbe to:probeTex results:blockResults commandBuffer:cb];
        }
        if (ok) {
            __weak SPFrameBudgetGenerator *weakSelf = self;
            const bool scored = probePrev && blockResults != nil;
            [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
                (void)owners;
                SPFrameBudgetGenerator *s = weakSelf;
                if (!s) return;
                const BOOL good = done.status == MTLCommandBufferStatusCompleted;
                const double gpuUs = good ? (done.GPUEndTime - done.GPUStartTime) * 1e6 : 0.0;
                dispatch_async(s->_work, ^{
                    if (gpuUs > 0.0) {
                        std::lock_guard<std::mutex> lock(s->_mtx);
                        s->_probeGpuUsEwma = s->_probeGpuUsEwma <= 0.0 ? gpuUs : 0.9 * s->_probeGpuUsEwma + 0.1 * gpuUs;
                    }
                    [s probeCompletedForSeq:seq scored:scored good:good];
                });
            }];
            [cb commit];

            std::lock_guard<std::mutex> lock(_mtx);
            for (auto it = _ring.rbegin(); it != _ring.rend(); ++it) if (it->seq == seq) { it->probeCommitted = true; break; }
        }
    }

    if (fileProviderSelected || (!_filledOnce && ringNearlyFull)) {
        dispatch_async(_work, ^{ [self tick]; });
    }
    return PushResult::Pushed;
}

#pragma mark - Motion analysis, planning, and conversion

- (void)probeRingAfterEngineReady {
    SPFrameBudgetMetal *metal = nil;
    NSMutableArray *owners = [NSMutableArray array];
    std::vector<uint64_t> scoredSeqs;
    std::vector<uint64_t> downsampledSeqs;
    id<MTLCommandBuffer> cb = nil;
    {
        std::lock_guard<std::mutex> lock(_mtx);
        if (_engineState != 2 || !_metal) return;
        metal = _metal;
        cb = [metal.commandQueue commandBuffer];
        SPBudgetEntry *prev = nullptr;
        for (auto &e : _ring) {
            if (!e.eligible || ![self entryMatchesEngineLocked:e]) { prev = nullptr; continue; }
            if (!e.probeTex) {
                e.probeTex = _probePool.empty() ? [metal newProbeTexture] : _probePool.back();
                if (!_probePool.empty()) _probePool.pop_back();
                e.probeCommitted = false;
                CVPixelBufferRetain(e.buffer);
                [owners addObject:CFBridgingRelease(e.buffer)];
                if (![metal encodeDownsampleOfFrame:e.buffer into:e.probeTex commandBuffer:cb owners:owners]) {
                    [self recycleEntryResourcesLocked:e];
                    prev = nullptr;
                    continue;
                }
                downsampledSeqs.push_back(e.seq);
            } else if (!e.probeCommitted) {

                prev = nullptr;
                continue;
            }
            if (prev && prev->pair.eligible && !prev->pair.probed && prev->probeTex && !e.blockResults) {
                e.blockResults = _blockPool.empty() ? [metal newBlockResultBuffer] : _blockPool.back();
                if (!_blockPool.empty()) _blockPool.pop_back();
                [metal encodeBlockMatchFrom:prev->probeTex to:e.probeTex results:e.blockResults commandBuffer:cb];
                scoredSeqs.push_back(e.seq);
            }
            prev = &e;
        }
    }

    if (scoredSeqs.empty() && downsampledSeqs.empty()) return;
    __weak SPFrameBudgetGenerator *weakSelf = self;
    [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
        (void)owners;
        SPFrameBudgetGenerator *s = weakSelf;
        if (!s) return;
        const BOOL good = done.status == MTLCommandBufferStatusCompleted;
        dispatch_async(s->_work, ^{
            for (uint64_t seq : scoredSeqs) [s probeCompletedForSeq:seq scored:true good:good];
        });
    }];
    [cb commit];
    {
        std::lock_guard<std::mutex> lock(_mtx);
        for (auto &e : _ring) {
            if (std::find(downsampledSeqs.begin(), downsampledSeqs.end(), e.seq) != downsampledSeqs.end()) e.probeCommitted = true;
        }
    }
    if (spDebug()) SPLOG(@"[Budget] 引擎就绪后补探针 %zu 对（缩放 %zu 帧）", scoredSeqs.size(), downsampledSeqs.size());
}

- (void)probeCompletedForSeq:(uint64_t)seq scored:(bool)scored good:(BOOL)good {
    if (!scored) return;
    SPFrameBudgetMetal *metal = nil;
    id<MTLBuffer> results = nil;
    {
        std::lock_guard<std::mutex> lock(_mtx);
        metal = _metal;
        for (auto &e : _ring) if (e.seq == seq) { results = e.blockResults; break; }
    }
    if (!metal || !results) return;
    SPBudgetProbeSummary s = good ? [metal summarizeBlockResults:results] : SPBudgetProbeSummary{};
    {
        std::lock_guard<std::mutex> lock(_mtx);

        for (auto &e : _ring) if (e.seq == seq && e.blockResults == results) {
            if (_blockPool.size() < _ringCapacity + 4) _blockPool.push_back(e.blockResults);
            e.blockResults = nil;
            break;
        }

        for (size_t i = 1; i < _ring.size(); ++i) {
            if (_ring[i].seq != seq) continue;
            SPBudgetEntry &prev = _ring[i - 1];
            if (!prev.pair.eligible) break;
            if (!s.valid) { prev.pair.eligible = false; prev.pair.state = SPBudgetPairState::Skipped; break; }
            prev.pair.probed = true;
            prev.pair.cut = s.cut;
            prev.pair.benefit = s.cut ? 0.0f : s.benefit;
            if (s.cut && spDebug()) {
                SPLOG(@"[Budget] 剪辑 pts=%.3f→%.3f unm=%.2f diff=%.2f coh=%.2f res=%.2f",
                      prev.ptsUs / 1e6, _ring[i].ptsUs / 1e6, s.unmatchedFraction, s.meanAbsDiff, s.coherence, s.residualRatio);
            }
            break;
        }
    }
    [self tick];
}

- (BOOL)canOverlapFilePairLocked {
    id<SPFileFrameProvider> provider=_activeFileProvider;
    const bool guided=_fileMotionPhases && [provider respondsToSelector:@selector(fileMotionGuideBytes)] &&
        [provider fileMotionGuideBytes];
    return (guided || _fileMidpointAhead) && _fileDisplay.divisor!=SPFileDisplayBudget::original &&
        !_fileDisplay.memoryLimited && !_thermalCap && _memoryPressure==SPBudgetMemoryPressure::Normal &&
        !_live.paused->load() && !_live.seekPending->load() &&
        [provider respondsToSelector:@selector(submitPrevious:current:previousPTSUs:currentPTSUs:phases:token:following:nextToken:completion:)];
}

// B can be used by the current job, its lookahead and the next job.
// All three must see the same conversion. Never retain a P010 original
// here or perform conversion while holding the scheduling lock.
- (CVPixelBufferRef)copyFileInput:(CVPixelBufferRef)source token:(uint64_t)seq
                         generation:(int64_t)generation policy:(uint64_t)policy {
    auto surface=CVPixelBufferGetIOSurface(source);
    if (!surface) return _fileProviderInput.copy(source);
    auto seed=IOSurfaceGetSeed(surface);
    auto &slot=_fileInputs[seq%_fileInputs.size()];
    {
        std::lock_guard<std::mutex> lock(_mtx);
        if (slot.image && slot.seq==seq && slot.seed==seed) return CVPixelBufferRetain(slot.image.buffer);
    }
    auto image=_fileProviderInput.copy(source);
    if (image && IOSurfaceGetSeed(surface)==seed) {
        std::lock_guard<std::mutex> lock(_mtx);
        if (_fileProviderBusy && !_emitterPaused && [self canOverlapFilePairLocked] &&
            _live.generation->load()==generation && _live.policyEpoch->load()==policy)
            slot={seq,seed,[[SPOwnedPixelBuffer alloc] initRetainingBuffer:image]};
    }
    return image;
}

// Never hold the decoder or presentation thread for a future original.
// Look up B again since the ring may have advanced during inference.
- (SPOwnedPixelBuffer *)followingForToken:(uint64_t)token generation:(int64_t)generation
                                   policy:(uint64_t)policy pts:(int64_t *)pts {
    std::unique_lock<std::mutex> lock(_mtx);
    if (!_fileProviderBusy || _emitterPaused || ![self canOverlapFilePairLocked] ||
        generation!=_live.generation->load() || policy!=_live.policyEpoch->load()) return nil;
    for (size_t i=0; i+1<_ring.size(); ++i) {
        const auto &b=_ring[i], &c=_ring[i+1];
        if (b.seq!=token) continue;
        if (!b.pair.eligible || b.pair.cut || b.chainEnd || b.pair.state!=SPBudgetPairState::Idle ||
            b.generation!=generation || b.epoch!=policy || !c.eligible || c.generation!=generation ||
            c.epoch!=policy || c.ptsUs<=b.ptsUs) return nil;
        // Without a motion field the speculation is useful only when
        // the next scheduled job requests this exact midpoint.
        if (!_fileMotionPhases && (b.scheduledBetween.size()!=1 ||
            b.scheduledBetween.front().action!=SPScheduleAction::Interpolate ||
            spCmp(b.scheduledBetween.front().phase,spMake(1,2))!=0)) return nil;
        *pts=c.ptsUs;
        auto original=[[SPOwnedPixelBuffer alloc] initRetainingBuffer:c.buffer];
        if (!sp::FileSDRInput::is10Bit(c.buffer)) return original;
        const uint64_t seq=c.seq;
        lock.unlock();
        auto converted=[self copyFileInput:original.buffer token:seq generation:generation policy:policy];
        return converted ? [[SPOwnedPixelBuffer alloc] initWithBufferNoCopy:converted] : nil;
    }
    return nil;
}

- (void)tick {
    std::unique_lock<std::mutex> lk(_mtx);
    id<SPFileFrameProvider> provider = _activeFileProvider;
    if (provider) {
        if (_fileProviderBusy || _emitterPaused) return;
        _pendingFileTail=false;
        if (_fileProviderFailed) {
            for (auto &entry:_ring) if(entry.pair.state==SPBudgetPairState::Idle)entry.pair.state=SPBudgetPairState::Skipped;
            _cv.notify_all(); return;
        }
        for (size_t i=0; i+1<_ring.size(); ++i) {
            SPBudgetEntry &a=_ring[i], &b=_ring[i+1];
            if (!a.pair.eligible || a.pair.state!=SPBudgetPairState::Idle || a.chainEnd) continue;
            NSMutableArray<NSNumber *> *phases=[NSMutableArray array];
            for (const auto &event:a.scheduledBetween) {
                if(event.action!=SPScheduleAction::Interpolate)continue;
                float phase=0;if(!spPhaseFitsFloat(event.phase,phase)){[phases removeAllObjects];break;}
                [phases addObject:@(phase)];
            }
            if(phases.count==0 || self.pausesFileFrames){a.pair.state=SPBudgetPairState::Skipped;_cv.notify_all();continue;}
            const bool mayOverlap = [self canOverlapFilePairLocked] &&
                (_fileMotionPhases || (phases.count==1 && phases.firstObject.doubleValue==.5));
            // Once the decoder is a few groups ahead, leave just the final
            // pair for the next arrival. Otherwise a full ring runs this
            // pipeline serially for every pair, despite ample ready output.
            if (mayOverlap && i>=2 && i+2==_ring.size() && !b.chainEnd &&
                _ring[i-1].pair.state==SPBudgetPairState::Ready &&
                _ring[i-2].pair.state==SPBudgetPairState::Ready) {
                _pendingFileTail=true;
                return;
            }
            const bool needsPreceding=[provider respondsToSelector:@selector(requiresPrecedingSource)] && [provider requiresPrecedingSource];
            if (needsPreceding && (!a.preceding || a.preceding->ptsUs >= a.ptsUs ||
                ![provider respondsToSelector:@selector(submitPreceding:previous:current:precedingPTSUs:previousPTSUs:currentPTSUs:phases:token:completion:)])) {
                a.pair.state=SPBudgetPairState::Skipped; _cv.notify_all(); continue;
            }
            if (_fileWait.pressured() && _activeFileRate.kind == SPRateKind::Multiplier &&
                _activeFileRate.multiplier == 2 && phases.count == 1 && _queueDepth &&
                !_live.paused->load() && !_live.seekPending->load() && a.deltaUs > 0) {
                const double sourceUs = a.deltaUs / std::max(_live.playbackRate->load(), 0.01);
                const double queuedUs = (_queueDepth() * 0.5 + i + (a.sourceEmitted ? 0.0 : 0.5)) * sourceUs;
                if (_fileWait.deferMidpoint(a.seq, queuedUs, sourceUs, _thermalCap != 0)) {
                    a.pair.state = SPBudgetPairState::Skipped;
                    _cv.notify_all();
                    continue;
                }
            }
            auto preceding=a.preceding;
            CVPixelBufferRef fa=CVPixelBufferRetain(a.buffer),fb=CVPixelBufferRetain(b.buffer);
            const uint64_t token=a.seq, policy=a.epoch;const int64_t generation=a.generation, previousPTSUs=a.ptsUs, currentPTSUs=b.ptsUs;
            _fileProviderBusy=true;a.pair.state=SPBudgetPairState::InFlight;a.submitUs=spNowUs();
            _fileJobStartUs = a.submitUs;
            if (_fileEighths && _activeFileRate.kind==SPRateKind::FixedFPS)
                _fileWait.beginGroup(token);
            // The pair may have retired by the time the single-flight job
            // finishes. Keep its true PTS interval and rate as submitted.
            _fileJobPeriodUs = a.deltaUs / std::max(_live.playbackRate->load(), 0.01);
            // Retry only with real queue credit. Sparse, hot or paused
            // playback keeps using the ordinary midpoint and its deadline.
            const bool hasCredit = _fileDisplay.recoveryPhases && _fileEighths && a.offGrid &&
                phases.count == 1 && phases.firstObject.doubleValue == 0.5 &&
                !_thermalCap && !_live.paused->load() && !_live.seekPending->load() &&
                _queueDepth && _fileWait.waitUs(_queueDepth(), _fileJobPeriodUs,
                                                 _fileJobPeriodUs / 2, false) >= _fileJobPeriodUs;
            _fileDisplay.regionReady(hasCredit && [provider respondsToSelector:@selector(fileRegionReady)] &&
                                      [provider respondsToSelector:@selector(canProbeFileRegion:current:)] &&
                                      [provider fileRegionReady]);
            bool probe = hasCredit && _fileDisplay.needsProbe();
            const bool checkRegion = probe && _fileDisplay.compactProbe;
            _fileJobProbing = probe;
            if (probe) {
                [phases insertObject:@0.375 atIndex:0];
                if (_fileDisplay.probePhases() >= 3) [phases addObject:@0.75];
                if (_fileDisplay.probePhases() >= 4) [phases addObject:@0.875];
            }
            const NSUInteger limit = _fileEighths ? 4 : 3;
            const bool restorePrecision = _fileEighths && sp::FileSDRInput::is10Bit(fa);
            const uint64_t nextToken=b.seq;
            __weak SPFrameBudgetGenerator *weakSelf=self;
            lk.unlock();
            // Convert only the admitted, single-flight job. Keep P010 in
            // the ring for originals, comparisons, cancellations and seeks.
            SPOwnedPixelBuffer *originalA = nil, *originalB = nil;
            if (restorePrecision) {
                originalA = [[SPOwnedPixelBuffer alloc] initRetainingBuffer:fa];
                originalB = [[SPOwnedPixelBuffer alloc] initRetainingBuffer:fb];
            }
            if (sp::FileSDRInput::is10Bit(fa)) {
                auto adapt = [&](CVPixelBufferRef image, uint64_t seq) {
                    return mayOverlap ? [self copyFileInput:image token:seq generation:generation policy:policy]
                                      : _fileProviderInput.copy(image);
                };
                CVPixelBufferRef pa=adapt(fa,token), pb=adapt(fb,nextToken);
                CVPixelBufferRef pp=needsPreceding ? _fileProviderInput.copy(preceding->buffer) : NULL;
                if (!pa || !pb || (needsPreceding && !pp)) {
                    if (pa) CVPixelBufferRelease(pa);
                    if (pb) CVPixelBufferRelease(pb);
                    if (pp) CVPixelBufferRelease(pp);
                    CVPixelBufferRelease(fa); CVPixelBufferRelease(fb);
                    [self fileProviderCompleted:provider token:token generation:generation policy:policy outputs:nil
                        error:[NSError errorWithDomain:@"OpenDuckFrame.FileProvider" code:2 userInfo:@{NSLocalizedDescriptionKey:@"无法准备文件插帧所需的 SDR 画面。"}]];
                    return;
                }
                if (pp) {
                    preceding=std::make_shared<SPBudgetPreviousSource>(pp,preceding->ptsUs);
                    CVPixelBufferRelease(pp);
                }
                CVPixelBufferRelease(fa); CVPixelBufferRelease(fb);
                fa=pa; fb=pb;
            }
            // The previous region cannot qualify the current image. If
            // motion just spread, submit the scheduled midpoint only.
            if (checkRegion && ![provider canProbeFileRegion:fa current:fb]) {
                std::lock_guard<std::mutex> lock(_mtx);
                _fileJobProbing = probe = false;
                _fileDisplay.compactProbe = false;
                [phases removeAllObjects];
                [phases addObject:@0.5];
            }
            SPFRCPhasesCompletion done=^(uint64_t returned,NSArray<SPOwnedPixelBuffer *> *outputs,double latency,NSError *error){
                (void)latency;SPFrameBudgetGenerator *strong=weakSelf;
                if(!strong){CVPixelBufferRelease(fa);CVPixelBufferRelease(fb);return;}
                dispatch_async(strong->_work,^{
                    CVPixelBufferRelease(fa);CVPixelBufferRelease(fb);
                    // Never patch the decoder's surfaces. Retire stale work
                    // without touching pixels and keep NV12 if allocation fails.
                    NSArray *ready = outputs;
                    if (originalA && !error && outputs.count == phases.count &&
                        generation == strong->_live.generation->load() && policy == strong->_live.policyEpoch->load()) {
                        NSMutableArray *restored = [NSMutableArray arrayWithCapacity:outputs.count];
                        for (NSUInteger i = 0; i < outputs.count; ++i) {
                            CVPixelBufferRef out = strong->_filePrecision.copyAtPhase(
                                originalA.buffer, originalB.buffer, outputs[i].buffer, phases[i].doubleValue);
                            if (!out) break;
                            [restored addObject:[[SPOwnedPixelBuffer alloc] initWithBufferNoCopy:out]];
                        }
                        if (restored.count == outputs.count) ready = restored;
                    }
                    // Only the scheduled midpoint belongs to the output
                    // queue and the generated/presented counters.
                    if (probe) ready = ready.count == phases.count ? @[ready[1]] : nil;
                    [strong fileProviderCompleted:provider token:returned generation:generation policy:policy outputs:ready error:error];
                });
            };
            BOOL submitted=needsPreceding
                ? [provider submitPreceding:preceding->buffer previous:fa current:fb precedingPTSUs:preceding->ptsUs previousPTSUs:previousPTSUs currentPTSUs:currentPTSUs phases:phases token:token completion:done]
                : spSubmitFileGroup(phases, limit, ^BOOL(NSArray *batch, SPFRCPhasesCompletion completion) {
                    SPFrameBudgetGenerator *s = weakSelf;
                    if (!s || generation != s->_live.generation->load() || policy != s->_live.policyEpoch->load()) return NO;
                    if (mayOverlap && !probe && batch.count==phases.count) {
                        SPFileFollowingFrame lookup=^(int64_t *pts) {
                            return [weakSelf followingForToken:nextToken generation:generation policy:policy pts:pts];
                        };
                        return [provider submitPrevious:fa current:fb previousPTSUs:previousPTSUs currentPTSUs:currentPTSUs
                            phases:batch token:token following:lookup nextToken:nextToken completion:completion];
                    }
                    return [provider submitPrevious:fa current:fb previousPTSUs:previousPTSUs currentPTSUs:currentPTSUs
                                             phases:batch token:token completion:completion];
                }, done);
            if(!submitted){
                CVPixelBufferRelease(fa);CVPixelBufferRelease(fb);
                [self fileProviderCompleted:provider token:token generation:generation policy:policy outputs:nil error:[NSError errorWithDomain:@"OpenDuckFrame.FileProvider" code:1 userInfo:@{NSLocalizedDescriptionKey:@"文件插帧引擎无法接收任务。"}]];
            }
            return;
        }
        [self maybePublishStatusLocked];
        return;
    }
    SPFRCEngine *engine = _engine;
    if (!engine || _engineState != 2) return;
    const size_t n = _ring.size();
    if (n >= 2) {
        std::vector<SPBudgetPair> pairs(n - 1);
        for (size_t i = 0; i + 1 < n; ++i) {
            pairs[i] = _ring[i].pair;
            if (!_ring[i].eligible || !_ring[i + 1].eligible || _ring[i].chainEnd) pairs[i].eligible = false;
        }
        SPBudgetPlanContext ctx;
        const double rate = std::max(_live.playbackRate->load(), 0.01);
        ctx.pairIntervalSec = ((_media.frameIntervalUs > 0 ? _media.frameIntervalUs : 41667) / 1e6) / rate;
        ctx.paused = _live.paused->load();

        const size_t depth = _queueDepth ? _queueDepth() : 0;
        const double outputInterval = _activeFileRate.kind == SPRateKind::FixedFPS && _fileDisplay.divisor > 0
            ? (1000000.0 * _activeFileRate.fps.den / _activeFileRate.fps.num) / rate
            : (ctx.pairIntervalSec * 1e6) / std::max(_activeFileRate.multiplier, 2);
        ctx.headOffsetSec = (double)spBudgetRunwayUs(depth, (int64_t)llround(outputInterval)) / 1e6;
        ctx.headSeq = _ring.front().seq;
        ctx.latencySec = engine.latencyEstimateSec;
        // The engine measures a single call. The planner admits whole pairs.
        if (_activeFileRate.kind == SPRateKind::FixedFPS && _fileDisplay.divisor == 1 &&
            std::any_of(_ring.begin(), _ring.end(), [](const auto &entry) {
                return entry.pair.eligible && !entry.pair.cut && entry.scheduledBetween.size() > 3;
            })) ctx.latencySec *= 2;
        ctx.sessions = std::max(1u, engine.sessionCount);
        [engine copySlotBusyRemaining:ctx.slotBusyUntilSec count:8];
        SPBudgetPlanConfig cfg;
        const double fps = _media.videoFps > 1.0 ? _media.videoFps : 24.0;
        cfg.maxSegmentPairs = std::max<size_t>(8, (size_t)llround(fps * 2.0));
        cfg.minSegmentPairs = std::max<size_t>(3, (size_t)llround(fps / 6.0));
        const int64_t planT0 = spNowUs();
        SPBudgetPlanResult plan = spBudgetPlan(pairs, ctx, cfg);
        const double planUs = (double)(spNowUs() - planT0);
        _tickUsEwma = _tickUsEwma <= 0.0 ? planUs : 0.9 * _tickUsEwma + 0.1 * planUs;
        _tickUsMax = std::max(_tickUsMax, planUs);
        for (size_t i = 0; i + 1 < n; ++i) {
            SPBudgetPairState st = _ring[i].pair.state;
            if (st == SPBudgetPairState::InFlight || st == SPBudgetPairState::Ready) continue;
            _ring[i].pair.state = pairs[i].state;
        }
        _lastSelectedSegments = plan.selectedSegments;
        _lastRejectedSegments = plan.rejectedSegments;
        _lastPlanned = plan.plannedPairs;

        size_t planned = plan.plannedPairs;
        size_t i = plan.hasNext ? plan.nextPair : n;
        while (i + 1 < n && engine.busyCount < engine.sessionCount) {
            if (_ring[i].pair.state != SPBudgetPairState::Planned) { ++i; continue; }
            SPBudgetEntry &a = _ring[i];
            SPBudgetEntry &b = _ring[i + 1];
            if (![self entryMatchesEngineLocked:a] || ![self entryMatchesEngineLocked:b]) {

                a.pair.state = SPBudgetPairState::Skipped;
                ++i;
                continue;
            }
            CVPixelBufferRef fa = CVPixelBufferRetain(a.buffer);
            CVPixelBufferRef fb = CVPixelBufferRetain(b.buffer);
            const uint64_t token = a.seq;
            __weak SPFrameBudgetGenerator *weakSelf = self;
            BOOL submitted = NO;
            if (a.usesFileCadence) {
                NSMutableArray<NSNumber *> *phases = [NSMutableArray array];
                for (const auto &event : a.scheduledBetween) {
                    if (event.action != SPScheduleAction::Interpolate) continue;
                    float phase = 0;
                    if (!spPhaseFitsFloat(event.phase, phase)) { [phases removeAllObjects]; break; }
                    [phases addObject:@(phase)];
                }
                if (phases.count > 0) {
                    const CMTime ptsA = CMTimeMake(a.ptsUs, 1000000), ptsB = CMTimeMake(b.ptsUs, 1000000);
                    const int64_t generation = a.generation;
                    const uint64_t policy = a.epoch;
                    const int divisor = _fileDisplay.divisor;
                    const double periodUs = a.deltaUs / rate;
                    submitted = spSubmitFileGroup(phases, 3, ^BOOL(NSArray *batch, SPFRCPhasesCompletion completion) {
                        SPFrameBudgetGenerator *s = weakSelf;
                        if (!s || generation != s->_live.generation->load() || policy != s->_live.policyEpoch->load()) return NO;
                        return [engine submitPhasesWithFrameA:fa frameB:fb ptsA:ptsA ptsB:ptsB
                            phases:batch sequential:NO token:token completion:completion];
                    }, ^(uint64_t t, NSArray<SPOwnedPixelBuffer *> *outputs, double latency, NSError *error) {
                        SPFrameBudgetGenerator *s = weakSelf;
                        if (!s) { CVPixelBufferRelease(fa); CVPixelBufferRelease(fb); return; }
                        NSMutableArray<SPOwnedPixelBuffer *> *kept = [NSMutableArray array];
                        for (SPOwnedPixelBuffer *box in outputs)
                            [kept addObject:[[SPOwnedPixelBuffer alloc] initRetainingBuffer:box.buffer]];
                        dispatch_async(s->_work, ^{
                            CVPixelBufferRelease(fa); CVPixelBufferRelease(fb);
                            [s pairCompleted:t outputs:kept error:error latency:latency period:periodUs
                                  generation:generation policy:policy divisor:divisor];
                        });
                    });
                }
            } else submitted = [engine submitPairWithFrameA:fa frameB:fb
                ptsA:CMTimeMake(a.ptsUs, 1000000) ptsB:CMTimeMake(b.ptsUs, 1000000) token:token
                completion:^(uint64_t t, CVPixelBufferRef midpoint, double latency, NSError *error) {
                    (void)latency;
                    SPFrameBudgetGenerator *s = weakSelf;
                    if (!s) { CVPixelBufferRelease(fa); CVPixelBufferRelease(fb); if (midpoint) CVPixelBufferRelease(midpoint); return; }
                    dispatch_async(s->_work, ^{
                        CVPixelBufferRelease(fa); CVPixelBufferRelease(fb);
                        [s pairCompleted:t midpoint:midpoint error:error];
                    });
                }];
            if (!submitted) { CVPixelBufferRelease(fa); CVPixelBufferRelease(fb); break; }
            a.pair.state = SPBudgetPairState::InFlight;
            a.submitUs = spNowUs();
            if (_calibrating && _calibWindowOpen && planned > ctx.sessions) _calibSaturated++;
            if (planned > 0) planned--;
            ++i;
        }
    }
    [self maybePublishStatusLocked];
    [self maybeLogLocked:engine];
    lk.unlock();
    [self calibrateStep];
    [self governSessions:engine];
}

- (void)governSessions:(SPFRCEngine *)engine {
    const int64_t now = spNowUs();
    unsigned target = 0, current = engine.sessionCount;
    {
        std::lock_guard<std::mutex> lock(_mtx);
        if (_engineState != 2 || now - _governorLastUs < 1000000) return;
        _governorLastUs = now;
        const uint64_t drops = _live.lateDrops ? _live.lateDrops->load() : 0;
        const uint64_t delta = drops >= _lateDropsSeen ? drops - _lateDropsSeen : 0;
        _lateDropsSeen = drops;
        if (_calibrating) {

            if (delta >= 10) _calibDisturbed = true;
            const unsigned hard = [self hardSessionCapLocked];
            if (hard == 0 || current <= hard) return;
            target = hard;
            _calibTrial = hard;
            _calibSaturated = 0;
            _calibWindowOpen = false;
            _calibDisturbed = false;
            _calibWarmUntilUs = now + 1500000;
            _calibQueue.erase(std::remove_if(_calibQueue.begin(), _calibQueue.end(), [&](unsigned t) { return t > hard; }),
                              _calibQueue.end());
            if (_calibQueue.empty() || _calibQueue.front() != hard) _calibQueue.insert(_calibQueue.begin(), hard);
            if (spDebug()) SPLOG(@"[Budget] 标定期间硬上限 %u（热 %u/内存 %u）→ 路数 %u→%u，试验重开",
                                 hard, _thermalCap, _memoryCap, current, hard);
        } else {
        _pressureBurstStreak = delta >= 3 ? _pressureBurstStreak + 1 : 0;
        if (delta > 0) {
            _pressureQuietSinceUs = now;

            if (_pressureBurstStreak >= 2 && engine.busyCount > 0 && now >= _pressureHoldUntilUs && current > 1) {
                _pressureCap = current - 1;
                _pressureHoldUntilUs = now + 60000000;
                _pressureBurstStreak = 0;
                if (spDebug()) SPLOG(@"[Budget] 迟到丢帧持续（%llu/s）→ 路数降至 %u（维持 60s）", (unsigned long long)delta, _pressureCap);
            }
        } else if (_pressureCap > 0 && now - _pressureQuietSinceUs > 120000000 && now >= _pressureHoldUntilUs) {
            _pressureCap++;
            _pressureQuietSinceUs = now;
            if (spDebug()) SPLOG(@"[Budget] 120s 无迟到 → 路数回升至 %u", _pressureCap);
        }
        target = _calibratedSessions > 0 ? _calibratedSessions : current;
        if (_thermalCap > 0) target = std::min(target, _thermalCap);
        if (_memoryCap > 0) target = std::min(target, _memoryCap);
        if (_pressureCap > 0) target = std::min(target, _pressureCap);
        if (_pressureCap >= target && _calibratedSessions > 0 && target >= _calibratedSessions) _pressureCap = 0;
        target = std::max(1u, target);

        const bool uncapped = _thermalCap == 0 && _memoryCap == 0 && _pressureCap == 0;
        bool hill = false;
        if (uncapped && [self ringNearlyFullLocked] && target == current) {
            if (_recalibRequested) hill = true;
            else if (_calibLatencySec > 0.0 && spBudgetLatencyDrifted(engine.latencyEstimateSec, _calibLatencySec)) {
                if (_driftSinceUs == 0) _driftSinceUs = now;
                else if (now - _driftSinceUs >= 30000000 && now - _hillLastUs >= 300000000) hill = true;
            } else {
                _driftSinceUs = 0;
            }
        }
        if (hill) {
            _recalibRequested = false;
            _driftSinceUs = 0;
            _hillLastUs = now;
            [self beginCalibrationLocked:SPBudgetCalibHill sessions:current persistedTp:0.0 warmSec:1.5];
            if (spDebug()) SPLOG(@"[Budget] 复测：爬山 路=%u±1（延迟 %.0fms vs 标定 %.0fms）",
                                 current, engine.latencyEstimateSec * 1e3, _calibLatencySec * 1e3);
            return;
        }
        }
    }
    if (target != current) {
        NSError *e = nil;
        if ([engine setSessionCount:target error:&e] && spDebug()) SPLOG(@"[Budget] 路数 %u→%u（治理）", current, target);
    }
}

- (void)fileProviderCompleted:(id<SPFileFrameProvider>)provider token:(uint64_t)token generation:(int64_t)generation policy:(uint64_t)policy outputs:(NSArray<SPOwnedPixelBuffer *> *)outputs error:(NSError *)error {
    BOOL current=NO, failed=NO, publishActive=NO;
    {
        std::lock_guard<std::mutex> lock(_mtx);
        _fileProviderBusy=false;
        current=provider==_activeFileProvider;
        if(current && generation==_live.generation->load() && policy==_live.policyEpoch->load()) {
            const int64_t elapsed = spNowUs() - _fileJobStartUs;
            // The last job before an uncovered original cannot overlap
            // across that boundary. Its one-off drain cost is not the
            // service rate for the fresh sequence that follows it.
            if (_fileSequenceEnd==token+1) _fileDisplay.endSequence(_fileWait);
            else if (!error && !_fileJobProbing)
                [self recordFileGroupLocked:elapsed period:_fileJobPeriodUs];
            bool accepted = false;
            // A deadline can retire the pair before its callback. A current
            // provider's real failure must still be reported and stop retries.
            if(error){_fileProviderFailed=true;_publishedActive=NO;failed=YES;}
            for(auto &entry:_ring) {
                if(entry.seq!=token || entry.generation!=generation || entry.epoch!=policy || entry.pair.state!=SPBudgetPairState::InFlight)continue;
                size_t required=0;for(const auto &event:entry.scheduledBetween)if(event.action==SPScheduleAction::Interpolate)++required;
                if(!error && required>0 && outputs.count==required){
                    for(SPOwnedPixelBuffer *box in outputs)entry.generatedBetween.push_back(CVPixelBufferRetain(box.buffer));
                    entry.pair.state=SPBudgetPairState::Ready;_counters.generated.fetch_add(required);_filledOnce=true;
                    accepted = true;
                    if(!_publishedActive){_publishedActive=YES;_publishedCode=static_cast<int>(SPInterpolationPolicyCode::Active);_lastStatusText=@"文件插帧运行中。";publishActive=YES;}
                }else { entry.pair.state=SPBudgetPairState::Skipped;_fileProviderFailed=true;_publishedActive=NO;failed=YES; }
                break;
            }
            // A probe can finish within one source interval yet miss its
            // shrinking queue deadline. Back off if its slot already retired.
            if (_fileJobProbing && !error &&
                _fileDisplay.finishProbe(_fileWait, accepted ? elapsed : 0, _fileJobPeriodUs))
                [self clearCoverageLocked];
        }
    }
    if(publishActive) [self publishStatus:@"文件插帧运行中。" active:YES code:static_cast<int>(SPInterpolationPolicyCode::Active)];
    if(current && failed) [self publishStatus:error.localizedDescription ?: @"文件插帧没有返回结果。" active:NO code:static_cast<int>(SPInterpolationPolicyCode::EngineFailed)];
    _cv.notify_all();[self tick];
}

- (void)pairCompleted:(uint64_t)token midpoint:(CVPixelBufferRef)midpoint error:(NSError *)error {
    {
        std::lock_guard<std::mutex> lock(_mtx);
        for (auto &e : _ring) {
            if (e.seq != token) continue;
            if (e.pair.state == SPBudgetPairState::InFlight) {
                if (midpoint) {
                    e.synth = midpoint; midpoint = nullptr;
                    e.pair.state = SPBudgetPairState::Ready;
                    _counters.generated.fetch_add(1);
                } else {
                    e.pair.state = SPBudgetPairState::Skipped;
                }
            }
            break;
        }
    }
    if (midpoint) { _counters.dropped.fetch_add(1); CVPixelBufferRelease(midpoint); }
    if (error && spDebug()) SPLOG(@"[Budget] FRC 对失败 token=%llu: %@", (unsigned long long)token, error.localizedDescription);
    _cv.notify_all();
    [self tick];
}

- (void)pairCompleted:(uint64_t)token outputs:(NSArray<SPOwnedPixelBuffer *> *)outputs error:(NSError *)error
              latency:(double)latency period:(double)periodUs generation:(int64_t)generation
               policy:(uint64_t)policy divisor:(int)divisor {
    {
        std::lock_guard<std::mutex> lock(_mtx);
        if (!error && _activeFileRate.kind == SPRateKind::FixedFPS && generation == _live.generation->load() &&
            policy == _live.policyEpoch->load() && divisor == _fileDisplay.divisor) {
            [self recordFileGroupLocked:llround(latency * 1e6 / std::max(1u, _engine.sessionCount)) period:periodUs];
        }
        for (auto &entry : _ring) {
            if (entry.seq != token || entry.pair.state != SPBudgetPairState::InFlight) continue;
            size_t required = 0;
            for (const auto &event : entry.scheduledBetween)
                if (event.action == SPScheduleAction::Interpolate) ++required;
            if (!error && outputs.count == required && required > 0) {
                for (SPOwnedPixelBuffer *box in outputs) entry.generatedBetween.push_back(CVPixelBufferRetain(box.buffer));
                entry.pair.state = SPBudgetPairState::Ready;
                _counters.generated.fetch_add(required);
            } else entry.pair.state = SPBudgetPairState::Skipped;
            break;
        }
    }
    if (error && spDebug()) SPLOG(@"[Budget] FRC 多相位失败 token=%llu: %@", (unsigned long long)token, error.localizedDescription);
    _cv.notify_all();
    [self tick];
}

#pragma mark - Status and logging under the mutex

- (void)maybePublishStatusLocked {

    if (!_lastSubmitPolicyActive) return;
    const int64_t now = spNowUs();
    if (now - _lastStatusUs < 1000000) return;
    _lastStatusUs = now;
    const size_t fill = _ring.size();
    const double fillRatio = _ringCapacity ? (double)fill / (double)_ringCapacity : 0.0;
    const bool paused = _live.paused->load();
    if (!_filledOnce && ([self ringNearlyFullLocked] || _chainEnded || (paused && fill > 0))) _filledOnce = true;
    NSString *text;
    BOOL active;
    int code;
    if (!_filledOnce) {
        text = [NSString stringWithFormat:NSLocalizedString(@"memc.status.budget.bufferingFmt", nil),
                (int)llround(fillRatio * 100.0)];
        active = NO;
        code = static_cast<int>(SPInterpolationPolicyCode::Preparing);
    } else {
        const int coverage = _coverageWindow.empty() ? 0
            : (int)llround(100.0 * (double)_coverageWindowCovered / (double)_coverageWindow.size() / 5.0) * 5;
        text = [NSString stringWithFormat:NSLocalizedString(@"memc.status.budget.activeFmt", nil),
                _engineWidth, _engineHeight, coverage, _bufferSeconds, _engine ? _engine.sessionCount : 0u];
        active = YES;
        code = static_cast<int>(SPInterpolationPolicyCode::Active);
    }
    if (_cadenceLimitReported) {
        text = @"这一段目标帧率超过原帧率的 5 倍，已暂时保持原画面；可降低目标帧率。";
    }
    if (_publishedCode == code && _publishedActive == active && _lastStatusText && [_lastStatusText isEqualToString:text]) return;
    _publishedCode = code; _publishedActive = active; _lastStatusText = text;
    [self publishStatus:text active:active code:code];
}

- (NSString *)calibDescriptionLocked {
    if (!_calibrating) return [NSString stringWithFormat:@"done(%u)", _calibratedSessions];
    const char *mode = _calibMode == SPBudgetCalibFull ? "full" : (_calibMode == SPBudgetCalibVerify ? "verify" : "hill");
    return [NSString stringWithFormat:@"%s:%u%s", mode, _calibTrial, _calibWindowOpen ? "" : "(warm)"];
}

- (void)maybeLogLocked:(SPFRCEngine *)engine {
    if (!spDebug()) return;
    const int64_t now = spNowUs();
    if (now - _lastLogUs < 5000000) return;
    _lastLogUs = now;
    const double cov = _coverageWindow.empty() ? 0.0 : (double)_coverageWindowCovered / (double)_coverageWindow.size();
    const double wcov = _emitBenefitSum > 1e-6 ? _emitBenefitCoveredSum / _emitBenefitSum : 0.0;
    const double T = (_media.frameIntervalUs > 0 ? _media.frameIntervalUs : 41667) / 1e6;
    const double windowSec = (double)_emitWindow.size() * T;
    const double togglesPerMin = windowSec > 0.0 ? _emitToggles * 60.0 / windowSec : 0.0;
    const uint64_t late = _live.lateDrops ? _live.lateDrops->load() : 0;
    const uint64_t lateDelta = late >= _kpiLateSeen ? late - _kpiLateSeen : 0;
    _kpiLateSeen = late;
    const uint64_t missedDelta = _pairsMissed >= _kpiMissedSeen ? _pairsMissed - _kpiMissedSeen : 0;
    _kpiMissedSeen = _pairsMissed;
    SPLOG(@"[BudgetKPI] cov=%.2f wcov=%.2f toggles/min=%.1f late=%llu expired=%llu fail=%llu | sess=%u busy=%u lat=%.0fms(frc %.0f conv %.1f) done=%llu | ring=%zu/%zu(%.1fs) fp=%.2fGB thermal=%ld cap(th/pr/mem)=%u/%u/%u calib=%@ | probe=%.2fms tick=%.0fµs(max %.0f) plan=%zu seg=%zu/%zu",
          cov, wcov, togglesPerMin, (unsigned long long)lateDelta, (unsigned long long)missedDelta,
          (unsigned long long)engine.failedPairs, engine.sessionCount, engine.busyCount, engine.latencyEstimateSec * 1e3,
          engine.frcCoreEstimateSec * 1e3, engine.conversionGPUEstimateSec * 1e3, (unsigned long long)engine.completedPairs,
          _ring.size(), _ringCapacity, _bufferSeconds, spPhysFootprintGB(), (long)NSProcessInfo.processInfo.thermalState,
          _thermalCap, _pressureCap, _memoryCap, [self calibDescriptionLocked], _probeGpuUsEwma / 1e3, _tickUsEwma, _tickUsMax,
          _lastPlanned, _lastSelectedSegments, _lastSelectedSegments + _lastRejectedSegments);
}

#pragma mark - Session calibration on the work queue

- (void)beginCalibrationLocked:(int)mode sessions:(unsigned)current persistedTp:(double)persistedTp warmSec:(double)warmSec {
    _calibMode = mode;
    _calibrating = mode != SPBudgetCalibNone;
    _calibQueue.clear();
    _calibSamples.clear();
    _calibPersistedTp = persistedTp;
    _calibratedSessions = mode == SPBudgetCalibFull ? 0 : current;

    std::vector<unsigned> wanted;
    if (mode == SPBudgetCalibFull) wanted = {3, 4, 2};
    else if (mode == SPBudgetCalibHill) {
        if (current < 4) wanted.push_back(current + 1);
        if (current > 1) wanted.push_back(current - 1);
    }
    _calibQueue = {current};
    for (unsigned t : wanted) {
        if (t == current) continue;
        if (![self sessionsAdmissibleLocked:t]) continue;
        _calibQueue.push_back(t);
    }
    _calibTrial = current;
    _calibSaturated = 0;
    _calibDisturbed = false;
    _calibStartUs = spNowUs();
    _calibWarmUntilUs = _calibStartUs + (int64_t)(warmSec * 1e6);
    _calibWindowOpen = false;
}

- (void)calibrateStep {
    SPFRCEngine *engine = nil;
    unsigned trial = 0;
    uint64_t saturated = 0;
    int64_t started = 0;
    {
        std::lock_guard<std::mutex> lock(_mtx);
        if (!_calibrating || !_engine || _engineState != 2) return;
        engine = _engine; trial = _calibTrial; saturated = _calibSaturated; started = _calibStartUs;
        const int64_t now = spNowUs();
        const bool warm = now >= _calibWarmUntilUs && [self ringNearlyFullLocked];
        if (!_calibWindowOpen) {
            if (!warm) return;
            _calibWindowOpen = true;
            _calibGen = _live.generation->load();
            _calibSaturated = 0;
            [engine resetThroughputWindow];
            return;
        }
        if (_live.generation->load() != _calibGen || _calibDisturbed) {
            if (spDebug() && _calibDisturbed) SPLOG(@"[Budget] 标定窗内停顿爆发 → 作废重测");
            _calibGen = _live.generation->load();
            _calibDisturbed = false;
            _calibSaturated = 0;
            [engine resetThroughputWindow];
            return;
        }
    }

    const uint64_t windowPairs = [engine throughputWindowPairs];
    const bool timeout = spNowUs() - started > 120000000;
    if ((windowPairs < 40 || saturated < 32) && !timeout) return;
    const double tp = [engine throughputWindowPairsPerSecond];
    const double latencyNow = engine.latencyEstimateSec;
    unsigned next = 0, best = 0;
    double bestTp = 0.0;
    NSString *key = nil;
    int mode = 0;
    {
        std::lock_guard<std::mutex> lock(_mtx);
        const bool valid = windowPairs >= 40 && saturated >= 32;
        if (valid) _calibSamples.push_back({trial, tp});
        if (!_calibQueue.empty() && _calibQueue.front() == trial) _calibQueue.erase(_calibQueue.begin());
        if (spDebug()) SPLOG(@"[Budget] 标定(%d) 路=%u 吞吐 %.1f 对/s（对 %llu 积压提交 %llu 有效=%d）",
                             _calibMode, trial, tp, (unsigned long long)windowPairs, (unsigned long long)saturated, (int)valid);
        if (!timeout && valid) {
            if (_calibMode == SPBudgetCalibVerify) {
                if (spBudgetCalibrationStale(tp, _calibPersistedTp)) {
                    if (spDebug()) SPLOG(@"[Budget] 验证窗偏离持久化值（%.1f vs %.1f 对/s）→ 完整重标定", tp, _calibPersistedTp);
                    _calibMode = SPBudgetCalibFull;
                    _calibratedSessions = 0;
                    for (unsigned t : {3u, 4u, 2u}) if (t != trial) _calibQueue.push_back(t);
                }
            }
            if (_calibMode == SPBudgetCalibFull && _calibQueue.empty()) {
                bool tested1 = false;
                for (auto &sm : _calibSamples) if (sm.sessions == 1) tested1 = true;
                if (spBudgetCalibrationBest(_calibSamples, trial) == 2 && !tested1) _calibQueue.push_back(1);
            }

            while (!_calibQueue.empty() && ![self sessionsAdmissibleLocked:_calibQueue.front()]) {
                _calibQueue.erase(_calibQueue.begin());
            }
            if (!_calibQueue.empty()) next = _calibQueue.front();
        }
        if (next) {
            _calibTrial = next;
            _memoryDesiredSessions = next;
            _calibSaturated = 0;
            _calibWindowOpen = false;
            _calibWarmUntilUs = spNowUs() + 1500000;
        } else {
            const unsigned fallback = _calibratedSessions > 0 ? _calibratedSessions : trial;
            best = spBudgetCalibrationBest(_calibSamples, fallback);
            for (auto &sm : _calibSamples) if (sm.sessions == best) bestTp = sm.pairsPerSec;
            if (bestTp <= 0.0 && _calibMode == SPBudgetCalibVerify) bestTp = _calibPersistedTp;
            _calibrating = false;
            mode = _calibMode;
            _calibMode = SPBudgetCalibNone;
            _calibratedSessions = best;
            _memoryDesiredSessions = best;
            _calibLatencySec = latencyNow;
            _driftSinceUs = 0;
            key = _calibKey;
        }
    }
    if (next) {
        NSError *e = nil;
        if (![engine setSessionCount:next error:&e]) {
            std::lock_guard<std::mutex> lock(_mtx);
            _calibrating = false;
            _calibMode = SPBudgetCalibNone;
            if (_calibratedSessions == 0) _calibratedSessions = engine.sessionCount;
        } else {
            [engine resetThroughputWindow];
        }
        return;
    }
    NSError *e = nil;
    [engine setSessionCount:best error:&e];
    if (key && bestTp > 0.0) {
        [[NSUserDefaults standardUserDefaults] setObject:@{@"sessions": @(best), @"pairsPerSec": @(bestTp),
                                                           @"latencyMs": @(latencyNow * 1e3)}
                                                  forKey:key];
    }
    if (spDebug()) SPLOG(@"[Budget] 标定完成(%d)：路=%u（%.1f 对/s，延迟 %.0fms）", mode, best, bestTp, latencyNow * 1e3);
}

@end

#pragma mark - Routing policy descriptions

NSString *SPFrameGeneratorLocalizedPolicyStatus(int policyCode) {
    const SPInterpolationPolicyCode code = (SPInterpolationPolicyCode)policyCode;
    switch (code) {
        case SPInterpolationPolicyCode::Off:
            return NSLocalizedString(@"memc.policy.off", nil);
        case SPInterpolationPolicyCode::Unavailable:
            return NSLocalizedString(@"memc.policy.unavailable", nil);
        case SPInterpolationPolicyCode::DynamicHDR:
            return NSLocalizedString(@"memc.policy.dynamicHDR", nil);
        case SPInterpolationPolicyCode::Interlaced:
            return NSLocalizedString(@"memc.policy.interlaced", nil);
        case SPInterpolationPolicyCode::ScanUnknown:
            return NSLocalizedString(@"memc.policy.scanUnknown", nil);
        case SPInterpolationPolicyCode::FastPlayback:
            return NSLocalizedString(@"memc.policy.fastPlayback", nil);
        case SPInterpolationPolicyCode::PixelFormat:
            return NSLocalizedString(@"memc.policy.pixelFormat", nil);
        case SPInterpolationPolicyCode::ChromaSiting:
            return NSLocalizedString(@"memc.policy.chromaSiting", nil);
        case SPInterpolationPolicyCode::ResolutionLimit:
            return NSLocalizedString(@"memc.policy.resolutionLimit", nil);
        case SPInterpolationPolicyCode::MissingIOSurface:
            return NSLocalizedString(@"memc.policy.missingIOSurface", nil);

        default:
            break;
    }
    const char *statusUTF8 = sp::spInterpolationPolicyStatusUTF8(code);
    return statusUTF8 ? [NSString stringWithUTF8String:statusUTF8] : nil;
}
