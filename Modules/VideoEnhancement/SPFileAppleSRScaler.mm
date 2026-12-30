#import "SPFileAppleSRScaler.h"
#import "SPFileColorTransfer.h"
#import "SPAppleLowLatencySR.h"
#import <VideoToolbox/VideoToolbox.h>
#import <VideoToolbox/VTFrameProcessor_LowLatencyFrameInterpolation.h>
#import <VideoToolbox/VTFrameProcessor_LowLatencySuperResolutionScaler.h>
#import <cmath>
#include <atomic>
#import "SPFileOutputPool.hpp"
#include "SPFileSDRInput.hpp"
#include "SPMotionFrameCompatibility.hpp"
#include "ShaderSource.h"
#include <array>
#include <algorithm>

static NSError *SPFileSRError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"OpenDuckFrame.FileAppleSR" code:code userInfo:@{NSLocalizedDescriptionKey:message}];
}

@implementation SPFileAppleSRScaler {
    SPAppleLowLatencySR *_engine;
    NSDictionary<NSString *, NSNumber *> *_submissionDiagnostics;
    VTPixelTransferSessionRef _outputTransfer;
    int _sourceWidth, _sourceHeight, _outputWidth, _outputHeight;
    SPFileOutputPool _fileOutputPool, _precisionPool, _uploadPool;
    sp::FileSDRInput _workingInput;
    id<MTLCommandQueue> _precisionQueue;
    id<MTLComputePipelineState> _precision;
    CVMetalTextureCacheRef _precisionCache;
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
        if (!current()) return;
        if (!SPAppleLowLatencySR.isSupported) {
            if (generating) [self warmInterpolationWidth:width height:height current:current];
            return;
        }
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
        if (generating) [self warmInterpolationWidth:width height:height current:current];
    }
}

+ (void)warmInterpolationWidth:(int)width height:(int)height current:(BOOL (^)(void))current {
    if (@available(macOS 26.0, *)) {
        if (!current() || !VTLowLatencyFrameInterpolationConfiguration.isSupported) return;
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
                             variant:variant picturesPerSecond:rate sourceFPS:0 sourceFormat:0 besideFrameGeneration:generating
                            onTiming:onTiming error:error];
}

- (instancetype)initWithSourceWidth:(int)sourceWidth sourceHeight:(int)sourceHeight outputWidth:(int)outputWidth outputHeight:(int)outputHeight variant:(NSString *)variant picturesPerSecond:(double)rate sourceFPS:(double)sourceFPS onTiming:(void (^)(BOOL))onTiming error:(NSError **)error {
    return [self initWithSourceWidth:sourceWidth sourceHeight:sourceHeight outputWidth:outputWidth outputHeight:outputHeight
                             variant:variant picturesPerSecond:rate sourceFPS:sourceFPS sourceFormat:0 besideFrameGeneration:rate > sourceFPS
                            onTiming:onTiming error:error];
}

- (instancetype)initWithSourceWidth:(int)sourceWidth sourceHeight:(int)sourceHeight outputWidth:(int)outputWidth outputHeight:(int)outputHeight variant:(NSString *)variant picturesPerSecond:(double)rate sourceFPS:(double)sourceFPS sourceFormat:(OSType)sourceFormat onTiming:(void (^)(BOOL))onTiming error:(NSError **)error {
    return [self initWithSourceWidth:sourceWidth sourceHeight:sourceHeight outputWidth:outputWidth outputHeight:outputHeight
                             variant:variant picturesPerSecond:rate sourceFPS:sourceFPS sourceFormat:sourceFormat
               besideFrameGeneration:rate > sourceFPS onTiming:onTiming error:error];
}

// Use tagged synthetic P010, not the movie, for the timed adapter path.
static CVPixelBufferRef SPFileSRTrial(OSType format, int width, int height) {
    SPFileOutputPool pool;
    CVPixelBufferRef frame = pool.createRaw(format,width,height);
    if (!frame) return nullptr;
    if (CVPixelBufferLockBaseAddress(frame,0) != kCVReturnSuccess) {
        CVPixelBufferRelease(frame); return nullptr;
    }
    for (int plane : {0,1}) {
        auto *row = static_cast<uint16_t *>(CVPixelBufferGetBaseAddressOfPlane(frame, plane));
        for (int y=0; y<(height>>plane); ++y) {
            std::fill_n(row, width, uint16_t((plane ? 512 : 129) << 6));
            if (!plane) std::fill_n(row + width/3, width/12, uint16_t(835 << 6));
            row += CVPixelBufferGetBytesPerRowOfPlane(frame,plane)/2;
        }
    }
    CVPixelBufferUnlockBaseAddress(frame,0);
    CVBufferSetAttachment(frame,kCVImageBufferColorPrimariesKey,kCVImageBufferColorPrimaries_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(frame,kCVImageBufferTransferFunctionKey,kCVImageBufferTransferFunction_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(frame,kCVImageBufferYCbCrMatrixKey,kCVImageBufferYCbCrMatrix_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    return frame;
}

- (instancetype)initWithSourceWidth:(int)sourceWidth sourceHeight:(int)sourceHeight outputWidth:(int)outputWidth outputHeight:(int)outputHeight variant:(NSString *)variant picturesPerSecond:(double)rate sourceFPS:(double)sourceFPS sourceFormat:(OSType)sourceFormat besideFrameGeneration:(BOOL)generating onTiming:(void (^)(BOOL))onTiming error:(NSError **)error {
    if (!(self = [super init])) return nil;
    _busy.store(false);
    _submittedPictures.store(0); _processingMicros.store(0); _failedPictures.store(0);
    _sourceWidth = sourceWidth;
    _sourceHeight = sourceHeight;
    BOOL automatic = outputWidth == 0 && outputHeight == 0;
    BOOL efficient = automatic && [variant isEqualToString:@"efficient"];
    const bool timeP010 = generating && sourceFPS > 0 && automatic && !efficient &&
        (sourceFormat == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
         sourceFormat == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange);
    auto prepare = [&](SPAppleLowLatencySR *engine, NSSize input, NSSize output, NSError **problem) -> BOOL {
        engine.besideFrameGeneration = generating;
        engine.onTiming = onTiming;
        if (generating && sourceFPS > 0) {
            engine.fileInputRate = sourceFPS;
            engine.fileOutputRate = rate;
        }
        const float factor = (float)(output.width/input.width);
        if (!timeP010) return [engine prepareWidth:(int)input.width height:(int)input.height scale:factor error:problem];
        if (![self prepareOutputTransfer:problem]) return NO;
        auto trial = SPFileSRTrial(sourceFormat,sourceWidth,sourceHeight);
        if (!trial) return NO;
        _outputWidth=(int)output.width; _outputHeight=(int)output.height;
        _engine=engine;
        __weak SPFileAppleSRScaler *weakSelf = self;
        engine.fileP010Trial = ^BOOL(int64_t pts, void (^done)(CVPixelBufferRef,NSError *)) {
            return [weakSelf submit:trial ptsUs:pts measuring:YES completion:done];
        };
        BOOL ok = [engine prepareWidth:(int)input.width height:(int)input.height scale:factor error:problem];
        engine.fileP010Trial = nil;
        CVPixelBufferRelease(trial);
        if (!ok) _engine=nil;
        return ok;
    };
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
            if (engine && prepare(engine,full,larger,nullptr)) {
                _submissionDiagnostics = engine.fileTimingDiagnostics;
                _tooSlow = ![engine keepsUpWith:rate ahead:YES];
                if (_tooSlow) { [engine invalidate]; _engine=nil; }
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
        return self;
    }
    double x = (double)outputWidth/input.width, y = (double)outputHeight/input.height;
    if (std::fabs(x-y) > 0.0001) { if (error) *error=SPFileSRError(2,@"Apple 超分需要保持来源宽高比。 "); return nil; }
    const BOOL prepared = _engine != nil;
    if (!prepared) _engine = [[SPAppleLowLatencySR alloc] init];
    _engine.allowsInputResize = (int)input.width != sourceWidth || (int)input.height != sourceHeight;
    if (!prepared && !prepare(_engine,input,NSMakeSize(outputWidth,outputHeight),error)) return nil;
    if (!_submissionDiagnostics) _submissionDiagnostics = _engine.fileTimingDiagnostics;
    // A single-session P010 plan also has to afford conversion and reconstruction.
    if (rate > 0 && ![_engine keepsUpWith:rate ahead:YES]) {
        [_engine invalidate];
        if (timeP010) {
            _engine=nil; _usesNativePassthrough = _tooSlow = YES;
            return self;
        }
        if (error) *error = SPFileSRError(1, @"苹果实时超分不支持当前视频尺寸或倍率。"); return nil;
    }
    if (![self prepareOutputTransfer:error]) return nil;
    _outputWidth=outputWidth; _outputHeight=outputHeight;
    return self;
}
- (BOOL)prepareOutputTransfer:(NSError **)error {
    if (_outputTransfer) return YES;
    if (VTPixelTransferSessionCreate(kCFAllocatorDefault, &_outputTransfer) == noErr && _outputTransfer) return YES;
    if (error) *error=SPFileSRError(3,@"无法准备文件超分输出格式转换。 ");
    return NO;
}
- (NSDictionary<NSString *, NSNumber *> *)submissionDiagnostics {
    if (!_submissionDiagnostics) return @{};
    NSMutableDictionary *snapshot = [_submissionDiagnostics mutableCopy];
    snapshot[@"tooSlow"] = @(_tooSlow);
    snapshot[@"nativePassthrough"] = @(_usesNativePassthrough);
    return snapshot;
}
- (void)dealloc {
    [_engine invalidate];
    if (_precisionCache) CFRelease(_precisionCache);
    if (_outputTransfer) CFRelease(_outputTransfer);
}
- (BOOL)acceptsNativeFile10Bit { return YES; }
- (uint64_t)submittedPictures { return _submittedPictures.load(); }
- (uint64_t)processingMicros { return _processingMicros.load(); }
- (uint64_t)failedPictures { return _failedPictures.load(); }
- (int)outputWidth { return _usesNativePassthrough ? _sourceWidth : _outputWidth; }
- (int)outputHeight { return _usesNativePassthrough ? _sourceHeight : _outputHeight; }
// Created lazily for the P010 path only. The original, scaled working
// image and textures stay alive until Metal has finished with all planes.
- (BOOL)restorePrecision:(CVPixelBufferRef)source scaled:(CVPixelBufferRef)scaled
                  siting:(sp::SPMotionChromaSiting)siting
              completion:(void (^)(CVPixelBufferRef, NSError *))completion {
    if (!_precision) {
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        id<MTLLibrary> library = [device newDefaultLibraryWithBundle:[NSBundle bundleForClass:SPFileAppleSRScaler.class] error:nil];
        if (!library) library = [device newLibraryWithSource:@(kSPShaderSource) options:nil error:nil];
        id<MTLFunction> function = [library newFunctionWithName:@"spFileAppleSR10"];
        if (!function) return NO;
        _precisionQueue = [device newCommandQueue];
        if (!_precisionQueue || CVMetalTextureCacheCreate(nullptr, nullptr, device, nullptr, &_precisionCache) != kCVReturnSuccess)
            return NO;
        _precision = [device newComputePipelineStateWithFunction:function error:nil];
        if (!_precision) { CFRelease(_precisionCache); _precisionCache = nullptr; return NO; }
    }

    CVPixelBufferRef out = _precisionPool.create(source, _outputWidth, _outputHeight);
    if (!out) return NO;
    std::array<CVMetalTextureRef,6> refs{};
    const CVPixelBufferRef frames[] = {source, scaled, out};
    bool valid = true;
    for (size_t i=0; i<refs.size(); ++i) {
        const size_t plane = i/3;
        const auto frame = frames[i%3];
        const MTLPixelFormat format = i%3 == 1
            ? (plane ? MTLPixelFormatRG8Unorm : MTLPixelFormatR8Unorm)
            : (plane ? MTLPixelFormatRG16Unorm : MTLPixelFormatR16Unorm);
        if (CVMetalTextureCacheCreateTextureFromImage(nullptr, _precisionCache, frame, nullptr, format,
                CVPixelBufferGetWidthOfPlane(frame,plane), CVPixelBufferGetHeightOfPlane(frame,plane),
                plane, &refs[i]) != kCVReturnSuccess || !refs[i] || !CVMetalTextureGetTexture(refs[i])) {
            valid = false;
            break;
        }
    }
    id<MTLCommandBuffer> command = valid ? [_precisionQueue commandBuffer] : nil;
    id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
    if (!encoder) {
        for (auto ref : refs) if (ref) CFRelease(ref);
        CVPixelBufferRelease(out);
        return NO;
    }
    [encoder setComputePipelineState:_precision];
    for (size_t p=0;p<2;++p) {
        const float center[] = {p ? siting.x * 0.5f : 0.5f, p ? siting.y * 0.5f : 0.5f, float(p), 0};
        [encoder setBytes:center length:sizeof(center) atIndex:0];
        for (size_t i=0;i<3;++i) [encoder setTexture:CVMetalTextureGetTexture(refs[3*p+i]) atIndex:i];
        [encoder dispatchThreads:MTLSizeMake(_outputWidth>>p, _outputHeight>>p, 1)
             threadsPerThreadgroup:MTLSizeMake(16,16,1)];
    }
    [encoder endEncoding];
    [command addCompletedHandler:^(id<MTLCommandBuffer> buffer) {
        for (auto ref : refs) CFRelease(ref);
        if (buffer.status == MTLCommandBufferStatusCompleted) completion(out,nil);
        else { CVPixelBufferRelease(out); completion(nullptr, SPFileSRError(6,@"文件 Apple 超分输出格式转换失败。")); }
    }];
    [command commit];
    return YES;
}

- (BOOL)submit:(CVPixelBufferRef)source completion:(void (^)(CVPixelBufferRef, NSError *))completion {
    return [self submit:source ptsUs:INT64_MIN completion:completion];
}
- (BOOL)submit:(CVPixelBufferRef)source ptsUs:(int64_t)ptsUs completion:(void (^)(CVPixelBufferRef, NSError *))completion {
    return [self submit:source ptsUs:ptsUs measuring:NO completion:completion];
}

- (BOOL)submit:(CVPixelBufferRef)source ptsUs:(int64_t)ptsUs measuring:(BOOL)measuring
    completion:(void (^)(CVPixelBufferRef,NSError *))completion {
    if (!source || !completion) return NO;
    const uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    void (^finish)(CVPixelBufferRef, NSError *) = ^(CVPixelBufferRef image, NSError *problem) {
        if (!measuring) {
            self->_processingMicros.fetch_add((clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) / NSEC_PER_USEC);
            if (!image || problem) self->_failedPictures.fetch_add(1);
            self->_submittedPictures.fetch_add(1);
        }
        completion(image, problem);
    };
    OSType format=CVPixelBufferGetPixelFormatType(source);
    CGRect clean=CVImageBufferGetCleanRect(source);
    CGRect whole=CGRectMake(0,0,CVPixelBufferGetWidth(source),CVPixelBufferGetHeight(source));
    CFTypeRef transfer=CVBufferCopyAttachment(source,kCVImageBufferTransferFunctionKey,NULL);
    BOOL hdr=transfer && (CFEqual(transfer,kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ) || CFEqual(transfer,kCVImageBufferTransferFunction_ITU_R_2100_HLG));
    if (transfer) CFRelease(transfer);
    const bool ten=sp::FileSDRInput::accepts10Bit(source);
    if (ptsUs==INT64_MIN || hdr || CVPixelBufferGetWidth(source)!=(size_t)_sourceWidth || CVPixelBufferGetHeight(source)!=(size_t)_sourceHeight || !CGRectEqualToRect(clean,whole) ||
        (!ten && format!=kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange && format!=kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)) {
        finish(NULL,SPFileSRError(4,@"文件 Apple 超分需要完整的 8 位 SDR 或 10 位 BT.709 SDR 视频帧及有效时间戳。")); return YES;
    }
    if (_usesNativePassthrough) {
        // The renderer consumes a +1 reference even when it is the very same
        // decoded or interpolated surface. No pixel conversion or GPU wait.
        completion(CVPixelBufferRetain(source), nil);
        return YES;
    }
    sp::SPMotionChromaSiting siting;
    if (ten && !sp::spMotionFrameChromaSiting(source, &siting)) {
        finish(nullptr,SPFileSRError(8,@"文件 Apple 超分暂不支持这种色度采样位置，请保留原始画面格式。"));
        return YES;
    }
    if (_busy.exchange(true)) return NO;
    // A software decoder can return ordinary memory. The previous NV12
    // adapter accepted that too. Stage an exact P010 copy only when needed.
    CVPixelBufferRef upload = nullptr;
    if (ten && !CVPixelBufferGetIOSurface(source)) {
        upload = _uploadPool.createRaw(format,_sourceWidth,_sourceHeight);
        if (!upload || !SPConfigureFileColorTransfer(_outputTransfer,source,YES) ||
            VTPixelTransferSessionTransferImage(_outputTransfer,source,upload) != noErr) {
            if (upload) CVPixelBufferRelease(upload);
            _busy.store(false); finish(nullptr,SPFileSRError(6,@"无法准备文件缩放所需的视频帧。")); return YES;
        }
        SPFileOutputPool::copyImageTags(source,upload);
        source=upload;
    }
    CVPixelBufferRef input = _workingInput.copy(source);
    if (!input) {
        if (upload) CVPixelBufferRelease(upload);
        _busy.store(false); finish(nullptr,SPFileSRError(6,@"无法准备文件缩放所需的视频帧。")); return YES;
    }
    if (ten && !upload) CVPixelBufferRetain(source);
    BOOL submitted=[self scale8:input ptsUs:ptsUs completion:^(CVPixelBufferRef scaled, NSError *error) {
        CVPixelBufferRelease(input);
        if (!ten || !scaled) {
            if (ten) CVPixelBufferRelease(source);
            self->_busy.store(false); finish(scaled,error);
            return;
        }
        void (^complete)(CVPixelBufferRef,NSError *) = ^(CVPixelBufferRef restored, NSError *failure) {
            CVPixelBufferRelease(source);
            CVPixelBufferRelease(scaled);
            self->_busy.store(false);
            finish(restored,failure);
        };
        if (![self restorePrecision:source scaled:scaled siting:siting completion:complete])
            complete(nullptr,SPFileSRError(9,@"无法创建缩放纹理或 GPU 命令。"));
    }];
    if (!submitted) {
        if (ten) CVPixelBufferRelease(source);
        CVPixelBufferRelease(input);
        _busy.store(false);
    }
    return submitted;
}

// The working image always has the same 8-bit range as the adapted input.
- (BOOL)scale8:(CVPixelBufferRef)source ptsUs:(int64_t)ptsUs
    completion:(void (^)(CVPixelBufferRef,NSError *))finish {
    const OSType format=CVPixelBufferGetPixelFormatType(source);
    if (!SPConfigureFileColorTransfer(_outputTransfer,source,YES)) {
        finish(NULL,SPFileSRError(7,@"无法确定或设置文件的色彩矩阵。"));return YES;
    }
    return [_engine submitSource:source pts:CMTimeMake(ptsUs,1000000) token:0 completion:^(uint64_t token, CVPixelBufferRef output, double elapsed, NSError *failure) {
        (void)token; (void)elapsed;
        if (!output || failure) { if (output) CVPixelBufferRelease(output); finish(NULL,failure ?: SPFileSRError(5,@"文件 Apple 超分失败。")); return; }
        // The SR destination is an owned, Metal-compatible surface with the
        // source color tags and the new geometry. Hand off its retain directly
        // when the renderer needs no range or format conversion.
        if (CVPixelBufferGetPixelFormatType(output) == format && CVPixelBufferGetIOSurface(output) &&
            CVPixelBufferGetWidth(output) == (size_t)self->_outputWidth &&
            CVPixelBufferGetHeight(output) == (size_t)self->_outputHeight) {
            finish(output, nil);
            return;
        }
        CVPixelBufferRef nv12 = self->_fileOutputPool.create(source, self->_outputWidth, self->_outputHeight);
        OSStatus converted=nv12 ? VTPixelTransferSessionTransferImage(self->_outputTransfer,output,nv12) : -1;
        CVPixelBufferRelease(output);
        if (converted!=noErr) { if (nv12) CVPixelBufferRelease(nv12); finish(NULL,SPFileSRError(6,@"文件 Apple 超分输出格式转换失败。")); return; }
        finish(nv12,nil);
    }];
}
@end
