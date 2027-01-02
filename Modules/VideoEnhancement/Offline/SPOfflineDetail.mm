#import "SPOfflineDetail.h"
#import "SPOfflinePolicy.hpp"
#import "SPOfflineResample.hpp"
#import "SPOfflineShaders.hpp"
#import "SPOfflineColor.hpp"
#import <CoreML/CoreML.h>
#import <Metal/Metal.h>
#include <atomic>
#include <chrono>
#include <simd/simd.h>

using namespace sp::offline;

namespace {
using Clock = std::chrono::steady_clock;
using Texture = id<MTLTexture>;
using Commands = id<MTLCommandBuffer>;
using Encoder = id<MTLComputeCommandEncoder>;
using Pipeline = id<MTLComputePipelineState>;

NSError *detailError(NSString *text, NSError *cause = nil) {
    NSMutableDictionary *info = [@{NSLocalizedDescriptionKey:text} mutableCopy];
    if (cause) info[NSUnderlyingErrorKey] = cause;
    return [NSError errorWithDomain:@"app.openduckframe.offline-detail" code:1 userInfo:info];
}

struct Kernels {
    id<MTLDevice> device;
    Pipeline extract, clamp, luma, compose, color, resize, residual, restore, sharpen, sharpenInset, sharpenPicture, decode420, encode420;
    id<MTLCommandQueue> queue;
    NSError *error;

    Kernels() {
        device = MTLCreateSystemDefaultDevice();
        NSError *cause = nil;
        id<MTLLibrary> library = [device newLibraryWithSource:offlineShaders options:nil error:&cause];
        auto build = [&](NSString *name, Pipeline __strong &pipeline) {
            id<MTLFunction> function = [library newFunctionWithName:name];
            if (function) pipeline = [device newComputePipelineStateWithFunction:function error:&cause];
            return pipeline != nil;
        };
        if (!library || !build(@"extractLuma", extract) || !build(@"clampLuma", clamp) ||
            !build(@"lumaRows", luma) || !build(@"compose", compose) || !build(@"colorRows", color) ||
            !build(@"resizeColor", resize) || !build(@"residual", residual) || !build(@"restore", restore) ||
            !build(@"sharpen", sharpen) || !build(@"sharpenInset", sharpenInset) || !build(@"sharpenPicture", sharpenPicture) ||
            !build(@"decode420", decode420) || !build(@"encode420", encode420) ||
            !(queue = [device newCommandQueue]))
            error = detailError(@"Cannot prepare Metal scaling", cause);
    }
};

const Kernels &kernels() {
    static const Kernels shared;
    return shared;
}

Texture surface(CVPixelBufferRef p, MTLPixelFormat format, size_t plane = 0) {
    IOSurfaceRef io = CVPixelBufferGetIOSurface(p);
    bool planar = CVPixelBufferIsPlanar(p);
    auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
        width:planar ? CVPixelBufferGetWidthOfPlane(p, plane) : CVPixelBufferGetWidth(p)
        height:planar ? CVPixelBufferGetHeightOfPlane(p, plane) : CVPixelBufferGetHeight(p) mipmapped:NO];
    desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    desc.storageMode = MTLStorageModeShared;
    if (io) return [kernels().device newTextureWithDescriptor:desc iosurface:io plane:plane];
    return format == MTLPixelFormatRGBA16Float ? [kernels().device newTextureWithDescriptor:desc] : nil;
}

Texture privateRGBA(size_t width, size_t height) {
    auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
        width:width height:height mipmapped:NO];
    desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    desc.storageMode = MTLStorageModePrivate;
    return [kernels().device newTextureWithDescriptor:desc];
}

// The original synchronous API also accepts ordinary, non-IOSurface frames.
// Only those callers transfer at the endpoints. Export pools map directly.
bool transferEndpoint(CVPixelBufferRef p, Texture texture, bool upload) {
    if (CVPixelBufferGetIOSurface(p)) return true;
    CVPixelBufferLockFlags flags = upload ? kCVPixelBufferLock_ReadOnly : 0;
    if (CVPixelBufferLockBaseAddress(p, flags)) return false;
    MTLRegion region = MTLRegionMake2D(0, 0, texture.width, texture.height);
    void *base = CVPixelBufferGetBaseAddress(p);
    size_t stride = CVPixelBufferGetBytesPerRow(p);
    if (upload) [texture replaceRegion:region mipmapLevel:0 withBytes:base bytesPerRow:stride];
    else [texture getBytes:base bytesPerRow:stride fromRegion:region mipmapLevel:0];
    CVPixelBufferUnlockBaseAddress(p, flags);
    return true;
}

void dispatch(Encoder encoder, Pipeline pipeline, size_t width, size_t height) {
    [encoder setComputePipelineState:pipeline];
    [encoder dispatchThreads:MTLSizeMake(width, height, 1)
        threadsPerThreadgroup:MTLSizeMake(pipeline.threadExecutionWidth, 8, 1)];
}

simd_float3 lumaWeights(NSDictionary *colors) {
    auto w = weights(colors[(id)kCVImageBufferYCbCrMatrixKey]).value_or(rec709);
    float r = w.red, b = w.blue;
    return {r, 1 - r - b, b};
}

bool convert(Encoder e, Texture rgba, CVPixelBufferRef result, CVPixelBufferRef input420 = nullptr, float sharpness = 0) {
    CVPixelBufferRef yuv = input420 ?: result;
    Texture y = surface(yuv, MTLPixelFormatR16Unorm), uv = surface(yuv, MTLPixelFormatRG16Unorm, 1);
    if (!y || !uv) return false;
    // Joined movies can change matrix halfway, so a decoded picture's own tag comes first.
    id matrix = CFBridgingRelease(CVBufferCopyAttachment(yuv, kCVImageBufferYCbCrMatrixKey, nullptr)) ?:
        CFBridgingRelease(CVBufferCopyAttachment(result, kCVImageBufferYCbCrMatrixKey, nullptr));
    auto m = conversion(matrix, isHDRTransfer(CFBridgingRelease(CVBufferCopyAttachment(
        yuv, kCVImageBufferTransferFunctionKey, nullptr))));
    if (!m) return false;
    [e setTexture:rgba atIndex:0];
    [e setTexture:y atIndex:1];
    [e setTexture:uv atIndex:2];
    [e setBytes:&*m length:sizeof(*m) atIndex:0];
    if (!input420) [e setBytes:&sharpness length:sizeof(sharpness) atIndex:1];
    const auto &k = kernels();
    dispatch(e, input420 ? k.decode420 : k.encode420, uv.width, uv.height);
    return true;
}

struct Scale {
    id<MTLBuffer> x, y;
    simd_uint2 horizontal, vertical;

    bool prepare(CGSize from, CGSize to, Filter filter, unsigned columns = 0) {
        auto upload = [&](const Axis &axis, simd_uint2 &shape) {
            shape = {columns ?: (unsigned)to.width, axis.taps};
            return [kernels().device newBufferWithBytes:axis.table.data() length:axis.table.size() * sizeof(Tap)
                options:MTLResourceStorageModeShared];
        };
        x = upload(Axis(from.width, to.width, filter), horizontal);
        y = upload(Axis(from.height, to.height, filter), vertical);
        return x && y;
    }

    void encode(Encoder encoder, Texture src, Texture dst, Pipeline finish, bool turned = false) const {
        const auto &k = kernels();
        for (unsigned first = 0; first < dst.width; first += horizontal.x) {
            size_t count = std::min<size_t>(horizontal.x, dst.width - first);
            [encoder setTexture:src atIndex:0];
            [encoder setBuffer:x offset:first * horizontal.y * sizeof(Tap) atIndex:1];
            [encoder setBytes:&horizontal length:sizeof(horizontal) atIndex:2];
            if (finish == k.compose) [encoder setBytes:&turned length:sizeof(turned) atIndex:4];
            dispatch(encoder, finish == k.compose ? k.luma : k.color, count, turned ? src.width : src.height);
            [encoder setTexture:dst atIndex:0];
            [encoder setBuffer:y offset:0 atIndex:1];
            [encoder setBytes:&vertical length:sizeof(vertical) atIndex:2];
            if (finish == k.resize) [encoder setBytes:&first length:sizeof(first) atIndex:4];
            dispatch(encoder, finish, count, dst.height);
        }
    }
};

// Use the surface directly whenever the model accepts its pitch. For a rejected
// padded layout only, expose a tight shared Metal buffer and blit at that boundary.
struct Tensor {
    Texture texture;
    MLMultiArray *array;
    id<MTLBuffer> tight;

    bool prepare(size_t w, size_t h, MLFeatureDescription *feature, NSError **error) {
        NSDictionary *attrs = @{(id)kCVPixelBufferIOSurfacePropertiesKey:@{}, (id)kCVPixelBufferMetalCompatibilityKey:@YES};
        CVPixelBufferRef p = nullptr;
        if (CVPixelBufferCreate(nullptr, w, h, kCVPixelFormatType_OneComponent16Half,
                                (__bridge CFDictionaryRef)attrs, &p)) return false;
        NSArray *shape = @[@1, @1, @(h), @(w)];
        texture = surface(p, MTLPixelFormatR16Float);
        array = [[MLMultiArray alloc] initWithPixelBuffer:p shape:shape];
        bool padded = CVPixelBufferGetBytesPerRow(p) != 2*w;
        CVPixelBufferRelease(p);
        if (!texture || !array) return false;
        if ([feature isAllowedValue:[MLFeatureValue featureValueWithMultiArray:array]]) return true;
        if (!padded) return false;
        tight = [kernels().device newBufferWithLength:2*w*h options:MTLResourceStorageModeShared];
        if (!tight) return false;
        array = [[MLMultiArray alloc] initWithDataPointer:tight.contents shape:shape dataType:MLMultiArrayDataTypeFloat16
            strides:@[@(h*w), @(h*w), @(w), @1] deallocator:nil error:error];
        return array && [feature isAllowedValue:[MLFeatureValue featureValueWithMultiArray:array]];
    }

    void blit(Commands commands, bool toModel) const {
        if (!tight) return;
        auto b = [commands blitCommandEncoder];
        MTLSize size = MTLSizeMake(texture.width, texture.height, 1);
        if (toModel)
            [b copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0) sourceSize:size
                toBuffer:tight destinationOffset:0 destinationBytesPerRow:2*size.width destinationBytesPerImage:0];
        else
            [b copyFromBuffer:tight sourceOffset:0 sourceBytesPerRow:2*size.width sourceBytesPerImage:0 sourceSize:size
                toTexture:texture destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0,0,0)];
        [b endEncoding];
    }
};

struct Pass {
    MLModel *model;
    MLDictionaryFeatureProvider *provider;
    Tensor input;

    bool prepare(NSURL *url, CGSize size, NSError **error) {
        MLModelConfiguration *config = [MLModelConfiguration new];
        config.computeUnits = MLComputeUnitsAll;
        if (@available(macOS 14.4, *)) {
            MLOptimizationHints *hints = [MLOptimizationHints new];
            hints.reshapeFrequency = MLReshapeFrequencyHintInfrequent;
            config.optimizationHints = hints;
        }
        model = [MLModel modelWithContentsOfURL:url configuration:config error:error];
        if (!model || !input.prepare(size.width, size.height, model.modelDescription.inputDescriptionsByName[@"input"], error))
            return false;
        provider = [[MLDictionaryFeatureProvider alloc] initWithDictionary:@{@"input":input.array} error:error];
        return provider != nil;
    }

    bool predict(const Tensor &out, NSError **error) const {
        MLPredictionOptions *options = [MLPredictionOptions new];
        options.outputBackings = @{@"output":out.array};
        id<MLFeatureProvider> result = [model predictionFromFeatures:provider options:options error:error];
        if (!result) return false;
        // outputBackings is a proposal. Never read stale data if Core ML ignored it.
        if ([result featureValueForName:@"output"].multiArrayValue == out.array) return true;
        *error = detailError(@"The detail model did not use its output backing");
        return false;
    }
};

struct Slot {
    dispatch_semaphore_t available = dispatch_semaphore_create(1);
    Tensor output;
};
}

BOOL SPOfflineConvertColor(CVPixelBufferRef source, CVPixelBufferRef result, float sharpness) {
    const auto &k = kernels();
    bool encode = CVPixelBufferIsPlanar(result);
    CVPixelBufferRef rgb = encode ? source : result;
    if (k.error || !CVPixelBufferGetIOSurface(rgb)) return NO;
    Texture rgba = surface(rgb, MTLPixelFormatRGBA16Float);
    Commands commands = rgba ? [k.queue commandBuffer] : nil;
    Encoder e = [commands computeCommandEncoder];
    if (!e) return NO;
    bool ok = convert(e, rgba, result, encode ? nullptr : source, sharpness);
    [e endEncoding];
    if (!ok) return NO;
    [commands commit];
    [commands waitUntilCompleted];
    return commands.status == MTLCommandBufferStatusCompleted;
}

BOOL SPOfflineCrop(CVPixelBufferRef source, CVPixelBufferRef result, CGPoint origin) {
    Texture src = surface(source, MTLPixelFormatRGBA16Float);
    Texture dst = surface(result, MTLPixelFormatRGBA16Float);
    Commands commands = src && dst ? [kernels().queue commandBuffer] : nil;
    auto blit = [commands blitCommandEncoder];
    if (!blit) return NO;
    [blit copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(origin.x, origin.y, 0)
               sourceSize:MTLSizeMake(dst.width, dst.height, 1) toTexture:dst destinationSlice:0
         destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    [blit endEncoding];
    [commands commit];
    [commands waitUntilCompleted];
    return commands.status == MTLCommandBufferStatusCompleted;
}

static BOOL sharpen(Pipeline kernel, float amount, CVPixelBufferRef source, CVPixelBufferRef result, CVPixelBufferRef encoded,
                    CVPixelBufferRef original, CGPoint origin, float sharpness, NSDictionary *colors, NSError **error) {
    const auto &k = kernels();
    Texture bars = original ? surface(original, MTLPixelFormatRGBA16Float) : nil;
    Texture src = k.error ? nil : surface(source, MTLPixelFormatRGBA16Float);
    Texture dst = k.error ? nil : surface(result, MTLPixelFormatRGBA16Float);
    Commands commands = src && dst && (!original || bars) && transferEndpoint(source, src, true) ? [k.queue commandBuffer] : nil;
    Encoder e = [commands computeCommandEncoder];
    if (e) {
        const simd_float3 rgb = lumaWeights(colors);
        [e setTexture:src atIndex:0];
        [e setTexture:dst atIndex:1];
        [e setBytes:&rgb length:sizeof(rgb) atIndex:3];
        [e setBytes:&amount length:sizeof(amount) atIndex:4];
        if (bars) {
            simd_uint2 offset = {unsigned(origin.x), unsigned(origin.y)};
            [e setTexture:bars atIndex:2];
            [e setBytes:&offset length:sizeof(offset) atIndex:5];
        }
        dispatch(e, kernel, dst.width, dst.height);
        bool ok = !encoded || convert(e, dst, encoded, nullptr, sharpness);
        [e endEncoding];
        if (ok) {
            [commands commit];
            [commands waitUntilCompleted];
            if (commands.status == MTLCommandBufferStatusCompleted && transferEndpoint(result, dst, false)) return YES;
        }
    }
    if (error) *error = k.error ?: detailError(@"Cannot sharpen the frame", commands.error);
    return NO;
}

BOOL SPOfflineSharpenGenerated(CVPixelBufferRef generated, CVPixelBufferRef result, CVPixelBufferRef encoded,
                               CVPixelBufferRef original, CGPoint origin, NSDictionary *colors, NSError **error,
                               float sharpness) {
    // Measured on film and animation: a quarter matches the detail of the neighbouring originals.
    const auto &k = kernels();
    return sharpen(original ? k.sharpenInset : k.sharpen, 0.25f, generated, result, encoded, original, origin, sharpness, colors, error);
}

BOOL SPOfflineSharpenPicture(CVPixelBufferRef source, CVPixelBufferRef result, float sharpness, NSDictionary *colors, NSError **error) {
    return sharpen(kernels().sharpenPicture, sharpness, source, result, nullptr, nullptr, CGPointZero, 0, colors, error);
}

@implementation SPOfflineDetailTask {
    dispatch_group_t _done;
    Clock::time_point _start;
    NSError *_error;
    id _original, _result;
}

- (instancetype)initWithOriginal:(CVPixelBufferRef)src result:(CVPixelBufferRef)dst {
    if ((self = [super init])) {
        _done = dispatch_group_create();
        dispatch_group_enter(_done);
        _start = Clock::now();
        _original = (__bridge id)src;
        _result = (__bridge id)dst;
    }
    return self;
}

- (void)finish:(NSError *)error {
    _seconds = std::chrono::duration<double>(Clock::now() - _start).count();
    _error = error;
    _original = _result = nil;
    dispatch_group_leave(_done);
}

- (BOOL)wait:(NSError **)error {
    dispatch_group_wait(_done, DISPATCH_TIME_FOREVER);
    if (error) *error = _error;
    return !_error;
}
@end

@implementation SPOfflineDetail {
    dispatch_queue_t _inference;
    dispatch_group_t _pending;
    std::atomic_bool _cancelled;
    id<MTLCommandQueue> _before, _after;
    std::vector<Pass> _passes;
    Slot _slots[2];
    bool _turned; // The model takes 1920 across and 1080 down, so a portrait picture goes through on its side.
    unsigned _next;
    Scale _color, _luma, _down, _up;
    Texture _small, _scaled;
    id<MTLBuffer> _rows;
    simd_float3 _rgb;
}

- (instancetype)initForResize:(CGSize)source target:(CGSize)target error:(NSError **)error {
    return [self initScaling:source target:target colors:nil error:error];
}

- (instancetype)initWithSource:(CGSize)source target:(CGSize)target colors:(NSDictionary *)colors error:(NSError **)error {
    return [self initScaling:source target:target colors:colors ?: @{} error:error];
}

- (instancetype)initScaling:(CGSize)source target:(CGSize)target colors:(NSDictionary *)colors error:(NSError **)error {
    if (!(self = [super init])) return nil;
    const auto &k = kernels();
    if (k.error) {
        if (error) *error = k.error;
        return nil;
    }
    _inference = dispatch_queue_create("app.openduckframe.offline-model", DISPATCH_QUEUE_SERIAL);
    _pending = dispatch_group_create();
    _after = [k.device newCommandQueue];
    NSError *cause = nil;
    // Resize-only can start at 4K or larger. Work in column strips instead
    // of keeping a full float4 frame. Detail already needs rows for the cubic passes.
    unsigned columns = colors ? target.width : std::min(target.width, 256.);
    size_t bytes = size_t(source.height * columns) * sizeof(simd_float4);
    bool ok = _after && _color.prepare(source, target, Filter::lanczos5, columns);
    if (colors) {
        _before = [k.device newCommandQueue];
        ok = ok && _before && [self prepareModel:source target:target colors:colors error:&cause];
        bytes = std::max(bytes, size_t(source.width * target.height) * sizeof(simd_float4));
        if (ok) {
            Texture luma = _slots[0].output.texture;
            bytes = std::max(bytes, (_turned ? luma.width : luma.height) * size_t(target.width) * sizeof(float));
        }
    }
    if (ok) _rows = [k.device newBufferWithLength:bytes options:MTLResourceStorageModePrivate];
    if (_rows) return self;
    if (error) *error = detailError(@"Cannot prepare frame scaling", cause);
    return nil;
}

- (BOOL)prepareModel:(CGSize)source target:(CGSize)target colors:(NSDictionary *)colors error:(NSError **)error {
    _rgb = lumaWeights(colors);
    NSURL *url = [NSBundle.mainBundle URLForResource:@"ArtCNN_C4F32" withExtension:@"mlmodelc"];
    if (!url) {
        *error = detailError(@"The bundled detail model is missing");
        return NO;
    }
    _turned = source.height > source.width;
    auto turn = [&](CGSize s) { return _turned ? CGSizeMake(s.height, s.width) : s; };
    CGSize size = turn(source);
    _passes.resize(detailPasses(source, target));
    for (auto &pass : _passes) {
        if (!pass.prepare(url, size, error)) return NO;
        size = CGSizeMake(2 * size.width, 2 * size.height);
    }
    for (auto &slot : _slots)
        if (!slot.output.prepare(size.width, size.height, _passes.back().model.modelDescription.outputDescriptionsByName[@"output"], error))
            return NO;
    _small = privateRGBA(source.width, source.height);
    return _small && _luma.prepare(turn(size), target, Filter::lanczos5) && _down.prepare(target, source, Filter::cubic) &&
        _up.prepare(source, target, Filter::cubic);
}

- (Commands)process:(Texture)src into:(Texture)dst yuv:(CVPixelBufferRef)yuv slot:(Slot &)slot error:(NSError **)error {
    const auto &k = kernels();
    // Core ML consumes a completed surface, not a Metal command encoder.
    // Only the final prediction needs two backings. Earlier passes run serially.
    for (size_t i = 0; i < _passes.size(); ++i) {
        if (_cancelled.load()) return nil;
        Pass &pass = _passes[i];
        Commands pre = [_before commandBuffer];
        if (i) pass.input.blit(pre, false);
        Encoder e = [pre computeCommandEncoder];
        if (!e) return nil;
        [e setTexture:i ? pass.input.texture : src atIndex:0];
        if (!i) {
            [e setTexture:pass.input.texture atIndex:1];
            [e setBytes:&_rgb length:sizeof(_rgb) atIndex:3];
            [e setBytes:&_turned length:sizeof(_turned) atIndex:4];
        }
        Texture grid = i ? pass.input.texture : src;
        dispatch(e, i ? k.clamp : k.extract, grid.width, grid.height);
        [e endEncoding];
        pass.input.blit(pre, true);
        [pre commit];
        [pre waitUntilCompleted];
        if (pre.status != MTLCommandBufferStatusCompleted) {
            *error = pre.error;
            return nil;
        }
        Tensor &out = i+1 < _passes.size() ? _passes[i+1].input : slot.output;
        if (_cancelled.load() || !pass.predict(out, error)) return nil;
    }
    if (_cancelled.load()) return nil;
    // One ordered command buffer per result, sharing row storage and residual
    // across frames on this queue while the next prediction runs independently.
    Commands post = [_after commandBuffer];
    slot.output.blit(post, false);
    Encoder e = [post computeCommandEncoder];
    if (!e) return nil;
    [e setBuffer:_rows offset:0 atIndex:0];
    _color.encode(e, src, dst, k.resize);
    if (!_passes.empty()) {
        [e setBytes:&_rgb length:sizeof(_rgb) atIndex:3];
        _luma.encode(e, slot.output.texture, dst, k.compose, _turned);
        [e setTexture:src atIndex:1];
        for (int i = 0; i < 3; ++i) {
            _down.encode(e, dst, _small, k.residual);
            _up.encode(e, _small, dst, k.restore);
        }
    }
    bool ok = !yuv || convert(e, dst, yuv, nullptr, _sharpness);
    [e endEncoding];
    return ok ? post : nil;
}

- (SPOfflineDetailTask *)submit:(CVPixelBufferRef)original into:(CVPixelBufferRef)result {
    Slot *slot = &_slots[_next++ % 2];
    dispatch_semaphore_wait(slot->available, DISPATCH_TIME_FOREVER);
    SPOfflineDetailTask *task = [[SPOfflineDetailTask alloc] initWithOriginal:original result:result];
    dispatch_group_enter(_pending);
    auto finish = ^(NSError *error) {
        if (self->_cancelled.load()) error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSUserCancelledError userInfo:nil];
        [task finish:error];
        dispatch_semaphore_signal(slot->available);
        dispatch_group_leave(self->_pending);
    };
    dispatch_async(_inference, ^{
        @autoreleasepool {
            NSError *cause = nil;
            CVPixelBufferRef yuv = CVPixelBufferIsPlanar(result) ? result : nullptr;
            // Only the ordered post queue uses this intermediate, even with both slots in flight.
            if (yuv && !self->_scaled)
                self->_scaled = privateRGBA(CVPixelBufferGetWidth(result), CVPixelBufferGetHeight(result));
            Texture src = surface(original, MTLPixelFormatRGBA16Float);
            Texture dst = yuv ? self->_scaled : surface(result, MTLPixelFormatRGBA16Float);
            if (!src || !dst || !transferEndpoint(original, src, true)) {
                finish(detailError(@"Cannot map frame surfaces"));
                return;
            }
            Commands post = [self process:src into:dst yuv:yuv slot:*slot error:&cause];
            if (!post) {
                finish(detailError(@"Cannot scale the frame", cause));
                return;
            }
            [post addCompletedHandler:^(Commands done) {
                NSError *error = done.error;
                if (!error && !yuv && !transferEndpoint(result, dst, false)) error = detailError(@"Cannot copy the scaled frame");
                finish(error);
            }];
            [post commit];
        }
    });
    return task;
}

- (void)cancelAndWait {
    _cancelled.store(true);
    dispatch_group_wait(_pending, DISPATCH_TIME_FOREVER);
}

- (BOOL)upscale:(CVPixelBufferRef)original into:(CVPixelBufferRef)result error:(NSError **)error {
    return [[self submit:original into:result] wait:error];
}
@end
