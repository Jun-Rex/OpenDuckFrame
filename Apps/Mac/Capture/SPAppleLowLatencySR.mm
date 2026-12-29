#import "SPAppleLowLatencySR.h"
#import "SPFileColorTransfer.h"
#import "SPFileLowLatencyEngine.h"
#include "SPFileSRBudget.hpp"
#import "SPLowLatencyEngine.h"
#import <VideoToolbox/VideoToolbox.h>
#import <VideoToolbox/VTFrameProcessor_LowLatencySuperResolutionScaler.h>
#import <cmath>
#include <algorithm>
#include <atomic>
#include <initializer_list>
#include <cstring>
#include <memory>
#include <vector>

static NSError *SPSRError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"app.openduckframe.apple-low-sr" code:code userInfo:@{NSLocalizedDescriptionKey: message}];
}

static CVPixelBufferPoolRef SPSRCreatePool(size_t width, size_t height, OSType format, NSDictionary *required) {
    NSDictionary *local = @{
        (id)kCVPixelBufferWidthKey: @(width), (id)kCVPixelBufferHeightKey: @(height),
        (id)kCVPixelBufferPixelFormatTypeKey: @(format), (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (id)kCVPixelBufferMetalCompatibilityKey: @YES,
    };
    CFDictionaryRef resolved = NULL;
    NSArray *list = required ? @[required, local] : @[local];
    if (CVPixelBufferCreateResolvedAttributesDictionary(kCFAllocatorDefault, (__bridge CFArrayRef)list, &resolved) != kCVReturnSuccess || !resolved) return NULL;
    CVPixelBufferPoolRef pool = NULL;
    CVReturn status = CVPixelBufferPoolCreate(NULL, NULL, resolved, &pool);
    CFRelease(resolved);
    return status == kCVReturnSuccess ? pool : NULL;
}

static CVPixelBufferRef SPSRNewBuffer(CVPixelBufferPoolRef pool) {
    // Outstanding outputs are owned by the bounded display/file queue. Never
    // recycle one while a caller or the compositor is still holding it.
    CVPixelBufferRef result = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(NULL, pool, &result) != kCVReturnSuccess) return NULL;
    CVBufferRemoveAllAttachments(result);
    return result;
}

static void SPSRRemoveSourceGeometry(CVPixelBufferRef buffer) {
    CVBufferRemoveAttachment(buffer, kCVImageBufferCleanApertureKey);
    CVBufferRemoveAttachment(buffer, kCVImageBufferPreferredCleanApertureKey);
    CVBufferRemoveAttachment(buffer, kCVImageBufferDisplayDimensionsKey);
}

static OSType SPSRFormat(NSDictionary *attributes, NSArray<NSNumber *> *supported) {
    id declared = attributes[(id)kCVPixelBufferPixelFormatTypeKey];
    NSArray *formats = [declared isKindOfClass:NSNumber.class] ? @[declared] : ([declared isKindOfClass:NSArray.class] ? declared : supported);
    for (NSNumber *number in formats) {
        OSType value = (OSType)number.unsignedIntValue;
        if (value == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || value == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || value == kCVPixelFormatType_32BGRA) return value;
    }
    return 0;
}

static BOOL SPSRISSDR8(CVPixelBufferRef source) {
    OSType format = CVPixelBufferGetPixelFormatType(source);
    if (format != kCVPixelFormatType_32BGRA && format != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange &&
        format != kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) return NO;
    CFTypeRef transfer = CVBufferCopyAttachment(source, kCVImageBufferTransferFunctionKey, NULL);
    BOOL hdr = transfer && (CFEqual(transfer, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ) ||
                            CFEqual(transfer, kCVImageBufferTransferFunction_ITU_R_2100_HLG));
    if (transfer) CFRelease(transfer);
    return !hdr;
}

// Pixels one half reads past the seam. The model looks less far than this,
// so both halves agree at the seam and need no blending.
static const int SPSRSeamMargin = 32;

// The left edge of the right half. A multiple of 4 stays even at 1.5×, which NV12 needs.
static int SPSRSeam(int width) { return (width / 2) & ~3; }

static BOOL SPSRCopyColumns(CVPixelBufferRef from, int fromX, CVPixelBufferRef to, int toX, int width) {
    if (CVPixelBufferLockBaseAddress(from, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return NO;
    if (CVPixelBufferLockBaseAddress(to, 0) != kCVReturnSuccess) {
        CVPixelBufferUnlockBaseAddress(from, kCVPixelBufferLock_ReadOnly);
        return NO;
    }
    const BOOL planar = CVPixelBufferIsPlanar(from);
    for (size_t plane = 0; plane < (planar ? 2 : 1); ++plane) {
        // An NV12 chroma row holds two bytes for every two pixels, the same as luma.
        const size_t bytes = planar ? 1 : 4;
        const uint8_t *source = (const uint8_t *)(planar ? CVPixelBufferGetBaseAddressOfPlane(from, plane) : CVPixelBufferGetBaseAddress(from));
        uint8_t *target = (uint8_t *)(planar ? CVPixelBufferGetBaseAddressOfPlane(to, plane) : CVPixelBufferGetBaseAddress(to));
        const size_t sourceStride = planar ? CVPixelBufferGetBytesPerRowOfPlane(from, plane) : CVPixelBufferGetBytesPerRow(from);
        const size_t targetStride = planar ? CVPixelBufferGetBytesPerRowOfPlane(to, plane) : CVPixelBufferGetBytesPerRow(to);
        const size_t rows = planar ? CVPixelBufferGetHeightOfPlane(from, plane) : CVPixelBufferGetHeight(from);
        for (size_t y = 0; y < rows; ++y)
            memcpy(target + y * targetStride + toX * bytes, source + y * sourceStride + fromX * bytes, width * bytes);
    }
    CVPixelBufferUnlockBaseAddress(to, 0);
    CVPixelBufferUnlockBaseAddress(from, kCVPixelBufferLock_ReadOnly);
    return YES;
}

static void SPSREndProcessors(NSArray *processors) {
    if (@available(macOS 15.4, *)) for (VTFrameProcessor *processor in processors) [processor endSession];
}

// A plan that still runs, or another app, slows a measurement down. What this Mac did once, it can do again.
static double SPSRProvenSeconds(NSString *work, double seconds) {
    static NSMutableDictionary<NSString *, NSNumber *> *proven;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ proven = [NSMutableDictionary dictionary]; });
    @synchronized (proven) {
        const double best = MIN(seconds, proven[work] ? proven[work].doubleValue : INFINITY);
        proven[work] = @(best);
        return best;
    }
}

static void SPSRSleepUntil(uint64_t when) {
    const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (when > now) usleep((useconds_t)((when - now) / NSEC_PER_USEC));
}

@interface SPLowLatencyEngine (SPSRTiming)
- (nullable NSError *)verifyPreparedSession:(double *)elapsed phaseCount:(int)count;
@end

@implementation SPAppleLowLatencySR {
    dispatch_queue_t _queue;
    // One session, or one for each half of a picture that is too large for one.
    NSArray *_processors;
    NSDictionary *_sourceAttributes;
    CVPixelBufferPoolRef _sourcePool, _destinationPool;
    CVPixelBufferPoolRef _halfSourcePool, _halfDestinationPool;
    VTPixelTransferSessionRef _transfer;
    OSType _sourceFormat;
    int _width, _height, _sessionWidth;
    double _scale;
    uint64_t _epoch;
    BOOL _inflight;
    double _generationSeconds; // An added frame, timed beside the upscaler. 0 without one.
    double _generationShare; // Fraction of the output stream generated for this plan.
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    _queue = dispatch_queue_create("app.openduckframe.apple-low-sr", DISPATCH_QUEUE_SERIAL);
    return self;
}

- (void)dealloc {
    if (_transfer) CFRelease(_transfer);
    if (_sourcePool) CFRelease(_sourcePool);
    if (_destinationPool) CFRelease(_destinationPool);
    if (_halfSourcePool) CFRelease(_halfSourcePool);
    if (_halfDestinationPool) CFRelease(_halfDestinationPool);
}

+ (BOOL)isSupported {
    if (@available(macOS 26.0, *)) return VTLowLatencySuperResolutionScalerConfiguration.isSupported;
    return NO;
}

+ (NSArray<NSNumber *> *)supportedFactorsForWidth:(int)width height:(int)height {
    if (width < 2 || height < 2) return @[];
    if (@available(macOS 26.0, *)) {
        if (!VTLowLatencySuperResolutionScalerConfiguration.isSupported) return @[];
        return [VTLowLatencySuperResolutionScalerConfiguration supportedScaleFactorsForFrameWidth:width frameHeight:height] ?: @[];
    }
    return @[];
}

// Two halves meet at the seam, and each reads a margin past it.
static int SPSRHalfWidth(int width) {
    const int half = width - SPSRSeam(width) + SPSRSeamMargin;
    return !(width & 3) && half < width ? half : 0;
}

+ (int)sessionWidthForWidth:(int)width height:(int)height scale:(float)scale {
    for (int session : {width, SPSRHalfWidth(width)}) {
        // The halves start at multiples of 4, which must land on even output pixels.
        if (session < width && fmodf(4 * scale, 2) != 0) continue;
        for (NSNumber *factor in [self supportedFactorsForWidth:session height:height])
            if (fabsf(factor.floatValue - scale) < 0.0001f) return session;
    }
    return 0;
}

+ (NSSize)inputSizeForWidth:(int)width height:(int)height preset:(int)preset {
    if (width < 4 || height < 4) return NSZeroSize;
    double ratio = 1.0;
    if (preset == 480 || preset == 720 || preset == 1080) {
        int maxWidth = preset == 480 ? 854 : (preset == 720 ? 1280 : 1920);
        ratio = MIN(1.0, MIN((double)maxWidth / width, (double)preset / height));
    }
    return NSMakeSize(MAX(4, ((int)(width * ratio)) & ~3), MAX(4, ((int)(height * ratio)) & ~3));
}

+ (NSSize)automaticOutputForWidth:(int)width height:(int)height {
    return [self outputForWidth:width height:height smallestFirst:NO];
}

+ (NSSize)efficientOutputForWidth:(int)width height:(int)height {
    return [self outputForWidth:width height:height smallestFirst:YES];
}

+ (NSSize)outputForWidth:(int)width height:(int)height smallestFirst:(BOOL)smallestFirst {
    NSArray<NSNumber *> *supported = [self supportedFactorsForWidth:width height:height];
    if (!supported.count) supported = [self supportedFactorsForWidth:SPSRHalfWidth(width) height:height];
    NSArray<NSNumber *> *factors = [supported
        sortedArrayUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) { return smallestFirst ? [a compare:b] : [b compare:a]; }];
    for (NSNumber *number in factors) {
        double factor = number.doubleValue, w = width * factor, h = height * factor;
        int outW = (int)llround(w), outH = (int)llround(h);
        if (factor > 1 && fabs(w - outW) < 0.0001 && fabs(h - outH) < 0.0001 &&
            outW <= 3840 && outH <= 2160 && !(outW & 1) && !(outH & 1) &&
            [self sessionWidthForWidth:width height:height scale:(float)factor]) return NSMakeSize(outW, outH);
    }
    return NSZeroSize;
}

- (BOOL)prepareWidth:(int)width height:(int)height scale:(float)scale error:(NSError **)error {
    __block uint64_t prepareEpoch;
    @synchronized (self) {
        if (_processors || _inflight) { if (error) *error = SPSRError(1, @"超分会话仍在运行，请等待结束。 "); return NO; }
        prepareEpoch = _epoch;
    }
    if (!std::isfinite(scale) || scale <= 1.f || width < 2 || height < 2) {
        if (error) *error = SPSRError(2, @"来源尺寸或倍率无效。 "); return NO;
    }
    const int session = [self.class sessionWidthForWidth:width height:height scale:scale];
    double outWidth = width * (double)scale, outHeight = height * (double)scale;
    if (!session || fabs(outWidth - round(outWidth)) > 0.0001 || fabs(outHeight - round(outHeight)) > 0.0001 ||
        outWidth > 3840 || outHeight > 2160) {
        if (error) *error = SPSRError(3, @"该来源尺寸不支持所选超分倍率，或输出超过当前预算。 "); return NO;
    }
    if (@available(macOS 26.0, *)) {
        if (@available(macOS 27.0, *)) {
            NSInteger maxDim = [VTLowLatencySuperResolutionScalerConfiguration maximumDimensionForSpatialScaleFactor:scale];
            NSInteger maxPixels = [VTLowLatencySuperResolutionScalerConfiguration maximumPixelCountForSpatialScaleFactor:scale];
            if (maxDim <= 0 || maxPixels <= 0 || session > maxDim || height > maxDim || (int64_t)session * height > maxPixels) {
                if (error) *error = SPSRError(4, @"所选尺寸超出这台 Mac 的低延迟超分限制。 "); return NO;
            }
        }
        VTLowLatencySuperResolutionScalerConfiguration *config = [[VTLowLatencySuperResolutionScalerConfiguration alloc]
            initWithFrameWidth:session frameHeight:height scaleFactor:scale];
        if (!config) { if (error) *error = SPSRError(5, @"无法创建低延迟超分配置。 "); return NO; }
        OSType sourceFormat = SPSRFormat(config.sourcePixelBufferAttributes, config.frameSupportedPixelFormats);
        OSType destFormat = SPSRFormat(config.destinationPixelBufferAttributes, config.frameSupportedPixelFormats);
        if (!sourceFormat || !destFormat) { if (error) *error = SPSRError(6, @"低延迟超分没有可用画面格式。 "); return NO; }
        const BOOL halves = session < width;
        NSMutableArray *processors = [NSMutableArray array];
        for (int i = 0; i < (halves ? 2 : 1); ++i) {
            VTFrameProcessor *processor = [[VTFrameProcessor alloc] init];
            NSError *local = nil;
            if (![processor startSessionWithConfiguration:config error:&local]) {
                SPSREndProcessors(processors);
                if (error) *error = local ?: SPSRError(7, @"低延迟超分模型准备失败。 "); return NO;
            }
            [processors addObject:processor];
        }
        @synchronized (self) {
            if (_processors || _inflight || _epoch != prepareEpoch) { SPSREndProcessors(processors); if (error) *error = SPSRError(1, @"超分会话状态已改变。 "); return NO; }
            const size_t outW = (size_t)round(outWidth), outH = (size_t)round(outHeight);
            NSDictionary *input = config.sourcePixelBufferAttributes, *output = config.destinationPixelBufferAttributes;
            // The session's own pixel requirements belong to what it reads and writes, not to the joined picture.
            CVPixelBufferPoolRef pools[4] = {
                SPSRCreatePool(width, height, sourceFormat, halves ? nil : input),
                SPSRCreatePool(outW, outH, destFormat, halves ? nil : output),
                halves ? SPSRCreatePool(session, height, sourceFormat, input) : NULL,
                halves ? SPSRCreatePool((size_t)round(session * (double)scale), outH, destFormat, output) : NULL,
            };
            if (!pools[0] || !pools[1] || (halves && (!pools[2] || !pools[3]))) {
                for (CVPixelBufferPoolRef pool : pools) if (pool) CFRelease(pool);
                SPSREndProcessors(processors);
                if (error) *error = SPSRError(11, @"无法分配超分输出缓冲。 ");
                return NO;
            }
            for (CVPixelBufferPoolRef pool : {_sourcePool, _destinationPool, _halfSourcePool, _halfDestinationPool}) if (pool) CFRelease(pool);
            _sourcePool = pools[0]; _destinationPool = pools[1];
            _halfSourcePool = pools[2]; _halfDestinationPool = pools[3];
            _processors = processors;
            _sourceAttributes = [input copy];
            _sourceFormat = sourceFormat;
            _width = width; _height = height; _sessionWidth = session; _scale = scale;
            ++_epoch;
        }
        _secondsPerFrame = _generationSeconds = 0;
        _fileTimingDiagnostics = nil;
        _generationShare = 0.5;
        if (halves || _fileP010Trial) {
            if (_onTiming) _onTiming(YES);
            const BOOL measured = _fileInputRate > 0 ? [self measureFile] : [self measure:error];
            if (_onTiming) _onTiming(NO);
            if (_fileInputRate > 0) @synchronized (self) {
                if (_epoch != prepareEpoch + 1) {
                    if (error) *error = SPSRError(9, @"超分结果属于已结束的会话。 ");
                    return NO;
                }
            }
            if (!measured) { [self invalidate]; return NO; }
        }
        return YES;
    }
    if (error) *error = SPSRError(8, @"低延迟超分需要 macOS 26 或更高版本。 ");
    return NO;
}

// One flat picture; it takes as long as any other.
- (double)timePicture:(CVPixelBufferRef)sample index:(int)index rate:(double)rate error:(NSError **)error {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block double seconds = 0;
    __block NSError *failure = nil;
    SPFRCEngineCompletion finish = ^(uint64_t, CVPixelBufferRef output, double elapsed, NSError *problem) {
        if (output) CVPixelBufferRelease(output);
        if (!output || problem) failure = problem ?: SPSRError(7, @"低延迟超分模型准备失败。 ");
        seconds = elapsed;
        dispatch_semaphore_signal(done);
    };
    const auto start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    const BOOL accepted = _fileP010Trial
        ? _fileP010Trial(llround(index * 1e6 / rate), ^(CVPixelBufferRef frame,NSError *problem) {
            finish(0, frame, (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) * 1e-9, problem);
        })
        : [self submitSource:sample pts:CMTimeMakeWithSeconds(index / rate, 60000) token:0 completion:finish];
    if (!accepted || dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC))) {
        // The callback can still arrive after timeout and owns its result.
        if (error) *error = SPSRError(7, @"低延迟超分模型准备失败。 ");
        return 0;
    }
    if (failure && error) *error = failure;
    return failure ? 0 : seconds;
}

// File playback can work ahead. Time a source pair as one unit, including
// all of its generated phases, against the actual stream of output pictures.
// Use valid SDR surfaces and keep the user's video out of the timing pass.
static CVPixelBufferRef SPSRFilePicture(int width, int height, int offset) {
    CVPixelBufferRef buffer = nullptr;
    CVPixelBufferCreate(NULL, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        (__bridge CFDictionaryRef)@{(id)kCVPixelBufferIOSurfacePropertiesKey:@{}}, &buffer);
    if (!buffer) return nullptr;
    if (CVPixelBufferLockBaseAddress(buffer, 0) != kCVReturnSuccess) {
        CVPixelBufferRelease(buffer);
        return nullptr;
    }
    for (int plane : {0, 1}) {
        auto *p = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(buffer, plane);
        const size_t stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane);
        for (size_t row = 0; row < CVPixelBufferGetHeightOfPlane(buffer, plane); ++row, p += stride) {
            memset(p, plane ? 128 : 32, width);
            if (!plane) memset(p + width/3 + offset, 208, width/12);
        }
    }
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    return buffer;
}

static bool SPSRTimePair(id<SPFileFrameProvider> provider, CVPixelBufferRef a, CVPixelBufferRef b,
                         const sp::FileSRWorkload::Pair &pair, dispatch_time_t deadline) {
    for (size_t i = 0; i < pair.phases.size(); i += 4) {
        NSMutableArray *phases = [NSMutableArray array];
        for (size_t j = i; j < std::min(i + 4, pair.phases.size()); ++j)
            [phases addObject:@(pair.phases[j])];
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        __block BOOL valid = NO;
        if (![provider submitPrevious:a current:b previousPTSUs:pair.firstUs currentPTSUs:pair.secondUs
                                phases:phases token:0 completion:^(uint64_t, NSArray *frames, double, NSError *failure) {
            valid = !failure && frames.count == phases.count;
            dispatch_semaphore_signal(done);
        }] || dispatch_semaphore_wait(done, deadline) || !valid) return false;
    }
    return true;
}

- (BOOL)measureFile {
    @synchronized (self) { if (!_processors) return NO; }
    const double input = _fileInputRate, output = _fileOutputRate;
    const auto work = sp::FileSRWorkload::plan(input, output);
    // A single session didn't need the split workload test. Only sample
    // the previously unaccounted P010 pipeline here; don't start a second
    // frame generator or add half a second to small-file startup.
    const bool single = _sessionWidth == _width;
    const int pictureCount = single ? 3 : work.pictures;
    const BOOL reuse = !_onTiming; // A retry beside actual playback must not start another generator.
    CVPixelBufferRef a = SPSRFilePicture(_width, _height, 0);
    CVPixelBufferRef b = reuse || single ? nullptr : SPSRFilePicture(_width, _height, _width / 32);
    // The application owns the provider. The media framework can also be loaded alone.
    id<SPFileFrameProvider> provider = nil;
    BOOL ok = !work.pairs.empty() && a && (single || reuse || b);
    if (ok && !single && !reuse) {
        Class cls = NSClassFromString(@"SPFileLowLatencyEngine");
        provider = [[cls alloc] initWithSourceFPS:input pictures:output/input];
        if (provider) {
            dispatch_semaphore_t done = dispatch_semaphore_create(0);
            __block BOOL valid = NO;
            [provider prepareWithSample:a completion:^(BOOL ready, NSString *) {
                valid = ready;
                dispatch_semaphore_signal(done);
            }];
            ok = !dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 12 * NSEC_PER_SEC)) && valid;
        } else ok = NO;
    }
    if (ok) ok = [self timePicture:a index:0 rate:output error:nil] > 0;
    auto pairs = std::make_shared<std::vector<double>>();
    std::vector<double> scales;
    const uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    const auto deadline = dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC);
    dispatch_group_t group = dispatch_group_create();
    if (ok && provider) dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        for (const auto &pair : work.pairs) @autoreleasepool {
            SPSRSleepUntil(start + pair.firstUs * NSEC_PER_USEC);
            const auto before = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            const bool odd = pairs->size() & 1;
            if (!SPSRTimePair(provider, odd ? b : a, odd ? a : b, pair, deadline)) break;
            pairs->push_back((clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - before) * 1e-9);
        }
    });
    for (int i = 0; ok && i < pictureCount; ++i) {
        if (!single) SPSRSleepUntil(start + (uint64_t)llround(i * NSEC_PER_SEC / output));
        const auto before = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (before - start >= NSEC_PER_SEC) break;
        ok = [self timePicture:a index:i+1 rate:output error:nil] > 0;
        scales.push_back((clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - before) * 1e-9);
    }
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
    [provider invalidate];
    if (a) CVPixelBufferRelease(a);
    if (b) CVPixelBufferRelease(b);
    const bool complete = ok && scales.size() == size_t(pictureCount) &&
                          (single || reuse || pairs->size() == work.pairs.size());
    _secondsPerFrame = sp::fileSRServiceSeconds(scales);
    _generationSeconds = sp::fileSRServiceSeconds(*pairs);
    _fileTimingDiagnostics = @{
        @"sourceFPS":@(input), @"requestedFPS":@(output), @"maxBatch":@(work.largestGroup),
        @"scaleMs":@(_secondsPerFrame*1000), @"generationMs":@(_generationSeconds*1000),
        @"sampledPairs":@(pairs->size()), @"sampledPictures":@(scales.size()),
        @"reusePlayback":@(reuse), @"complete":@(complete), @"p010":@(_fileP010Trial != nil),
        @"pressure":@(std::max(output*_secondsPerFrame, input*_generationSeconds)),
    };
    // A partial timing run cannot admit enlargement. keepsUpWith: uses
    // complete together with both service times before committing the plan.
    return YES;
}

// Alone, the best of a few pictures is what the size needs: the Neural Engine sleeps in between and may be
// busy with something else. Beside frame generation the usual time counts, waiting included. Half a second
// then runs at the planned cadence; without its pauses, one would always wait for the other.
- (BOOL)measure:(NSError **)error {
    CVPixelBufferRef sample = NULL;
    CVPixelBufferCreate(NULL, _width, _height, kCVPixelFormatType_32BGRA,
        (__bridge CFDictionaryRef)@{(id)kCVPixelBufferIOSurfacePropertiesKey:@{}}, &sample);
    if (!sample) { if (error) *error = SPSRError(11, @"无法分配超分输出缓冲。 "); return NO; }
    // It belongs to the app, and this file also to the media framework.
    Class generatorClass = _besideFrameGeneration ? NSClassFromString(@"SPLowLatencyEngine") : Nil;
    SPLowLatencyEngine *generator = [generatorClass isSupported] ? [[generatorClass alloc] init] : nil;
    const BOOL fitted = _besideFrameGeneration && _liveGenerationSize.width >= 2 && _liveGenerationSize.height >= 2;
    const int generationWidth = fitted ? (int)_liveGenerationSize.width : _width;
    const int generationHeight = fitted ? (int)_liveGenerationSize.height : _height;
    if (![generator prepareLiveWidth:generationWidth height:generationHeight frames:1 error:nil]) generator = nil;
    // A smaller fallback or an unavailable generator cannot prove a live plan.
    if (fitted && (!generator || generator.width != generationWidth || generator.height != generationHeight)) {
        [generator invalidate];
        CVPixelBufferRelease(sample);
        if (error) *error = SPSRError(7, @"低延迟超分模型准备失败。 ");
        return NO;
    }
    const BOOL planned = generator && _liveInputRate >= 1 && _liveOutputRate > _liveInputRate &&
                         std::isfinite(_liveOutputRate);
    // Count at least one generated picture per pair on the live path. A display
    // match such as 24 → 60 has more than half its pictures generated.
    const double outputRate = planned ? _liveOutputRate : 60;
    const double generatedRate = planned ? MAX(outputRate / 2, outputRate - _liveInputRate) : 36;
    if (planned) _generationShare = generatedRate / outputRate;
    const uint64_t generationInterval = (uint64_t)llround(NSEC_PER_SEC / generatedRate);
    const uint64_t outputInterval = (uint64_t)llround(NSEC_PER_SEC / outputRate);
    std::vector<double> times;
    auto generation = std::make_shared<std::vector<double>>();
    __block BOOL generationFailed = NO;
    // The first picture also loads the model.
    BOOL ok = [self timePicture:sample index:0 rate:outputRate error:error] > 0;
    auto stop = std::make_shared<std::atomic<bool>>(false);
    dispatch_group_t group = dispatch_group_create();
    if (ok && generator) dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        uint64_t next = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        double seconds = 0;
        while (!stop->load()) {
            if ([generator verifyPreparedSession:&seconds phaseCount:1]) {
                generationFailed = YES;
                break;
            }
            generation->push_back(seconds);
            SPSRSleepUntil(next += generationInterval);
        }
    });
    uint64_t next = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    const int pictures = generator ? MAX(4, (int)lround(outputRate / 2)) : 4;
    for (int i = 1; ok && i <= pictures; ++i) {
        const double seconds = [self timePicture:sample index:i rate:outputRate error:error];
        ok = seconds > 0;
        times.push_back(seconds);
        if (generator) SPSRSleepUntil(next += outputInterval);
    }
    stop->store(true);
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
    const int timedWidth = generator.width, timedHeight = generator.height;
    [generator invalidate];
    CVPixelBufferRelease(sample);
    if (!ok) return NO;
    if ((fitted || planned) && (generationFailed || generation->empty())) {
        if (error) *error = SPSRError(7, @"低延迟超分模型准备失败。 ");
        return NO;
    }
    std::sort(times.begin(), times.end());
    std::sort(generation->begin(), generation->end());
    NSString *work = [NSString stringWithFormat:@"%dx%d %g", _width, _height, _scale];
    if (!generation->empty()) {
        work = [work stringByAppendingFormat:@" at %g fps, %dx%d at %g added fps",
                outputRate, timedWidth, timedHeight, generatedRate];
    }
    _generationSeconds = generation->empty() ? 0 : SPSRProvenSeconds([work stringByAppendingString:@" generation"], (*generation)[generation->size() / 2]);
    _secondsPerFrame = generation->empty() ? SPSRProvenSeconds(work, times.front())
        : SPSRProvenSeconds([work stringByAppendingString:@" beside generation"], times[times.size() / 2]);
    return YES;
}

// Live, an added frame waits for one after the other, so both have to fit. A player works ahead and lets
// them overlap. An M5 Max needs about 0.83 at 60 pictures a second, half of them added, and keeps up. An M3
// with 1600×900 needs 1.1 and loses a third of the added frames, but plays even 1080p files without a loss.
- (BOOL)keepsUpWith:(double)picturesPerSecond ahead:(BOOL)ahead {
    if (_fileTimingDiagnostics) {
        return [_fileTimingDiagnostics[@"complete"] boolValue] &&
               sp::fileSRFits(_secondsPerFrame, _generationSeconds, picturesPerSecond, _fileInputRate);
    }
    if (_secondsPerFrame <= 0) return YES;
    const double share = _secondsPerFrame * picturesPerSecond;
    if (_generationSeconds <= 0) return share <= 0.5;
    return ahead ? share <= 0.9 : share + _generationSeconds * picturesPerSecond * _generationShare <= 0.95;
}

// Called on the queue with the whole picture in the session's format. Each half writes
// its own columns of the output.
- (void)processHalves:(NSArray *)processors source:(CVPixelBufferRef)source output:(CVPixelBufferRef)output
                  pts:(CMTime)pts completion:(void (^)(NSError *))completion API_AVAILABLE(macos(26.0)) {
    const int seam = SPSRSeam(_width), right = _width - _sessionWidth;
    const double scale = _scale;
    dispatch_group_t group = dispatch_group_create();
    __block NSError *failure = nil;
    for (int i = 0; i < 2; ++i) {
        CVPixelBufferRef input = SPSRNewBuffer(_halfSourcePool), result = SPSRNewBuffer(_halfDestinationPool);
        VTLowLatencySuperResolutionScalerParameters *parameters = nil;
        if (input && result && SPSRCopyColumns(source, i ? right : 0, input, 0, _sessionWidth)) {
            CVBufferPropagateAttachments(source, input);
            SPSRRemoveSourceGeometry(input);
            CVBufferPropagateAttachments(input, result);
            VTFrameProcessorFrame *from = [[VTFrameProcessorFrame alloc] initWithBuffer:input presentationTimeStamp:pts];
            VTFrameProcessorFrame *to = [[VTFrameProcessorFrame alloc] initWithBuffer:result presentationTimeStamp:pts];
            if (from && to) parameters = [[VTLowLatencySuperResolutionScalerParameters alloc] initWithSourceFrame:from destinationFrame:to];
        }
        if (!parameters) {
            if (input) CVPixelBufferRelease(input);
            if (result) CVPixelBufferRelease(result);
            @synchronized (group) { failure = SPSRError(12, @"超分参数创建失败。 "); }
            break;
        }
        // Columns kept from this half, in source pixels.
        const int first = i ? seam : 0, end = i ? _width : seam, origin = i ? right : 0;
        dispatch_group_enter(group);
        [(VTFrameProcessor *)processors[i] processWithParameters:parameters completionHandler:^(id<VTFrameProcessorParameters>, NSError *problem) {
            if (!problem && !SPSRCopyColumns(result, (int)lround((first - origin) * scale), output, (int)lround(first * scale), (int)lround((end - first) * scale)))
                problem = SPSRError(11, @"无法分配超分输出缓冲。 ");
            CVPixelBufferRelease(input); CVPixelBufferRelease(result);
            if (problem) @synchronized (group) { failure = problem; }
            dispatch_group_leave(group);
        }];
    }
    dispatch_group_notify(group, _queue, ^{ completion(failure); });
}

- (BOOL)submitSource:(CVPixelBufferRef)source pts:(CMTime)pts token:(uint64_t)token completion:(SPFRCEngineCompletion)completion {
    if (!source || !completion || !CMTIME_IS_NUMERIC(pts) || !SPSRISSDR8(source)) return NO;
    __block NSArray *processors = nil;
    __block uint64_t seen = 0;
    @synchronized (self) {
        if (!_processors || _inflight || (!self.allowsInputResize &&
            (CVPixelBufferGetWidth(source) != (size_t)_width || CVPixelBufferGetHeight(source) != (size_t)_height))) return NO;
        _inflight = YES; processors = _processors; seen = _epoch;
    }
    CVPixelBufferRetain(source);
    dispatch_async(_queue, ^{
        CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
        void (^finish)(CVPixelBufferRef, NSError *) = ^(CVPixelBufferRef output, NSError *local) {
            BOOL stale;
            @synchronized (self) { stale = seen != self->_epoch; self->_inflight = NO; }
            if (stale && output) { CVPixelBufferRelease(output); output = NULL; }
            CVPixelBufferRelease(source);
            if (stale) { SPSREndProcessors(processors); local = SPSRError(9, @"超分结果属于已结束的会话。 "); }
            completion(token, output, MAX(0, CFAbsoluteTimeGetCurrent() - started), local);
        };
        BOOL invalidated;
        @synchronized (self) { invalidated = seen != self->_epoch; }
        if (invalidated) { finish(NULL, nil); return; }
        if (!self->_transfer) VTPixelTransferSessionCreate(kCFAllocatorDefault, &self->_transfer);
        CFTypeRef sourceMatrix = CVBufferCopyAttachment(source, kCVImageBufferYCbCrMatrixKey, NULL);
        BOOL outputIsYUV = self->_sourceFormat != kCVPixelFormatType_32BGRA;
        BOOL configured = self->_transfer && SPConfigureFileColorTransfer(self->_transfer, source, outputIsYUV && sourceMatrix != NULL);
        if (sourceMatrix) CFRelease(sourceMatrix);
        if (!configured) { finish(NULL, SPSRError(10, @"低延迟超分输入格式转换失败。 ")); return; }
        // Size and format alone do not guarantee VT's extended pixel requirements.
        BOOL direct = !self.allowsInputResize && CVPixelBufferGetPixelFormatType(source) == self->_sourceFormat &&
            CVPixelBufferGetWidth(source) == (size_t)self->_width && CVPixelBufferGetHeight(source) == (size_t)self->_height &&
            CVPixelBufferGetIOSurface(source) && (processors.count > 1 ||
            CVPixelBufferIsCompatibleWithAttributes(source, (__bridge CFDictionaryRef)self->_sourceAttributes));
        CVPixelBufferRef adapted = direct ? CVPixelBufferRetain(source) : SPSRNewBuffer(self->_sourcePool);
        if (!direct) {
            if (!adapted || VTPixelTransferSessionTransferImage(self->_transfer, source, adapted) != noErr) {
                if (adapted) CVPixelBufferRelease(adapted);
                finish(NULL, SPSRError(10, @"低延迟超分输入格式转换失败。 ")); return;
            }
            CVBufferPropagateAttachments(source, adapted);
            if (self.allowsInputResize) SPSRRemoveSourceGeometry(adapted);
        }
        CVPixelBufferRef output = SPSRNewBuffer(self->_destinationPool);
        if (!output) { CVPixelBufferRelease(adapted); finish(NULL, SPSRError(11, @"无法分配超分输出缓冲。 ")); return; }
        CVBufferPropagateAttachments(source, output);
        if (@available(macOS 26.0, *)) {
            if (processors.count > 1) {
                [self processHalves:processors source:adapted output:output pts:pts completion:^(NSError *local) {
                    CVPixelBufferRelease(adapted);
                    if (local) { CVPixelBufferRelease(output); finish(NULL, local); return; }
                    SPSRRemoveSourceGeometry(output);
                    finish(output, nil);
                }];
                return;
            }
            VTFrameProcessorFrame *inputFrame = [[VTFrameProcessorFrame alloc] initWithBuffer:adapted presentationTimeStamp:pts];
            VTFrameProcessorFrame *outputFrame = [[VTFrameProcessorFrame alloc] initWithBuffer:output presentationTimeStamp:pts];
            VTLowLatencySuperResolutionScalerParameters *parameters = inputFrame && outputFrame
                ? [[VTLowLatencySuperResolutionScalerParameters alloc] initWithSourceFrame:inputFrame destinationFrame:outputFrame] : nil;
            if (!parameters) { CVPixelBufferRelease(adapted); CVPixelBufferRelease(output); finish(NULL, SPSRError(12, @"超分参数创建失败。 ")); return; }
            [(VTFrameProcessor *)processors[0] processWithParameters:parameters completionHandler:^(id<VTFrameProcessorParameters> result, NSError *local) {
                (void)result;
                dispatch_async(self->_queue, ^{
                    CVPixelBufferRelease(adapted);
                    if (local) { CVPixelBufferRelease(output); finish(NULL, local); }
                    else {
                        // VT propagates input attachments again during inference.
                        SPSRRemoveSourceGeometry(output);
                        finish(output, nil);
                    }
                });
            }];
            return;
        }
        CVPixelBufferRelease(adapted); CVPixelBufferRelease(output); finish(NULL, SPSRError(8, @"低延迟超分需要 macOS 26。 "));
    });
    return YES;
}

- (void)invalidate {
    NSArray *retired = nil;
    BOOL active;
    @synchronized (self) { ++_epoch; retired = _processors; _processors = nil; active = _inflight; }
    if (retired && !active) dispatch_async(_queue, ^{ SPSREndProcessors(retired); });
    // An active job owns the retired sessions and closes them after its callback.
}
@end
