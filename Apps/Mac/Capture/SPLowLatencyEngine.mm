#import "SPLowLatencyEngine.h"

#import <VideoToolbox/VideoToolbox.h>
#import <VideoToolbox/VTFrameProcessor.h>
#import <VideoToolbox/VTFrameProcessor_LowLatencyFrameInterpolation.h>
#import <CoreMedia/CoreMedia.h>
#import <IOSurface/IOSurface.h>
#import <ImageIO/ImageIO.h>
#import <atomic>
#include <algorithm>
#include <cmath>
#include <chrono>
#include <mutex>
#include "SPLivePacing.hpp"
#include "SPGameCadence.hpp"
#include "SPFileMotionGuide.hpp"
#include "SPGameMotionInput.hpp"
#include "SPPictureSession.hpp"

using namespace sp::picture;

static NSSize SPLLFitLiveSize(int width, int height, NSInteger maxDimension, NSInteger maxPixels) {
    double scale = std::min({1.0, (double)maxDimension / width, (double)maxDimension / height,
                             std::sqrt((double)maxPixels / ((double)width * height))});
    return NSMakeSize(std::max(2, (int)(width * scale) & ~1), std::max(2, (int)(height * scale) & ~1));
}

// Largest even size of the source's aspect whose 32-pixel-aligned area fits maxPixels.
// On macOS 27.2 (M5 Max) a session starts at, but inference then rejects with
// VTFrameProcessorUnknownError (-19730), some sizes inside the published limits whose
// aligned area exceeds the pixel limit: 1820x1138 from a 16:10 display, for one.
static NSSize SPLLFitAlignedLiveSize(int width, int height, NSInteger maxDimension, NSInteger maxPixels) {
    NSSize fit = SPLLFitLiveSize(width, height, maxDimension, maxPixels);
    auto aligned = [](int value) { return (int64_t)((value + 31) & ~31); };
    for (int w = (int)fit.width; w >= 2; w -= 2) {
        int h = std::min((int)fit.height, std::max(2, (int)((double)w * height / width) & ~1));
        if (aligned(w) * aligned(h) <= maxPixels) return NSMakeSize(w, h);
    }
    return fit;
}

static const NSInteger SPLLVerifyTimeoutCode = 16;

static NSError *SPLLError(NSInteger code, NSString *text) {
    return [NSError errorWithDomain:SPLLErrorDomain code:code userInfo:@{NSLocalizedDescriptionKey: text}];
}

static BOOL SPLLSame(int64_t n, int64_t d, int64_t tn, int64_t td) {
    if (n <= 0 || d <= 0 || tn <= 0 || td <= 0) return NO;
    return (__int128)n * td == (__int128)d * tn;
}

static void SPLLAttach709(CVPixelBufferRef buffer) {
    if (!buffer) return;
    CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
}

static NSDictionary *SPLLAttributes(size_t width, size_t height, OSType format, NSDictionary *required) {
    NSDictionary *ours = @{
        (id)kCVPixelBufferWidthKey: @(width),
        (id)kCVPixelBufferHeightKey: @(height),
        (id)kCVPixelBufferPixelFormatTypeKey: @(format),
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (id)kCVPixelBufferMetalCompatibilityKey: @YES,
    };
    if (!required) return ours;
    CFDictionaryRef resolved = NULL;
    CVPixelBufferCreateResolvedAttributesDictionary(kCFAllocatorDefault, (__bridge CFArrayRef)@[required, ours], &resolved);
    return CFBridgingRelease(resolved) ?: ours;
}

static CVPixelBufferRef SPLLCreate(size_t width, size_t height, OSType format, NSDictionary *attributes = nil) {
    if (!attributes) attributes = SPLLAttributes(width, height, format, nil);
    CVPixelBufferRef buffer = NULL;
    CVPixelBufferCreate(kCFAllocatorDefault, width, height, format, (__bridge CFDictionaryRef)attributes, &buffer);
    SPLLAttach709(buffer);
    return buffer;
}

// Pools belong to one session and one role. VT and downstream consumers keep
// their +1 references, so Core Video can recycle only fully released buffers.
@interface SPLLBufferPool : NSObject
- (instancetype)initWithWidth:(size_t)width height:(size_t)height format:(OSType)format
                     required:(NSDictionary *)required limit:(size_t)limit;
- (CVPixelBufferRef)newBuffer CF_RETURNS_RETAINED;
@end

@implementation SPLLBufferPool {
    CVPixelBufferPoolRef _pool;
    NSDictionary *_attributes, *_options;
    size_t _width, _height;
    OSType _format;
}

- (instancetype)initWithWidth:(size_t)width height:(size_t)height format:(OSType)format
                     required:(NSDictionary *)required limit:(size_t)limit {
    if (!(self = [super init])) return nil;
    _width = width;
    _height = height;
    _format = format;
    _attributes = SPLLAttributes(width, height, format, required);
    if (limit) {
        _options = @{(id)kCVPixelBufferPoolAllocationThresholdKey: @(limit)};
        CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL, (__bridge CFDictionaryRef)_attributes, &_pool);
    }
    return self;
}

- (void)dealloc {
    CVPixelBufferPoolRelease(_pool);
}

- (CVPixelBufferRef)newBuffer {
    CVPixelBufferRef buffer = NULL;
    if (!_pool || CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(kCFAllocatorDefault, _pool,
            (__bridge CFDictionaryRef)_options, &buffer) != kCVReturnSuccess) {
        // Presentation can outlive inference. Fall back to a non-pooled buffer
        // rather than waiting, dropping the phase or expanding the cache.
        return SPLLCreate(_width, _height, _format, _attributes);
    }
    CVBufferRemoveAllAttachments(buffer);
    SPLLAttach709(buffer);
    return buffer;
}
@end

// The optional probe accepts fixture paths from its caller; no developer path
// is part of the application. Decode all three images to the same RGB space.
static CVPixelBufferRef SPLLReadFixture(NSString *path) {
    NSURL *url = [NSURL fileURLWithPath:path];
    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (!source) return NULL;
    CGImageRef image = CGImageSourceCreateImageAtIndex(source, 0, NULL);
    CFRelease(source);
    if (!image) return NULL;
    size_t width = CGImageGetWidth(image), height = CGImageGetHeight(image);
    CVPixelBufferRef buffer = SPLLCreate(width, height, kCVPixelFormatType_32BGRA);
    if (!buffer) { CGImageRelease(image); return NULL; }
    CVPixelBufferLockBaseAddress(buffer, 0);
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceITUR_709);
    CGContextRef context = CGBitmapContextCreate(CVPixelBufferGetBaseAddress(buffer), width, height, 8,
        CVPixelBufferGetBytesPerRow(buffer), space, kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
    if (space) CGColorSpaceRelease(space);
    if (context) { CGContextDrawImage(context, CGRectMake(0, 0, width, height), image); CGContextRelease(context); }
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    CGImageRelease(image);
    if (!context) { CVPixelBufferRelease(buffer); return NULL; }
    return buffer;
}

static double SPLLFixtureMAE(CVPixelBufferRef lhs, CVPixelBufferRef rhs) {
    if (!lhs || !rhs || CVPixelBufferGetPixelFormatType(lhs) != kCVPixelFormatType_32BGRA ||
        CVPixelBufferGetPixelFormatType(rhs) != kCVPixelFormatType_32BGRA ||
        CVPixelBufferGetWidth(lhs) != CVPixelBufferGetWidth(rhs) || CVPixelBufferGetHeight(lhs) != CVPixelBufferGetHeight(rhs)) return -1;
    CVPixelBufferLockBaseAddress(lhs, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(rhs, kCVPixelBufferLock_ReadOnly);
    const uint8_t *a = (const uint8_t *)CVPixelBufferGetBaseAddress(lhs);
    const uint8_t *b = (const uint8_t *)CVPixelBufferGetBaseAddress(rhs);
    size_t sa = CVPixelBufferGetBytesPerRow(lhs), sb = CVPixelBufferGetBytesPerRow(rhs);
    size_t width = CVPixelBufferGetWidth(lhs), height = CVPixelBufferGetHeight(lhs);
    double sum = 0; uint64_t count = 0;
    for (size_t y = 0; y < height; y += 2) for (size_t x = 0; x < width; x += 2) {
        for (size_t c = 0; c < 3; ++c) { sum += abs((int)a[y * sa + x * 4 + c] - (int)b[y * sb + x * 4 + c]); ++count; }
    }
    CVPixelBufferUnlockBaseAddress(rhs, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferUnlockBaseAddress(lhs, kCVPixelBufferLock_ReadOnly);
    return count ? sum / count : -1;
}

static OSType SPLLFormat(NSDictionary *attrs, NSArray<NSNumber *> *supported) {
    id value = attrs[(id)kCVPixelBufferPixelFormatTypeKey];
    if ([value isKindOfClass:[NSNumber class]]) return (OSType)[value unsignedIntValue];
    NSArray *listed = [value isKindOfClass:[NSArray class]] ? value : supported;
    for (NSNumber *item in listed) {
        if (item.unsignedIntValue == kCVPixelFormatType_32BGRA) return kCVPixelFormatType_32BGRA;
    }
    if (listed.count > 0) return (OSType)[listed[0] unsignedIntValue];
    return kCVPixelFormatType_32BGRA;
}

static int SPLLMaxLuma(CVPixelBufferRef buffer) {
    if (!buffer || CVPixelBufferGetPixelFormatType(buffer) != kCVPixelFormatType_32BGRA) return -1;
    CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
    uint8_t *base = (uint8_t *)CVPixelBufferGetBaseAddress(buffer);
    int width = (int)CVPixelBufferGetWidth(buffer);
    int height = (int)CVPixelBufferGetHeight(buffer);
    size_t stride = CVPixelBufferGetBytesPerRow(buffer);
    int maxLuma = 0;
    for (int y = 0; y < height; y += 2) {
        uint8_t *row = base + (size_t)y * stride;
        for (int x = 0; x < width; x += 2) maxLuma = MAX(maxLuma, row[x * 4 + 1]);
    }
    CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
    return maxLuma;
}

static void SPLLPaintChecker(CVPixelBufferRef buffer, int centerX) {
    CVPixelBufferLockBaseAddress(buffer, 0);
    uint8_t *base = (uint8_t *)CVPixelBufferGetBaseAddress(buffer);
    int width = (int)CVPixelBufferGetWidth(buffer);
    int height = (int)CVPixelBufferGetHeight(buffer);
    size_t stride = CVPixelBufferGetBytesPerRow(buffer);
    if (base) {
        for (int y = 0; y < height; ++y) memset(base + (size_t)y * stride, 0, stride);
        int size = 72;
        int x0 = centerX - size / 2;
        int y0 = height / 2 - size / 2;
        for (int y = 0; y < size; ++y) {
            int py = y0 + y;
            if (py < 0 || py >= height) continue;
            uint8_t *row = base + (size_t)py * stride;
            for (int x = 0; x < size; ++x) {
                int px = x0 + x;
                if (px < 0 || px >= width) continue;
                BOOL on = ((x / 6) ^ (y / 6)) & 1;
                uint8_t value = on ? 255 : 20;
                row[px * 4 + 0] = value;
                row[px * 4 + 1] = value;
                row[px * 4 + 2] = value;
                row[px * 4 + 3] = 255;
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(buffer, 0);
}

static void SPLLPaintBar(CVPixelBufferRef buffer, int x0, int x1) {
    CVPixelBufferLockBaseAddress(buffer, 0);
    uint8_t *base = (uint8_t *)CVPixelBufferGetBaseAddress(buffer);
    int width = (int)CVPixelBufferGetWidth(buffer);
    int height = (int)CVPixelBufferGetHeight(buffer);
    size_t stride = CVPixelBufferGetBytesPerRow(buffer);
    if (base && x1 > x0) {
        for (int y = 0; y < height; ++y) memset(base + (size_t)y * stride, 0, stride);
        int y0 = height * 30 / 100;
        int y1 = height * 70 / 100;
        for (int y = y0; y < y1; ++y) {
            uint8_t *row = base + (size_t)y * stride;
            for (int x = MAX(0, x0); x < MIN(width, x1); ++x) {
                row[x * 4 + 0] = 255;
                row[x * 4 + 1] = 255;
                row[x * 4 + 2] = 255;
                row[x * 4 + 3] = 255;
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(buffer, 0);
}

static double SPLLCenter(CVPixelBufferRef buffer) {
    if (CVPixelBufferGetPixelFormatType(buffer) != kCVPixelFormatType_32BGRA) return -1;
    CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
    uint8_t *base = (uint8_t *)CVPixelBufferGetBaseAddress(buffer);
    int width = (int)CVPixelBufferGetWidth(buffer);
    int height = (int)CVPixelBufferGetHeight(buffer);
    size_t stride = CVPixelBufferGetBytesPerRow(buffer);
    double sum = 0;
    double weight = 0;
    int y0 = height * 30 / 100;
    int y1 = height * 70 / 100;
    for (int y = y0; y < y1; y += 2) {
        uint8_t *row = base + (size_t)y * stride;
        for (int x = 0; x < width; x += 2) {
            int luma = row[x * 4 + 1];
            if (luma > 12) {
                sum += (double)x * luma;
                weight += luma;
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
    return weight > 0 ? sum / weight : -1;
}

// The VT completion can outlive the active configuration. Keep scratch
// textures with that submission and use them only on its serial queue.
struct SPLiveGuide {
    // The fitted game path uses the faster half-only VT configuration
    // at the already admitted inference size. It never owns a capture.
    SPLowLatencyEngine *midpoint=nil;
    int captureWidth=0, captureHeight=0, phaseCount=0;
    double directSeconds=0;
    std::unique_ptr<SPFileMotionGuide> motion;
    SPFileOutputPool outputs;
    std::atomic<bool> enabled{true};
    std::atomic<uint64_t> pairs{0};
    ~SPLiveGuide() { [midpoint invalidate]; }

    bool accepts(CVPixelBufferRef frame, OSType format) const {
        return compatibleInput(frame,format) && CVPixelBufferGetWidth(frame)==size_t(captureWidth) &&
            CVPixelBufferGetHeight(frame)==size_t(captureHeight);
    }

    static bool compatibleInput(CVPixelBufferRef frame, OSType format) {
        if (!frame || CVPixelBufferGetPixelFormatType(frame)!=format || !CVPixelBufferGetIOSurface(frame)) return false;
        // The midpoint is tagged for the SDR 709 capture configuration.
        // The originals may omit optional attachments, but never mix
        // samples from an explicitly different matrix or transfer curve.
        auto compatible=[frame](CFStringRef key, CFStringRef expected) {
            auto value=CVBufferCopyAttachment(frame,key,nullptr);
            if (!value) return true;
            const bool same=CFEqual(value,expected);
            CFRelease(value);
            return same;
        };
        return compatible(kCVImageBufferColorPrimariesKey,kCVImageBufferColorPrimaries_ITU_R_709_2) &&
            compatible(kCVImageBufferYCbCrMatrixKey,kCVImageBufferYCbCrMatrix_ITU_R_709_2) &&
            compatible(kCVImageBufferTransferFunctionKey,kCVImageBufferTransferFunction_ITU_R_709_2) &&
            !CVBufferHasAttachment(frame,kCVImageBufferMasteringDisplayColorVolumeKey) &&
            !CVBufferHasAttachment(frame,kCVImageBufferContentLightLevelInfoKey);
    }
};

@interface SPLowLatencyEngine ()
- (BOOL)submitUncheckedPrevious:(CVPixelBufferRef)previous
                        current:(CVPixelBufferRef)current
                    previousPTS:(CMTime)previousPTS
                     currentPTS:(CMTime)currentPTS
               previousIdentity:(uint64_t)previousID
                currentIdentity:(uint64_t)currentID
                         phases:(NSArray<NSNumber *> *)phases
                          token:(uint64_t)token
                   firstQuarter:(SPLiveFirstQuarter)firstQuarter
                     completion:(SPFRCPhasesCompletion)completion;
@end

@implementation SPLowLatencyEngine {
    VTFrameProcessor *_processor;
    // The caller owns submission and retirement. Only publish prepared sessions under @synchronized(self).
    SPLowLatencyEngine *_activePicture, *_readyPicture;
    BarRect _activeArea, _preparingArea, _rejectedArea;
    PlaybackBars _bars;
    Inputs _pictureInputs;
    Outputs _pictureOutputs;
    std::mutex _outputLock;
    int _preset;
    OSType _liveOutput;
    BOOL _liveSRInput, _switchingPicture;
    dispatch_group_t _jobs;
    uint64_t _priorGuidePairs;
    SPLowLatencyEngine *_doubleRate, *_quadRate;
    std::shared_ptr<SPLiveGuide> _liveGuide;
    VTLowLatencyFrameInterpolationConfiguration *_config;
    VTPixelTransferSessionRef _transfer;
    VTPixelTransferSessionRef _outputTransfer;
    dispatch_queue_t _queue;
    NSDictionary *_sourceAttributes;
    SPLLBufferPool *_inputPool, *_phasePool, *_restorePool;
    OSType _sourceFormat;
    OSType _destFormat;
    NSInteger _frames;
    int _width;
    int _height;
    NSString *_modelID;
    NSString *_preparationFallbackReason;
    double _verificationDelayForTesting;
    BOOL _reuseFileInput, _fitGameMidpoint;
    SPOwnedPixelBuffer *_fileSource, *_fileInput;
    CMTime _fileInputPTS;
    uint32_t _fileInputSeed;
    // Only the reduced, internally owned B survives until the next live submission.
    SPOwnedPixelBuffer *_liveInput;
    uint64_t _liveIdentity, _liveReuseCount;
    uint32_t _liveSeed;
    IOSurfaceID _liveSurface;
    CMTime _livePTS;
    std::atomic<uint64_t> _epoch;
}

+ (BOOL)isSupported {
    if (@available(macOS 26.0, *)) return VTLowLatencyFrameInterpolationConfiguration.isSupported;
    return NO;
}

+ (BOOL)supportsPhaseNumerator:(int64_t)numerator
                   denominator:(int64_t)denominator
                        frames:(NSInteger)frames
                      outFloat:(float *)outFloat {
    if (SPLLSame(numerator, denominator, 1, 2)) {
        if (outFloat) *outFloat = 0.5f;
        return YES;
    }
    if (frames == 3) {
        for (int i = 1; i < 8; i += 2) {
            if (SPLLSame(numerator, denominator, i, 8)) {
                if (outFloat) *outFloat = i / 8.0f;
                return YES;
            }
        }
    }
    if (frames < 2) return NO;
    if (SPLLSame(numerator, denominator, 1, 4)) {
        if (outFloat) *outFloat = 0.25f;
        return YES;
    }
    if (SPLLSame(numerator, denominator, 3, 4)) {
        if (outFloat) *outFloat = 0.75f;
        return YES;
    }
    return NO;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    _epoch.store(0);
    _queue = dispatch_queue_create("app.openduckframe.lowlatency",
                                   dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    dispatch_queue_set_specific(_queue, (__bridge const void *)self, (__bridge void *)self, NULL);
    _jobs = dispatch_group_create();
    _modelID = @"vt.llfi.temporal.1";
    return self;
}

- (void)dealloc {
    if (_transfer) CFRelease(_transfer);
    if (_outputTransfer) CFRelease(_outputTransfer);
}

- (NSInteger)frames { return _frames; }
- (int)width { @synchronized(self) { return _width; } }
- (int)height { @synchronized(self) { return _height; } }
- (int64_t)inferencePixels {
    @synchronized(self) { return _activePicture ? _activePicture.inferencePixels : (int64_t)_width*_height; }
}
- (NSString *)modelID { return _modelID; }
- (NSString *)preparationFallbackReason { return _preparationFallbackReason ?: @""; }

- (BOOL)prepareLiveWidth:(int)width height:(int)height frames:(NSInteger)frames error:(NSError **)error {
    return [self prepareLiveWidth:width height:height frames:frames processingPreset:0 error:error];
}

- (BOOL)prepareFileWidth:(int)width height:(int)height error:(NSError **)error {
    NSError *nativeError = nil;
    if ([self prepareWidth:width height:height frames:1 error:&nativeError]) return YES;
    if ([nativeError.domain isEqualToString:SPLLErrorDomain] &&
        (nativeError.code == 4 || nativeError.code == 5)) {
        return [self prepareFittedWidth:width height:height frames:1 processingPreset:0 restoreBGRA:NO error:error];
    }
    if (error) *error = nativeError;
    return NO;
}

- (BOOL)prepareLiveWidth:(int)width height:(int)height frames:(NSInteger)frames processingPreset:(int)preset error:(NSError **)error {
    if (![self prepareFittedWidth:width height:height frames:frames processingPreset:preset restoreBGRA:YES error:error]) return NO;
    [self enableLivePictures:preset];
    return YES;
}

- (void)enableLivePictures:(int)preset {
    _preset=preset;
    _liveOutput=_restorePool ? kCVPixelFormatType_32BGRA : _destFormat;
}

- (BOOL)prepareFittedWidth:(int)width height:(int)height frames:(NSInteger)frames processingPreset:(int)preset
              restoreBGRA:(BOOL)restore error:(NSError **)error {
    if (width < 2 || height < 2 || (width & 1) || (height & 1) || (frames < 1 || frames > 3) || !self.class.isSupported)
        return [self prepareWidth:width height:height frames:frames error:error];
    // macOS 26 does not expose per-device limits. Keep that path at 720p.
    NSInteger maxDimension = 1280, maxPixels = 1280 * 720;
    if (@available(macOS 27.0, *)) {
        NSInteger dimension = [VTLowLatencyFrameInterpolationConfiguration maximumDimensionForSpatialScaleFactor:1];
        NSInteger pixels = [VTLowLatencyFrameInterpolationConfiguration maximumPixelCountForSpatialScaleFactor:1];
        if (dimension > 0) maxDimension = dimension;
        if (pixels > 0) maxPixels = pixels;
    }
    if (preset == 900) {
        maxDimension = MIN(maxDimension, 1600);
        maxPixels = MIN(maxPixels, 1600 * 900);
    } else if (preset == 720) {
        maxDimension = MIN(maxDimension, 1280);
        maxPixels = MIN(maxPixels, 1280 * 720);
    }
    // A session can start at a size its inference then rejects, so each candidate runs one
    // real inference before it is used: the documented fit, the largest size whose aligned
    // area fits the pixel limit, then 720p.
    const NSSize candidates[3] = {
        SPLLFitLiveSize(width, height, maxDimension, maxPixels),
        SPLLFitAlignedLiveSize(width, height, maxDimension, maxPixels),
        SPLLFitLiveSize(width, height, MIN(maxDimension, 1280), MIN(maxPixels, 1280 * 720)),
    };
    NSString *firstFailure = nil;
    NSError *lastError = nil;
    for (int i = 0; i < 3; ++i) {
        const NSSize size = candidates[i];
        if ((i > 0 && NSEqualSizes(size, candidates[0])) || (i > 1 && NSEqualSizes(size, candidates[1]))) continue;
        NSError *candidateError = nil;
        if ([self prepareWidth:(int)size.width height:(int)size.height frames:frames error:&candidateError])
            candidateError = [self verifyPreparedSession:restore ? &_liveVerificationSeconds : nullptr];
        if (!candidateError) {
            _preparationFallbackReason = firstFailure ?: @"";
            if (restore && (width != _width || height != _height)) {
                // Original capture sizes can exceed the VT processing limits.
                // Cache two phase batches within 64 MiB of BGRA pixels.
                size_t cap = std::min<size_t>(frames == 3 ? 8 : 6, (64ull << 20) / ((size_t)width * height * 4));
                _restorePool = [[SPLLBufferPool alloc] initWithWidth:width height:height
                    format:kCVPixelFormatType_32BGRA required:nil limit:cap];
            }
            return YES;
        }
        if (!firstFailure) firstFailure = [NSString stringWithFormat:@"%dx%d: %@", (int)size.width, (int)size.height,
            candidateError.localizedDescription ?: @"Low-latency preparation failed at the larger size"];
        lastError = candidateError;
        // A rejected size fails at once. A timeout says nothing about the size, so stop
        // rather than hold the caller's serial preparation queue for another candidate.
        if ([candidateError.domain isEqualToString:SPLLErrorDomain] && candidateError.code == SPLLVerifyTimeoutCode) break;
    }
    [self invalidate];
    if (error) *error = lastError;
    return NO;
}

- (SPLowLatencyEngine *)fitVideoQueueForWidth:(int)width height:(int)height
                                  byteBudget:(uint64_t)bytes refreshHz:(double)hz error:(NSError **)error {
    if (width <= 0 || height <= 0 || _frames != 1 || !std::isfinite(hz) || hz <= 0 ||
        (int64_t)_width * _height <= 1280 * 720) return self;
    // The video detector accepts up to 30 fps. Match the BGRA display queue.
    const double fps = std::min(60.0, hz);
    const double tick = 1.0 / fps;
    const uint64_t slots = sp::queueSlots((uint64_t)width * height * 4, bytes, NSProcessInfo.processInfo.physicalMemory, fps);
    const double queue = sp::videoQueueSeconds(slots, fps);
    if (queue >= 0.140) return self;

    // Retest after cold startup, with output restoration enabled. Allow for
    // midpoint lookahead, the input bucket and one display slot. Even with
    // deeper buffering, reserve the second tick for conversion and composition.
    const double available = std::min(tick, queue - 3 * tick - 0.003);
    double warm = 0;
    NSError *failure = [self verifyPreparedSession:&warm];
    if (failure) {
        [self invalidate];
        if (error) *error = failure;
        return nil;
    }
    if (warm <= available) return self;
    // Decide once per configuration. A failed smaller session must not remove
    // the working higher-resolution session or change the saved profile.
    SPLowLatencyEngine *lighter = [SPLowLatencyEngine new];
    if (![lighter prepareLiveWidth:width height:height frames:1 processingPreset:720 error:nullptr]) return self;
    lighter->_preparationFallbackReason = @"Automatic video: reduced inference size for the display queue";
    [self invalidate];
    return lighter;
}

- (void)setVerificationDelayForTesting:(double)seconds { _verificationDelayForTesting = seconds; }

// One inference at the prepared size, through the same adapt and submit path as live frames.
// The wait is bounded at one second; a rejected size reports in milliseconds.
- (nullable NSError *)verifyPreparedSession:(double *)elapsed {
    return [self verifyPreparedSession:elapsed phaseCount:_frames == 3 ? 4 : (_frames == 2 ? 3 : 1)];
}

- (nullable NSError *)verifyPreparedSession:(double *)elapsed phaseCount:(int)count {
    CVPixelBufferRef a = SPLLCreate((size_t)_width, (size_t)_height, kCVPixelFormatType_32BGRA);
    CVPixelBufferRef b = SPLLCreate((size_t)_width, (size_t)_height, kCVPixelFormatType_32BGRA);
    if (!a || !b) {
        if (a) CVPixelBufferRelease(a);
        if (b) CVPixelBufferRelease(b);
        return SPLLError(14, @"低延迟验证画面创建失败");
    }
    SPLLPaintBar(a, _width / 3, _width / 3 + _width / 16);
    SPLLPaintBar(b, _width / 3 + _width / 32, _width / 3 + _width / 32 + _width / 16);
    NSArray<NSNumber *> *phases = count == 4 ? @[@0.25, @0.375, @0.625, @0.75] :
        (count == 3 ? @[@0.25, @0.5, @0.75] : (count == 2 ? @[@0.375, @0.75] : @[@0.5]));
    auto result=[self verifyPrevious:a current:b phases:phases elapsed:elapsed firstQuarter:nullptr];
    CVPixelBufferRelease(a);
    CVPixelBufferRelease(b);
    return result;
}

- (nullable NSError *)verifyPrevious:(CVPixelBufferRef)a current:(CVPixelBufferRef)b
                              phases:(NSArray<NSNumber *> *)phases elapsed:(double *)elapsed
                        firstQuarter:(double *)quarter {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block NSError *failure = nil;
    const double delay = _verificationDelayForTesting;
    const auto start = std::chrono::steady_clock::now();
    __block double first=0;
    SPLiveFirstQuarter early=nil;
    if (quarter) early=^(SPOwnedPixelBuffer *frame) {
        if (frame) first=std::chrono::duration<double>(std::chrono::steady_clock::now()-start).count();
    };
    BOOL submitted = [self submitUncheckedPrevious:a current:b previousPTS:CMTimeMake(0, 30) currentPTS:CMTimeMake(1, 30) previousIdentity:0 currentIdentity:0
        phases:phases token:0 firstQuarter:early completion:^(uint64_t token, NSArray<SPOwnedPixelBuffer *> *frames, double seconds, NSError *callError) {
            (void)token; (void)seconds;
            failure = callError ?: (frames.count == phases.count ? nil : SPLLError(12, @"低延迟输出数量和相位不一致"));
            if (delay > 0) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                                          dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ dispatch_semaphore_signal(done); });
            else dispatch_semaphore_signal(done);
        }];
    NSError *result = nil;
    if (!submitted) result = SPLLError(15, @"低延迟验证推理未能提交");
    else if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) != 0) result = SPLLError(SPLLVerifyTimeoutCode, @"低延迟验证推理超时");
    else result = failure;
    if (quarter && !result) *quarter = first;
    if (elapsed && !result) *elapsed = std::chrono::duration<double>(std::chrono::steady_clock::now() - start).count();
    return result;
}

- (BOOL)prepareWidth:(int)width height:(int)height frames:(NSInteger)frames error:(NSError **)error {
    if (width < 2 || height < 2 || (width & 1) || (height & 1)) {
        if (error) *error = SPLLError(2, @"低延迟插帧要求偶数宽高");
        return NO;
    }
    if (frames < 1 || frames > 3) {
        if (error) *error = SPLLError(3, @"低延迟插帧只支持 1 至 3 级插值");
        return NO;
    }
    if (@available(macOS 26.0, *)) {
        if (!VTLowLatencyFrameInterpolationConfiguration.isSupported) {
            if (error) *error = SPLLError(1, @"这台 Mac 不支持 Apple 低延迟插帧");
            return NO;
        }
        if (@available(macOS 27.0, *)) {
            NSInteger maxDim = [VTLowLatencyFrameInterpolationConfiguration maximumDimensionForSpatialScaleFactor:1];
            NSInteger maxCount = [VTLowLatencyFrameInterpolationConfiguration maximumPixelCountForSpatialScaleFactor:1];
            if (maxDim > 0 && (width > maxDim || height > maxDim)) {
                if (error) *error = SPLLError(4, [NSString stringWithFormat:@"画面边长超过低延迟上限 %ld", (long)maxDim]);
                return NO;
            }
            if (maxCount > 0 && (NSInteger)width * (NSInteger)height > maxCount) {
                if (error) *error = SPLLError(5, @"画面像素数超过低延迟上限");
                return NO;
            }
        }
        VTLowLatencyFrameInterpolationConfiguration *config =
            [[VTLowLatencyFrameInterpolationConfiguration alloc] initWithFrameWidth:width
                                                                        frameHeight:height
                                                         numberOfInterpolatedFrames:frames];
        if (!config) {
            if (error) *error = SPLLError(6, @"低延迟配置创建失败");
            return NO;
        }
        __block VTFrameProcessor *processor = nil;
        __block NSError *local = nil;
        __block BOOL started = NO;
        void (^start)(void) = ^{
            processor = [[VTFrameProcessor alloc] init];
            started = [processor startSessionWithConfiguration:config error:&local];
        };
        if (dispatch_get_specific((__bridge const void *)self) == (__bridge void *)self) start();
        else dispatch_sync(_queue, start);
        if (!started) {
            if (error) *error = local ?: SPLLError(7, @"低延迟模型准备失败");
            return NO;
        }
        if (_processor) {
            _epoch += 1;
            VTFrameProcessor *previous = _processor;
            dispatch_group_notify(_jobs,_queue, ^{ [previous endSession]; });
        }
        [self clearFileInput];
        _liveGuide.reset();
        _fitGameMidpoint = NO;
        _processor = processor;
        _config = config;
        _frames = frames;
        _width = width;
        _height = height;
        _preparationFallbackReason = @"";
        _modelID = frames >= 2 ? @"vt.llfi.temporal.2" : @"vt.llfi.temporal.1";
        _sourceAttributes = config.sourcePixelBufferAttributes;
        NSDictionary *destinationAttributes = config.destinationPixelBufferAttributes;
        _sourceFormat = SPLLFormat(_sourceAttributes, config.frameSupportedPixelFormats);
        _destFormat = SPLLFormat(destinationAttributes, config.frameSupportedPixelFormats);
        // Two pairs can be in flight, each with up to four display-matched phases.
        _inputPool = [[SPLLBufferPool alloc] initWithWidth:width height:height
            format:_sourceFormat required:_sourceAttributes limit:4];
        _phasePool = [[SPLLBufferPool alloc] initWithWidth:width height:height
            format:_destFormat required:destinationAttributes limit:frames == 3 ? 8 : 6];
        _restorePool = nil;
        return YES;
    }
    if (error) *error = SPLLError(8, @"Apple 低延迟插帧需要 macOS 26");
    return NO;
}

// Higher temporal levels can cost more even for the same phases. Warm only
// the integer modes this plan can select, before installing the session.
- (BOOL)prepareIntegerRate:(int)multiplier followsDisplay:(BOOL)follows error:(NSError **)error {
    for (int m : {2, 4}) {
        if (!follows && m != multiplier) continue;
        SPLowLatencyEngine *engine = [SPLowLatencyEngine new];
        if (![engine prepareWidth:_width height:_height frames:m / 2 error:error]) return NO;
        engine->_restorePool = _restorePool;
        engine->_liveSRInput = _liveSRInput;
        NSError *failure = [engine verifyPreparedSession:nullptr];
        if (failure) {
            [engine invalidate];
            if (error) *error = failure;
            return NO;
        }
        if (_liveOutput) [engine enableLivePictures:_preset];
        if (m == 2) _doubleRate = engine;
        else _quadRate = engine;
    }
    return YES;
}

- (SPLowLatencyEngine *)engineForMultiplier:(int)multiplier {
    return multiplier == 2 ? _doubleRate : _quadRate;
}

- (uint64_t)liveInputReuseCount {
    @synchronized(self) {
        return _liveReuseCount + _activePicture.liveInputReuseCount + _doubleRate.liveInputReuseCount + _quadRate.liveInputReuseCount;
    }
}

// A fitted live comparison must include both adaptation and restoration,
// at the same dimensions and pixel format for the two alternatives.
static SPOwnedPixelBuffer *SPLLGameSample(int width,int height,OSType format,int shift) {
    auto b=SPLLCreate(width,height,format);
    if (!b) return nil;
    auto owner=[[SPOwnedPixelBuffer alloc] initWithBufferNoCopy:b];
    if (CVPixelBufferLockBaseAddress(b,0)!=kCVReturnSuccess) return nil;
    for (int p=0;p<2;++p) {
        auto row=(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(b,p);
        auto stride=CVPixelBufferGetBytesPerRowOfPlane(b,p);
        for (int y=0;y<(height>>p);++y,row+=stride) {
            if (p) memset(row,128,width);
            else for (int x=0;x<width;++x) {
                const bool bar=x>=width/3+shift && x<width/2+shift && y>height/3 && y<2*height/3;
                row[x]=bar ? 215 : 32+(((x+shift)/7*39+y/11*17)&127);
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(b,0);
    return owner;
}

// Display-matched video or an independently moving native game crop.
- (double)prepareLiveGuideForPhases:(int)count direct:(double)direct {
    if (_restorePool) return direct;
    return [self prepareGuideForPhases:count direct:direct width:_width height:_height displayHz:0];
}

- (void)prepareFittedGameGuideForPhases:(int)count width:(int)width height:(int)height displayHz:(double)hz {
    if (!_restorePool || width<_width || height<_height || width>2*_width || height>2*_height ||
        ((width|height)&1) || count<1 || count>3) return;
    // A direct midpoint and a dedicated 2x fallback benefit from the
    // same input filter. Neither needs an additional VT or Metal session.
    if (_doubleRate) [_doubleRate prepareFittedGameGuideForPhases:1 width:width height:height displayHz:hz];
    _fitGameMidpoint = _frames==1 && 2*width==3*_width && 2*height==3*_height;
    if (count==1 || NSProcessInfo.processInfo.thermalState>=NSProcessInfoThermalStateSerious) return;
    [self prepareGuideForPhases:count direct:INFINITY width:width height:height displayHz:hz];
}

- (double)prepareGuideForPhases:(int)count direct:(double)direct width:(int)width height:(int)height displayHz:(double)hz {
    // Level two accepts exactly the quarter/half/three-quarter group.
    if ((_frames!=3 && !(_frames==2 && count==3)) || count<2 || count>4 ||
        _sourceFormat!=_destFormat ||
        (_sourceFormat!=kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange &&
         _sourceFormat!=kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)) return direct;
    auto device = MTLCreateSystemDefaultDevice();
    auto library = [device newDefaultLibraryWithBundle:[NSBundle bundleForClass:SPLowLatencyEngine.class] error:nil];
    auto guide = SPFileMotionGuide::make(device,library,width,height,_restorePool && count==3);
    if (!guide) return direct;
    auto plan=std::make_shared<SPLiveGuide>();
    SPOwnedPixelBuffer *a=nil, *b=nil;
    NSArray<NSNumber *> *positions=nil;
    if (_restorePool) {
        a=SPLLGameSample(width,height,_sourceFormat,0);
        b=SPLLGameSample(width,height,_sourceFormat,12);
        if (!a || !b) return direct;
        positions=count==2 ? @[@.375,@.625] : @[@.25,@.5,@.75];
        for (int i=0;i<2;++i) {
            double elapsed=0;
            if ([self verifyPrevious:a.buffer current:b.buffer phases:positions elapsed:&elapsed firstQuarter:nullptr]) return direct;
            direct=std::min(direct,elapsed);
        }
        plan->midpoint=[SPLowLatencyEngine new];
        if (![plan->midpoint prepareWidth:_width height:_height frames:1 error:nullptr]) return direct;
        plan->captureWidth=width; plan->captureHeight=height;
        if (count==2) positions=@[@(1./3),@(2./3)];
    }
    plan->phaseCount=count;
    plan->directSeconds=direct;
    plan->motion=std::move(guide);
    _liveGuide=plan;
    // The first quarter can be handed to the presenter before the
    // group. Time that same path, retaining the full throughput guard.
    double timings[3], due[3];
    for (int i=0;i<4;++i) {
        double elapsed=0, first=0;
        NSError *failure = positions
            ? [self verifyPrevious:a.buffer current:b.buffer phases:positions elapsed:&elapsed
                       firstQuarter:count==3 && hz>0 ? &first : nullptr]
            : [self verifyPreparedSession:&elapsed phaseCount:count];
        if (failure || !plan->enabled || plan->pairs.load()!=uint64_t(i+1)) {
            _liveGuide.reset();
            return direct;
        }
        if (i) {
            timings[i-1]=elapsed;
            due[i-1]=sp::gameGroupReadySeconds(elapsed,first,hz);
        }
    }
    std::sort(timings,timings+3);
    std::sort(due,due+3);
    if (due[1]>=direct || timings[1]>1./30) {
        _liveGuide.reset();
        return direct;
    }
    plan->pairs=0;
    if (positions) _liveVerificationSeconds=timings[1];
    return timings[1];
}

- (uint64_t)liveGuidePairs { return _priorGuidePairs + (_liveGuide ? _liveGuide->pairs.load() : 0); }
- (BOOL)retainsLiveMotionPhases { return _liveGuide && _liveGuide->enabled; }

- (void)enableAdjacentFileInputReuse { _reuseFileInput = YES; }

- (void)clearFileInput {
    _reuseFileInput = NO;
    _fileSource = nil;
    _fileInput = nil;
}

- (BOOL)canUseLiveInputDirectly:(CVPixelBufferRef)source {
    // Pass a frame through only if it already meets the session's buffer requirements.
    // Window captures arrive as unpadded 420v; when a dimension is not a multiple of 16
    // the session asks for extended pixels and rejects such a frame with
    // VTFrameProcessorProcessingError (-19740). Those frames are copied below.
    return source && CVPixelBufferGetPixelFormatType(source) == _sourceFormat &&
        (int)CVPixelBufferGetWidth(source) == _width &&
        (int)CVPixelBufferGetHeight(source) == _height &&
        CVPixelBufferGetIOSurface(source) != NULL &&
        CVPixelBufferIsCompatibleWithAttributes(source, (__bridge CFDictionaryRef)_sourceAttributes);
}

- (CVPixelBufferRef)adapt:(CVPixelBufferRef)source format:(OSType)format {
    if (!source) return NULL;
    if (format == _sourceFormat && [self canUseLiveInputDirectly:source]) {
        CVPixelBufferRetain(source);
        return source;
    }
    CVPixelBufferRef destination = [_inputPool newBuffer];
    if (!destination) return NULL;
    // This fit is only for motion estimation in a verified game plan.
    // Leave other ratios, color conversions and file input to VT.
    if (((_fitGameMidpoint && SPLiveGuide::compatibleInput(source,format)) ||
         (_liveGuide && _liveGuide->midpoint && _liveGuide->accepts(source,format))) &&
        sp::gameFit::resize(source,destination)) return destination;
    if (!_transfer && VTPixelTransferSessionCreate(kCFAllocatorDefault, &_transfer) != noErr) {
        CVPixelBufferRelease(destination);
        return NULL;
    }
    if (VTPixelTransferSessionTransferImage(_transfer, source, destination) != noErr) {
        CVPixelBufferRelease(destination);
        return NULL;
    }
    SPLLAttach709(destination);
    return destination;
}

// Private live dual-engine path. Selected only on the prepared session before
// its first live submission. The scaler consumes the native phase format at
// _width x _height instead of requiring a BGRA round trip at capture size.
- (BOOL)useInferenceSizeForLiveSR {
    if (!_restorePool || (_sourceFormat != kCVPixelFormatType_32BGRA &&
        _sourceFormat != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange &&
        _sourceFormat != kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)) return NO;
    _restorePool = nil;
    _liveSRInput = YES;
    _liveOutput = _destFormat;
    return YES;
}

- (CVPixelBufferRef)copyInputForLiveSR:(CVPixelBufferRef)source CF_RETURNS_RETAINED {
    CVPixelBufferRef adapted = [self adapt:source format:_sourceFormat];
    if (adapted && adapted != source) {
        CVBufferRemoveAttachment(adapted, kCVImageBufferCleanApertureKey);
        CVBufferRemoveAttachment(adapted, kCVImageBufferPreferredCleanApertureKey);
        CVBufferRemoveAttachment(adapted, kCVImageBufferDisplayDimensionsKey);
    }
    return adapted;
}

- (BOOL)submitPrevious:(CVPixelBufferRef)previous
               current:(CVPixelBufferRef)current
                phases:(NSArray<NSNumber *> *)phases
                 token:(uint64_t)token
            completion:(SPFRCPhasesCompletion)completion {
    return [self submitPrevious:previous current:current previousPTS:CMTimeMake(0, 30)
                     currentPTS:CMTimeMake(1, 30) phases:phases token:token completion:completion];
}

- (BOOL)submitPrevious:(CVPixelBufferRef)previous
               current:(CVPixelBufferRef)current
           previousPTS:(CMTime)previousPTS
            currentPTS:(CMTime)currentPTS
                phases:(NSArray<NSNumber *> *)phases
                 token:(uint64_t)token
            completion:(SPFRCPhasesCompletion)completion {
    return [self submitPrevious:previous current:current previousPTS:previousPTS currentPTS:currentPTS
               previousIdentity:0 currentIdentity:0 phases:phases token:token completion:completion];
}

- (BOOL)submitPrevious:(CVPixelBufferRef)previous
               current:(CVPixelBufferRef)current
           previousPTS:(CMTime)previousPTS
            currentPTS:(CMTime)currentPTS
      previousIdentity:(uint64_t)previousID
       currentIdentity:(uint64_t)currentID
                phases:(NSArray<NSNumber *> *)phases
                 token:(uint64_t)token
            completion:(SPFRCPhasesCompletion)completion {
    return [self submitPrevious:previous current:current previousPTS:previousPTS currentPTS:currentPTS
                previousIdentity:previousID currentIdentity:currentID phases:phases token:token
                    firstQuarter:nil completion:completion];
}

- (BOOL)submitPrevious:(CVPixelBufferRef)previous
               current:(CVPixelBufferRef)current
           previousPTS:(CMTime)previousPTS
            currentPTS:(CMTime)currentPTS
      previousIdentity:(uint64_t)previousID
       currentIdentity:(uint64_t)currentID
                phases:(NSArray<NSNumber *> *)phases
                 token:(uint64_t)token
          firstQuarter:(SPLiveFirstQuarter)firstQuarter
            completion:(SPFRCPhasesCompletion)completion {
    if (!CMTIME_IS_NUMERIC(previousPTS) || !CMTIME_IS_NUMERIC(currentPTS) || CMTimeCompare(previousPTS, currentPTS) >= 0) return NO;
    for (NSNumber *phase in phases) {
        float value = phase.floatValue;
        BOOL known = fabsf(value - 0.5f) < 0.0001f || (_frames >= 2 && (fabsf(value - 0.25f) < 0.0001f || fabsf(value - 0.75f) < 0.0001f));
        if (_frames == 3) {
            const float eighth = roundf(value * 8);
            known = eighth >= 1 && eighth <= 7 && (_liveGuide || fabsf(value - eighth / 8) < 0.0001f);
        }
        if (!known) return NO;
    }
    // File sessions are already in picture coordinates.
    if (!_liveOutput)
        return [self submitUncheckedPrevious:previous current:current previousPTS:previousPTS currentPTS:currentPTS
                            previousIdentity:previousID currentIdentity:currentID phases:phases token:token
                                firstQuarter:firstQuarter completion:completion];
    if (!previous || !current || !completion || !phases.count || phases.count>(_frames==3 ? 4u:3u)) return NO;
    auto picture=_bars.pair(previous,current,previousPTS,currentPTS);
    auto full=extent(previous);
    // The fitted game guide needs the verified capture-to-midpoint ratio.
    // Live SR also shares a fixed full-frame grid with the originals.
    if (!_liveSRInput && !_fitGameMidpoint && !(_liveGuide && _liveGuide->enabled && _liveGuide->midpoint)) {
        bool hadGuide=bool(_liveGuide);
        [self selectPicture:lowLatencyArea(picture.session,full) full:full];
        if (hadGuide && !_liveGuide) phases=SPFileMotionGuide::nativePhases(phases,true);
    }
    auto session=_activePicture ?: self;
    auto area=_activePicture ? _activeArea : full;
    if (area==full && picture.a==full && picture.b==full)
        return [session submitUncheckedPrevious:previous current:current previousPTS:previousPTS currentPTS:currentPTS
                              previousIdentity:previousID currentIdentity:currentID phases:phases token:token
                                  firstQuarter:firstQuarter completion:completion];

    auto a=[[SPOwnedPixelBuffer alloc] initRetainingBuffer:previous];
    auto b=[[SPOwnedPixelBuffer alloc] initRetainingBuffer:current];
    auto x=area==full ? a : _pictureInputs.crop(previous,area,previousPTS);
    auto y=area==full ? b : _pictureInputs.crop(current,area,currentPTS);
    if (!x || !y) return NO;
    uint64_t epoch=_epoch;
    OSType format=_liveOutput;
    __block SPOwnedPixelBuffer *delivered=nil;
    SPLiveFirstQuarter early=nil;
    if (firstQuarter) early=^(SPOwnedPixelBuffer *quarter) {
        // Fitted game quarters are rendered directly in the original NV12 format.
        if (epoch==self->_epoch && compose(quarter.buffer,a.buffer,picture.a)) {
            delivered=quarter;
            firstQuarter(quarter);
        }
    };
    return [session submitUncheckedPrevious:x.buffer current:y.buffer previousPTS:previousPTS currentPTS:currentPTS
        previousIdentity:previousID currentIdentity:currentID phases:phases token:token firstQuarter:early
        completion:^(uint64_t t,NSArray<SPOwnedPixelBuffer *> *images,double seconds,NSError *error) {
            if (epoch!=self->_epoch) error=SPLLError(11,@"低延迟结果属于旧会话");
            if (!error) {
                // A fitted game can return native guided frames or a BGRA retry.
                OSType out=area==full ? CVPixelBufferGetPixelFormatType(images.firstObject.buffer) : format;
                std::lock_guard<std::mutex> lock(session->_outputLock);
                images=session->_pictureOutputs.restore(images,phases,a.buffer,b.buffer,picture,area,out,delivered);
                if (!images) error=SPLLError(13,@"低延迟插帧输出尺寸恢复失败");
            }
            completion(t,error ? nil : images,seconds,error);
        }];
}

// Only the submitter installs a verified session. Preparation never touches the running one.
- (void)selectPicture:(BarRect)wanted full:(BarRect)full {
    SPLowLatencyEngine *next=nil;
    @synchronized(self) {
        if (wanted==_rejectedArea) wanted=full;
        if (_switchingPicture) return;
        next=_readyPicture;
        _readyPicture=nil;
    }
    if (next && _preparingArea==wanted) {
        auto old=_activePicture ?: self;
        if (_activePicture) _liveReuseCount+=old.liveInputReuseCount;
        _priorGuidePairs+=_liveGuide ? _liveGuide->pairs.load() : 0;
        _liveGuide=next->_liveGuide;
        auto size=fullInferenceSize(full,wanted,CGSizeMake(next.width,next.height));
        @synchronized(self) {
            _activePicture=next;
            _activeArea=wanted;
            _width=int(size.width); _height=int(size.height);
        }
        _pictureInputs.reset();
        [old releaseProcessor];
        return;
    }
    [next invalidate];
    if (wanted==(_activePicture ? _activeArea : full)) return;
    @synchronized(self) {
        _preparingArea=wanted;
        _switchingPicture=YES;
    }
    uint64_t epoch=_epoch;
    NSInteger frames=_frames;
    int preset=_preset, count=self.retainsLiveMotionPhases ? _liveGuide->phaseCount : 0;
    double direct=count ? _liveGuide->directSeconds : 0;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
        auto candidate=[SPLowLatencyEngine new];
        NSError *failure=nil;
        BOOL ok=epoch==self->_epoch && [candidate prepareFittedWidth:wanted.width() height:wanted.height()
            frames:frames processingPreset:preset restoreBGRA:YES error:&failure];
        if (ok && count) [candidate prepareLiveGuideForPhases:count direct:direct];
        @synchronized(self) {
            if (epoch==self->_epoch) {
                self->_switchingPicture=NO;
                if (wanted==self->_preparingArea) {
                    if (ok) { self->_readyPicture=candidate; return; }
                    if (rejectedSize(failure)) self->_rejectedArea=wanted;
                }
            }
        }
        [candidate invalidate];
    });
}

- (BOOL)submitUncheckedPrevious:(CVPixelBufferRef)previous
                        current:(CVPixelBufferRef)current
                    previousPTS:(CMTime)previousPTS
                     currentPTS:(CMTime)currentPTS
               previousIdentity:(uint64_t)previousID
                currentIdentity:(uint64_t)currentID
                         phases:(NSArray<NSNumber *> *)phases
                          token:(uint64_t)token
                   firstQuarter:(SPLiveFirstQuarter)firstQuarter
                     completion:(SPFRCPhasesCompletion)completion {
    if (!completion || !_processor || phases.count == 0 || phases.count > (_frames == 3 ? 4u : 3u)) return NO;
    // A guide can render the true display instant. Keep an independently
    // valid array for VT if that GPU operation cannot finish.
    NSArray<NSNumber *> *requested = [phases copy];
    auto plan = _liveGuide;
    NSArray<NSNumber *> *native = plan ? SPFileMotionGuide::nativePhases(requested,true) : requested;
    if (!native) return NO;
    // A fitted movie is processed in order. Reuse B from the last pair as
    // this A, but never infer identity solely from a repeated PTS or address.
    const bool reuse = _reuseFileInput && _fileInput && _fileSource.buffer == previous &&
        CMTimeCompare(_fileInputPTS, previousPTS) == 0 &&
        IOSurfaceGetSeed(CVPixelBufferGetIOSurface(previous)) == _fileInputSeed;
    // Capture identities are unique for the lifetime of the processor. Never
    // retain a ScreenCaptureKit surface or assume equal PTS implies equal pixels.
    IOSurfaceRef last = _liveInput && previousID && _liveIdentity == previousID && previous
        ? CVPixelBufferGetIOSurface(previous) : nullptr;
    const bool adjacent = last && IOSurfaceGetID(last) == _liveSurface && IOSurfaceGetSeed(last) == _liveSeed &&
        CMTimeCompare(_livePTS, previousPTS) == 0;
    if (adjacent) ++_liveReuseCount;
    CVPixelBufferRef cached = adjacent ? _liveInput.buffer : (reuse ? _fileInput.buffer : nullptr);
    CVPixelBufferRef adaptedA = cached ? CVPixelBufferRetain(cached) : [self adapt:previous format:_sourceFormat];
    _liveInput = nil;
    if (_reuseFileInput) { _fileSource = nil; _fileInput = nil; }
    CVPixelBufferRef adaptedB = [self adapt:current format:_sourceFormat];
    if (!adaptedA || !adaptedB) {
        if (adaptedA) CVPixelBufferRelease(adaptedA);
        if (adaptedB) CVPixelBufferRelease(adaptedB);
        return NO;
    }
    if (currentID && _restorePool && adaptedB != current && !_reuseFileInput) {
        if (IOSurfaceRef surface = CVPixelBufferGetIOSurface(current)) {
            _liveInput = [[SPOwnedPixelBuffer alloc] initRetainingBuffer:adaptedB];
            _liveIdentity = currentID;
            _liveSurface = IOSurfaceGetID(surface);
            _liveSeed = IOSurfaceGetSeed(surface);
            _livePTS = currentPTS;
        }
    }
    if (_reuseFileInput && adaptedB != current) {
        constexpr size_t limit = 16ULL << 20;
        IOSurfaceRef surface = CVPixelBufferGetIOSurface(current);
        const size_t decoded = CVPixelBufferGetDataSize(current), fitted = CVPixelBufferGetDataSize(adaptedB);
        if (surface && decoded && fitted && decoded < limit && fitted <= limit - decoded) {
            _fileSource = [[SPOwnedPixelBuffer alloc] initRetainingBuffer:current];
            _fileInput = [[SPOwnedPixelBuffer alloc] initRetainingBuffer:adaptedB];
            _fileInputSeed = IOSurfaceGetSeed(surface);
            _fileInputPTS = currentPTS;
        }
    }
    uint64_t seen = _epoch;
    VTFrameProcessor *processor = _processor;
    SPLLBufferPool *phasePool = _phasePool;
    SPLLBufferPool *restorePool = _restorePool;
    const OSType outputFormat=_destFormat;
    // Keep the two originals only for this in-flight reconstruction.
    // A change of source format goes through the normal VT path.
    SPOwnedPixelBuffer *left=nil, *right=nil;
    if (plan && plan->midpoint && plan->enabled &&
        (requested.count>1 || requested.firstObject.doubleValue!=.5) &&
        plan->accepts(previous,_destFormat) && plan->accepts(current,_destFormat)) {
        left=[[SPOwnedPixelBuffer alloc] initRetainingBuffer:previous];
        right=[[SPOwnedPixelBuffer alloc] initRetainingBuffer:current];
    }
    auto jobs=_jobs;
    dispatch_group_enter(jobs);
    dispatch_async(_queue, ^{
        const auto started = CFAbsoluteTimeGetCurrent();
        void (^finish)(NSArray<SPOwnedPixelBuffer *> *, NSError *) = ^(NSArray<SPOwnedPixelBuffer *> *owned, NSError *error) {
            dispatch_group_leave(jobs);
            CVPixelBufferRelease(adaptedA);
            CVPixelBufferRelease(adaptedB);
            double seconds = MAX(0, CFAbsoluteTimeGetCurrent() - started);
            if (seen != self->_epoch) {
                completion(token, nil, seconds, SPLLError(11, @"低延迟结果属于旧会话"));
                return;
            }
            if (error) {
                completion(token, nil, seconds, error);
                return;
            }
            if (owned.count != requested.count) {
                completion(token, nil, seconds, SPLLError(12, @"低延迟输出数量和相位不一致"));
                return;
            }
            if (!restorePool || (left && CVPixelBufferGetPixelFormatType(owned.firstObject.buffer)==outputFormat &&
                CVPixelBufferGetWidth(owned.firstObject.buffer)==size_t(plan->captureWidth) &&
                CVPixelBufferGetHeight(owned.firstObject.buffer)==size_t(plan->captureHeight))) {
                completion(token, owned, seconds, nil);
                return;
            }
            // Keep output geometry equal to the captured source. The output
            // transfer has its own serial queue/session, separate from adapt:.
            dispatch_async(self->_queue, ^{
                if (seen != self->_epoch) {
                    completion(token, nil, seconds, SPLLError(11, @"低延迟结果属于旧会话"));
                    return;
                }
                NSMutableArray<SPOwnedPixelBuffer *> *restored = [NSMutableArray array];
                if (!self->_outputTransfer) VTPixelTransferSessionCreate(kCFAllocatorDefault, &self->_outputTransfer);
                for (SPOwnedPixelBuffer *output in owned) {
                    CVPixelBufferRef dst = [restorePool newBuffer];
                    if (!dst || !self->_outputTransfer ||
                        VTPixelTransferSessionTransferImage(self->_outputTransfer, output.buffer, dst) != noErr) {
                        if (dst) CVPixelBufferRelease(dst);
                        completion(token, nil, MAX(0, CFAbsoluteTimeGetCurrent() - started),
                                   SPLLError(13, @"低延迟插帧输出尺寸恢复失败"));
                        return;
                    }
                    SPLLAttach709(dst);
                    [restored addObject:[[SPOwnedPixelBuffer alloc] initWithBufferNoCopy:dst]];
                }
                completion(token, restored, MAX(0, CFAbsoluteTimeGetCurrent() - started), nil);
            });
        };
        if (seen != self->_epoch || !processor) {
            finish(nil, SPLLError(9, @"低延迟会话已结束"));
            return;
        }
        if (@available(macOS 26.0, *)) {
            typedef void (^Result)(NSArray<SPOwnedPixelBuffer *> *, NSError *);
            auto process = ^(NSArray<NSNumber *> *phaseCopy, Result result) {
                VTFrameProcessorFrame *frameA = [[VTFrameProcessorFrame alloc] initWithBuffer:adaptedA presentationTimeStamp:previousPTS];
                VTFrameProcessorFrame *frameB = [[VTFrameProcessorFrame alloc] initWithBuffer:adaptedB presentationTimeStamp:currentPTS];
                NSMutableArray<VTFrameProcessorFrame *> *destinations = [NSMutableArray array];
                NSMutableArray<SPOwnedPixelBuffer *> *owned = [NSMutableArray array];
                BOOL built = frameA && frameB;
                for (NSUInteger i = 0; built && i < phaseCopy.count; ++i) {
                    CVPixelBufferRef dst = [phasePool newBuffer];
                    float phase = phaseCopy[i].floatValue;
                    CMTime delta = CMTimeConvertScale(CMTimeSubtract(currentPTS, previousPTS), 1000000000,
                                                       kCMTimeRoundingMethod_RoundHalfAwayFromZero);
                    CMTime destinationPTS = CMTimeAdd(previousPTS, CMTimeMultiplyByFloat64(delta, phase));
                    VTFrameProcessorFrame *frame = dst ? [[VTFrameProcessorFrame alloc] initWithBuffer:dst presentationTimeStamp:destinationPTS] : nil;
                    if (!frame) {
                        if (dst) CVPixelBufferRelease(dst);
                        built = NO;
                        break;
                    }
                    [destinations addObject:frame];
                    [owned addObject:[[SPOwnedPixelBuffer alloc] initWithBufferNoCopy:dst]];
                }
                VTLowLatencyFrameInterpolationParameters *params = built
                    ? [[VTLowLatencyFrameInterpolationParameters alloc] initWithSourceFrame:frameB
                                                                               previousFrame:frameA
                                                                          interpolationPhase:phaseCopy
                                                                           destinationFrames:destinations]
                    : nil;
                if (!params) {
                    result(nil, SPLLError(10, @"低延迟参数创建失败"));
                    return;
                }
                auto once=std::make_shared<std::atomic<bool>>(false);
                [processor processWithParameters:params completionHandler:^(id<VTFrameProcessorParameters>, NSError *error) {
                    if (!once->exchange(true)) result(owned,error);
                }];
            };
            if (!plan || !plan->enabled || (plan->midpoint && !left) ||
                (requested.count==1 && requested.firstObject.doubleValue==.5)) {
                process(native,finish);
                return;
            }
            // Same two VT-ready inputs, one midpoint and a common field.
            // An incomplete render gets exactly one direct attempt. Never
            // resubmit an old pair to a new session or its adaptation cache.
            __block SPOwnedPixelBuffer *early=nil;
            Result ready=^(NSArray<SPOwnedPixelBuffer *> *middle, NSError *error) {
                dispatch_async(self->_queue, ^{
                    if (seen!=self->_epoch) { finish(nil,nil); return; }
                    NSArray<SPOwnedPixelBuffer *> *frames=nil;
                    if (!error && middle.count==1 && plan->enabled) {
                        frames=plan->motion->render(left ? left.buffer : adaptedA,middle.firstObject,
                            right ? right.buffer : adaptedB,early ? @[@.5,@.75] : requested,plan->outputs,
                            left ? SPFileMotionGuide::Midpoint::fittedGame : SPFileMotionGuide::Midpoint::native);
                        if (early && frames.count==2) frames=@[early,frames[0],frames[1]];
                    }
                    if (frames.count==requested.count) {
                        ++plan->pairs;
                        finish(frames,nil);
                    } else if (seen==self->_epoch) {
                        plan->enabled=false;
                        process(native,finish);
                    } else finish(nil,nil);
                });
            };
            if (!left) {
                process(@[@.5],ready);
            } else if (![plan->midpoint submitPrevious:adaptedA current:adaptedB
                previousPTS:previousPTS currentPTS:currentPTS phases:@[@.5] token:token
                completion:^(uint64_t, NSArray<SPOwnedPixelBuffer *> *middle, double, NSError *error) {
                    ready(middle,error);
                }]) {
                plan->enabled=false;
                process(native,finish);
            } else if (firstQuarter && [requested isEqualToArray:@[@.25,@.5,@.75]]) {
                // The midpoint runs on its own VT queue. Its callback joins
                // this serial queue after the early pass releases the field.
                early=plan->motion->firstQuarter(left.buffer,right.buffer,plan->outputs);
                if (early && seen==self->_epoch) firstQuarter(early);
            }
            return;
        }
        finish(nil, SPLLError(8, @"Apple 低延迟插帧需要 macOS 26"));
    });
    return YES;
}

- (void)resetPictureTracking {
    [_doubleRate resetPictureTracking];
    [_quadRate resetPictureTracking];
    _bars.resetPictureTracking();
    _pictureInputs.reset();
    auto session=_activePicture ?: self;
    session->_liveInput=nil;
    @synchronized(self) {
        _preparingArea={};
        [_readyPicture invalidate]; _readyPicture=nil;
    }
}

- (void)invalidate {
    _liveGuide.reset();
    _fitGameMidpoint = NO;
    [_doubleRate invalidate]; _doubleRate = nil;
    [_quadRate invalidate]; _quadRate = nil;
    @synchronized(self) {
        ++_epoch;
        _switchingPicture=NO;
        [_readyPicture invalidate]; _readyPicture=nil;
        [_activePicture invalidate]; _activePicture=nil;
    }
    [self clearFileInput];
    _liveReuseCount=0;
    _priorGuidePairs=0;
    _liveSRInput=NO;
    _liveOutput=0;
    _bars={};
    _pictureInputs.reset();
    [self releaseProcessor];
}

- (void)releaseProcessor {
    VTFrameProcessor *processor = _processor;
    _processor = nil;
    _liveInput = nil;
    _config = nil;
    _inputPool = nil;
    _phasePool = nil;
    _restorePool = nil;
    if (!processor) return;
    // VT can crash when a session ends before its frames come back, also after a check timed out.
    // A guided pair may still need its direct retry on the old processor.
    dispatch_group_notify(_jobs,_queue, ^{ [processor endSession]; });
}

+ (NSDictionary<NSString *, id> *)measureEngine:(SPLowLatencyEngine *)engine
                                         phases:(NSArray<NSNumber *> *)phases
                                       expected:(NSArray<NSNumber *> *)expected
                                          width:(int)width
                                           barA:(int)centerA
                                           barB:(int)centerB
                                      unchecked:(BOOL)unchecked {
    CVPixelBufferRef a = SPLLCreate((size_t)width, (size_t)engine.height, kCVPixelFormatType_32BGRA);
    CVPixelBufferRef b = SPLLCreate((size_t)width, (size_t)engine.height, kCVPixelFormatType_32BGRA);
    if (!a || !b) {
        if (a) CVPixelBufferRelease(a);
        if (b) CVPixelBufferRelease(b);
        return @{@"ok": @NO, @"reason": @"buffer"};
    }
    SPLLPaintChecker(a, centerA);
    SPLLPaintChecker(b, centerB);
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block NSArray<SPOwnedPixelBuffer *> *outputs = nil;
    __block NSError *error = nil;
    __block double latency = 0;
    BOOL submitted = unchecked
        ? [engine submitUncheckedPrevious:a current:b previousPTS:CMTimeMake(0, 30) currentPTS:CMTimeMake(1, 30) previousIdentity:0 currentIdentity:0 phases:phases token:1 firstQuarter:nil completion:^(uint64_t token, NSArray<SPOwnedPixelBuffer *> *frames, double seconds, NSError *callError) {
        (void)token;
        outputs = frames;
        error = callError;
        latency = seconds;
        dispatch_semaphore_signal(done);
    }]
        : [engine submitPrevious:a current:b phases:phases token:1 completion:^(uint64_t token, NSArray<SPOwnedPixelBuffer *> *frames, double seconds, NSError *callError) {
        (void)token;
        outputs = frames;
        error = callError;
        latency = seconds;
        dispatch_semaphore_signal(done);
    }];
    if (!submitted) {
        CVPixelBufferRelease(a);
        CVPixelBufferRelease(b);
        return @{@"ok": @NO, @"reason": @"submit"};
    }
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    CVPixelBufferRelease(a);
    CVPixelBufferRelease(b);
    NSMutableArray *centers = [NSMutableArray array];
    NSMutableArray *maxLumas = [NSMutableArray array];
    BOOL positions = outputs.count == expected.count && error == nil;
    for (NSUInteger i = 0; i < outputs.count; ++i) {
        CVPixelBufferRef raw = outputs[i].buffer;
        CVPixelBufferRef bgra = raw;
        BOOL releaseCopy = NO;
        if (CVPixelBufferGetPixelFormatType(raw) != kCVPixelFormatType_32BGRA) {
            bgra = SPLLCreate(CVPixelBufferGetWidth(raw), CVPixelBufferGetHeight(raw), kCVPixelFormatType_32BGRA);
            VTPixelTransferSessionRef transfer = NULL;
            if (bgra && VTPixelTransferSessionCreate(kCFAllocatorDefault, &transfer) == noErr) {
                VTPixelTransferSessionTransferImage(transfer, raw, bgra);
            }
            if (transfer) CFRelease(transfer);
            releaseCopy = YES;
        }
        double center = bgra ? SPLLCenter(bgra) : -1;
        [maxLumas addObject:@(bgra ? SPLLMaxLuma(bgra) : -1)];
        if (releaseCopy && bgra) CVPixelBufferRelease(bgra);
        [centers addObject:@(center)];
        double want = expected[i].doubleValue;
        int outW = (int)CVPixelBufferGetWidth(raw);
        int outH = (int)CVPixelBufferGetHeight(raw);
        double tolerance = abs(centerB - centerA) <= 32 ? 4.0 : 12.0;
        if (outW != width || outH != engine.height || fabs(center - want) > tolerance) positions = NO;
    }
    return @{
        @"ok": @(positions),
        @"error": error.localizedDescription ?: @"",
        @"errorCode": @(error.code),
        @"errorInfo": error.userInfo.description ?: @"",
        @"latencySec": @(latency),
        @"centers": centers,
        @"expected": expected,
        @"outputCount": @(outputs.count),
        @"maxLuma": maxLumas,
        @"sourceFormat": @(engine->_sourceFormat),
        @"destinationFormat": @(engine->_destFormat),
    };
}

+ (NSDictionary<NSString *, id> *)measureFixture {
    NSDictionary *env = NSProcessInfo.processInfo.environment;
    NSString *pathA = env[@"ODF_PHASE_FIXTURE_A"];
    NSString *pathB = env[@"ODF_PHASE_FIXTURE_B"];
    NSString *pathMid = env[@"ODF_PHASE_FIXTURE_MID"];
    if (!pathA.length || !pathB.length || !pathMid.length) return @{@"provided": @NO};
    CVPixelBufferRef a = SPLLReadFixture(pathA), b = SPLLReadFixture(pathB), gt = SPLLReadFixture(pathMid);
    if (!a || !b || !gt || CVPixelBufferGetWidth(a) != CVPixelBufferGetWidth(b) ||
        CVPixelBufferGetHeight(a) != CVPixelBufferGetHeight(b) || CVPixelBufferGetWidth(a) != CVPixelBufferGetWidth(gt) ||
        CVPixelBufferGetHeight(a) != CVPixelBufferGetHeight(gt)) {
        if (a) CVPixelBufferRelease(a); if (b) CVPixelBufferRelease(b); if (gt) CVPixelBufferRelease(gt);
        return @{@"provided": @YES, @"processed": @NO, @"error": @"fixture decode or dimensions"};
    }
    int width = (int)CVPixelBufferGetWidth(a), height = (int)CVPixelBufferGetHeight(a);
    SPLowLatencyEngine *engine = [[SPLowLatencyEngine alloc] init];
    NSError *prepareError = nil;
    if (![engine prepareWidth:width height:height frames:1 error:&prepareError]) {
        CVPixelBufferRelease(a); CVPixelBufferRelease(b); CVPixelBufferRelease(gt);
        return @{@"provided": @YES, @"processed": @NO, @"error": prepareError.localizedDescription ?: @"prepare"};
    }
    __block NSArray<SPOwnedPixelBuffer *> *outputs = nil;
    __block NSError *runError = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    BOOL submitted = [engine submitPrevious:a current:b previousPTS:CMTimeMake(0, 60) currentPTS:CMTimeMake(2, 60) phases:@[@0.5f] token:1
        completion:^(uint64_t token, NSArray<SPOwnedPixelBuffer *> *frames, double seconds, NSError *error) {
            (void)token; (void)seconds; outputs = frames; runError = error; dispatch_semaphore_signal(done);
        }];
    if (submitted) dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    CVPixelBufferRef raw = outputs.firstObject.buffer;
    CVPixelBufferRef rgb = NULL;
    if (raw) {
        rgb = SPLLCreate(CVPixelBufferGetWidth(raw), CVPixelBufferGetHeight(raw), kCVPixelFormatType_32BGRA);
        VTPixelTransferSessionRef transfer = NULL;
        if (!rgb || VTPixelTransferSessionCreate(kCFAllocatorDefault, &transfer) != noErr ||
            VTPixelTransferSessionTransferImage(transfer, raw, rgb) != noErr) {
            if (rgb) CVPixelBufferRelease(rgb); rgb = NULL;
        }
        if (transfer) CFRelease(transfer);
    }
    double modelMAE = SPLLFixtureMAE(rgb, gt), sourceMAE = SPLLFixtureMAE(a, gt);
    if (rgb) CVPixelBufferRelease(rgb);
    CVPixelBufferRelease(a); CVPixelBufferRelease(b); CVPixelBufferRelease(gt);
    [engine invalidate];
    return @{@"provided": @YES, @"processed": @(submitted && runError == nil && modelMAE >= 0),
             @"width": @(width), @"height": @(height), @"phase": @0.5,
             @"inputIntervalSeconds": @(2.0 / 60.0), @"outputCount": @(outputs.count), @"modelMAE": @(modelMAE), @"sourceMAE": @(sourceMAE),
             @"colorSpace": @"ITU-R BT.709, RGB components; every second pixel",
             @"error": runError.localizedDescription ?: @""};
}

+ (NSDictionary<NSString *, id> *)probePhases {
    BOOL half = [self supportsPhaseNumerator:1 denominator:2 frames:1 outFloat:NULL];
    BOOL quarter = [self supportsPhaseNumerator:1 denominator:4 frames:2 outFloat:NULL];
    BOOL threeQuarter = [self supportsPhaseNumerator:3 denominator:4 frames:2 outFloat:NULL];
    BOOL thirdRejected = ![self supportsPhaseNumerator:1 denominator:3 frames:2 outFloat:NULL];
    BOOL onePointRejectsQuarter = ![self supportsPhaseNumerator:1 denominator:4 frames:1 outFloat:NULL];
    if (![self isSupported]) {
        return @{
            @"ok": @NO,
            @"supported": @NO,
            @"reason": @"Apple 低延迟插帧在这台系统上不可用",
            @"thirdRejected": @(thirdRejected),
            @"onePointRejectsQuarter": @(onePointRejectsQuarter),
        };
    }
    SPLowLatencyEngine *engine = [[SPLowLatencyEngine alloc] init];
    NSError *error = nil;
    if (![engine prepareWidth:640 height:360 frames:2 error:&error]) {
        return @{@"ok": @NO, @"supported": @YES, @"reason": error.localizedDescription ?: @"prepare", @"thirdRejected": @(thirdRejected)};
    }
    // Keep the large-motion checker below as a stress sample, and measure a
    // separate 24 px displacement on a fresh processor for comparison.
    SPLowLatencyEngine *smallEngine = [[SPLowLatencyEngine alloc] init];
    NSError *smallError = nil;
    NSDictionary *smallMotion = @{@"ok": @NO};
    if ([smallEngine prepareWidth:640 height:360 frames:2 error:&smallError]) {
        smallMotion = [self measureEngine:smallEngine phases:@[@0.25f, @0.5f, @0.75f]
                                 expected:@[@314, @320, @326] width:640 barA:308 barB:332 unchecked:NO];
        [smallEngine invalidate];
    } else {
        smallMotion = @{@"ok": @NO, @"error": smallError.localizedDescription ?: @"prepare"};
    }
    const int centerA = 240;
    const int centerB = 400;
    auto expect = ^(float phase) {
        return @((double)centerA * (1.0 - phase) + (double)centerB * phase);
    };
    SPLowLatencyEngine *one = [[SPLowLatencyEngine alloc] init];
    NSError *oneError = nil;
    NSDictionary *frames1 = @{@"ok": @NO};
    if ([one prepareWidth:640 height:360 frames:1 error:&oneError]) {
        frames1 = [self measureEngine:one phases:@[@0.5f] expected:@[expect(0.5f)] width:640 barA:centerA barB:centerB unchecked:NO];
        [one invalidate];
    } else {
        frames1 = @{@"ok": @NO, @"error": oneError.localizedDescription ?: @"prepare"};
    }
    NSDictionary *dyadic = [self measureEngine:engine
                                        phases:@[@0.25f, @0.5f, @0.75f]
                                      expected:@[expect(0.25f), expect(0.5f), expect(0.75f)]
                                         width:640
                                          barA:centerA
                                          barB:centerB
                                     unchecked:NO];
    NSDictionary *onlyHalf = [self measureEngine:engine
                                         phases:@[@0.5f]
                                       expected:@[expect(0.5f)]
                                          width:640
                                           barA:centerA
                                           barB:centerB
                                      unchecked:NO];
    NSDictionary *third = [self measureEngine:engine
                                              phases:@[@(1.0f / 3.0f), @(2.0f / 3.0f)]
                                            expected:@[expect(1.0f / 3.0f), expect(2.0f / 3.0f)]
                                               width:640
                                                barA:centerA
                                                barB:centerB
                                           unchecked:YES];
    CVPixelBufferRef junkA = SPLLCreate(640, 360, kCVPixelFormatType_32BGRA);
    CVPixelBufferRef junkB = SPLLCreate(640, 360, kCVPixelFormatType_32BGRA);
    BOOL thirdSubmitted = [engine submitPrevious:junkA
                                        current:junkB
                                         phases:@[@(1.0f / 3.0f)]
                                          token:9
                                     completion:^(uint64_t token, NSArray<SPOwnedPixelBuffer *> *outputs, double latency, NSError *callError) {
        (void)token; (void)outputs; (void)latency; (void)callError;
    }];
    BOOL samePTSSubmitted = [engine submitPrevious:junkA current:junkB
        previousPTS:CMTimeMake(1, 30) currentPTS:CMTimeMake(1, 30) phases:@[@0.5f] token:10
        completion:^(uint64_t token, NSArray<SPOwnedPixelBuffer *> *outputs, double latency, NSError *callError) {
            (void)token; (void)outputs; (void)latency; (void)callError;
        }];
    CVPixelBufferRelease(junkA);
    CVPixelBufferRelease(junkB);
    [engine invalidate];
    BOOL ok = half && quarter && threeQuarter && thirdRejected && onePointRejectsQuarter && [dyadic[@"ok"] boolValue] && !thirdSubmitted && !samePTSSubmitted;
    return @{
        @"ok": @(ok),
        @"supported": @YES,
        @"modelID": engine.modelID ?: @"",
        @"frames": @(engine.frames),
        @"thirdRejectedByContract": @(thirdRejected),
        @"onePointRejectsQuarter": @(onePointRejectsQuarter),
        @"productRejectedThirdSubmit": @(!thirdSubmitted),
        @"duplicatePTSRejected": @(!samePTSSubmitted),
        @"frames1": frames1,
        @"smallMotion24px": smallMotion,
        @"realFixture": [self measureFixture],
        @"dyadic": dyadic,
        @"onlyHalf": onlyHalf,
        @"experimentalThird": third,
        @"thirdDeclaredSupported": @NO,
    };
}

@end
