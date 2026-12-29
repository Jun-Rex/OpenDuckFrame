#import "SPGamePredictor.h"
#include "SPGamePredictionPolicy.hpp"
#import <QuartzCore/QuartzCore.h>
#import <CoreML/CoreML.h>
#include <initializer_list>
#include <cmath>
#include <cstring>

static constexpr unsigned SPDensePan = 65 * 65, SPWidePan = SPDensePan + 33 * 33;

static NSError *SPPredictionError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"app.openduckframe.game-prediction" code:code
                          userInfo:@{NSLocalizedDescriptionKey:message}];
}

// An optional 7×7 Core ML correlation stage replaces the 49 offset tests
// in spGameMatch. It only produces coarse costs. The camera prior, sub-tile
// search, confidence networks and warp stay on Metal.
@interface SPGameMotionSearch : NSObject
@property(nonatomic, strong) id<MTLComputePipelineState> pack, refine;
@property(nonatomic, strong) id<MTLBuffer> luma, costs;
- (BOOL)predict;
@end

@implementation SPGameMotionSearch {
    MLModel *_model;
    MLPredictionOptions *_options;
    MLDictionaryFeatureProvider *_input;
    MLMultiArray *_output;
}

static MLMultiArray *motionArray(id<MTLBuffer> buffer, int depth, int rows, int columns) {
    return [[MLMultiArray alloc] initWithDataPointer:buffer.contents
        shape:@[@1, @(depth), @(rows), @(columns)] dataType:MLMultiArrayDataTypeFloat16
        strides:@[@(depth*rows*columns), @(rows*columns), @(columns), @1]
        deallocator:^(void *) { (void)buffer; } error:NULL];
}

- (instancetype)initWithDevice:(id<MTLDevice>)device library:(id<MTLLibrary>)library model:(MLModel *)model {
    if (!(self = [super init])) return nil;
    id<MTLFunction> pack = [library newFunctionWithName:@"spGameMotionInput"];
    id<MTLFunction> refine = [library newFunctionWithName:@"spGameMotionRefine"];
    if (!pack || !refine) return nil;
    _pack = [device newComputePipelineStateWithFunction:pack error:NULL];
    _refine = [device newComputePipelineStateWithFunction:refine error:NULL];
    if (!_pack || _refine.threadExecutionWidth != 32) return nil;
    _luma = [device newBufferWithLength:2*294*518*sizeof(__fp16) options:MTLResourceStorageModeShared];
    _costs = [device newBufferWithLength:49*72*128*sizeof(__fp16) options:MTLResourceStorageModeShared];
    if (!_luma || !_costs) return nil;
    MLMultiArray *pair = motionArray(_luma, 2, 294, 518);
    _output = motionArray(_costs, 49, 72, 128);
    if (!pair || !_output) return nil;
    _input = [[MLDictionaryFeatureProvider alloc] initWithDictionary:@{@"luma":pair} error:NULL];
    _options = [MLPredictionOptions new];
    _options.outputBackings = @{@"cost":_output};
    _model = model;
    // Compile and warm the real shape on a background queue, not on a frame.
    if (!_input || ![self predict]) return nil;
    return self;
}

- (BOOL)predict {
    id<MLFeatureProvider> result = [_model predictionFromFeatures:_input options:_options error:NULL];
    MLMultiArray *cost = [result featureValueForName:@"cost"].multiArrayValue;
    if (!cost || cost.dataType != _output.dataType || ![cost.shape isEqual:_output.shape] ||
        ![cost.strides isEqual:_output.strides]) return NO;
    // Output backings are a proposal. Some runtimes allocate their own.
    if (cost == _output) return YES;
    __block BOOL valid = NO;
    [cost getBytesWithHandler:^(const void *bytes, NSInteger length) {
        valid = length >= (NSInteger)self->_costs.length;
        if (valid && bytes != self->_costs.contents)
            memcpy(self->_costs.contents, bytes, self->_costs.length);
    }];
    return valid;
}

@end

@interface SPGamePredictor ()
@property(atomic, strong) SPGameMotionSearch *motionSearch;
@end

@implementation SPGamePredictor {
    id<MTLLibrary> _library;
    BOOL _motionAttempted;
    sp::GameMotionBudget _motionBudget;
    id<MTLCommandQueue> _queue;
    id<MTLComputePipelineState> _panSearch, _panSelect, _match, _forecast, _warp;
    id<MTLBuffer> _matches, _counts, _panScores, _pan;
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
    _library = library;
    _motionBackend = @"metal";
    _motionBudgetMilliseconds = 3;
    _panSearch = pipeline(@"spGamePan");
    _panSelect = pipeline(@"spGameSelectPan");
    _match = pipeline(@"spGameMatch");
    _forecast = pipeline(@"spGameForecast");
    _warp = pipeline(@"spGameWarp");
    _queue = [device newCommandQueue];
    _panScores = [device newBufferWithLength:SPWidePan*2*sizeof(float) options:MTLResourceStorageModeShared];
    _pan = [device newBufferWithLength:8*sizeof(float) options:MTLResourceStorageModeShared];
    _counts = [device newBufferWithLength:3*sizeof(uint32_t) options:MTLResourceStorageModeShared];
    if (_panSearch.threadExecutionWidth != 32 || _panSelect.threadExecutionWidth != 32 || !_panScores || !_pan ||
        _match.threadExecutionWidth != 32 || !_forecast || !_warp || !_queue || !_counts ||
        CVMetalTextureCacheCreate(NULL, NULL, device, NULL, &_cache) != kCVReturnSuccess) {
        if (error) *error = failure ?: SPPredictionError(1, @"Game prediction requires the Metal motion kernels.");
        return nil;
    }
    return self;
}

- (void)prepareNeuralMotion {
    if (@available(macOS 14.4, *)) {
        NSURL *url = [[NSBundle bundleForClass:self.class] URLForResource:@"ODFGameMotion" withExtension:@"mlmodelc"];
        if (!url) return;
        MLModelConfiguration *configuration = [MLModelConfiguration new];
        configuration.computeUnits = MLComputeUnitsCPUAndNeuralEngine;
        __weak SPGamePredictor *weakSelf = self;
        [MLComputePlan loadContentsOfURL:url configuration:configuration completionHandler:^(MLComputePlan *plan, NSError *) {
            // Do not offload to the CPU just because the model can be loaded.
            NSArray *layers = plan.modelStructure.neuralNetwork.layers;
            if (!layers.count || !weakSelf) return;
            for (MLModelStructureNeuralNetworkLayer *layer in layers) {
                MLComputePlanDeviceUsage *use = [plan computeDeviceUsageForNeuralNetworkLayer:layer];
                if (![use.preferredComputeDevice isKindOfClass:MLNeuralEngineComputeDevice.class]) return;
            }
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                SPGamePredictor *owner = weakSelf;
                if (!owner) return;
                MLModel *model = [MLModel modelWithContentsOfURL:url configuration:configuration error:NULL];
                if (model) owner.motionSearch = [[SPGameMotionSearch alloc] initWithDevice:owner->_queue.device
                    library:owner->_library model:model];
            });
        }];
    }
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
    return [self copyPredictionFrom:previous current:current mouseDeltaX:0 mouseDeltaY:0 error:error];
}

- (CVPixelBufferRef)copyPredictionFrom:(CVPixelBufferRef)previous
                                current:(CVPixelBufferRef)current
                            mouseDeltaX:(double)dx mouseDeltaY:(double)dy
                                  error:(NSError **)error {
    return [self copyPredictionFrom:previous current:current phase:0.5 mouseDeltaX:dx mouseDeltaY:dy error:error];
}

- (CVPixelBufferRef)copyPredictionFrom:(CVPixelBufferRef)previous
                                current:(CVPixelBufferRef)current
                                  phase:(double)phase
                            mouseDeltaX:(double)dx mouseDeltaY:(double)dy
                                  error:(NSError **)error {
    const double start = CACurrentMediaTime();
    _lastSceneMotion = CGPointZero;
    _motionBackend = @"metal";
    _lastMouseCompensated = NO;
    _lastMilliseconds = _lastConfidence = 0;
    if (error) *error = nil;
    if (!previous || !current || !(float(phase) > 0 && phase <= 0.5)) return NULL;
    const size_t w = CVPixelBufferGetWidth(current), h = CVPixelBufferGetHeight(current);
    const OSType fmt = CVPixelBufferGetPixelFormatType(current);
    const bool nv12 = fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                      fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
    if ((!nv12 && fmt != kCVPixelFormatType_32BGRA) || w < 16 || h < 16 ||
        CVPixelBufferGetWidth(previous) != w || CVPixelBufferGetHeight(previous) != h ||
        CVPixelBufferGetPixelFormatType(previous) != fmt) return NULL;

    uint32_t params[4] = {nv12 ? (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ? 1u : 2u) : 0u};
    const float horizon = (float)phase;
    std::memcpy(&params[3], &horizon, sizeof(horizon));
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
    const CVPixelBufferRef buffers[] = {previous, current, output, current, previous};
    const MTLPixelFormat color = MTLPixelFormatBGRA8Unorm;
    CVMetalTextureRef refs[5] = {};
    bool ready = true;
    for (int i = 0; i < (nv12 ? 5 : 3); ++i) {
        const size_t plane = i >= 3;
        const MTLPixelFormat type = (i == 2 || !nv12) ? color : (plane ? MTLPixelFormatRG8Unorm : MTLPixelFormatR8Unorm);
        CVMetalTextureCacheCreateTextureFromImage(NULL, _cache, buffers[i], NULL, type, w >> plane,
                                                  h >> plane, plane, &refs[i]);
        if (!refs[i] || !CVMetalTextureGetTexture(refs[i])) { ready = false; break; }
    }
    auto *counts = (uint32_t *)_counts.contents;
    counts[0] = counts[1] = counts[2] = 0;
    id<MTLCommandBuffer> commands = ready ? [_queue commandBuffer] : nil;
    id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
    const uint32_t searchOptions[] = {(w >= 160 && h >= 160) ? SPWidePan : SPDensePan, params[0]};
    bool attemptedSearch = false;
    if (encoder) {
        const MTLSize tiles = MTLSizeMake(_flow.width,_flow.height,1);
        const MTLSize group = MTLSizeMake(32,1,1);
        float mouse[2] = {};
        if (std::isfinite(dx) && std::isfinite(dy) && std::abs(dx) <= 64 && std::abs(dy) <= 64) {
            mouse[0] = (float)dx;
            mouse[1] = (float)dy;
        }
        [encoder setComputePipelineState:_panSearch];
        [encoder setTexture:CVMetalTextureGetTexture(refs[0]) atIndex:0];
        [encoder setTexture:CVMetalTextureGetTexture(refs[1]) atIndex:1];
        [encoder setBuffer:_panScores offset:0 atIndex:0];
        [encoder setBytes:params length:sizeof(uint32_t) atIndex:1];
        [encoder setBytes:searchOptions length:sizeof(searchOptions) atIndex:3];
        [encoder dispatchThreadgroups:MTLSizeMake(searchOptions[0],1,1) threadsPerThreadgroup:group];
        [encoder setComputePipelineState:_panSelect];
        [encoder setBuffer:_pan offset:0 atIndex:1];
        [encoder setBytes:mouse length:sizeof(mouse) atIndex:2];
        [encoder dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:group];
        // A fixed 128×72 cost field contains up to 2048×1152 source pixels.
        // Keep other sizes on Metal. No input is resized to fit the model.
        BOOL candidate = _usesNeuralMotion && w >= 640 && h >= 360 && w <= 2048 && h <= 1152;
        if (candidate && !_motionAttempted) {
            _motionAttempted = YES;
            [self prepareNeuralMotion];
        }
        SPGameMotionSearch *search = candidate && _motionBudget.available(start) ? self.motionSearch : nil;
        BOOL neural = NO;
        if (search) {
            [encoder setComputePipelineState:search.pack];
            [encoder setBuffer:search.luma offset:0 atIndex:0];
            [encoder setBytes:params length:sizeof(uint32_t) atIndex:1];
            [encoder dispatchThreads:MTLSizeMake(518,294,1) threadsPerThreadgroup:MTLSizeMake(16,16,1)];
            [encoder endEncoding];
            [commands commit];
            [commands waitUntilCompleted];
            if (commands.status == MTLCommandBufferStatusCompleted) {
                attemptedSearch = true;
                neural = [search predict];
                commands = [_queue commandBuffer];
                encoder = [commands computeCommandEncoder];
                [encoder setTexture:CVMetalTextureGetTexture(refs[0]) atIndex:0];
                [encoder setTexture:CVMetalTextureGetTexture(refs[1]) atIndex:1];
            } else {
                encoder = nil;
            }
        }
        if (neural) {
            _motionBackend = @"coreml";
            [encoder setBuffer:search.costs offset:0 atIndex:3];
        }
        [encoder setComputePipelineState:neural ? search.refine : _match];
        [encoder setBuffer:_matches offset:0 atIndex:0];
        [encoder setBytes:params length:sizeof(uint32_t) atIndex:1];
        [encoder setBuffer:_pan offset:0 atIndex:2];
        [encoder dispatchThreadgroups:tiles threadsPerThreadgroup:group];
        [encoder setComputePipelineState:_forecast];
        [encoder setBuffer:_counts offset:0 atIndex:1];
        [encoder setTexture:_flow atIndex:0];
        [encoder dispatchThreads:tiles threadsPerThreadgroup:MTLSizeMake(8,8,1)];
        [encoder setComputePipelineState:_warp];
        [encoder setBuffer:_pan offset:0 atIndex:2];
        [encoder setBytes:params length:sizeof(params) atIndex:0];
        [encoder setTexture:CVMetalTextureGetTexture(refs[0]) atIndex:0];
        [encoder setTexture:CVMetalTextureGetTexture(refs[nv12 ? 3 : 1]) atIndex:2];
        [encoder setTexture:_flow atIndex:3];
        [encoder setTexture:CVMetalTextureGetTexture(refs[2]) atIndex:4];
        [encoder setTexture:CVMetalTextureGetTexture(refs[nv12 ? 4 : 0]) atIndex:5];
        [encoder dispatchThreads:MTLSizeMake(w,h,1) threadsPerThreadgroup:MTLSizeMake(16,16,1)];
        [encoder endEncoding];
        [commands commit];
        [commands waitUntilCompleted];
    }
    for (CVMetalTextureRef ref : refs) if (ref) CFRelease(ref);
    CVMetalTextureCacheFlush(_cache, 0);
    const double finished = CACurrentMediaTime();
    _lastMilliseconds = (finished-start)*1000;
    if (attemptedSearch)
        _motionBudget.record(finished, [_motionBackend isEqualToString:@"coreml"],
                             _lastMilliseconds, _motionBudgetMilliseconds);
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
    const auto *pan = static_cast<const float *>(_pan.contents);
    if (pan[4] >= 0.625f)
        _lastSceneMotion = CGPointMake(-pan[0], -pan[1]);
    _lastMouseCompensated = counts[2] > 0;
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
