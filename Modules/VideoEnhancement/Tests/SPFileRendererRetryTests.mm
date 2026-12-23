#import "SPMetalRenderer.h"
#import "SPFileLanczosScaler.h"
#include <atomic>
#include <cassert>

// No window or physical display. Withhold the drawable to deterministically
// exercise the retry path without changing the renderer's commit accounting.
static std::atomic<int> calls{0};
static std::atomic<int64_t> latestPTS{0};
static dispatch_semaphore_t attempt, held, released;
@interface SPOutputLifetime : NSObject @end
@implementation SPOutputLifetime
- (void)dealloc { dispatch_semaphore_signal(released); }
@end
static void (^finishScale)(void);

@interface SPRetryLayer : CAMetalLayer @end
@implementation SPRetryLayer
- (id<CAMetalDrawable>)nextDrawable {
    dispatch_semaphore_signal(attempt);
    return nil;
}
@end

@interface SPRetryScaler : SPFileLanczosScaler @end
@implementation SPRetryScaler
- (BOOL)submit:(CVPixelBufferRef)source ptsUs:(int64_t)pts completion:(void (^)(CVPixelBufferRef, NSError *))done {
    ++calls;
    latestPTS.store(pts);
    CVPixelBufferRef result = NULL;
    NSDictionary *attrs = @{(id)kCVPixelBufferIOSurfacePropertiesKey:@{}, (id)kCVPixelBufferMetalCompatibilityKey:@YES};
    assert(CVPixelBufferCreate(NULL, 64, 64, CVPixelBufferGetPixelFormatType(source),
                               (__bridge CFDictionaryRef)attrs, &result) == kCVReturnSuccess);
    CVBufferSetAttachment(result, CFSTR("retry-lifetime"), (__bridge CFTypeRef)[SPOutputLifetime new], kCVAttachmentMode_ShouldNotPropagate);
    if (pts == 222) {
        finishScale = ^{ done(result, nil); };
        dispatch_semaphore_signal(held);
    } else {
        done(result, nil);
    }
    return YES;
}
@end

static void waitFor(dispatch_semaphore_t event) {
    assert(!dispatch_semaphore_wait(event, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)));
}

int main() { @autoreleasepool {
    attempt = dispatch_semaphore_create(0);
    held = dispatch_semaphore_create(0);
    released = dispatch_semaphore_create(0);
    SPRetryLayer *layer = [SPRetryLayer layer];
    layer.drawableSize = CGSizeMake(64, 64);
    SPMetalRenderer *renderer = [[SPMetalRenderer alloc] initWithLayer:layer logId:999];
    NSError *error = nil;
    SPRetryScaler *scaler = [[SPRetryScaler alloc] initWithDevice:renderer.device width:64 height:64 error:&error];
    assert(scaler);
    CVPixelBufferRef source = NULL;
    NSDictionary *attrs = @{(id)kCVPixelBufferIOSurfacePropertiesKey:@{}, (id)kCVPixelBufferMetalCompatibilityKey:@YES};
    assert(CVPixelBufferCreate(NULL, 32, 32, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                               (__bridge CFDictionaryRef)attrs, &source) == kCVReturnSuccess);
    [renderer setFileLanczosScaler:scaler];
    auto submit = [&](int64_t pts) {
        BOOL accepted = [renderer renderPixelBuffer:source original:source ptsUs:pts presented:^(double) { abort(); }];
        assert(accepted);
    };
    submit(111);
    for (int i = 0; i < 3; ++i) waitFor(attempt);
    assert(calls.load() == 1);
    // The exact same address and PTS still constitute a new submission.
    submit(111);
    for (int i = 0; i < 3; ++i) waitFor(attempt);
    assert(calls.load() == 2);
    submit(222);
    waitFor(held);
    [renderer discardPendingSubmits];
    for (int i = 0; i < 100; ++i) submit(300 + i);
    assert(calls.load() == 3);
    finishScale(); finishScale = nil;
    for (int i = 0; i < 3; ++i) waitFor(attempt);
    assert(calls.load() == 4 && latestPTS.load() == 399);
    // A seek plus bypass may render immediately while retired inference runs.
    submit(222);
    waitFor(held);
    [renderer setFileViewMode:1];
    submit(500);
    waitFor(attempt);
    assert(calls.load() == 5);
    finishScale(); finishScale = nil;
    [renderer setSubmitsSuspended:YES];
    [renderer setFileViewMode:2];
    for (int i = 0; i < 100; ++i) submit(600 + i);
    assert(calls.load() == 5);
    [renderer setSubmitsSuspended:NO];
    [renderer kickSubmitDrain];
    for (int i = 0; i < 3; ++i) waitFor(attempt);
    assert(calls.load() == 6 && latestPTS.load() == 699);
    [renderer discardPendingSubmits];
    for (int i = 0; i < 6; ++i) waitFor(released);
    assert(renderer.committedFrameCount == 0 && renderer.hardRenderFailureCount == 0);
    CVPixelBufferRelease(source);
    puts("Renderer retry, same-PTS replacement, retired scaler, burst, suspension and commit accounting passed");
}}
