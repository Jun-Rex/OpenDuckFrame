#import "SPStaticTileRestorer.h"
#include <initializer_list>

static const int SPStaticTile = 16;

@implementation SPStaticTileRestorer {
    id<MTLDevice> _device;
    id<MTLCommandQueue> _queue;
    id<MTLComputePipelineState> _pipeline, _nv12Pipeline;
    id<MTLBuffer> _counter;
    CVMetalTextureCacheRef _cache;
    CVPixelBufferPoolRef _pool;
    size_t _poolWidth, _poolHeight;
    OSType _poolFormat;
}

+ (int)tileSize { return SPStaticTile; }

- (instancetype)initWithDevice:(id<MTLDevice>)device error:(NSError **)error {
    if (!(self = [super init])) return nil;
    NSError *failure = nil;
    // The kernel ships in the app's default library; resolve it through the
    // image that defines this class so test hosts load the same library.
    id<MTLLibrary> library = [device newDefaultLibraryWithBundle:[NSBundle bundleForClass:SPStaticTileRestorer.class] error:&failure]
        ?: [device newDefaultLibrary];
    id<MTLFunction> function = [library newFunctionWithName:@"spRestoreStaticTiles"];
    _pipeline = function ? [device newComputePipelineStateWithFunction:function error:&failure] : nil;
    if (!_pipeline || _pipeline.maxTotalThreadsPerThreadgroup < (NSUInteger)(SPStaticTile * SPStaticTile)) {
        if (error) *error = failure ?: [NSError errorWithDomain:@"app.openduckframe.static-tiles" code:1
            userInfo:@{NSLocalizedDescriptionKey: @"静态区域还原着色器不可用"}];
        return nil;
    }
    _device = device;
    id<MTLFunction> nv12 = [library newFunctionWithName:@"spRestoreStaticNV12"];
    if (nv12) _nv12Pipeline = [device newComputePipelineStateWithFunction:nv12 error:nil];
    if (_nv12Pipeline.maxTotalThreadsPerThreadgroup < (NSUInteger)(SPStaticTile * SPStaticTile))
        _nv12Pipeline = nil;
    _queue = [device newCommandQueue];
    _counter = [device newBufferWithLength:2 * sizeof(uint32_t) options:MTLResourceStorageModeShared];
    if (!_queue || !_counter || CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, device, NULL, &_cache) != kCVReturnSuccess) {
        if (error) *error = [NSError errorWithDomain:@"app.openduckframe.static-tiles" code:2
            userInfo:@{NSLocalizedDescriptionKey: @"静态区域还原资源创建失败"}];
        return nil;
    }
    return self;
}

- (void)dealloc {
    if (_cache) CFRelease(_cache);
    if (_pool) CVPixelBufferPoolRelease(_pool);
}

// Output buffers are recycled; a new IOSurface per generated frame costs
// more than the tile pass itself.
- (CVPixelBufferRef)createOutputWidth:(size_t)width height:(size_t)height format:(OSType)format {
    if (!_pool || _poolWidth != width || _poolHeight != height || _poolFormat != format) {
        if (_pool) CVPixelBufferPoolRelease(_pool);
        _pool = NULL;
        NSDictionary *attributes = @{(id)kCVPixelBufferPixelFormatTypeKey: @(format),
            (id)kCVPixelBufferWidthKey: @(width), (id)kCVPixelBufferHeightKey: @(height),
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{}, (id)kCVPixelBufferMetalCompatibilityKey: @YES};
        if (CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL, (__bridge CFDictionaryRef)attributes, &_pool) != kCVReturnSuccess) _pool = NULL;
        _poolWidth = width; _poolHeight = height; _poolFormat = format;
    }
    CVPixelBufferRef output = NULL;
    if (_pool) CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, _pool, &output);
    if (output) CVBufferRemoveAllAttachments(output);
    return output;
}

- (CVMetalTextureRef)textureFor:(CVPixelBufferRef)buffer plane:(size_t)plane {
    CVMetalTextureRef ref = NULL;
    const bool planar = CVPixelBufferIsPlanar(buffer);
    MTLPixelFormat format = !planar ? MTLPixelFormatBGRA8Unorm : (plane ? MTLPixelFormatRG8Unorm : MTLPixelFormatR8Unorm);
    CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, _cache, buffer, NULL, format,
        planar ? CVPixelBufferGetWidthOfPlane(buffer, plane) : CVPixelBufferGetWidth(buffer),
        planar ? CVPixelBufferGetHeightOfPlane(buffer, plane) : CVPixelBufferGetHeight(buffer), plane, &ref);
    return ref;
}

- (CVPixelBufferRef)copyRestoringGenerated:(CVPixelBufferRef)generated
                                  previous:(CVPixelBufferRef)previous
                                   current:(CVPixelBufferRef)current
                               staticTiles:(uint32_t *)staticTiles
                                totalTiles:(uint32_t *)totalTiles {
    return [self copyRestoring:generated previous:previous current:current format:kCVPixelFormatType_32BGRA
                   staticTiles:staticTiles totalTiles:totalTiles];
}

- (CVPixelBufferRef)copyRestoringNV12Generated:(CVPixelBufferRef)generated
                                      previous:(CVPixelBufferRef)previous
                                       current:(CVPixelBufferRef)current
                                   staticTiles:(uint32_t *)staticTiles
                                    totalTiles:(uint32_t *)totalTiles {
    if (!_nv12Pipeline || !generated || !previous || !current) return NULL;
    OSType format = CVPixelBufferGetPixelFormatType(generated);
    if (format != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange &&
        format != kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) return NULL;
    // Identical numbers with different colorimetry do not represent the same pixels.
    for (CFStringRef key : {kCVImageBufferYCbCrMatrixKey, kCVImageBufferColorPrimariesKey, kCVImageBufferTransferFunctionKey}) {
        id reference = nil;
        for (CVPixelBufferRef buffer : {generated, previous, current}) {
            id value = CFBridgingRelease(CVBufferCopyAttachment(buffer, key, NULL));
            if (reference && value && ![value isEqual:reference]) return NULL;
            if (value) reference = value;
        }
    }
    return [self copyRestoring:generated previous:previous current:current format:format
                   staticTiles:staticTiles totalTiles:totalTiles];
}

- (CVPixelBufferRef)copyRestoring:(CVPixelBufferRef)generated previous:(CVPixelBufferRef)previous
                           current:(CVPixelBufferRef)current format:(OSType)format
                       staticTiles:(uint32_t *)staticTiles totalTiles:(uint32_t *)totalTiles {
    if (!generated || !previous || !current) return NULL;
    const size_t width = CVPixelBufferGetWidth(generated), height = CVPixelBufferGetHeight(generated);
    const bool planar = format != kCVPixelFormatType_32BGRA;
    if (width == 0 || height == 0 || (planar && ((width | height) & 1))) return NULL;
    for (CVPixelBufferRef buffer : {generated, previous, current}) {
        if (CVPixelBufferGetPixelFormatType(buffer) != format ||
            CVPixelBufferGetWidth(buffer) != width || CVPixelBufferGetHeight(buffer) != height) return NULL;
        if (planar && (CVPixelBufferGetPlaneCount(buffer) != 2 ||
            CVPixelBufferGetWidthOfPlane(buffer, 0) != width || CVPixelBufferGetHeightOfPlane(buffer, 0) != height ||
            CVPixelBufferGetWidthOfPlane(buffer, 1) != width/2 || CVPixelBufferGetHeightOfPlane(buffer, 1) != height/2)) return NULL;
    }
    CVPixelBufferRef output = [self createOutputWidth:width height:height format:format];
    if (!output) return NULL;
    const CVPixelBufferRef buffers[] = {previous, current, generated, output};
    CVMetalTextureRef refs[8] = {};
    const NSUInteger count = planar ? 8 : 4;
    BOOL ready = YES;
    for (NSUInteger i = 0; i < count && ready; ++i) {
        refs[i] = [self textureFor:buffers[i % 4] plane:i / 4];
        ready = refs[i] && CVMetalTextureGetTexture(refs[i]);
    }
    BOOL completed = NO;
    const uint32_t tilesX = (uint32_t)((width + SPStaticTile - 1) / SPStaticTile);
    const uint32_t tilesY = (uint32_t)((height + SPStaticTile - 1) / SPStaticTile);
    uint32_t restored = 0; bool strokes = false;
    if (ready) {
        auto *counts = (uint32_t *)_counter.contents;
        counts[0] = counts[1] = 0;
        id<MTLCommandBuffer> command = [_queue commandBuffer];
        id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
        [encoder setComputePipelineState:planar ? _nv12Pipeline : _pipeline];
        for (NSUInteger i = 0; i < count; ++i) [encoder setTexture:CVMetalTextureGetTexture(refs[i]) atIndex:i];
        [encoder setBuffer:_counter offset:0 atIndex:0];
        [encoder setBytes:&_detail length:sizeof(_detail) atIndex:1];
        [encoder dispatchThreadgroups:MTLSizeMake(tilesX, tilesY, 1)
                threadsPerThreadgroup:MTLSizeMake(SPStaticTile, SPStaticTile, 1)];
        [encoder endEncoding];
        [command commit];
        [command waitUntilCompleted];
        completed = command.status == MTLCommandBufferStatusCompleted;
        if (completed) { restored = counts[0]; strokes = counts[1] != 0; }
    }
    for (CVMetalTextureRef ref : refs) if (ref) CFRelease(ref);
    CVMetalTextureCacheFlush(_cache, 0);
    if (completed) {
        if (staticTiles) *staticTiles = restored;
        if (totalTiles) *totalTiles = tilesX * tilesY;
    }
    if (!completed || (restored == 0 && !strokes && _detail <= 0)) { CVPixelBufferRelease(output); return NULL; }
    CVBufferPropagateAttachments(generated, output);
    return output;
}

@end
