#import "SPGamePredictor.h"
#import <QuartzCore/QuartzCore.h>
#include <initializer_list>

static NSError *SPPredictionError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"app.openduckframe.game-prediction" code:code
                          userInfo:@{NSLocalizedDescriptionKey:message}];
}

@implementation SPGamePredictor {
    id<MTLCommandQueue> _queue;
    id<MTLComputePipelineState> _match, _forecast, _warp;
    id<MTLBuffer> _matches, _counts;
    id<MTLTexture> _flow;
    CVMetalTextureCacheRef _cache;
    CVPixelBufferPoolRef _pool;
    size_t _width, _height;
}

- (instancetype)initWithDevice:(id<MTLDevice>)device error:(NSError **)error {
    if (!(self = [super init])) return nil;
    NSError *failure = nil;
    id<MTLLibrary> library = [device newDefaultLibraryWithBundle:[NSBundle bundleForClass:self.class] error:&failure]
        ?: [device newDefaultLibrary];
    auto pipeline = [&](NSString *name) -> id<MTLComputePipelineState> {
        id<MTLFunction> fn = [library newFunctionWithName:name];
        return fn ? [device newComputePipelineStateWithFunction:fn error:&failure] : nil;
    };
    _match = pipeline(@"spGameMatch");
    _forecast = pipeline(@"spGameForecast");
    _warp = pipeline(@"spGameWarp");
    _queue = [device newCommandQueue];
    _counts = [device newBufferWithLength:2*sizeof(uint32_t) options:MTLResourceStorageModeShared];
    if (_match.threadExecutionWidth != 32 || !_forecast || !_warp || !_queue || !_counts ||
        CVMetalTextureCacheCreate(NULL, NULL, device, NULL, &_cache) != kCVReturnSuccess) {
        if (error) *error = failure ?: SPPredictionError(1, @"Game prediction requires the Metal motion kernels.");
        return nil;
    }
    return self;
}

- (void)dealloc {
    if (_pool) CVPixelBufferPoolRelease(_pool);
    if (_cache) CFRelease(_cache);
}

- (CVPixelBufferRef)copyDestinationWidth:(size_t)width height:(size_t)height {
    if (!_pool || !_flow || !_matches || _width != width || _height != height) {
        if (_pool) CVPixelBufferPoolRelease(_pool);
        _pool = NULL;
        NSDictionary *attrs = @{(id)kCVPixelBufferWidthKey:@(width), (id)kCVPixelBufferHeightKey:@(height),
            (id)kCVPixelBufferPixelFormatTypeKey:@(kCVPixelFormatType_32BGRA),
            (id)kCVPixelBufferIOSurfacePropertiesKey:@{}, (id)kCVPixelBufferMetalCompatibilityKey:@YES};
        if (CVPixelBufferPoolCreate(NULL, NULL, (__bridge CFDictionaryRef)attrs, &_pool) != kCVReturnSuccess) return NULL;
        const size_t x = (width+15)/16, y = (height+15)/16;
        MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float
                                                                                      width:x height:y mipmapped:NO];
        desc.usage = MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead;
        desc.storageMode = MTLStorageModePrivate;
        _flow = [_queue.device newTextureWithDescriptor:desc];
        // GameMatch contains a float2 and four scalar floats, aligned to 8.
        _matches = [_queue.device newBufferWithLength:x*y*6*sizeof(float) options:MTLResourceStorageModePrivate];
        if (!_flow || !_matches) return NULL;
        _width = width; _height = height;
    }
    CVPixelBufferRef output = NULL;
    CVPixelBufferPoolCreatePixelBuffer(NULL, _pool, &output);
    return output;
}

- (CVPixelBufferRef)copyPredictionFrom:(CVPixelBufferRef)previous
                                current:(CVPixelBufferRef)current error:(NSError **)error {
    const double start = CACurrentMediaTime();
    _lastMilliseconds = _lastConfidence = 0;
    if (error) *error = nil;
    if (!previous || !current) return NULL;
    const size_t w = CVPixelBufferGetWidth(current), h = CVPixelBufferGetHeight(current);
    const OSType fmt = CVPixelBufferGetPixelFormatType(current);
    const bool nv12 = fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                      fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
    if ((!nv12 && fmt != kCVPixelFormatType_32BGRA) || w < 16 || h < 16 ||
        CVPixelBufferGetWidth(previous) != w || CVPixelBufferGetHeight(previous) != h ||
        CVPixelBufferGetPixelFormatType(previous) != fmt) return NULL;

    uint32_t params[4] = {nv12 ? (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ? 1u : 2u) : 0u};
    for (CFStringRef key : {kCVImageBufferColorPrimariesKey, kCVImageBufferTransferFunctionKey,
                            kCVImageBufferYCbCrMatrixKey, kCVImageBufferChromaLocationTopFieldKey}) {
        id a = CFBridgingRelease(CVBufferCopyAttachment(previous,key,NULL));
        id b = CFBridgingRelease(CVBufferCopyAttachment(current,key,NULL));
        if (a != b && ![a isEqual:b]) return NULL;
        if (!b || !nv12) continue;
        if (key == kCVImageBufferYCbCrMatrixKey) {
            params[1] = [b isEqual:(id)kCVImageBufferYCbCrMatrix_ITU_R_601_4];
            if (!params[1] && ![b isEqual:(id)kCVImageBufferYCbCrMatrix_ITU_R_709_2]) return NULL;
        } else if (key == kCVImageBufferChromaLocationTopFieldKey) {
            params[2] = [b isEqual:(id)kCVImageBufferChromaLocation_Left];
            if (!params[2] && ![b isEqual:(id)kCVImageBufferChromaLocation_Center]) return NULL;
        }
    }
    if (nv12) {
        for (CVPixelBufferRef b : {previous,current}) {
            if (CVPixelBufferGetPlaneCount(b) != 2 || CVPixelBufferGetWidthOfPlane(b,0) != w ||
                CVPixelBufferGetHeightOfPlane(b,0) != h || 2*CVPixelBufferGetWidthOfPlane(b,1) != w ||
                2*CVPixelBufferGetHeightOfPlane(b,1) != h) return NULL;
        }
    }
    CVPixelBufferRef output = [self copyDestinationWidth:w height:h];
    if (!output) {
        if (error) *error = SPPredictionError(2, @"Could not allocate the game motion field.");
        return NULL;
    }
    const CVPixelBufferRef buffers[] = {previous, current, output, current};
    const MTLPixelFormat color = MTLPixelFormatBGRA8Unorm;
    CVMetalTextureRef refs[4] = {};
    bool ready = true;
    for (int i = 0; i < (nv12 ? 4 : 3); ++i) {
        const size_t plane = i == 3;
        const MTLPixelFormat type = (i == 2 || !nv12) ? color : (plane ? MTLPixelFormatRG8Unorm : MTLPixelFormatR8Unorm);
        CVMetalTextureCacheCreateTextureFromImage(NULL, _cache, buffers[i], NULL, type, w >> plane,
                                                  h >> plane, plane, &refs[i]);
        if (!refs[i] || !CVMetalTextureGetTexture(refs[i])) { ready = false; break; }
    }
    auto *counts = (uint32_t *)_counts.contents;
    counts[0] = counts[1] = 0;
    id<MTLCommandBuffer> commands = ready ? [_queue commandBuffer] : nil;
    id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
    if (encoder) {
        const MTLSize tiles = MTLSizeMake(_flow.width,_flow.height,1);
        [encoder setComputePipelineState:_match];
        [encoder setTexture:CVMetalTextureGetTexture(refs[0]) atIndex:0];
        [encoder setTexture:CVMetalTextureGetTexture(refs[1]) atIndex:1];
        [encoder setBuffer:_matches offset:0 atIndex:0];
        [encoder setBytes:params length:sizeof(uint32_t) atIndex:1];
        [encoder dispatchThreadgroups:tiles threadsPerThreadgroup:MTLSizeMake(32,1,1)];
        [encoder setComputePipelineState:_forecast];
        [encoder setBuffer:_counts offset:0 atIndex:1];
        [encoder setTexture:_flow atIndex:0];
        [encoder dispatchThreads:tiles threadsPerThreadgroup:MTLSizeMake(8,8,1)];
        [encoder setComputePipelineState:_warp];
        [encoder setBytes:params length:sizeof(params) atIndex:0];
        [encoder setTexture:CVMetalTextureGetTexture(refs[0]) atIndex:0];
        [encoder setTexture:CVMetalTextureGetTexture(refs[nv12 ? 3 : 1]) atIndex:2];
        [encoder setTexture:_flow atIndex:3];
        [encoder setTexture:CVMetalTextureGetTexture(refs[2]) atIndex:4];
        [encoder dispatchThreads:MTLSizeMake(w,h,1) threadsPerThreadgroup:MTLSizeMake(16,16,1)];
        [encoder endEncoding];
        [commands commit];
        [commands waitUntilCompleted];
    }
    for (CVMetalTextureRef ref : refs) if (ref) CFRelease(ref);
    CVMetalTextureCacheFlush(_cache, 0);
    _lastMilliseconds = (CACurrentMediaTime()-start)*1000;
    if (!encoder || commands.status != MTLCommandBufferStatusCompleted) {
        if (error) *error = commands.error ?: SPPredictionError(3, @"Could not process the captured game frames.");
        CVPixelBufferRelease(output);
        return NULL;
    }
    const double confidence = counts[0] ? counts[1] / (1024.0 * counts[0]) : 0;
    if (confidence < 0.35) {
        CVPixelBufferRelease(output);
        return NULL;
    }
    _lastConfidence = confidence;
    CVBufferRemoveAllAttachments(output);
    CVBufferPropagateAttachments(current, output);
    if (nv12) {
        CVBufferRemoveAttachment(output, kCVImageBufferYCbCrMatrixKey);
        CVBufferRemoveAttachment(output, kCVImageBufferChromaLocationTopFieldKey);
        CVBufferRemoveAttachment(output, kCVImageBufferChromaLocationBottomFieldKey);
    }
    return output;
}

@end
