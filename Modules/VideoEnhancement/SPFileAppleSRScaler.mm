#import "SPFileAppleSRScaler.h"
#import "SPFileColorTransfer.h"
#import "SPAppleLowLatencySR.h"
#import <VideoToolbox/VideoToolbox.h>
#import <VideoToolbox/VTFrameProcessor_LowLatencyFrameInterpolation.h>
#import <VideoToolbox/VTFrameProcessor_LowLatencySuperResolutionScaler.h>
#import <cmath>
#include <atomic>
#import "SPFileOutputPool.hpp"

static NSError *SPFileSRError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"OpenDuckFrame.FileAppleSR" code:code userInfo:@{NSLocalizedDescriptionKey:message}];
}

@implementation SPFileAppleSRScaler {
    SPAppleLowLatencySR *_engine;
    NSDictionary<NSString *, NSNumber *> *_submissionDiagnostics;
    VTPixelTransferSessionRef _outputTransfer;
    int _sourceWidth, _sourceHeight, _outputWidth, _outputHeight;
    SPFileOutputPool _fileOutputPool;
    std::atomic<bool> _busy;
    std::atomic<uint64_t> _submittedPictures, _processingMicros, _failedPictures;
}

// Select the same automatic sizes for a hint and for real preparation.
// Only real preparation can measure and admit the full-size candidate.
static NSSize SPFullFileOutput(int width, int height, NSSize full, NSSize capped) {
    if (width > 1920 || height > 1080 || full.width != width || full.height != height ||
        NSEqualSizes(full, capped)) return NSZeroSize;
    return [SPAppleLowLatencySR automaticOutputForWidth:(int)full.width height:(int)full.height];
}

// Both startSession calls can spend seconds loading models for an unseen size.
// Warm only one of two identical halves. Do not keep a session or pass video
// to it, and never treat success as evidence of real-time capacity.
+ (void)warmAutomaticWidth:(int)width height:(int)height picturesPerSecond:(double)rate
     besideFrameGeneration:(BOOL)generating current:(BOOL (^)(void))current {
    if (@available(macOS 26.0, *)) {
        if (!current() || !SPAppleLowLatencySR.isSupported) return;
        NSSize input = [SPAppleLowLatencySR inputSizeForWidth:width height:height preset:720];
        const NSSize full = [SPAppleLowLatencySR inputSizeForWidth:width height:height preset:0];
        NSSize output = SPFullFileOutput(width, height, full, input);
        if (std::isfinite(rate) && output.width > width) input = full;
        else output = [SPAppleLowLatencySR automaticOutputForWidth:(int)input.width height:(int)input.height];
        if (input.width == width && input.height == height && (output.width > width || output.height > height) && current()) {
            const float factor = (float)(output.width / input.width);
            const int session = [SPAppleLowLatencySR sessionWidthForWidth:(int)input.width height:(int)input.height scale:factor];
            if (session > 0) {
                VTLowLatencySuperResolutionScalerConfiguration *sr = [[VTLowLatencySuperResolutionScalerConfiguration alloc]
                    initWithFrameWidth:session frameHeight:(int)input.height scaleFactor:factor];
                VTFrameProcessor *scaler = [VTFrameProcessor new];
                if (sr && [scaler startSessionWithConfiguration:sr error:nil]) [scaler endSession];
            }
        }
        if (!generating || !current() || !VTLowLatencyFrameInterpolationConfiguration.isSupported) return;
        if (@available(macOS 27.0, *)) {
            const NSInteger side = [VTLowLatencyFrameInterpolationConfiguration maximumDimensionForSpatialScaleFactor:1];
            const NSInteger pixels = [VTLowLatencyFrameInterpolationConfiguration maximumPixelCountForSpatialScaleFactor:1];
            if ((side > 0 && MAX(width, height) > side) || (pixels > 0 && (int64_t)width * height > pixels)) return;
        }
        VTLowLatencyFrameInterpolationConfiguration *fg = [[VTLowLatencyFrameInterpolationConfiguration alloc]
            initWithFrameWidth:width frameHeight:height numberOfInterpolatedFrames:1];
        VTFrameProcessor *generator = [VTFrameProcessor new];
        if (fg && [generator startSessionWithConfiguration:fg error:nil]) [generator endSession];
    }
}

- (instancetype)initWithSourceWidth:(int)sourceWidth sourceHeight:(int)sourceHeight outputWidth:(int)outputWidth outputHeight:(int)outputHeight error:(NSError **)error {
    return [self initWithSourceWidth:sourceWidth sourceHeight:sourceHeight outputWidth:outputWidth outputHeight:outputHeight variant:@"none" error:error];
}

- (instancetype)initWithSourceWidth:(int)sourceWidth sourceHeight:(int)sourceHeight outputWidth:(int)outputWidth outputHeight:(int)outputHeight variant:(NSString *)variant error:(NSError **)error {
    return [self initWithSourceWidth:sourceWidth sourceHeight:sourceHeight outputWidth:outputWidth outputHeight:outputHeight variant:variant picturesPerSecond:0 besideFrameGeneration:NO onTiming:nil error:error];
}

- (instancetype)initWithSourceWidth:(int)sourceWidth sourceHeight:(int)sourceHeight outputWidth:(int)outputWidth outputHeight:(int)outputHeight variant:(NSString *)variant picturesPerSecond:(double)rate besideFrameGeneration:(BOOL)generating onTiming:(void (^)(BOOL))onTiming error:(NSError **)error {
    return [self initWithSourceWidth:sourceWidth sourceHeight:sourceHeight outputWidth:outputWidth outputHeight:outputHeight
                             variant:variant picturesPerSecond:rate sourceFPS:0 besideFrameGeneration:generating
                            onTiming:onTiming error:error];
}

- (instancetype)initWithSourceWidth:(int)sourceWidth sourceHeight:(int)sourceHeight outputWidth:(int)outputWidth outputHeight:(int)outputHeight variant:(NSString *)variant picturesPerSecond:(double)rate sourceFPS:(double)sourceFPS onTiming:(void (^)(BOOL))onTiming error:(NSError **)error {
    return [self initWithSourceWidth:sourceWidth sourceHeight:sourceHeight outputWidth:outputWidth outputHeight:outputHeight
                             variant:variant picturesPerSecond:rate sourceFPS:sourceFPS besideFrameGeneration:rate > sourceFPS
                            onTiming:onTiming error:error];
}

- (instancetype)initWithSourceWidth:(int)sourceWidth sourceHeight:(int)sourceHeight outputWidth:(int)outputWidth outputHeight:(int)outputHeight variant:(NSString *)variant picturesPerSecond:(double)rate sourceFPS:(double)sourceFPS besideFrameGeneration:(BOOL)generating onTiming:(void (^)(BOOL))onTiming error:(NSError **)error {
    if (!(self = [super init])) return nil;
    _busy.store(false);
    _submittedPictures.store(0); _processingMicros.store(0); _failedPictures.store(0);
    void (^configure)(SPAppleLowLatencySR *) = ^(SPAppleLowLatencySR *engine) {
        engine.besideFrameGeneration = generating;
        engine.onTiming = onTiming;
        if (generating && sourceFPS > 0) {
            engine.fileInputRate = sourceFPS;
            engine.fileOutputRate = rate;
        }
    };
    BOOL automatic = outputWidth == 0 && outputHeight == 0;
    BOOL efficient = automatic && [variant isEqualToString:@"efficient"];
    NSSize input = automatic ? [SPAppleLowLatencySR inputSizeForWidth:sourceWidth height:sourceHeight preset:(efficient ? 480 : 720)] : NSMakeSize(sourceWidth, sourceHeight);
    if (automatic) {
        NSSize output = efficient
            ? [SPAppleLowLatencySR efficientOutputForWidth:(int)input.width height:(int)input.height]
            : [SPAppleLowLatencySR automaticOutputForWidth:(int)input.width height:(int)input.height];
        // 720p would reduce this source first. The halves keep all of it when this Mac is fast enough.
        const NSSize full = [SPAppleLowLatencySR inputSizeForWidth:sourceWidth height:sourceHeight preset:0];
        if (!efficient && rate > 0) {
            const NSSize larger = SPFullFileOutput(sourceWidth, sourceHeight, full, input);
            const BOOL canEnlarge = larger.width > sourceWidth;
            SPAppleLowLatencySR *engine = canEnlarge && std::isfinite(rate) ? [[SPAppleLowLatencySR alloc] init] : nil;
            configure(engine);
            if (engine && [engine prepareWidth:(int)full.width height:(int)full.height scale:(float)(larger.width / full.width) error:nil]) {
                _submissionDiagnostics = engine.fileTimingDiagnostics;
                _tooSlow = ![engine keepsUpWith:rate ahead:YES];
                if (_tooSlow) [engine invalidate];
                else { _engine = engine; input = full; output = larger; }
            } else _tooSlow = canEnlarge;
        }
        // Preserve the decoded image if the full candidate was not admitted.
        // A 900p source shrunk to 720p and enlarged to 1080p loses texture.
        if (!efficient && (input.width < sourceWidth || input.height < sourceHeight))
            output = NSMakeSize(sourceWidth, sourceHeight);
        outputWidth = (int)output.width; outputHeight = (int)output.height;
    }
    // Taking over from the animation model, before macOS 26 the picture keeps its size instead of failing.
    const BOOL missing = automatic && [variant isEqualToString:@"optional"] && !SPAppleLowLatencySR.isSupported;
    if (missing) { outputWidth = sourceWidth; outputHeight = sourceHeight; }
    if (sourceWidth < 2 || sourceHeight < 2 || outputWidth < 2 || outputHeight < 2 || (outputWidth & 1) || (outputHeight & 1) ||
        outputWidth > 3840 || outputHeight > 2160) {
        if (error) *error = SPFileSRError(1, @"苹果实时超分不支持当前视频尺寸或倍率。"); return nil;
    }
    // Compare the runtime-selected output, not the capped inference input.
    // Equal-size inference would discard native detail without adding pixels.
    if (missing || (automatic && !efficient && outputWidth <= sourceWidth && outputHeight <= sourceHeight)) {
        _usesNativePassthrough = YES;
        _outputWidth = _sourceWidth = sourceWidth;
        _outputHeight = _sourceHeight = sourceHeight;
        return self;
    }
    double x = (double)outputWidth/input.width, y = (double)outputHeight/input.height;
    if (std::fabs(x-y) > 0.0001) { if (error) *error=SPFileSRError(2,@"Apple 超分需要保持来源宽高比。 "); return nil; }
    const BOOL prepared = _engine != nil;
    if (!prepared) _engine = [[SPAppleLowLatencySR alloc] init];
    if (!prepared) configure(_engine);
    _engine.allowsInputResize = (int)input.width != sourceWidth || (int)input.height != sourceHeight;
    if (!prepared && ![_engine prepareWidth:(int)input.width height:(int)input.height scale:(float)x error:error]) return nil;
    if (!_submissionDiagnostics) _submissionDiagnostics = _engine.fileTimingDiagnostics;
    // Only a size set by hand still gets here with halves that are too slow.
    if (rate > 0 && ![_engine keepsUpWith:rate ahead:YES]) {
        [_engine invalidate]; if (error) *error = SPFileSRError(1, @"苹果实时超分不支持当前视频尺寸或倍率。"); return nil;
    }
    if (VTPixelTransferSessionCreate(kCFAllocatorDefault, &_outputTransfer) != noErr || !_outputTransfer) {
        [_engine invalidate]; if (error) *error=SPFileSRError(3,@"无法准备文件超分输出格式转换。 "); return nil;
    }
    _sourceWidth=sourceWidth; _sourceHeight=sourceHeight; _outputWidth=outputWidth; _outputHeight=outputHeight;
    return self;
}
- (NSDictionary<NSString *, NSNumber *> *)submissionDiagnostics {
    if (!_submissionDiagnostics) return @{};
    NSMutableDictionary *snapshot = [_submissionDiagnostics mutableCopy];
    snapshot[@"tooSlow"] = @(_tooSlow);
    snapshot[@"nativePassthrough"] = @(_usesNativePassthrough);
    return snapshot;
}
- (void)dealloc { [_engine invalidate]; if (_outputTransfer) CFRelease(_outputTransfer); }
- (uint64_t)submittedPictures { return _submittedPictures.load(); }
- (uint64_t)processingMicros { return _processingMicros.load(); }
- (uint64_t)failedPictures { return _failedPictures.load(); }
- (int)outputWidth { return _outputWidth; }
- (int)outputHeight { return _outputHeight; }
- (BOOL)submit:(CVPixelBufferRef)source completion:(void (^)(CVPixelBufferRef, NSError *))completion {
    return [self submit:source ptsUs:INT64_MIN completion:completion];
}
- (BOOL)submit:(CVPixelBufferRef)source ptsUs:(int64_t)ptsUs completion:(void (^)(CVPixelBufferRef, NSError *))completion {
    if (!source || !completion) return NO;
    const uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    void (^finish)(CVPixelBufferRef, NSError *) = ^(CVPixelBufferRef image, NSError *problem) {
        self->_processingMicros.fetch_add((clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) / NSEC_PER_USEC);
        if (!image || problem) self->_failedPictures.fetch_add(1);
        self->_submittedPictures.fetch_add(1);
        completion(image, problem);
    };
    OSType format=CVPixelBufferGetPixelFormatType(source);
    CGRect clean=CVImageBufferGetCleanRect(source);
    CGRect whole=CGRectMake(0,0,CVPixelBufferGetWidth(source),CVPixelBufferGetHeight(source));
    CFTypeRef transfer=CVBufferCopyAttachment(source,kCVImageBufferTransferFunctionKey,NULL);
    BOOL hdr=transfer && (CFEqual(transfer,kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ) || CFEqual(transfer,kCVImageBufferTransferFunction_ITU_R_2100_HLG));
    if (transfer) CFRelease(transfer);
    if (ptsUs==INT64_MIN || hdr || CVPixelBufferGetWidth(source)!=(size_t)_sourceWidth || CVPixelBufferGetHeight(source)!=(size_t)_sourceHeight || !CGRectEqualToRect(clean,whole) ||
        (format!=kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange && format!=kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)) {
        finish(NULL,SPFileSRError(4,@"文件 Apple 超分需要完整的 SDR 8 位 NV12 视频帧及有效时间戳。")); return YES;
    }
    if (_usesNativePassthrough) {
        // The renderer consumes a +1 reference even when it is the very same
        // decoded or interpolated surface. No pixel conversion or GPU wait.
        completion(CVPixelBufferRetain(source), nil);
        return YES;
    }
    // Preserve the source range and colorimetry for VT output conversion.
    if (_busy.exchange(true)) return NO;
    if (!SPConfigureFileColorTransfer(_outputTransfer,source,YES)) {
        _busy.store(false); finish(NULL,SPFileSRError(7,@"无法确定或设置文件的色彩矩阵。"));return YES;
    }
    CVPixelBufferRetain(source);
    BOOL submitted=[_engine submitSource:source pts:CMTimeMake(ptsUs,1000000) token:0 completion:^(uint64_t token, CVPixelBufferRef output, double elapsed, NSError *failure) {
        (void)token; (void)elapsed;
        if (!output || failure) { if (output) CVPixelBufferRelease(output); CVPixelBufferRelease(source); self->_busy.store(false); finish(NULL,failure ?: SPFileSRError(5,@"文件 Apple 超分失败。")); return; }
        // The SR destination is an owned, Metal-compatible surface with the
        // source color tags and the new geometry. Hand off its retain directly
        // when the renderer needs no range or format conversion.
        if (CVPixelBufferGetPixelFormatType(output) == format && CVPixelBufferGetIOSurface(output) &&
            CVPixelBufferGetWidth(output) == (size_t)self->_outputWidth &&
            CVPixelBufferGetHeight(output) == (size_t)self->_outputHeight) {
            CVPixelBufferRelease(source);
            self->_busy.store(false);
            finish(output, nil);
            return;
        }
        CVPixelBufferRef nv12 = self->_fileOutputPool.create(source, self->_outputWidth, self->_outputHeight);
        OSStatus converted=nv12 ? VTPixelTransferSessionTransferImage(self->_outputTransfer,output,nv12) : -1;
        CVPixelBufferRelease(output);
        if (converted!=noErr) { if (nv12) CVPixelBufferRelease(nv12); CVPixelBufferRelease(source); self->_busy.store(false); finish(NULL,SPFileSRError(6,@"文件 Apple 超分输出格式转换失败。")); return; }
        CVPixelBufferRelease(source); self->_busy.store(false); finish(nv12,nil);
    }];
    if (!submitted) { CVPixelBufferRelease(source); _busy.store(false); }
    return submitted;
}
@end
