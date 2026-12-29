#import "SPMetalRenderer.h"
#import <Metal/Metal.h>
#include <atomic>
#include <cassert>

// Interrupt submission exactly during callback registration, after encoding.
// The queue records present/commit requests without sending a drawable to Metal.
static dispatch_semaphore_t finished;
static std::atomic<int> presentations{0}, commits{0}, abandonedCompletions{0};
static void (^interrupt)(void);

@interface SPFenceLayer : CAMetalLayer
@property (nonatomic, strong) id<MTLTexture> texture;
@end
@implementation SPFenceLayer
- (id<CAMetalDrawable>)nextDrawable { return (id)self; }
- (void)addPresentedHandler:(MTLDrawablePresentedHandler)handler {}
@end

// Upscaling can stop working during a movie. The picture must still be shown.
@interface SPFailingScaler : NSObject
@end
@implementation SPFailingScaler
- (BOOL)submit:(CVPixelBufferRef)source ptsUs:(int64_t)ptsUs completion:(void (^)(CVPixelBufferRef, NSError *))completion {
    completion(NULL, [NSError errorWithDomain:@"test" code:1 userInfo:@{NSLocalizedDescriptionKey:@"scaler stopped"}]);
    return YES;
}
@end

@interface SPFenceCommand : NSObject
@property (nonatomic, strong) id<MTLCommandBuffer> actual;
@property (nonatomic, copy) MTLCommandBufferHandler completion;
@end
@implementation SPFenceCommand
- (id<MTLRenderCommandEncoder>)renderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)descriptor {
    return [self.actual renderCommandEncoderWithDescriptor:descriptor];
}
- (void)presentDrawable:(id<MTLDrawable>)drawable { ++presentations; }
- (void)addCompletedHandler:(MTLCommandBufferHandler)handler {
    self.completion = handler;
    interrupt();
}
- (void)commit {
    ++commits;
    self.completion(self.actual);
    self.completion = nil;
}
- (void)dealloc {
    // Metal can deliver a completion even for a command dropped before commit.
    // Exercise both this case and silent cancellation in a single run.
    if (_completion && !abandonedCompletions.load()) {
        assert(_actual.status == MTLCommandBufferStatusNotEnqueued);
        _completion(_actual);
        ++abandonedCompletions;
    }
    dispatch_semaphore_signal(finished);
}
@end
@interface SPFenceQueue : NSObject
@property (nonatomic, strong) id<MTLCommandQueue> actual;
@end
@implementation SPFenceQueue
- (id<MTLCommandBuffer>)commandBuffer {
    SPFenceCommand *command = [SPFenceCommand new];
    command.actual = [self.actual commandBuffer];
    return (id)command;
}
@end

int main() { @autoreleasepool {
    finished = dispatch_semaphore_create(0);
    SPFenceLayer *layer = [SPFenceLayer layer];
    layer.drawableSize = CGSizeMake(64, 64);
    SPMetalRenderer *renderer = [[SPMetalRenderer alloc] initWithLayer:layer logId:998];
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:layer.pixelFormat
        width:64 height:64 mipmapped:NO];
    desc.usage = MTLTextureUsageRenderTarget;
    layer.texture = [renderer.device newTextureWithDescriptor:desc];
    SPFenceQueue *probe = [SPFenceQueue new];
    probe.actual = [renderer.device newCommandQueue];
    [renderer setValue:probe forKey:@"queue"];
    CVPixelBufferRef source = NULL;
    NSDictionary *attrs = @{(id)kCVPixelBufferIOSurfacePropertiesKey:@{}, (id)kCVPixelBufferMetalCompatibilityKey:@YES};
    assert(CVPixelBufferCreate(NULL, 32, 32, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                              (__bridge CFDictionaryRef)attrs, &source) == kCVReturnSuccess);
    auto submit = [&](void (^action)(void)) {
        interrupt = action;
        assert([renderer renderPixelBuffer:source ptsUs:111 presented:^(double){ abort(); }]);
        assert(!dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)));
        // Wait for the final accounting under the renderer configuration lock.
        (void)[renderer outputModeDescription];
        interrupt = nil;
    };
    submit(^{ [renderer discardPendingSubmits]; });
    assert(abandonedCompletions == 1);
    submit(^{ [renderer setFileLanczosScaler:nil]; });
    submit(^{ [renderer setFileViewMode:1]; });
    submit(^{ [renderer setSubmitsSuspended:YES]; });
    [renderer discardPendingSubmits];
    [renderer setSubmitsSuspended:NO];
    fprintf(stderr, "Interrupted frames present=%d commit=%d counted=%llu\n", presentations.load(), commits.load(), renderer.committedFrameCount);
    assert(!presentations && !commits && !renderer.committedFrameCount);
    assert(renderer.lastCommittedPTSUs==INT64_MIN);
    submit(^{});
    assert(presentations == 1 && commits == 1 && renderer.committedFrameCount == 1);
    assert(renderer.lastCommittedPTSUs==111);
    [renderer discardPendingSubmits];
    assert(renderer.lastCommittedPTSUs==INT64_MIN && renderer.committedFrameCount==1);
    [renderer setFileViewMode:0];
    [renderer setFileLanczosScaler:(id)[SPFailingScaler new]];
    submit(^{}); submit(^{});
    assert(presentations == 3 && renderer.committedFrameCount == 3 && [renderer.fileScaleStatus isEqual:@"scaler stopped"]);
    [renderer setFileLanczosScaler:nil];
    submit(^{});
    assert(presentations == 4 && !renderer.fileScaleStatus.length);
    CVPixelBufferRelease(source);
    puts("Renderer commit fence regression passed");
}}
