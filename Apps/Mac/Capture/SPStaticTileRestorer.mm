#import "SPStaticTileRestorer.h"
#include <initializer_list>
#include <arm_neon.h>
#include <algorithm>
#include <vector>

static const int SPStaticTile = 16;

namespace {
// BT.709 luma in 1/5000 of an 8-bit code. The 1-2-1 blur uses the
// unrounded values, including the samples on the other side of a tile.
uint32x4_t gameLuma(uint16x4_t blue, uint16x4_t green, uint16x4_t red) {
    return vmlal_n_u16(vmlal_n_u16(vmull_n_u16(blue, 361), green, 3576), red, 1063);
}

void loadGameRow(const uint8_t *bgra, uint32_t *row, size_t width) {
    for (size_t x = 0; x < width; x += 8) {
        auto p = vld4_u8(bgra + x*4);
        auto b = vmovl_u8(p.val[0]), g = vmovl_u8(p.val[1]), r = vmovl_u8(p.val[2]);
        vst1q_u32(row+x, gameLuma(vget_low_u16(b), vget_low_u16(g), vget_low_u16(r)));
        vst1q_u32(row+x+4, gameLuma(vget_high_u16(b), vget_high_u16(g), vget_high_u16(r)));
    }
    row[-1] = row[0];
    row[width] = row[width-1];
}

uint32x4_t horizontalLuma(const uint32_t *p) {
    return vaddq_u32(vaddq_u32(vld1q_u32(p-1), vld1q_u32(p+1)), vshlq_n_u32(vld1q_u32(p), 1));
}

int16x4_t gameDetail(const uint32_t *a, const uint32_t *b, const uint32_t *c, float scale) {
    auto sum = vaddq_u32(vaddq_u32(horizontalLuma(a), horizontalLuma(c)), vshlq_n_u32(horizontalLuma(b), 1));
    auto delta = vreinterpretq_s32_u32(vsubq_u32(vshlq_n_u32(vld1q_u32(b), 4), sum));
    return vmovn_s32(vcvtnq_s32_f32(vmulq_n_f32(vcvtq_f32_s32(delta), scale)));
}
}

@implementation SPStaticTileRestorer {
    id<MTLDevice> _device;
    id<MTLCommandQueue> _queue;
    id<MTLComputePipelineState> _pipeline, _nv12Pipeline;
    id<MTLBuffer> _counter;
    CVMetalTextureCacheRef _cache;
    CVPixelBufferPoolRef _pool;
    size_t _poolWidth, _poolHeight;
    OSType _poolFormat;
    std::vector<uint32_t> _lumaRows;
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

// The shader can restore a stroke only when a changing tile contains
// stable dark *and* light pixels. Check a superset on the green channel.
// If it might contain a stroke, use the full classifier for the pair.
- (NSIndexSet *)staticMaskForPrevious:(CVPixelBufferRef)a current:(CVPixelBufferRef)b {
    if (!a || !b || CVPixelBufferGetPixelFormatType(a)!=kCVPixelFormatType_32BGRA ||
        CVPixelBufferGetPixelFormatType(b)!=kCVPixelFormatType_32BGRA) return nil;
    const size_t w=CVPixelBufferGetWidth(a), h=CVPixelBufferGetHeight(a);
    if (w%SPStaticTile || CVPixelBufferGetWidth(b)!=w || CVPixelBufferGetHeight(b)!=h) return nil;
    if (CVPixelBufferLockBaseAddress(a,kCVPixelBufferLock_ReadOnly)) return nil;
    if (CVPixelBufferLockBaseAddress(b,kCVPixelBufferLock_ReadOnly)) {
        CVPixelBufferUnlockBaseAddress(a,kCVPixelBufferLock_ReadOnly);
        return nil;
    }
    const auto p=(const uint8_t *)CVPixelBufferGetBaseAddress(a);
    const auto q=(const uint8_t *)CVPixelBufferGetBaseAddress(b);
    const size_t sa=CVPixelBufferGetBytesPerRow(a), sb=CVPixelBufferGetBytesPerRow(b);
    // The two locked inputs are immutable. Inspect independent runs
    // of whole tile rows and combine them in raster order. Any possible
    // stroke in a changing tile requires the normal GPU pass.
    const size_t rows=(h+SPStaticTile-1)/SPStaticTile;
    const size_t chunks=w*h>=(1u<<20) ? 4 : 1;
    NSMutableIndexSet *parts[4]={};
    auto slices=parts;
    auto inspect=^(size_t i) {
        auto keep=[NSMutableIndexSet indexSet];
        const size_t first=i*rows/chunks, end=(i+1)*rows/chunks;
        NSUInteger tile=first*(w/SPStaticTile);
        for (size_t y=first*SPStaticTile; y<end*SPStaticTile; y+=SPStaticTile) for (size_t x=0; x<w; x+=SPStaticTile,++tile) {
            auto changed=vdupq_n_u8(0), low=vdupq_n_u8(255), high=vdupq_n_u8(0);
            for (size_t r=y; r<std::min(y+SPStaticTile,h); ++r) {
                auto u=vld4q_u8(p+r*sa+x*4), v=vld4q_u8(q+r*sb+x*4);
                for (int c=0; c<4; ++c) changed=vorrq_u8(changed,veorq_u8(u.val[c],v.val[c]));
                low=vminq_u8(low,vmaxq_u8(u.val[1],v.val[1]));
                high=vmaxq_u8(high,vminq_u8(u.val[1],v.val[1]));
            }
            if (!vmaxvq_u8(changed)) [keep addIndex:tile];
            else if (vminvq_u8(low)<=25 && vmaxvq_u8(high)>=230) return;
        }
        slices[i]=keep;
    };
    if (chunks==1) inspect(0);
    else dispatch_apply(chunks,DISPATCH_APPLY_AUTO,inspect);
    CVPixelBufferUnlockBaseAddress(b,kCVPixelBufferLock_ReadOnly);
    CVPixelBufferUnlockBaseAddress(a,kCVPixelBufferLock_ReadOnly);
    for (size_t i=1; i<chunks; ++i) {
        if (!parts[i]) return nil;
        [parts[0] addIndexes:parts[i]];
    }
    return parts[0];
}

- (BOOL)restoreMask:(NSIndexSet *)mask current:(CVPixelBufferRef)current
          toPrivate:(CVPixelBufferRef)generated totalTiles:(uint32_t *)total {
    if (!mask || !current || !generated || current==generated ||
        CVPixelBufferGetPixelFormatType(current)!=kCVPixelFormatType_32BGRA ||
        CVPixelBufferGetPixelFormatType(generated)!=kCVPixelFormatType_32BGRA) return NO;
    const size_t w=CVPixelBufferGetWidth(current), h=CVPixelBufferGetHeight(current);
    if (w%SPStaticTile || CVPixelBufferGetWidth(generated)!=w || CVPixelBufferGetHeight(generated)!=h) return NO;
    const size_t columns=w/SPStaticTile;
    *total=(uint32_t)(columns*((h+SPStaticTile-1)/SPStaticTile));
    if (!mask.count) return YES;
    if (mask.lastIndex>=*total || CVPixelBufferLockBaseAddress(current,kCVPixelBufferLock_ReadOnly)) return NO;
    if (CVPixelBufferLockBaseAddress(generated,0)) {
        CVPixelBufferUnlockBaseAddress(current,kCVPixelBufferLock_ReadOnly);
        return NO;
    }
    auto src=(const uint8_t *)CVPixelBufferGetBaseAddress(current);
    auto dst=(uint8_t *)CVPixelBufferGetBaseAddress(generated);
    const size_t read=CVPixelBufferGetBytesPerRow(current), write=CVPixelBufferGetBytesPerRow(generated);
    [mask enumerateIndexesUsingBlock:^(NSUInteger index, BOOL *) {
        const size_t x=(index%columns)*SPStaticTile*4, y=(index/columns)*SPStaticTile;
        for (size_t r=y; r<std::min(h,y+SPStaticTile); ++r)
            memcpy(dst+r*write+x,src+r*read+x,SPStaticTile*4);
    }];
    CVPixelBufferUnlockBaseAddress(generated,0);
    CVPixelBufferUnlockBaseAddress(current,kCVPixelBufferLock_ReadOnly);
    return YES;
}

- (CVPixelBufferRef)copyGameDetail:(CVPixelBufferRef)generated current:(CVPixelBufferRef)current
                             mask:(NSIndexSet *)mask totalTiles:(uint32_t *)total {
    const OSType format = kCVPixelFormatType_32BGRA;
    if (!mask || !generated || !current || !(_detail > 0 && _detail <= 1) ||
        CVPixelBufferGetPixelFormatType(generated) != format || CVPixelBufferGetPixelFormatType(current) != format)
        return nullptr;
    const size_t w = CVPixelBufferGetWidth(generated), h = CVPixelBufferGetHeight(generated);
    if (!w || !h || w % SPStaticTile || CVPixelBufferGetWidth(current) != w || CVPixelBufferGetHeight(current) != h)
        return nullptr;
    auto output = [self createOutputWidth:w height:h format:format];
    if (!output) return nullptr;
    if (CVPixelBufferLockBaseAddress(generated, kCVPixelBufferLock_ReadOnly)) {
        CVPixelBufferRelease(output);
        return nullptr;
    }
    if (CVPixelBufferLockBaseAddress(output, 0)) {
        CVPixelBufferUnlockBaseAddress(generated, kCVPixelBufferLock_ReadOnly);
        CVPixelBufferRelease(output);
        return nullptr;
    }
    const auto src = (const uint8_t *)CVPixelBufferGetBaseAddress(generated);
    const auto dst = (uint8_t *)CVPixelBufferGetBaseAddress(output);
    const auto read = CVPixelBufferGetBytesPerRow(generated), write = CVPixelBufferGetBytesPerRow(output);
    // Each worker needs just three rows with room for the two edge taps.
    const size_t chunks = w*h >= (1u<<19) ? 4 : 1;
    const size_t pitch = w+16;
    _lumaRows.resize(3*pitch*chunks);
    auto rows = _lumaRows.data();
    const float scale = _detail / (5000.f*16);
    auto paint = ^(size_t part) {
        const size_t first = part*h/chunks, end = (part+1)*h/chunks;
        if (first == end) return;
        auto a = rows+4+part*3*pitch, b = a+pitch, c = b+pitch;
        loadGameRow(src+(first ? first-1 : 0)*read, a, w);
        loadGameRow(src+first*read, b, w);
        for (size_t y = first; y < end; ++y) {
            loadGameRow(src+std::min(h-1,y+1)*read, c, w);
            for (size_t x = 0; x < w; x += 8) {
                auto offset = vcombine_s16(gameDetail(a+x,b+x,c+x,scale), gameDetail(a+x+4,b+x+4,c+x+4,scale));
                auto p = vld4_u8(src+y*read+x*4);
                for (int i = 0; i < 3; ++i)
                    p.val[i] = vqmovun_s16(vaddq_s16(vreinterpretq_s16_u16(vmovl_u8(p.val[i])), offset));
                vst4_u8(dst+y*write+x*4, p);
            }
            auto tmp = a; a = b; b = c; c = tmp;
        }
    };
    if (chunks == 1) paint(0);
    else dispatch_apply(chunks, DISPATCH_APPLY_AUTO, paint);
    CVPixelBufferUnlockBaseAddress(output, 0);
    CVPixelBufferUnlockBaseAddress(generated, kCVPixelBufferLock_ReadOnly);
    if (![self restoreMask:mask current:current toPrivate:output totalTiles:total]) {
        CVPixelBufferRelease(output);
        return nullptr;
    }
    CVBufferPropagateAttachments(generated, output);
    return output;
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
