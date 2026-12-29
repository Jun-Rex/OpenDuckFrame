#import "SPMetalFXDenoiser.h"
#include "ShaderSource.h"

@implementation SPMetalFXDenoiser {
    id<MTLComputePipelineState> _pipeline;
    id<MTLTexture> _filtered;
    float _parameters[2];
}

- (instancetype)initWithDevice:(id<MTLDevice>)device
                         width:(NSUInteger)width height:(NSUInteger)height
                        format:(MTLPixelFormat)format usage:(MTLTextureUsage)usage
                         level:(NSString *)level error:(NSError **)error {
    if (!(self = [super init])) return nil;
    float radius;
    if ([level isEqual:@"light"]) { radius = 11; _parameters[1] = 0.55f; }
    else if ([level isEqual:@"medium"]) { radius = 21; _parameters[1] = 0.80f; }
    else if ([level isEqual:@"strong"]) { radius = 32; _parameters[1] = 1.0f; }
    else return nil;
    _level = [level copy];
    _parameters[0] = (255.0f/radius) * (255.0f/radius);

    id<MTLLibrary> library = [device newDefaultLibraryWithBundle:[NSBundle bundleForClass:self.class] error:nil];
    id<MTLFunction> kernel = [library newFunctionWithName:@"spCleanBeforeScaling"];
    if (!kernel) {
        library = [device newLibraryWithSource:@(kSPShaderSource) options:nil error:error];
        kernel = [library newFunctionWithName:@"spCleanBeforeScaling"];
    }
    if (!kernel) return nil;
    _pipeline = [device newComputePipelineStateWithFunction:kernel error:error];
    if (!_pipeline) return nil;
    auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:NO];
    desc.storageMode = MTLStorageModePrivate;
    desc.usage = usage | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    _filtered = [device newTextureWithDescriptor:desc];
    return _filtered ? self : nil;
}

- (id<MTLTexture>)encode:(id<MTLTexture>)source command:(id<MTLCommandBuffer>)command {
    if (source.width!=_filtered.width || source.height!=_filtered.height ||
        source.pixelFormat!=_filtered.pixelFormat) return nil;
    id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
    if (!encoder) return nil;
    [encoder setComputePipelineState:_pipeline];
    [encoder setTexture:source atIndex:0];
    [encoder setTexture:_filtered atIndex:1];
    [encoder setBytes:_parameters length:sizeof(_parameters) atIndex:0];
    const NSUInteger tw=_pipeline.threadExecutionWidth;
    [encoder dispatchThreads:MTLSizeMake(source.width,source.height,1)
          threadsPerThreadgroup:MTLSizeMake(tw, MIN((NSUInteger)8, _pipeline.maxTotalThreadsPerThreadgroup/tw),1)];
    [encoder endEncoding];
    return _filtered;
}
@end
