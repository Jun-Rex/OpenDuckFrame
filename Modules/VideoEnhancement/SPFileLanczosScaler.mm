#import "SPFileLanczosScaler.h"
#import <MetalPerformanceShaders/MetalPerformanceShaders.h>
#include <atomic>
#import "SPFileOutputPool.hpp"
#include "SPFileSDRInput.hpp"
#include "SPMotionFrameCompatibility.hpp"
#include "ShaderSource.h"

static NSError *SPFileScaleError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"OpenDuckFrame.FileLanczos" code:code userInfo:@{NSLocalizedDescriptionKey:message}];
}

@implementation SPFileLanczosScaler {
    id<MTLDevice> _device;
    id<MTLCommandQueue> _queue;
    MPSImageLanczosScale *_luma;
    MPSImageLanczosScale *_chroma;
    id<MTLComputePipelineState> _p010;
    CVMetalTextureCacheRef _cache;
    int _width, _height;
    SPFileOutputPool _fileOutputPool;
    std::atomic<bool> _busy;
}

- (instancetype)initWithDevice:(id<MTLDevice>)device width:(int)width height:(int)height error:(NSError **)error {
    if (!(self = [super init])) return nil;
    _busy.store(false);
    if (!device || !MPSSupportsMTLDevice(device) || width < 2 || height < 2 || width > 3840 || height > 2160 || (width & 1) || (height & 1)) {
        if (error) *error = SPFileScaleError(1, @"设备不支持或输出尺寸无效（须为偶数，最高 3840×2160）。");
        return nil;
    }
    _device = device; _width = width; _height = height;
    _queue = [device newCommandQueue];
    _luma = [[MPSImageLanczosScale alloc] initWithDevice:device];
    _chroma = [[MPSImageLanczosScale alloc] initWithDevice:device];
    // Extend boundary samples. Zero padding darkens the perimeter and shifts
    // chroma away from neutral even on a completely uniform frame.
    _luma.edgeMode = MPSImageEdgeModeClamp;
    _chroma.edgeMode = MPSImageEdgeModeClamp;
    if (!_queue || !_luma || !_chroma || CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, device, NULL, &_cache) != kCVReturnSuccess) {
        if (error) *error = SPFileScaleError(2, @"Lanczos 图像处理器准备失败。");
        return nil;
    }
    return self;
}

- (void)dealloc { if (_cache) CFRelease(_cache); }
// Only the Lanczos initializer installs these kernels. Subclasses that
// implement their own scaler must declare support independently.
- (BOOL)acceptsNativeFile10Bit { return _luma != nil && _chroma != nil; }
- (int)outputWidth { return _width; }
- (int)outputHeight { return _height; }

// Lazy: ordinary playback and NV12 jobs never compile a P010 pipeline.
- (BOOL)prepareP010 {
    if (_p010) return YES;
    NSError *error = nil;
    id<MTLLibrary> library = [_device newDefaultLibraryWithBundle:[NSBundle bundleForClass:SPFileLanczosScaler.class] error:&error];
    if (!library) library = [_device newLibraryWithSource:@(kSPShaderSource) options:nil error:&error];
    id<MTLFunction> function = [library newFunctionWithName:@"spFileLanczos10"];
    if (function) _p010 = [_device newComputePipelineStateWithFunction:function error:&error];
    return _p010 != nil;
}

- (BOOL)submit:(CVPixelBufferRef)source ptsUs:(int64_t)ptsUs completion:(void (^)(CVPixelBufferRef, NSError *))completion {
    (void)ptsUs;
    return [self submit:source completion:completion];
}

- (BOOL)submit:(CVPixelBufferRef)source completion:(void (^)(CVPixelBufferRef, NSError *))completion {
    if (!source || !completion || _busy.exchange(true)) return NO;
    const OSType format = CVPixelBufferGetPixelFormatType(source);
    CFTypeRef transfer = CVBufferCopyAttachment(source, kCVImageBufferTransferFunctionKey, NULL);
    BOOL hdr = transfer && (CFEqual(transfer, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ) ||
                            CFEqual(transfer, kCVImageBufferTransferFunction_ITU_R_2100_HLG));
    if (transfer) CFRelease(transfer);
    const bool ten = sp::FileSDRInput::accepts10Bit(source);
    if ((!ten && format != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange && format != kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) || hdr) {
        _busy.store(false);
        completion(NULL, SPFileScaleError(3, @"文件 Lanczos 需要 SDR 的 8 位 NV12 或 10 位 BT.709 视频。"));
        return YES;
    }
    sp::SPMotionChromaSiting siting;
    if (ten && !sp::spMotionFrameChromaSiting(source, &siting)) {
        _busy.store(false);
        completion(NULL, SPFileScaleError(8, @"文件 Lanczos 暂不支持这种色度采样位置，请保留原始画面格式。"));
        return YES;
    }
    CGRect clean = CVImageBufferGetCleanRect(source);
    CGRect whole = CGRectMake(0, 0, CVPixelBufferGetWidth(source), CVPixelBufferGetHeight(source));
    if (!CGRectEqualToRect(clean, whole)) {
        _busy.store(false);
        completion(NULL, SPFileScaleError(7, @"文件 Lanczos 暂不支持带裁切区域的视频。"));
        return YES;
    }
    CVPixelBufferRef output = _fileOutputPool.create(source, _width, _height);
    if (!output) {
        _busy.store(false); completion(NULL, SPFileScaleError(4, @"无法分配缩放输出。")); return YES;
    }
    CVMetalTextureRef refs[4] = { NULL, NULL, NULL, NULL };
    const MTLPixelFormat pixelFormats[2] = {
        ten ? MTLPixelFormatR16Unorm : MTLPixelFormatR8Unorm,
        ten ? MTLPixelFormatRG16Unorm : MTLPixelFormatRG8Unorm
    };
    BOOL valid = YES;
    for (size_t i=0; i<2; ++i) {
        CVReturn a = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, _cache, source, NULL, pixelFormats[i], CVPixelBufferGetWidthOfPlane(source,i), CVPixelBufferGetHeightOfPlane(source,i), i, &refs[i]);
        CVReturn b = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, _cache, output, NULL, pixelFormats[i], CVPixelBufferGetWidthOfPlane(output,i), CVPixelBufferGetHeightOfPlane(output,i), i, &refs[i+2]);
        if (a != kCVReturnSuccess || b != kCVReturnSuccess || !refs[i] || !refs[i+2]) valid = NO;
    }
    id<MTLCommandBuffer> command = valid && (!ten || [self prepareP010]) ? [_queue commandBuffer] : nil;
    id<MTLComputeCommandEncoder> encoder = ten ? [command computeCommandEncoder] : nil;
    if (!command || (ten && !encoder)) {
        for (auto ref : refs) if (ref) CFRelease(ref);
        CVPixelBufferRelease(output); _busy.store(false);
        completion(NULL, SPFileScaleError(5, @"无法创建缩放纹理或 GPU 命令。")); return YES;
    }
    CVPixelBufferRetain(source);
    if (ten) {
        [encoder setComputePipelineState:_p010];
        for (size_t plane = 0; plane < 2; ++plane) {
            // Siting is in luma pixels. One P010 chroma texel spans 2x2 pixels.
            const float center[2] = {plane ? siting.x * 0.5f : 0.5f, plane ? siting.y * 0.5f : 0.5f};
            [encoder setBytes:center length:sizeof(center) atIndex:0];
            id<MTLTexture> out = CVMetalTextureGetTexture(refs[plane+2]);
            [encoder setTexture:CVMetalTextureGetTexture(refs[plane]) atIndex:0];
            [encoder setTexture:out atIndex:1];
            [encoder dispatchThreads:MTLSizeMake(out.width, out.height, 1) threadsPerThreadgroup:MTLSizeMake(16,16,1)];
        }
        [encoder endEncoding];
    } else {
        [_luma encodeToCommandBuffer:command sourceTexture:CVMetalTextureGetTexture(refs[0]) destinationTexture:CVMetalTextureGetTexture(refs[2])];
        [_chroma encodeToCommandBuffer:command sourceTexture:CVMetalTextureGetTexture(refs[1]) destinationTexture:CVMetalTextureGetTexture(refs[3])];
    }
    CVMetalTextureRef r0=refs[0],r1=refs[1],r2=refs[2],r3=refs[3];
    [command addCompletedHandler:^(id<MTLCommandBuffer> done) {
        CFRelease(r0); CFRelease(r1); CFRelease(r2); CFRelease(r3);
        CVPixelBufferRelease(source);
        self->_busy.store(false);
        if (done.status == MTLCommandBufferStatusCompleted) completion(output, nil);
        else { CVPixelBufferRelease(output); completion(NULL, SPFileScaleError(6, @"Lanczos GPU 处理失败。")); }
    }];
    [command commit];
    return YES;
}
@end
