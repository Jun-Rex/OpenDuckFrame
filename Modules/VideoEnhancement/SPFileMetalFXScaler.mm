#import "SPFileMetalFXScaler.h"
#import "SPFrameBudgetMetal.h"
#import "SPMetalFXDenoiser.h"
#include "SPFileSDRInput.hpp"
#import <MetalFX/MetalFX.h>
#include <algorithm>
#include <atomic>
#include <cmath>

static NSError *SPFileMetalFXError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"OpenDuckFrame.FileMetalFX" code:code
                           userInfo:@{NSLocalizedDescriptionKey:message}];
}

static bool SPFileNV12(OSType format) {
    return format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
           format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
}

static bool SPFileTag(CVPixelBufferRef source, CFStringRef key, CFStringRef expected) {
    CFTypeRef value = CVBufferCopyAttachment(source, key, NULL);
    if (!value) return false;
    const bool equal = CFEqual(value, expected);
    CFRelease(value);
    return equal;
}

static bool SPFileMetalFXInput(CVPixelBufferRef source, int width, int height, bool &is601) {
    if (CVPixelBufferGetWidth(source) != (size_t)width || CVPixelBufferGetHeight(source) != (size_t)height ||
        !CGRectEqualToRect(CVImageBufferGetCleanRect(source), CGRectMake(0, 0, width, height))) return false;
    if (sp::FileSDRInput::is10Bit(source)) return sp::FileSDRInput::accepts10Bit(source);
    if (!SPFileNV12(CVPixelBufferGetPixelFormatType(source)) || CVPixelBufferGetPlaneCount(source) != 2 ||
        !SPFileTag(source, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2)) return false;
    is601 = SPFileTag(source, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_601_4);
    if (is601) return SPFileTag(source, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_SMPTE_C) ||
                      SPFileTag(source, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_EBU_3213);
    return SPFileTag(source, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2) &&
           SPFileTag(source, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2);
}

@implementation SPFileMetalFXScaler {
    id<MTLDevice> _device;
    id<MTLFXSpatialScaler> _scaler;
    SPMetalFXDenoiser *_denoiser;
    id<MTLTexture> _input;
    SPFrameBudgetMetal *_convert8, *_convert10;
    BOOL _uses601;
    SPFileOutputPool _fileOutputPool;
    dispatch_queue_t _queue;
    std::atomic<bool> _busy, _displayFailed;
    id<MTLCommandQueue> _drawQueue;
    int _inputWidth, _inputHeight, _outputWidth, _outputHeight;
}

+ (NSSize)automaticOutputForWidth:(int)width height:(int)height {
    if (width < 16 || height < 16 || (width & 1) || (height & 1) || width >= 3840 || height >= 2160)
        return NSZeroSize;
    const double factor = std::min({2.0, 3840.0 / width, 2160.0 / height});
    const int w = int(lround(width * factor / 2)) * 2, h = int(lround(height * factor / 2)) * 2;
    return w > width && h > height ? NSMakeSize(w, h) : NSZeroSize;
}

- (instancetype)initWithDevice:(id<MTLDevice>)device sourceWidth:(int)sourceWidth sourceHeight:(int)sourceHeight
                   outputWidth:(int)outputWidth outputHeight:(int)outputHeight error:(NSError **)error {
    return [self initWithDevice:device sourceWidth:sourceWidth sourceHeight:sourceHeight
                    outputWidth:outputWidth outputHeight:outputHeight
                   sourceFormat:kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange error:error];
}

- (instancetype)initWithDevice:(id<MTLDevice>)device sourceWidth:(int)sourceWidth sourceHeight:(int)sourceHeight
                   outputWidth:(int)outputWidth outputHeight:(int)outputHeight
                  sourceFormat:(OSType)format error:(NSError **)error {
    if (!(self = [super init])) return nil;
    _busy.store(false);
    _displayFailed.store(false);
    if (outputWidth == 0 && outputHeight == 0) {
        const NSSize size = [self.class automaticOutputForWidth:sourceWidth height:sourceHeight];
        outputWidth = (int)size.width;
        outputHeight = (int)size.height;
    }
    const bool p010 = format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                      format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange;
    if (!device || ![MTLFXSpatialScalerDescriptor supportsDevice:device] || (!p010 && !SPFileNV12(format)) ||
        sourceWidth < 16 || sourceHeight < 16 || outputWidth < sourceWidth || outputHeight < sourceHeight ||
        outputWidth > 3840 || outputHeight > 2160 || outputWidth > sourceWidth * 2 || outputHeight > sourceHeight * 2 ||
        ((sourceWidth | sourceHeight | outputWidth | outputHeight) & 1) ||
        std::abs(outputWidth * sourceHeight - outputHeight * sourceWidth) > std::max(sourceWidth, sourceHeight)) {
        if (error) *error = SPFileMetalFXError(1, @"设备不支持 MetalFX 或文件输出尺寸无效。");
        return nil;
    }
    _device = device;
    _inputWidth = sourceWidth; _inputHeight = sourceHeight;
    _outputWidth = outputWidth; _outputHeight = outputHeight;
    _queue = dispatch_queue_create("app.openduckframe.file-metalfx", DISPATCH_QUEUE_SERIAL);
    MTLFXSpatialScalerDescriptor *d = [MTLFXSpatialScalerDescriptor new];
    d.inputWidth = sourceWidth; d.inputHeight = sourceHeight;
    d.outputWidth = outputWidth; d.outputHeight = outputHeight;
    d.colorTextureFormat = d.outputTextureFormat = MTLPixelFormatRGBA16Float;
    d.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;
    _scaler = [d newSpatialScalerWithDevice:device];
    if (!_scaler) {
        if (error) *error = SPFileMetalFXError(2, @"MetalFX 文件缩放准备失败。");
        return nil;
    }
    // Conversion, scaling and quantization share one command buffer. The
    // same private half-float surfaces also serve direct presentation.
    auto texture = [&](int w, int h, MTLTextureUsage usage) {
        MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                                   width:w height:h mipmapped:NO];
        t.storageMode = MTLStorageModePrivate;
        t.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | usage;
        return [device newTextureWithDescriptor:t];
    };
    _input = texture(sourceWidth, sourceHeight, _scaler.colorTextureUsage);
    _scaler.colorTexture = _input;
    _scaler.outputTexture = texture(outputWidth, outputHeight, _scaler.outputTextureUsage);
    _scaler.inputContentWidth = sourceWidth;
    _scaler.inputContentHeight = sourceHeight;
    if (!_scaler.colorTexture || !_scaler.outputTexture) {
        if (error) *error = SPFileMetalFXError(3, @"MetalFX 纹理分配失败。");
        return nil;
    }
    return self;
}

- (BOOL)prepareDenoising:(NSString *)level error:(NSError **)error {
    if (!level.length || [level isEqual:@"none"]) {
        _denoiser = nil;
        _scaler.colorTexture = _input;
        return YES;
    }
    NSError *cause = nil;
    SPMetalFXDenoiser *filter = [[SPMetalFXDenoiser alloc] initWithDevice:_device width:_inputWidth height:_inputHeight
        format:_input.pixelFormat usage:_scaler.colorTextureUsage level:level error:&cause];
    if (!filter) {
        if (error) *error = cause ?: SPFileMetalFXError(2, @"MetalFX 文件缩放准备失败。");
        return NO;
    }
    _denoiser = filter;
    return YES;
}

- (BOOL)acceptsNativeFile10Bit { return YES; }
- (int)outputWidth { return _outputWidth; }
- (int)outputHeight { return _outputHeight; }

// An original and a synthesized picture can use different bit depths.
// Never reuse range or matrix coefficients across incompatible frames.
- (SPFrameBudgetMetal *)conversionFor:(CVPixelBufferRef)source uses601:(BOOL)is601 error:(NSError **)error {
    const OSType format = CVPixelBufferGetPixelFormatType(source);
    const bool ten = sp::FileSDRInput::is10Bit(source);
    SPFrameBudgetMetal *converter = ten ? _convert10 : _convert8;
    if (converter && converter.pixelFormat == format && (ten || is601 == _uses601)) return converter;
    converter = [[SPFrameBudgetMetal alloc] initWithDevice:_device library:nil width:_inputWidth
                                                   height:_inputHeight pixelFormat:format error:error];
    if (!converter) return nil;
    [converter adoptColorMatrixFromFrame:source];
    if (ten) _convert10 = converter;
    else { _convert8 = converter; _uses601 = is601; }
    return converter;
}

- (BOOL)submit:(CVPixelBufferRef)source completion:(void (^)(CVPixelBufferRef, NSError *))completion {
    return [self submit:source ptsUs:INT64_MIN completion:completion];
}

- (BOOL)submit:(CVPixelBufferRef)source ptsUs:(int64_t)ptsUs completion:(void (^)(CVPixelBufferRef, NSError *))completion {
    if (!source || !completion || _busy.exchange(true)) return NO;
    CVPixelBufferRetain(source);
    dispatch_async(_queue, ^{ @autoreleasepool {
        CVPixelBufferRef result = NULL;
        NSError *failure = nil;
        bool is601 = false;
        if (ptsUs == INT64_MIN || !SPFileMetalFXInput(source, self->_inputWidth, self->_inputHeight, is601)) {
            failure = SPFileMetalFXError(4, @"MetalFX 需要完整的 SDR 视频帧、有效时间戳和受支持的色彩标记。");
        } else {
            SPFrameBudgetMetal *converter = [self conversionFor:source uses601:is601 error:&failure];
            if (converter) {
                result = self->_fileOutputPool.create(source, self->_outputWidth, self->_outputHeight);
                if (!result) failure = SPFileMetalFXError(6, @"MetalFX 画面分配失败。");
                else failure = [self scale:source to:result converter:converter];
            } else if (!failure) failure = SPFileMetalFXError(5, @"MetalFX 色彩转换准备失败。");
        }
        CVPixelBufferRelease(source);
        if (failure && result) { CVPixelBufferRelease(result); result = NULL; }
        self->_busy.store(false);
        completion(result, failure);
    }});
    return YES;
}

- (NSError *)encodeInput:(CVPixelBufferRef)source converter:(SPFrameBudgetMetal *)converter
                   command:(id<MTLCommandBuffer>)command owners:(NSMutableArray *)owners {
    if (![converter encodeConvertFrame:source toRGBATexture:_input commandBuffer:command owners:owners])
        return SPFileMetalFXError(7, @"MetalFX 输入转换失败。");
    if (_denoiser) {
        id<MTLTexture> filtered = [_denoiser encode:_input command:command];
        if (!filtered) return SPFileMetalFXError(7, @"MetalFX 输入转换失败。");
        _scaler.colorTexture = filtered;
    }
    [_scaler encodeToCommandBuffer:command];
    return nil;
}

- (id<MTLTexture>)encodeForPresentation:(CVPixelBufferRef)source ptsUs:(int64_t)ptsUs
                                command:(id<MTLCommandBuffer>)command {
    bool is601 = false;
    if (!source || ptsUs == INT64_MIN || !command || command.commandQueue.device != _device ||
        _displayFailed.load() || !SPFileMetalFXInput(source, _inputWidth, _inputHeight, is601) ||
        _busy.exchange(true)) return nil;

    id<MTLTexture> output = nil;
    // All encodes that use this pair of textures must be ordered on
    // the same GPU queue, including ordinary comparison frames after
    // a view change. The CPU lock protects the encoder configuration.
    if (!_drawQueue || _drawQueue == command.commandQueue) {
        SPFrameBudgetMetal *converter = [self conversionFor:source uses601:is601 error:nullptr];
        NSMutableArray *owners = [NSMutableArray arrayWithObject:(__bridge id)source];
        if (converter && ![self encodeInput:source converter:converter command:command owners:owners]) {
            _drawQueue = command.commandQueue;
            output = _scaler.outputTexture;
            [command addCompletedHandler:^(id<MTLCommandBuffer> done) {
                (void)owners;
                if (done.status == MTLCommandBufferStatusError) self->_displayFailed.store(true);
            }];
        }
    }
    _busy.store(false);
    return output;
}

- (NSError *)scale:(CVPixelBufferRef)source to:(CVPixelBufferRef)result converter:(SPFrameBudgetMetal *)converter {
    id<MTLCommandBuffer> command = [(_drawQueue ?: converter.commandQueue) commandBuffer];
    if (!command) return SPFileMetalFXError(9, @"MetalFX 指令创建失败。");
    __attribute__((objc_precise_lifetime)) NSMutableArray *owners = [NSMutableArray array];
    NSError *error = [self encodeInput:source converter:converter command:command owners:owners];
    if (error) return error;
    if (![converter encodeConvertRGBATexture:_scaler.outputTexture toFrame:result commandBuffer:command owners:owners])
        return SPFileMetalFXError(11, @"MetalFX 输出转换失败。");
    [command commit];
    [command waitUntilCompleted];
    if (command.status != MTLCommandBufferStatusCompleted)
        return command.error ?: SPFileMetalFXError(10, @"MetalFX GPU 处理失败。");
    return nil;
}
@end
