#import <AppKit/AppKit.h>
#import <VideoToolbox/VideoToolbox.h>
#import <mach/mach_time.h>
#import <dlfcn.h>
#include <algorithm>
#include <atomic>
#include <memory>
#import "SPLowLatencyEngine.h"
#include "SPGameMotionInput.hpp"
#import "SPLiveProcessor.h"

@interface SPLowLatencyEngine (VerificationTesting)
- (void)setVerificationDelayForTesting:(double)seconds;
@end

@interface SPLiveProcessor (GameTesting)
- (void)easeGameAt:(double)nowMs;
@end

@interface SPLiveProcessor (VideoDetailTesting)
- (void)resetSchedulerOnQueue;
- (void)advanceVideoDetailAt:(double)nowMs;
- (double)matchedTargetFPS;
@end

static double elapsedMS(uint64_t start) {
    mach_timebase_info_data_t base; mach_timebase_info(&base);
    return (double)(mach_absolute_time()-start)*base.numer/base.denom/1e6;
}

// Window captures arrive as 420v without extended pixels; display captures as BGRA.
static CVPixelBufferRef source(int width, int height, int offset, OSType format=kCVPixelFormatType_32BGRA) {
    CVPixelBufferRef buffer = NULL;
    CVPixelBufferCreate(NULL, width, height, format,
        (__bridge CFDictionaryRef)@{(id)kCVPixelBufferIOSurfacePropertiesKey:@{},
                                    (id)kCVPixelBufferMetalCompatibilityKey:@YES}, &buffer);
    if (!buffer) return NULL;
    CVPixelBufferLockBaseAddress(buffer, 0);
    if (format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) {
        uint8_t *luma=(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(buffer,0), *chroma=(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(buffer,1);
        size_t lumaStride=CVPixelBufferGetBytesPerRowOfPlane(buffer,0), chromaStride=CVPixelBufferGetBytesPerRowOfPlane(buffer,1);
        for (int y=0; y<height; ++y) for (int x=0; x<width; ++x)
            luma[y*lumaStride+x]=(x>width/3+offset && x<width/3+offset+100 && y>height/3 && y<height*2/3) ? 220 : 30;
        for (int y=0; y<height/2; ++y) memset(chroma+y*chromaStride, 128, (size_t)width);
        CVPixelBufferUnlockBaseAddress(buffer, 0);
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
        return buffer;
    }
    uint8_t *base = (uint8_t *)CVPixelBufferGetBaseAddress(buffer);
    size_t stride = CVPixelBufferGetBytesPerRow(buffer);
    for (int y=0; y<height; ++y) for (int x=0; x<width; ++x) {
        uint8_t *p=base+y*stride+x*4;
        uint8_t value=(x>width/3+offset && x<width/3+offset+100 && y>height/3 && y<height*2/3) ? 230 : 25;
        p[0]=p[1]=p[2]=value; p[3]=255;
    }
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    return buffer;
}

static NSDictionary *runSize(int width, int height, NSInteger slots, int preset=0, OSType format=kCVPixelFormatType_32BGRA) {
    SPLowLatencyEngine *engine=[NSClassFromString(@"SPLowLatencyEngine") new];
    NSError *prepareError=nil;
    const uint64_t start=mach_absolute_time();
    BOOL prepared=[engine prepareLiveWidth:width height:height frames:slots processingPreset:preset error:&prepareError];
    const double prepareMS=elapsedMS(start);
    if (!prepared) return @{@"ok":@NO, @"error":prepareError.localizedDescription ?: @"prepare", @"prepareMS":@(prepareMS)};
    NSInteger maxDimension=1280, maxPixels=1280*720;
    if (@available(macOS 27.0, *)) {
        maxDimension=[VTLowLatencyFrameInterpolationConfiguration maximumDimensionForSpatialScaleFactor:1];
        maxPixels=[VTLowLatencyFrameInterpolationConfiguration maximumPixelCountForSpatialScaleFactor:1];
    }
    BOOL bounded=engine.width>0 && engine.height>0 && !(engine.width&1) && !(engine.height&1) &&
        (maxDimension<=0 || (engine.width<=maxDimension && engine.height<=maxDimension)) &&
        (maxPixels<=0 || (int64_t)engine.width*engine.height<=maxPixels);
    BOOL unchangedSmall=width!=1280 || height!=720 || (engine.width==width && engine.height==height);
    if (preset==720) bounded=bounded && engine.width<=1280 && engine.height<=1280 && (int64_t)engine.width*engine.height<=1280*720;
    CVPixelBufferRef a=source(width,height,0,format), b=source(width,height,24,format);
    NSArray *phases=slots==2 ? @[@0.25,@0.5,@0.75] : @[@0.5];
    dispatch_semaphore_t done=dispatch_semaphore_create(0);
    __block NSArray<SPOwnedPixelBuffer *> *outputs=nil;
    __block NSError *runError=nil;
    __block BOOL tokenOK=NO;
    BOOL submitted=a && b && [engine submitPrevious:a current:b previousPTS:CMTimeMake(0,30) currentPTS:CMTimeMake(1,30)
        phases:phases token:41 completion:^(uint64_t token, NSArray<SPOwnedPixelBuffer *> *frames, double seconds, NSError *error) {
            tokenOK=token==41; outputs=frames; runError=error; dispatch_semaphore_signal(done);
        }];
    BOOL finished=submitted && dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,20*NSEC_PER_SEC))==0;
    BOOL geometry=finished && outputs.count==phases.count, color=geometry;
    for (SPOwnedPixelBuffer *output in outputs) {
        geometry=geometry && CVPixelBufferGetWidth(output.buffer)==width && CVPixelBufferGetHeight(output.buffer)==height;
        CFTypeRef primaries=CVBufferGetAttachment(output.buffer,kCVImageBufferColorPrimariesKey,NULL);
        color=color && primaries && CFEqual(primaries,kCVImageBufferColorPrimaries_ITU_R_709_2);
    }
    BOOL sourceIntact=a && b && CVPixelBufferGetWidth(a)==width && CVPixelBufferGetHeight(b)==height;
    if(a) CVPixelBufferRelease(a); if(b) CVPixelBufferRelease(b);
    NSDictionary *report=@{@"ok":@(prepared && bounded && unchangedSmall && submitted && finished && geometry && color && tokenOK && !runError && sourceIntact),
        @"input":@[@(width),@(height)], @"processing":@[@(engine.width),@(engine.height)],
        @"processingPreset":@(preset), @"format":format==kCVPixelFormatType_32BGRA ? @"BGRA" : @"420v",
        @"phases":phases, @"outputCount":@(outputs.count), @"sourceGeometryPreserved":@(sourceIntact),
        @"outputGeometryPreserved":@(geometry), @"bt709Preserved":@(color), @"bounded":@(bounded),
        @"error":runError.localizedDescription ?: @"", @"fallbackReason":engine.preparationFallbackReason, @"prepareMS":@(prepareMS)};
    [engine invalidate]; return report;
}

// Three successive X4 pairs hold nine outputs, more than the reusable pool.
// The next pair can recycle released buffers without inheriting their metadata.
static NSDictionary *runRetainedOutput(int width, int height) {
    SPLowLatencyEngine *engine = [NSClassFromString(@"SPLowLatencyEngine") new];
    NSError *error = nil;
    if (![engine prepareLiveWidth:width height:height frames:2 processingPreset:720 error:&error])
        return @{@"ok":@NO, @"error":error.localizedDescription ?: @"prepare"};
    NSMutableArray<SPOwnedPixelBuffer *> *held = [NSMutableArray array];
    const CFStringRef marker = CFSTR("SPAppleLiveSizeTests.output");
    BOOL ok = YES;
    for (int i = 0; i < 4 && ok; ++i) { @autoreleasepool {
        CVPixelBufferRef a = source(width, height, i * 4);
        CVPixelBufferRef b = source(width, height, (i + 1) * 4);
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        __block NSArray<SPOwnedPixelBuffer *> *outputs = nil;
        BOOL submitted = a && b && [engine submitPrevious:a current:b
            previousPTS:CMTimeMake(i,24) currentPTS:CMTimeMake(i+1,24)
            phases:@[@0.25,@0.5,@0.75] token:i+1
            completion:^(uint64_t token, NSArray<SPOwnedPixelBuffer *> *frames, double, NSError *failure) {
                if (!failure && token == (uint64_t)i + 1) outputs = frames;
                dispatch_semaphore_signal(done);
            }];
        ok = submitted && dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW,20*NSEC_PER_SEC)) == 0
            && outputs.count == 3;
        if (a) CVPixelBufferRelease(a);
        if (b) CVPixelBufferRelease(b);
        if (!ok) break;
        for (SPOwnedPixelBuffer *box in outputs) {
            CVPixelBufferRef buffer = box.buffer;
            CFTypeRef primaries = CVBufferCopyAttachment(buffer, kCVImageBufferColorPrimariesKey, NULL);
            ok = ok && primaries && CFEqual(primaries, kCVImageBufferColorPrimaries_ITU_R_709_2)
                && CVPixelBufferGetWidth(buffer) == width && CVPixelBufferGetHeight(buffer) == height
                && !CVBufferHasAttachment(buffer, marker);
            if (primaries) CFRelease(primaries);
            for (SPOwnedPixelBuffer *other in held)
                ok = ok && CVPixelBufferGetIOSurface(buffer) != CVPixelBufferGetIOSurface(other.buffer);
            CVBufferSetAttachment(buffer, marker, kCFBooleanTrue, kCVAttachmentMode_ShouldNotPropagate);
            [held addObject:box];
        }
        if (i == 2) [held removeAllObjects];
    }}
    [engine invalidate];
    for (SPOwnedPixelBuffer *output in held) ok = ok && CVBufferHasAttachment(output.buffer, marker);
    return @{@"ok":@(ok), @"input":@[@(width),@(height)]};
}

// A verification callback later than the one-second bound fails preparation after one
// candidate instead of trying the next; one inside the bound is accepted.
static NSDictionary *runSlowVerification(double delay, BOOL expectPrepared) {
    SPLowLatencyEngine *engine=[NSClassFromString(@"SPLowLatencyEngine") new];
    [engine setVerificationDelayForTesting:delay];
    NSError *error=nil;
    const uint64_t start=mach_absolute_time();
    BOOL prepared=[engine prepareLiveWidth:1920 height:1200 frames:1 processingPreset:0 error:&error];
    const double ms=elapsedMS(start);
    BOOL ok=expectPrepared ? prepared && ms<1500 : !prepared && error.code==16 && ms<1500;
    NSDictionary *report=@{@"ok":@(ok), @"callbackDelayMS":@(delay*1000), @"prepared":@(prepared), @"prepareMS":@(ms),
        @"error":error.localizedDescription ?: @""};
    [engine invalidate]; return report;
}

static BOOL runVideoBudget() {
    SPLowLatencyEngine *engine=[NSClassFromString(@"SPLowLatencyEngine") new];
    NSError *error=nil;
    if (![engine prepareLiveWidth:2880 height:1800 frames:1 processingPreset:0 error:&error]) return NO;
    // Plenty of queue space must preserve the original. A tight queue with
    // a deliberately slow warm sample must restore the same output geometry.
    [engine setVerificationDelayForTesting:0.08];
    if (engine != [engine fitVideoQueueForWidth:2880 height:1800 byteBudget:512ull<<20 refreshHz:60 error:&error]) return NO;
    SPLowLatencyEngine *video=[engine fitVideoQueueForWidth:2880 height:1800 byteBudget:160ull<<20 refreshHz:60 error:&error];
    BOOL ok=video && !error && (int64_t)video.width*video.height<=1280*720 &&
        [video fitVideoQueueForWidth:2880 height:1800 byteBudget:160ull<<20 refreshHz:60 error:&error]==video;
    [video invalidate];
    return ok;
}

// Exercise the real fitted input cache. The same time is insufficient after a
// source change, and the same held identity is insufficient after a surface write.
static BOOL runLiveInputReuse() {
    SPLowLatencyEngine *engine=[NSClassFromString(@"SPLowLatencyEngine") new];
    if (![engine prepareLiveWidth:1600 height:900 frames:1 processingPreset:720 error:nullptr]) return NO;
    CVPixelBufferRef a=source(1600,900,0), b=source(1600,900,48);
    auto submit = [&](CVPixelBufferRef left, CVPixelBufferRef right, int t, uint64_t first, uint64_t second) {
        dispatch_semaphore_t done=dispatch_semaphore_create(0);
        __block BOOL ok=NO;
        BOOL submitted=[engine submitPrevious:left current:right previousPTS:CMTimeMake(t,30)
            currentPTS:CMTimeMake(t+1,30) previousIdentity:first currentIdentity:second
            phases:@[@0.5] token:1 completion:^(uint64_t, NSArray<SPOwnedPixelBuffer *> *frames, double, NSError *error) {
                ok=!error && frames.count==1 && CVPixelBufferGetWidth(frames[0].buffer)==1600 &&
                    CVPixelBufferGetHeight(frames[0].buffer)==900;
                dispatch_semaphore_signal(done);
            }];
        return submitted && !dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC)) && ok;
    };
    BOOL ok=a && b && submit(a,b,0,1,2) && submit(b,a,1,2,3) && engine.liveInputReuseCount==1 &&
        submit(a,b,2,8,9) && engine.liveInputReuseCount==1;
    if (ok) {
        CVPixelBufferLockBaseAddress(b,0);
        ((uint8_t *)CVPixelBufferGetBaseAddress(b))[0]^=255;
        CVPixelBufferUnlockBaseAddress(b,0);
        ok=submit(b,a,3,9,10) && engine.liveInputReuseCount==1 &&
           submit(a,b,5,10,11) && engine.liveInputReuseCount==1;
    }
    [engine invalidate];
    if (a) CVPixelBufferRelease(a);
    if (b) CVPixelBufferRelease(b);
    return ok && !engine.liveInputReuseCount;
}

// Automatic SR cannot add detail when its output is smaller than the source.
// A checked toggle must not take buffer time away from X2 in this case.
static NSDictionary *runPreservedPlan(BOOL scale) {
    SPLiveProcessor *p=[NSClassFromString(@"SPLiveProcessor") new];
    [p adoptSourceGeneration:1];
    SPLivePlanRequest *r=[NSClassFromString(@"SPLivePlanRequest") new];
    r.interpolationEnabled=YES; r.engineID=@"apple.lowlatency"; r.modelID=@"vt.llfi.temporal.1";
    r.captureSourceKind=SPLiveCaptureSourceKindWindow; r.automaticVideoCadence=YES;
    r.rateKind=SPLiveRateMultiplier; r.multiplier=2; r.displayRefreshHz=60;
    r.scaleEnabled=scale; r.scaleEngine=SPLiveScaleAppleLowLatencySR; r.srInputPreset=480;
    [p updateRequest:r];
    CVPixelBufferRef first=source(2880,1800,0);
    if (!first) { [p stop]; return @{@"ok":@NO}; }
    [p pushPixelBuffer:first ptsNum:0 ptsDen:30 host:mach_absolute_time() generation:1];
    CVPixelBufferRelease(first);
    for(int i=0;i<500 && !p.resolvedPlan.committed && !p.resolvedPlan.unavailableReason.length;++i) usleep(10000);
    NSDictionary *s=p.stats;
    BOOL ok=p.resolvedPlan.committed && !p.resolvedPlan.scaleActive &&
        [s[@"sourceDetailPreserved"] boolValue]==scale && [s[@"livePacing"][@"active"] boolValue] &&
        p.resolvedPlan.outputWidth==2880 && p.resolvedPlan.outputHeight==1800;
    NSDictionary *result=@{@"ok":@(ok),@"scaleRequested":@(scale),@"delay":s[@"delayMs"] ?: @0,
        @"error":p.resolvedPlan.unavailableReason ?: @""};
    [p stop]; return result;
}

// The rate follows the display, including a move that also changes the capture size.
static NSDictionary *runDisplayMoves(void) {
    SPLiveProcessor *p=[NSClassFromString(@"SPLiveProcessor") new];
    [p adoptSourceGeneration:1];
    SPLivePlanRequest *r=[NSClassFromString(@"SPLivePlanRequest") new];
    r.interpolationEnabled=YES; r.engineID=@"apple.lowlatency"; r.modelID=@"vt.llfi.temporal.2";
    r.captureSourceKind=SPLiveCaptureSourceKindWindow; r.automaticVideoCadence=YES; r.followsDisplayRate=YES;
    r.rateKind=SPLiveRateMultiplier; r.multiplier=4; r.displayRefreshHz=120;
    [p setRawCadenceRefreshHz:120 captureLimit:60 displayID:1];
    [p updateRequest:r];
    __block int pts=0;
    auto push=^(int width,int height) {
        CVPixelBufferRef frame=source(width,height,pts%8*6);
        [p pushPixelBuffer:frame ptsNum:pts++ ptsDen:30 host:mach_absolute_time() generation:1];
        CVPixelBufferRelease(frame);
    };
    // The workbench always sends both.
    auto display=^(double hz) { [p setRawCadenceRefreshHz:hz captureLimit:60 displayID:1]; [p updateDisplayRefreshHz:hz]; };
    auto runs=^BOOL(NSString *model,int width,int height) {
        for(int i=0;i<150;++i) {
            push(width,height); usleep(33333);
            NSDictionary *s=p.stats;
            if(p.resolvedPlan.committed && p.resolvedPlan.interpolationActive && [s[@"modelID"] isEqual:model] &&
               [s[@"sourceWidth"] intValue]==width && [s[@"processingWidth"] intValue]>0) return YES;
        }
        return NO;
    };
    NSString *two=@"vt.llfi.temporal.1", *four=@"vt.llfi.temporal.2";
    BOOL began=runs(four,1280,720);
    display(60);
    BOOL slower=runs(two,1280,720);
    push(1600,900); display(120);
    BOOL resized=runs(four,1600,900);
    r.multiplier=2; r.modelID=two; r.followsDisplayRate=NO; [p updateRequest:r];
    BOOL chosen=runs(two,1600,900);
    display(60); display(120);
    for(int i=0;i<30;++i) { push(1600,900); usleep(33333); }
    chosen=chosen && [p.stats[@"modelID"] isEqual:two];
    [p stop];
    return @{@"ok":@(began&&slower&&resized&&chosen),@"began":@(began),@"slower":@(slower),@"resized":@(resized),@"chosen":@(chosen)};
}

@interface SPLowLatencyEngine (UpscaleTesting)
- (nullable NSError *)verifyPreparedSession:(double *)elapsed phaseCount:(int)count;
- (void)prepareFittedGameGuideForPhases:(int)count width:(int)width height:(int)height displayHz:(double)hz;
- (BOOL)retainsLiveMotionPhases;
- (uint64_t)liveGuidePairs;
- (CVPixelBufferRef)copyInputForLiveSR:(CVPixelBufferRef)source CF_RETURNS_RETAINED;
@end

@interface SPLiveProcessor (UpscaleTesting)
- (void)failAsyncScaleOnQueue:(NSString *)reason;
@end

// Changes everywhere like a movie; its rate is not recognized from a small moving object.
static CVPixelBufferRef moviePicture(int width, int height, int index) {
    CVPixelBufferRef picture=source(width,height,index*6);
    CVPixelBufferLockBaseAddress(picture,0);
    uint8_t *base=(uint8_t *)CVPixelBufferGetBaseAddress(picture);
    const size_t stride=CVPixelBufferGetBytesPerRow(picture);
    for (int y=0; y<height; ++y) if (y<=height/3 || y>=height*2/3)
        for (int x=0; x<width; ++x) ((uint32_t *)(base+y*stride))[x]=0xff000000u|(32+(x/32+y/32+index)%2*12)*0x010101u;
    CVPixelBufferUnlockBaseAddress(picture,0);
    return picture;
}

// The UI's 8 ms stats read may fall back to the previous cached snapshot.
// Fence each measurement on the processor queue without stalling the frame feed.
static NSDictionary *measurementBoundary(SPLiveProcessor *processor) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block NSDictionary *sample = nil;
    [processor requestStatsSnapshotOnQueue:dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0)
                               completion:^(NSDictionary *stats) {
        sample = stats;
        dispatch_semaphore_signal(done);
    }];
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC))) return nil;
    return sample;
}

// Compare the live motion grid with the same engine's verified hardware fit.
// A restored output size alone would also pass after a soft 720p round trip.
static NSDictionary *runVideoDetail(int width, int height, SPLiveCaptureSourceKind kind,
                                    SPLiveScaleEngine scaler, BOOL matched, int appleInput=-1) {
    SPLowLatencyEngine *reference=[NSClassFromString(@"SPLowLatencyEngine") new];
    NSError *error=nil;
    if (![reference prepareLiveWidth:width height:height frames:matched ? 3 : 1 error:&error])
        return @{@"ok":@NO, @"error":error.localizedDescription ?: @"reference"};
    const int expectedWidth=reference.width, expectedHeight=reference.height;
    [reference invalidate];
    SPLiveProcessor *p=[NSClassFromString(@"SPLiveProcessor") new];
    [p adoptSourceGeneration:1];
    SPLivePlanRequest *r=[NSClassFromString(@"SPLivePlanRequest") new];
    r.captureSourceKind=kind; r.interpolationEnabled=YES; r.engineID=@"apple.lowlatency";
    r.rateKind=SPLiveRateMultiplier; r.multiplier=2; r.displayRefreshHz=60;
    r.automaticVideoCadence=YES; r.startsLight=YES; r.matchesDisplayRate=matched; r.displayMatchRatio=2.5;
    r.scaleEnabled=scaler!=0; r.scaleEngine=scaler; r.srInputPreset=scaler==SPLiveScaleAppleLowLatencySR ? appleInput : 0;
    [p updateRequest:r];
    CVPixelBufferRef frame=source(width,height,0);
    if (!frame) { [p stop]; return @{@"ok":@NO, @"error":@"input"}; }
    [p pushPixelBuffer:frame ptsNum:0 ptsDen:24 host:mach_absolute_time() generation:1];
    CVPixelBufferRelease(frame);
    for (int i=0;i<500 && !p.resolvedPlan.committed && !p.resolvedPlan.unavailableReason.length;++i) usleep(10000);
    __block double before=0, after=0;
    if (matched && p.resolvedPlan.committed) {
        // Simulate three seconds of missed 24 -> 60 phases on the real scheduler.
        dispatch_sync((dispatch_queue_t)[(id)p valueForKey:@"q"], ^{
            [p setValue:@24 forKey:@"videoDetectedFPS"];
            [p resetSchedulerOnQueue];
            before=[p matchedTargetFPS];
            for (int i=0;i<=3;++i) {
                [p setValue:@(36*i) forKey:@"epochScheduled"];
                [p setValue:@(36*i) forKey:@"epochDeadline"];
                [p advanceVideoDetailAt:i*1000.0];
            }
            after=[p matchedTargetFPS];
        });
    }
    NSDictionary *s=measurementBoundary(p);
    SPLiveResolvedPlan *plan=p.resolvedPlan;
    const int w=[s[@"lowLatencyProcessingWidth"] intValue], h=[s[@"lowLatencyProcessingHeight"] intValue];
    const int sw=[s[@"srInputWidth"] intValue], sh=[s[@"srInputHeight"] intValue];
    const BOOL detail=plan.scaleActive ? sw==width && sh==height && plan.outputWidth>width && plan.outputHeight>height
        : plan.outputWidth==width && plan.outputHeight==height && (!r.scaleEnabled || (plan.sourceDetailPreserved && plan.scaleNote.length));
    const BOOL ok=plan.committed && plan.interpolationActive && detail && w==expectedWidth && h==expectedHeight &&
        (!matched || (before==60 && after==48)) && ![s[@"liveDetailSwitches"] intValue];
    NSDictionary *result=@{@"ok":@(ok), @"source":@[@(width),@(height)], @"verified":@[@(expectedWidth),@(expectedHeight)],
        @"motion":@[@(w),@(h)], @"scaler":@(scaler), @"scaleInput":@[@(sw),@(sh)], @"target":@[@(before),@(after)],
        @"scaleActive":@(plan.scaleActive), @"scaleNote":plan.scaleNote ?: @"", @"error":plan.unavailableReason ?: @""};
    [p stop];
    return result;
}

// Frame generation must run whatever becomes of upscaling, and the plan says why a picture keeps its size.
// Films get what an M5 Max uses on a 120 Hz display, and upscaling must not make the added frames late.
static NSDictionary *runUpscale(NSString *name, int width, int height, int preset, int outWidth, int outHeight,
                                int fps, BOOL interpolate, BOOL breaks, BOOL (^expected)(SPLiveResolvedPlan *plan),
                                SPLiveScaleEngine scaler=SPLiveScaleAppleLowLatencySR, BOOL match=YES, BOOL startsLight=NO) {
    SPLiveProcessor *p=[NSClassFromString(@"SPLiveProcessor") new];
    [p adoptSourceGeneration:1];
    SPLivePlanRequest *r=[NSClassFromString(@"SPLivePlanRequest") new];
    r.interpolationEnabled=interpolate; r.engineID=@"apple.lowlatency"; r.modelID=@"vt.llfi.temporal.1";
    r.captureSourceKind=SPLiveCaptureSourceKindWindow; r.rateKind=SPLiveRateMultiplier; r.multiplier=2;
    r.displayRefreshHz=120; r.automaticVideoCadence=r.interpolateDuringStartup=r.matchesDisplayRate=fps<=30; r.displayMatchRatio=2.5;
    if (!match) { r.matchesDisplayRate=NO; r.displayRefreshHz=60; r.interpolateDuringStartup=NO; }
    r.startsLight=startsLight;
    r.scaleEnabled=YES; r.scaleEngine=scaler; r.srInputPreset=preset;
    r.outputWidth=outWidth; r.outputHeight=outHeight;
    [p updateRequest:r];
    // Drawing these takes longer than a frame, so do it first to keep the rate.
    NSMutableArray *pictures=[NSMutableArray array];
    for(int i=0;i<24;++i) [pictures addObject:CFBridgingRelease(moviePicture(width,height,i))];
    __block int pts=0;
    auto play=^(int frames, BOOL (^until)(void)) {
        uint64_t next=clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        for(int i=0;i<frames && !until();++i) {
            [p pushPixelBuffer:(__bridge CVPixelBufferRef)pictures[pts%pictures.count] ptsNum:pts ptsDen:fps host:mach_absolute_time() generation:1];
            ++pts; next+=1000000000/fps;
            const uint64_t now=clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            if (next>now) usleep((useconds_t)((next-now)/1000)); else next=now;
        }
    };
    play(fps*8, ^BOOL{ return p.resolvedPlan.committed || p.resolvedPlan.unavailableReason.length; });
    BOOL recovered=YES;
    if (breaks && p.resolvedPlan.scaleActive) {
        dispatch_sync((dispatch_queue_t)[(id)p valueForKey:@"q"], ^{ [p failAsyncScaleOnQueue:@"test"]; });
        play(fps*8, ^BOOL{ return p.resolvedPlan.committed && p.resolvedPlan.scaleNote.length>0; });
        recovered=p.resolvedPlan.committed && p.resolvedPlan.scaleNote.length && !p.resolvedPlan.scaleActive;
    }
    // Once the movie is recognized, 24 becomes 60 and the added frames are the most.
    if (p.resolvedPlan.scaleActive && interpolate && fps<=30) play(fps*10, ^BOOL{ return [p.stats[@"detectedVideoFPS"] intValue]==fps; });
    play(fps, ^BOOL{ return NO; });
    NSDictionary *was=measurementBoundary(p);
    if (was) play(fps*3, ^BOOL{ return NO; });
    NSDictionary *s=was ? measurementBoundary(p) : nil;
    const BOOL stale=[was[@"snapshotStale"] boolValue] || [s[@"snapshotStale"] boolValue];
    if (!was || !s || stale) {
        [p stop];
        return @{@"case":name, @"ok":@NO, @"snapshotStale":@(stale),
                 @"error":stale ? @"stale snapshot" : (!was ? @"start snapshot timed out" : @"end snapshot timed out")};
    }
    auto during=^int(NSString *key) { return [s[key] intValue]-[was[key] intValue]; };
    const int made=during(@"syntheticOK"), lost=during(@"pendingExpiredDrops")+during(@"lateReadyDrops")+during(@"queueDrops");
    SPLiveResolvedPlan *plan=p.resolvedPlan;
    BOOL generates=!interpolate || (plan.interpolationActive && made>0), inTime=!plan.scaleActive || lost*4<=made;
    const BOOL fullInput=!interpolate || scaler!=SPLiveScaleAppleLowLatencySR || preset>0 || !plan.scaleActive ||
        ([s[@"srInputWidth"] intValue]==(width&~3) && [s[@"srInputHeight"] intValue]==(height&~3));
    NSDictionary *result=@{@"case":name, @"ok":@(recovered && generates && inTime && fullInput && expected(plan)), @"generates":@(generates),
        @"snapshotStale":@(stale), @"inputSequences":@[was[@"pumpedInputSequence"] ?: @0, s[@"pumpedInputSequence"] ?: @0],
        @"snapshotEndHostTicks":@[was[@"statsSampling"][@"endHostTicks"] ?: NSNull.null, s[@"statsSampling"][@"endHostTicks"] ?: NSNull.null],
        @"pendingExpired":@(during(@"pendingExpiredDrops")), @"lateReady":@(during(@"lateReadyDrops")), @"queueDrops":@(during(@"queueDrops")),
        @"made":@(made), @"lost":@(lost), @"neededMs":s[@"r9RequiredBudgetMs"] ?: @0, @"allowedMs":s[@"r9AllowedBudgetMs"] ?: @0,
        @"scaleActive":@(plan.scaleActive), @"output":[NSString stringWithFormat:@"%dx%d",plan.outputWidth,plan.outputHeight],
        @"srInput":[NSString stringWithFormat:@"%@x%@",s[@"srInputWidth"],s[@"srInputHeight"]],
        @"note":plan.scaleNote ?: @"", @"error":plan.unavailableReason ?: @"", @"scaleMs":s[@"scaleP95ms"] ?: @0,
        @"generated":s[@"syntheticOK"] ?: @0, @"submitted":s[@"submitted"] ?: @0, @"arrivalFPS":s[@"pumpArrivalRate"] ?: @0, @"videoFPS":s[@"detectedVideoFPS"] ?: @0,
        @"scaleEngine":plan.scaleEngineID ?: @"", @"scheduleDelta":@(during(@"epochScheduled")), @"config":s[@"configVersion"] ?: @0,
        @"inflightDrops":@(during(@"inflightLimitDropsLifetime")), @"native":s[@"nativeBudgetActive"] ?: @NO,
        @"staticHolds":@(during(@"staticHoldPhases")), @"unseen":@(during(@"unseenPhases"))};
    [p stop]; return result;
}

// The settings an M5 Max gets on a 120 Hz display. Turning upscaling on, or changing it, measures the halves
// while the plan before still works, and must not end upscaling that this Mac can do. A failure must not undo
// a change on its way either.
static NSDictionary *runUpscaleChanges(BOOL enlarges) {
    SPLiveProcessor *p=[NSClassFromString(@"SPLiveProcessor") new];
    [p adoptSourceGeneration:1];
    SPLivePlanRequest *r=[NSClassFromString(@"SPLivePlanRequest") new];
    r.interpolationEnabled=YES; r.engineID=@"apple.lowlatency"; r.modelID=@"vt.llfi.temporal.1";
    r.captureSourceKind=SPLiveCaptureSourceKindWindow; r.rateKind=SPLiveRateMultiplier; r.multiplier=2;
    r.displayRefreshHz=120; r.automaticVideoCadence=r.interpolateDuringStartup=r.matchesDisplayRate=YES; r.displayMatchRatio=2.5;
    r.scaleEnabled=YES; r.scaleEngine=SPLiveScaleAppleLowLatencySR; r.srInputPreset=1080;
    NSMutableArray *pictures=[NSMutableArray array];
    for(int i=0;i<24;++i) [pictures addObject:CFBridgingRelease(moviePicture(2560,1440,i))];
    __block int pts=0;
    auto play=^BOOL(double seconds, BOOL (^until)(void)) {
        for(int i=0;i<seconds*24;++i,++pts) {
            if (until()) return YES;
            [p pushPixelBuffer:(__bridge CVPixelBufferRef)pictures[pts%pictures.count] ptsNum:pts ptsDen:24 host:mach_absolute_time() generation:1];
            usleep(41000);
        }
        return NO;
    };
    NSMutableArray *kept=[NSMutableArray array];
    r.scaleEnabled=NO; [p updateRequest:r];
    BOOL ok=play(10, ^BOOL{ return [p.stats[@"detectedVideoFPS"] intValue]==24; });
    for(int i=0;i<6;++i) {
        r.scaleEnabled=YES;
        const uint64_t before=p.resolvedPlan.configVersion;
        [p updateRequest:r];
        BOOL settled=play(8, ^BOOL{ return p.resolvedPlan.committed && p.resolvedPlan.configVersion>before; });
        play(1, ^BOOL{ return NO; });
        const BOOL scaled=settled && p.resolvedPlan.scaleActive;
        // A slower Mac may refuse, but always.
        ok=ok && settled && (scaled || !enlarges) && (!kept.count || scaled==[kept[0] boolValue]); [kept addObject:@(scaled)];
    }
    // The new plan was already on its way when the old upscaler failed.
    r.multiplier=4; r.modelID=@"vt.llfi.temporal.2"; r.matchesDisplayRate=NO; r.srInputPreset=720;
    [p updateRequest:r];
    dispatch_sync((dispatch_queue_t)[(id)p valueForKey:@"q"], ^{ [p failAsyncScaleOnQueue:@"test"]; });
    BOOL replaced=play(8, ^BOOL{ return p.resolvedPlan.committed && [p.stats[@"modelID"] isEqual:@"vt.llfi.temporal.2"]; }) && !p.resolvedPlan.scaleNote.length;
    NSDictionary *result=@{@"case":@"settings change while upscaling", @"ok":@(ok && replaced), @"scaled":kept, @"replaced":@(replaced), @"note":p.resolvedPlan.scaleNote ?: @""};
    [p stop]; return result;
}

// The Mac was fast enough at the start, and then something else keeps it busy. Added frames matter more.
static NSDictionary *runBusyMac(void) {
    SPLiveProcessor *p=[NSClassFromString(@"SPLiveProcessor") new];
    [p adoptSourceGeneration:1];
    SPLivePlanRequest *r=[NSClassFromString(@"SPLivePlanRequest") new];
    r.interpolationEnabled=YES; r.engineID=@"apple.lowlatency"; r.modelID=@"vt.llfi.temporal.1";
    r.captureSourceKind=SPLiveCaptureSourceKindWindow; r.rateKind=SPLiveRateMultiplier; r.multiplier=2;
    r.displayRefreshHz=120; r.automaticVideoCadence=r.matchesDisplayRate=YES; r.displayMatchRatio=2.5;
    r.scaleEnabled=YES; r.scaleEngine=SPLiveScaleAppleLowLatencySR; r.srInputPreset=1080;
    NSMutableArray *pictures=[NSMutableArray array];
    for(int i=0;i<24;++i) [pictures addObject:CFBridgingRelease(moviePicture(2560,1440,i))];
    __block int pts=0;
    auto play=^BOOL(double seconds, BOOL (^until)(void)) {
        for(int i=0;i<seconds*24;++i,++pts) {
            if (until()) return YES;
            [p pushPixelBuffer:(__bridge CVPixelBufferRef)pictures[pts%pictures.count] ptsNum:pts ptsDen:24 host:mach_absolute_time() generation:1];
            usleep(41000);
        }
        return NO;
    };
    [p updateRequest:r];
    play(10, ^BOOL{ return p.resolvedPlan.committed && [p.stats[@"detectedVideoFPS"] intValue]==24; });
    const BOOL began=p.resolvedPlan.scaleActive;
    auto busy=std::make_shared<std::atomic<bool>>(true);
    dispatch_group_t others=dispatch_group_create();
    for(int i=0;i<3 && began;++i) dispatch_group_async(others, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
        SPLowLatencyEngine *other=[NSClassFromString(@"SPLowLatencyEngine") new];
        if ([other prepareLiveWidth:2560 height:1440 frames:1 error:nil]) while(*busy && ![other verifyPreparedSession:NULL phaseCount:1]) {}
        [other invalidate];
    });
    auto count=^int(NSArray *keys) { int n=0; NSDictionary *s=p.stats; for(NSString *key in keys) n+=[s[key] intValue]; return n; };
    NSArray *drops=@[@"pendingExpiredDrops",@"lateReadyDrops",@"queueDrops"];
    NSMutableArray *lost=[NSMutableArray array]; // in each second
    for(int i=0;i<(began ? 25 : 1) && (!p.resolvedPlan.committed || p.resolvedPlan.scaleActive);++i) {
        const int was=count(drops);
        play(1, ^BOOL{ return p.resolvedPlan.committed && !p.resolvedPlan.scaleActive; });
        [lost addObject:@(count(drops)-was)];
    }
    *busy=false; dispatch_group_wait(others,DISPATCH_TIME_FOREVER);
    SPLiveResolvedPlan *plan=p.resolvedPlan;
    const BOOL gaveUp=plan.sourceDetailPreserved && !plan.scaleActive && plan.scaleNote.length;
    const int before=[p.stats[@"syntheticOK"] intValue];
    play(2, ^BOOL{ return NO; });
    const int made=[p.stats[@"syntheticOK"] intValue]-before;
    NSDictionary *result=@{@"case":@"Mac gets busy", @"ok":@(gaveUp && made>40), @"began":@(began), @"lost":lost, @"made":@(made), @"note":plan.scaleNote ?: @""};
    [p stop]; return result;
}

// The 2x game may filter the motion input at a 3:2 fit. A movie and
// an explicit matrix conversion on that game must still go through VT.
static BOOL runFittedGameInput() {
    constexpr int w=1920,h=1080;
    auto engine=(SPLowLatencyEngine *)[NSClassFromString(@"SPLowLatencyEngine") new];
    if (![engine prepareLiveWidth:w height:h frames:1 processingPreset:720 error:nullptr]) return NO;
    const auto fmt=kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    auto a=source(w,h,0,fmt), ref=source(1280,720,0,fmt);
    if (!a || !ref) {
        if (a) CVPixelBufferRelease(a);
        if (ref) CVPixelBufferRelease(ref);
        [engine invalidate]; return NO;
    }
    auto equal=[](CVPixelBufferRef x,CVPixelBufferRef y) {
        if (!x || !y || CVPixelBufferGetPixelFormatType(x)!=CVPixelBufferGetPixelFormatType(y) ||
            CVPixelBufferGetWidth(x)!=CVPixelBufferGetWidth(y) || CVPixelBufferGetHeight(x)!=CVPixelBufferGetHeight(y))
            return false;
        CVPixelBufferLockBaseAddress(x,kCVPixelBufferLock_ReadOnly);
        CVPixelBufferLockBaseAddress(y,kCVPixelBufferLock_ReadOnly);
        bool same=true;
        for (size_t k=0;k<2;++k) {
            auto p=(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(x,k), q=(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(y,k);
            for (size_t j=0;same && j<CVPixelBufferGetHeightOfPlane(x,k);++j)
                same=memcmp(p+j*CVPixelBufferGetBytesPerRowOfPlane(x,k),
                            q+j*CVPixelBufferGetBytesPerRowOfPlane(y,k),CVPixelBufferGetWidth(x))==0;
        }
        CVPixelBufferUnlockBaseAddress(y,kCVPixelBufferLock_ReadOnly);
        CVPixelBufferUnlockBaseAddress(x,kCVPixelBufferLock_ReadOnly);
        return same;
    };
    CVBufferSetAttachment(a,kCVImageBufferYCbCrMatrixKey,kCVImageBufferYCbCrMatrix_ITU_R_601_4,kCVAttachmentMode_ShouldPropagate);
    auto regular=[engine copyInputForLiveSR:a];
    [engine prepareFittedGameGuideForPhases:1 width:w height:h displayHz:60];
    auto converted=[engine copyInputForLiveSR:a];
    bool ok=equal(regular,converted);
    if (regular) CFRelease(regular);
    if (converted) CFRelease(converted);
    CVBufferSetAttachment(a,kCVImageBufferYCbCrMatrixKey,kCVImageBufferYCbCrMatrix_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    auto game=[engine copyInputForLiveSR:a];
    if (game && engine.width==1280 && engine.height==720 && CVPixelBufferGetPixelFormatType(game)==fmt)
        ok=ok && sp::gameFit::resize(a,ref) && equal(game,ref);
    ok=ok && game && !engine.retainsLiveMotionPhases;
    if (game) CFRelease(game);
    CFRelease(a); CFRelease(ref);
    [engine invalidate];
    return ok;
}

// The measured choice can differ by hardware and concurrent work. In
// either case a change to BGRA or a conflicting matrix must use VT at
// the original dimensions and cannot poison the following native pair.
static NSDictionary *runFittedGameGuide(int rate) {
    constexpr int w=1920,h=1080;
    SPLowLatencyEngine *engine=[NSClassFromString(@"SPLowLatencyEngine") new];
    NSError *error=nil;
    if (![engine prepareLiveWidth:w height:h frames:rate==3 ? 3 : 2 processingPreset:720 error:&error])
        return @{@"ok":@NO,@"error":error.localizedDescription ?: @"prepare"};
    [engine prepareFittedGameGuideForPhases:rate-1 width:w height:h displayHz:60];
    const BOOL guided=engine.retainsLiveMotionPhases;
    NSArray<NSNumber *> *phases=rate==4 ? @[@.25,@.5,@.75] :
        (guided ? @[@(1./3),@(2./3)] : @[@.375,@.625]);
    const OSType yuv=kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    BOOL ok=engine.liveGuidePairs==0 && engine.width<=1280 && engine.height<=720;
    for (int i=0;i<5 && ok;++i) { @autoreleasepool {
        OSType format=i==1 ? kCVPixelFormatType_32BGRA : yuv;
        auto a=source(w,h,i*12,format), b=source(w,h,(i+1)*12,format);
        if (i==2 && b) {
            CVBufferRemoveAttachment(b,kCVImageBufferYCbCrMatrixKey);
            CVBufferSetAttachment(b,kCVImageBufferYCbCrMatrixKey,kCVImageBufferYCbCrMatrix_ITU_R_601_4,
                                  kCVAttachmentMode_ShouldNotPropagate);
            auto matrix=CVBufferCopyAttachment(b,kCVImageBufferYCbCrMatrixKey,nullptr);
            ok=matrix && CFEqual(matrix,kCVImageBufferYCbCrMatrix_ITU_R_601_4);
            if (matrix) CFRelease(matrix);
        }
        if (i==3 && a) CVBufferSetAttachment(a,kCVImageBufferTransferFunctionKey,
            kCVImageBufferTransferFunction_ITU_R_2100_HLG,kCVAttachmentMode_ShouldPropagate);
        const BOOL expectGuide=guided && (i==0 || i==4);
        const uint64_t before=engine.liveGuidePairs;
        const uint64_t token=43+i;
        __block BOOL valid=NO;
        __block NSUInteger earlyCount=0;
        __block SPOwnedPixelBuffer *leading=nil;
        auto done=dispatch_semaphore_create(0);
        BOOL sent=a && b && [engine submitPrevious:a current:b previousPTS:CMTimeMake(i,20) currentPTS:CMTimeMake(i+1,20)
            previousIdentity:0 currentIdentity:0 phases:phases token:token
            firstQuarter:^(SPOwnedPixelBuffer *frame) { ++earlyCount; leading=frame; }
            completion:^(uint64_t delivered,NSArray<SPOwnedPixelBuffer *> *images,double,NSError *failure){
                valid=!failure && delivered==token && images.count==phases.count &&
                    earlyCount==(expectGuide && rate==4) && (!earlyCount || leading==images.firstObject);
                for (SPOwnedPixelBuffer *image in images) {
                    auto frame=image.buffer;
                    valid=valid && frame && CVPixelBufferGetWidth(frame)==w && CVPixelBufferGetHeight(frame)==h &&
                        CVPixelBufferGetPixelFormatType(frame)==(expectGuide ? yuv : kCVPixelFormatType_32BGRA);
                }
                dispatch_semaphore_signal(done);
            }];
        ok=ok && sent && dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC))==0 &&
            valid && engine.liveGuidePairs==before+expectGuide;
        if (!ok) fprintf(stderr,"Game %dx pair %d submitted=%d valid=%d before=%llu after=%llu expectGuide=%d\n",
                         rate,i,sent,valid,before,engine.liveGuidePairs,expectGuide);
        if (a) CVPixelBufferRelease(a);
        if (b) CVPixelBufferRelease(b);
    }}
    uint64_t pairs=engine.liveGuidePairs;
    // Retiring the engine after the first callback must cancel the tail
    // exactly once. The first supplied buffer remains owned by the receiver.
    if (ok && guided && rate==4) {
        auto a=source(w,h,0,yuv), b=source(w,h,12,yuv);
        auto done=dispatch_semaphore_create(0);
        __block unsigned prefix=0;
        __block SPOwnedPixelBuffer *kept=nil;
        __block BOOL retired=NO;
        BOOL sent=a && b && [engine submitPrevious:a current:b previousPTS:CMTimeMake(0,15) currentPTS:CMTimeMake(1,15)
            previousIdentity:0 currentIdentity:0 phases:phases token:71
            firstQuarter:^(SPOwnedPixelBuffer *frame) { ++prefix; kept=frame; [engine invalidate]; }
            completion:^(uint64_t delivered,NSArray<SPOwnedPixelBuffer *> *images,double,NSError *failure){
                retired=prefix==1 && kept.buffer && CVPixelBufferGetWidth(kept.buffer)==w &&
                    delivered==71 && failure && !images.count;
                dispatch_semaphore_signal(done);
            }];
        ok=sent && !dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC)) && retired;
        if (a) CVPixelBufferRelease(a);
        if (b) CVPixelBufferRelease(b);
    }
    [engine invalidate];
    ok=ok && !engine.retainsLiveMotionPhases && !engine.liveGuidePairs;
    return @{@"ok":@(ok),@"multiplier":@(rate),@"guided":@(guided),@"guidePairs":@(pairs)};
}

// Exercise identity forwarding through the game plan, not just the engine.
// The fitted motion input can be reused without scaling that smaller picture.
static NSDictionary *runGameSpatialReuse(int multiplier) {
    SPLiveProcessor *p=[NSClassFromString(@"SPLiveProcessor") new];
    [p adoptSourceGeneration:1];
    SPLivePlanRequest *r=[NSClassFromString(@"SPLivePlanRequest") new];
    r.captureSourceKind=SPLiveCaptureSourceKindWindow; r.favorsLatency=YES;
    r.interpolationEnabled=YES; r.engineID=@"apple.lowlatency"; r.modelID=@"vt.llfi.temporal.1";
    r.rateKind=SPLiveRateMultiplier; r.multiplier=multiplier; r.displayRefreshHz=30*multiplier;
    r.viewMode=SPLiveViewEnhanced;
    r.lowLatencyProcessingPreset=720; r.scaleEnabled=YES; r.scaleEngine=SPLiveScaleBilinear;
    [p updateRequest:r];
    NSMutableArray *frames=[NSMutableArray array];
    for (int i=0; i<8; ++i) [frames addObject:CFBridgingRelease(moviePicture(1600,900,i))];
    int active=0;
    for (int i=0; i<150 && active<12; ++i) {
        [p pushPixelBuffer:(__bridge CVPixelBufferRef)frames[i%8] ptsNum:i ptsDen:30
                      host:mach_absolute_time() generation:1];
        usleep(33333);
        if (p.resolvedPlan.committed) ++active;
    }
    NSDictionary *s=measurementBoundary(p);
    BOOL ok=p.resolvedPlan.interpolationActive && p.resolvedPlan.scaleActive &&
        [s[@"favorsLatency"] boolValue] && [s[@"liveInputReuseCount"] intValue]>0 &&
        [s[@"syntheticOK"] intValue]>0 && ![s[@"syntheticFail"] intValue] &&
        [s[@"sourceWidth"] intValue]==1600 && [s[@"sourceHeight"] intValue]==900 &&
        [s[@"processingWidth"] intValue]==1280 && [s[@"processingHeight"] intValue]==720 &&
        p.resolvedPlan.outputWidth==3200 && p.resolvedPlan.outputHeight==1800;
    // Switching to a comparison must retire enhanced-only surfaces even
    // when the new multiplier cannot submit another async pair.
    [p setViewMode:SPLiveViewCompare];
    NSDictionary *after=measurementBoundary(p);
    BOOL retired=[after[@"clockEpoch"] unsignedLongLongValue]>[s[@"clockEpoch"] unsignedLongLongValue];
    ok &= retired;
    [p stop];
    return @{@"ok":@(ok), @"retired":@(retired), @"reused":s[@"liveInputReuseCount"] ?: @0,
             @"generated":s[@"syntheticOK"] ?: @0, @"engine":s[@"scaleEngineID"] ?: @"",
             @"motion":@[s[@"processingWidth"] ?: @0,s[@"processingHeight"] ?: @0],
             @"output":@[s[@"resolvedOutputWidth"] ?: @0,s[@"resolvedOutputHeight"] ?: @0]};
}

// Simulate the decision that the lightest detail level is overloaded. The
// scheduler, 4x session and submitted midpoint requests are all real.
static NSDictionary *runGameRate(bool slowPrediction = false) {
    SPLiveProcessor *p=[NSClassFromString(@"SPLiveProcessor") new];
    [p adoptSourceGeneration:1];
    SPLivePlanRequest *r=[NSClassFromString(@"SPLivePlanRequest") new];
    r.interpolationEnabled=YES; r.engineID=@"apple.lowlatency"; r.modelID=@"vt.llfi.temporal.2";
    r.captureSourceKind=SPLiveCaptureSourceKindWindow; r.rateKind=SPLiveRateMultiplier;
    r.multiplier=4; r.displayRefreshHz=120; r.favorsLatency=YES; r.lowLatencyProcessingPreset=720;
    // A 15 FPS game can predict the first quarter but cannot safely
    // predict the midpoint. Relief must interpolate it from real inputs.
    const int fps=slowPrediction ? 15 : 36;
    if (slowPrediction) {
        r.displayRefreshHz=60;
        r.predictsGameFrames=YES;
        r.predictionPercent=100;
    }
    [p updateRequest:r];
    NSMutableArray *pictures=[NSMutableArray array];
    for (int i=0;i<8;++i) [pictures addObject:CFBridgingRelease(moviePicture(1280,720,i))];
    __block int pts=0;
    const uint64_t startTime=clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    auto play=^(int count) {
        for (int i=0;i<count;++i) {
            [p pushPixelBuffer:(__bridge CVPixelBufferRef)pictures[pts%8] ptsNum:pts ptsDen:fps host:mach_absolute_time() generation:1];
            ++pts;
            // Absolute deadlines prevent sleep rounding from drifting past the 150 ms clock reset.
            uint64_t next=startTime+pts*1000000000ULL/fps, now=clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            if (next>now) usleep((useconds_t)((next-now)/1000));
        }
    };
    for(int i=0;i<12 && !p.resolvedPlan.committed;++i) play(12);
    play(18);
    NSDictionary *start=measurementBoundary(p);
    play(18);
    NSDictionary *quad=measurementBoundary(p);
    dispatch_sync((dispatch_queue_t)[(id)p valueForKey:@"q"], ^{
        [p easeGameAt:clock_gettime_nsec_np(CLOCK_UPTIME_RAW)/1e6];
    });
    play(12);
    NSDictionary *before=measurementBoundary(p);
    play(72);
    NSDictionary *after=measurementBoundary(p);
    int (^delta)(NSString *)=^int(NSString *key){ return [after[key] intValue]-[before[key] intValue]; };
    int inputs=delta(@"pumpedInputSequence"), scheduled=delta(@"scheduledSynthetic"), made=delta(@"syntheticOK");
    int first=[quad[@"scheduledSynthetic"] intValue]-[start[@"scheduledSynthetic"] intValue];
    BOOL fresh = start && quad && before && after;
    for (NSDictionary *snapshot in @[start ?: @{},quad ?: @{},before ?: @{},after ?: @{}])
        fresh &= ![snapshot[@"snapshotStale"] boolValue];
    BOOL ok=fresh && p.resolvedPlan.committed && first>0 && first==3*([quad[@"pumpedInputSequence"] intValue]-[start[@"pumpedInputSequence"] intValue]) &&
        [after[@"rateRequestedMultiplier"] intValue]==4 && [after[@"rateEffectiveMultiplier"] intValue]==2 &&
        [after[@"rateBudgetLimit"] isEqual:@"compute"] && ![after[@"rateBudgetPassthrough"] boolValue] &&
        [after[@"configVersion"] isEqual:quad[@"configVersion"]] && [after[@"clockEpoch"] isEqual:quad[@"clockEpoch"]] &&
        inputs>=68 && scheduled==inputs && made>0 && ![after[@"syntheticFail"] intValue];
    if (slowPrediction) {
        ok &= [after[@"predictionEnabled"] boolValue] && [after[@"predictionPercent"] intValue]==100 &&
              !delta(@"predictedFrames") && made>=inputs-1 && made<=inputs+1;
    }
    [p stop];
    return @{@"case":slowPrediction ? @"Slow game prediction under 2x relief" : @"Game 4x overload to 2x", @"predicted":@(delta(@"predictedFrames")), @"ok":@(ok), @"quadPhases":@(first),
        @"quadInputs":@([quad[@"pumpedInputSequence"] intValue]-[start[@"pumpedInputSequence"] intValue]),
        @"plan":@[quad[@"configVersion"] ?: @0,before[@"configVersion"] ?: @0,after[@"configVersion"] ?: @0],
        @"clock":@[quad[@"clockEpoch"] ?: @0,before[@"clockEpoch"] ?: @0,after[@"clockEpoch"] ?: @0],
        @"limit":after[@"rateBudgetLimit"] ?: @"", @"requested":after[@"rateRequestedMultiplier"] ?: @0,
        @"originalsOnly":after[@"rateBudgetPassthrough"] ?: @0,
        @"inputs":@(inputs), @"scheduled":@(scheduled), @"made":@(made), @"effective":after[@"rateEffectiveMultiplier"] ?: @0,
        @"failures":after[@"syntheticFail"] ?: @0};
}

// Drive real capture timing through a display change. Check work scheduled as
// well as work completed: discarding extra model output would still waste it.
static NSDictionary *runFastVideo(BOOL scale) {
    SPLiveProcessor *p=[NSClassFromString(@"SPLiveProcessor") new];
    [p adoptSourceGeneration:1];
    SPLivePlanRequest *r=[NSClassFromString(@"SPLivePlanRequest") new];
    r.interpolationEnabled=YES; r.engineID=@"apple.lowlatency"; r.modelID=scale ? @"vt.llfi.temporal.1" : @"vt.llfi.temporal.2";
    r.captureSourceKind=SPLiveCaptureSourceKindWindow; r.rateKind=SPLiveRateMultiplier; r.multiplier=scale ? 2 : 4;
    r.followsDisplayRate=!scale; r.displayRefreshHz=120; r.captureCapFPS=60;
    r.automaticVideoCadence=r.matchesDisplayRate=YES; r.displayMatchRatio=scale ? 2.5 : 5;
    if (scale) { r.scaleEnabled=YES; r.scaleEngine=SPLiveScaleAppleLowLatencySR; r.srInputPreset=720; }
    NSMutableArray *pictures=[NSMutableArray array];
    for(int i=0;i<8;++i) [pictures addObject:CFBridgingRelease(moviePicture(1280,720,i))];
    [p setRawCadenceRefreshHz:120 captureLimit:60 displayID:1];
    [p updateRequest:r];
    __block int pts=0;
    auto play=^(int frames) {
        uint64_t next=clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        for(int i=0;i<frames;++i) {
            [p pushPixelBuffer:(__bridge CVPixelBufferRef)pictures[pts%8] ptsNum:pts ptsDen:60 host:mach_absolute_time() generation:1];
            ++pts; next+=1000000000/60;
            const uint64_t now=clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            if (next>now) usleep((useconds_t)((next-now)/1000)); else next=now;
        }
    };
    for(int i=0;i<12 && [p.stats[@"fastVideoFPS"] intValue]!=60;++i) play(30);
    BOOL ok=YES;
    NSMutableArray *observed=[NSMutableArray array];
    for(int hz : {120,60}) {
        if (hz==60) {
            [p setRawCadenceRefreshHz:60 captureLimit:60 displayID:2];
            [p updateDisplayRefreshHz:60];
        }
        play(30);
        NSDictionary *before=p.stats;
        play(60);
        NSDictionary *after=p.stats;
        int (^delta)(NSString *)=^int(NSString *key) { return [after[key] intValue]-[before[key] intValue]; };
        const int inputs=delta(@"pumpedInputSequence"), scheduled=delta(@"scheduledSynthetic"), made=delta(@"syntheticOK");
        const BOOL native=scale || hz==60;
        const int multiplier=native ? 1 : 2;
        ok=ok && p.resolvedPlan.committed && inputs>=55 && [after[@"fastVideoFPS"] intValue]==60 &&
            (!scale || (p.resolvedPlan.scaleActive && p.resolvedPlan.outputWidth==1920 && [after[@"scaleP95ms"] doubleValue]>0)) &&
            [after[@"fastVideoMultiplier"] intValue]==multiplier && [after[@"rateEffectiveMultiplier"] intValue]==multiplier &&
            [after[@"nativeBudgetActive"] boolValue]==native && [after[@"estimatedRequestedFPS"] intValue]==60*multiplier &&
            (native ? scheduled==0 && made==0 && [after[@"delayMs"] doubleValue]==0 : scheduled==inputs && made>0);
        [observed addObject:@{@"hz":@(hz), @"inputs":@(inputs), @"scheduled":@(scheduled), @"made":@(made),
            @"rate":after[@"fastVideoFPS"] ?: @0, @"effective":after[@"rateEffectiveMultiplier"] ?: @0,
            @"native":after[@"nativeBudgetActive"] ?: @NO, @"delayMs":after[@"delayMs"] ?: @(-1),
            @"scaleActive":@(p.resolvedPlan.scaleActive), @"width":@(p.resolvedPlan.outputWidth)}];
    }
    [p stop];
    return @{@"case":scale ? @"60 FPS with upscaling at 120 Hz then 60 Hz" : @"60 FPS at 120 Hz then 60 Hz",
             @"ok":@(ok), @"observed":observed};
}

// A small moving object is not reliable evidence of 60 FPS. Keep the existing
// capture-timing and upscaling fallback in this case.
static NSDictionary *runUnrecognizedRate(void) {
    SPLiveProcessor *p=[NSClassFromString(@"SPLiveProcessor") new];
    [p adoptSourceGeneration:1];
    SPLivePlanRequest *r=[NSClassFromString(@"SPLivePlanRequest") new];
    r.interpolationEnabled=YES; r.engineID=@"apple.lowlatency"; r.modelID=@"vt.llfi.temporal.1";
    r.captureSourceKind=SPLiveCaptureSourceKindWindow; r.rateKind=SPLiveRateMultiplier; r.multiplier=2;
    r.displayRefreshHz=120; r.automaticVideoCadence=r.matchesDisplayRate=YES; r.displayMatchRatio=2.5;
    r.scaleEnabled=YES; r.scaleEngine=SPLiveScaleAppleLowLatencySR; r.srInputPreset=1080;
    NSMutableArray *pictures=[NSMutableArray array];
    for(int i=0;i<8;++i) [pictures addObject:CFBridgingRelease(source(2560,1440,i*6))];
    [p updateRequest:r];
    BOOL began=NO; NSMutableSet *plans=[NSMutableSet set]; double cost=0;
    for(int i=0;i<60*11;++i) {
        [p pushPixelBuffer:(__bridge CVPixelBufferRef)pictures[i%8] ptsNum:i ptsDen:60 host:mach_absolute_time() generation:1];
        usleep(16000);
        if (!p.resolvedPlan.committed) continue;
        [plans addObject:@(p.resolvedPlan.configVersion)];
        if (p.resolvedPlan.scaleActive) { began=YES; cost=[p.stats[@"scaleP95ms"] doubleValue]; }
    }
    SPLiveResolvedPlan *plan=p.resolvedPlan;
    // A Mac with twice the speed needed could go on.
    BOOL fallback=[p.stats[@"videoUsingCaptureTiming"] boolValue] && ![p.stats[@"detectedVideoFPS"] intValue] &&
        ![p.stats[@"fastVideoFPS"] intValue];
    BOOL ok=fallback && plan.interpolationActive && plans.count<=2 && (plan.scaleActive ? cost<5 : plan.scaleNote.length>0);
    NSDictionary *result=@{@"case":@"60 FPS video while matching the display", @"ok":@(ok), @"began":@(began), @"plans":@(plans.count),
        @"captureTiming":@(fallback), @"scaleActive":@(plan.scaleActive), @"note":plan.scaleNote ?: @"", @"scaleMs":@(cost), @"arrivalFPS":p.stats[@"pumpArrivalRate"] ?: @0};
    [p stop]; return result;
}

@interface SPSpatialScaler (SpatialTesting)
- (BOOL)encodeSource:(CVPixelBufferRef)source result:(CVPixelBufferRef *)result
               token:(uint64_t)token completion:(SPFRCEngineCompletion)completion error:(NSError **)error;
@end

// A diagonal half-plane with analytically known pixel coverage. Both diagonal
// directions should benefit from edge tracking without ringing into the flats.
static NSDictionary *runSpatialPixels() {
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    Class cls = NSClassFromString(@"SPSpatialScaler");
    constexpr int n = 32;
    auto make = [&](SPLiveScaleEngine engine, int w, int h) {
        return [[cls alloc] initWithDevice:device inputW:n inputH:n outputW:w outputH:h engine:engine error:NULL];
    };
    bool integer = !make(SPLiveScaleInteger,48,48) && !make(SPLiveScaleInteger,64,96);
    bool linear = true, bounded = true, sharper = true, format = true;
    int linearError=0, edgeError=0;
    for (bool reverse : {false,true}) {
        auto value = [=](int x, int y, int size) {
            if (reverse) x=size-1-x;
            return x==y ? 128 : (x>y ? 232 : 24);
        };
        CVPixelBufferRef input=source(n,n,0);
        CVPixelBufferRef nv12=source(n,n,0,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
        if (!input || !nv12) {
            if (input) CVPixelBufferRelease(input);
            if (nv12) CVPixelBufferRelease(nv12);
            return @{@"ok":@NO, @"case":@"Spatial fixture allocation"};
        }
        CVPixelBufferLockBaseAddress(input,0);
        auto base=(uint8_t *)CVPixelBufferGetBaseAddress(input);
        for (int y=0; y<n; ++y) for (int x=0; x<n; ++x) {
            auto pixel=base+y*CVPixelBufferGetBytesPerRow(input)+4*x;
            pixel[0]=pixel[1]=pixel[2]=value(x,y,n); pixel[3]=255;
        }
        CVPixelBufferUnlockBaseAddress(input,0);
        int errors[2]={};
        for (auto mode : {SPLiveScaleInteger,SPLiveScaleBilinear,SPLiveScaleEdgeAdaptive}) {
            SPSpatialScaler *scaler=make(mode,2*n,2*n);
            CVPixelBufferRef invalid=[scaler scaleBuffer:nv12 error:NULL];
            format &= !invalid;
            if (invalid) CVPixelBufferRelease(invalid);
            CVPixelBufferRef result=[scaler scaleBuffer:input error:NULL];
            if (!result) { bounded=false; continue; }
            NSNumber *ratio=CFBridgingRelease(CVBufferCopyAttachment(result,CFSTR("app.openduckframe.integerScale"),NULL));
            integer &= mode==SPLiveScaleInteger ? ratio.intValue==2 : !ratio;
            CVPixelBufferLockBaseAddress(result,kCVPixelBufferLock_ReadOnly);
            auto output=(uint8_t *)CVPixelBufferGetBaseAddress(result);
            for (int y=0; y<2*n; ++y) for (int x=0; x<2*n; ++x) {
                auto p=output+y*CVPixelBufferGetBytesPerRow(result)+4*x;
                bounded &= p[0]>=24 && p[0]<=232 && p[0]==p[1] && p[1]==p[2] && p[3]==255;
                if (mode==SPLiveScaleInteger) {
                    integer &= p[0]==value(x/2,y/2,n);
                    continue;
                }
                if (!x || !y || x==2*n-1 || y==2*n-1) continue;
                if (mode==SPLiveScaleBilinear) {
                    const int ix=(x-1)/2, iy=(y-1)/2, fx=x%2?1:3, fy=y%2?1:3;
                    const int ref=((4-fx)*((4-fy)*value(ix,iy,n)+fy*value(ix,iy+1,n))
                        +fx*((4-fy)*value(ix+1,iy,n)+fy*value(ix+1,iy+1,n))+8)/16;
                    linear &= abs(ref-p[0])<=1;
                }
                errors[mode==SPLiveScaleBilinear?0:1] += abs(value(x,y,2*n)-p[0]);
            }
            CVPixelBufferUnlockBaseAddress(result,kCVPixelBufferLock_ReadOnly);
            CVPixelBufferRelease(result);
        }
        CVPixelBufferRelease(input); CVPixelBufferRelease(nv12);
        sharper &= errors[1]<errors[0];
        linearError+=errors[0]; edgeError+=errors[1];
    }
    return @{@"case":@"Integer copy, bilinear reference, both diagonals",
             @"ok":@(integer && linear && bounded && sharper && format),
             @"exactBlocks":@(integer), @"matchesBilinear":@(linear), @"bounded":@(bounded),
             @"rejectsNV12":@(format), @"bilinearAbsoluteError":@(linearError), @"edgeAbsoluteError":@(edgeError)};
}

// Move the same detail across tile seams. Both sizes leave partial
// workgroups, where the RCAS neighbors must use the clamped image border.
static NSDictionary *runFSRTiles() {
    auto device=MTLCreateSystemDefaultDevice();
    Class cls=NSClassFromString(@"SPSpatialScaler");
    constexpr int w=52,h=36;
    bool flat=true, shifted=true, alpha=true, contrast=true;
    int worst=0;
    for (int stride : {3,4}) {
        const int width=w*stride/2, height=h*stride/2;
        SPSpatialScaler *scaler=[[cls alloc] initWithDevice:device inputW:w inputH:h
            outputW:width outputH:height engine:SPLiveScaleFSR1 error:NULL];
        auto render=[&](int offset) -> CVPixelBufferRef {
            CVPixelBufferRef input=source(w,h,0);
            if (!input) return NULL;
            CVPixelBufferLockBaseAddress(input,0);
            for (int y=0;y<h;++y) for (int x=0;x<w;++x) {
                auto p=(uint8_t*)CVPixelBufferGetBaseAddress(input)+y*CVPixelBufferGetBytesPerRow(input)+4*x;
                int u=x-offset, v=y-offset;
                p[0]=offset<0 ? 0 : (u>v ? 200 : 52);
                p[1]=offset<0 ? 127 : (uint8_t)(u*19+v*43);
                p[2]=offset<0 ? 255 : (uint8_t)(u*31-v*23);
                p[3]=255;
            }
            CVPixelBufferUnlockBaseAddress(input,0);
            CVPixelBufferRef output=[scaler scaleBuffer:input error:NULL];
            CVPixelBufferRelease(input);
            return output;
        };
        auto solid=render(-1), a=render(0), b=render(2);
        auto pixel=[](CVPixelBufferRef frame, int x, int y) {
            return (uint8_t*)CVPixelBufferGetBaseAddress(frame)+y*CVPixelBufferGetBytesPerRow(frame)+4*x;
        };
        if (solid && a && b) {
            for (auto frame:{solid,a,b}) CVPixelBufferLockBaseAddress(frame,kCVPixelBufferLock_ReadOnly);
            for (int y=0;y<height;++y) for (int x=0;x<width;++x) {
                auto p=pixel(solid,x,y);
                flat &= !p[0] && abs(p[1]-127)<=1 && p[2]==255;
                alpha &= p[3]==255 && pixel(a,x,y)[3]==255 && pixel(b,x,y)[3]==255;
                if (x<6 || y<6 || x+stride>=width-6 || y+stride>=height-6) continue;
                auto before=pixel(a,x,y), after=pixel(b,x+stride,y+stride);
                for (int c=0;c<3;++c) worst=std::max(worst,abs(before[c]-after[c]));
            }
            contrast &= pixel(a,32,16)[0]>=195 && pixel(a,16,32)[0]<=57;
            for (auto frame:{solid,a,b}) CVPixelBufferUnlockBaseAddress(frame,kCVPixelBufferLock_ReadOnly);
        } else shifted=false;
        for (auto frame:{solid,a,b}) if (frame) CVPixelBufferRelease(frame);
    }
    return @{@"case":@"FSR 1 constant colors and translated texture across tile seams",
             @"ok":@(flat && shifted && alpha && contrast && worst<=2),
             @"solid":@(flat),@"opaque":@(alpha),@"contrast":@(contrast),@"maxShiftError":@(worst)};
}

// A sharp step would ring with an unrestricted cubic filter. The transition
// retains the cubic weights (0.203125 and 0.796875 at quarter positions),
// while every texel on the flat sides has to stay on its own plateau.
static NSDictionary *runCubicSteps() {
    id<MTLDevice> device=MTLCreateSystemDefaultDevice();
    Class cls=NSClassFromString(@"SPSpatialScaler");
    SPSpatialScaler *scaler=[[cls alloc] initWithDevice:device inputW:32 inputH:32
        outputW:64 outputH:64 engine:SPLiveScaleCatmullRom error:NULL];
    bool bounded=true, cubic=true;
    for (bool vertical : {false,true}) {
        CVPixelBufferRef input=source(32,32,0);
        if (!input) return @{@"case":@"Cubic fixture allocation", @"ok":@NO};
        CVPixelBufferLockBaseAddress(input,0);
        for (int y=0; y<32; ++y) for (int x=0; x<32; ++x) {
            auto p=(uint8_t*)CVPixelBufferGetBaseAddress(input)+y*CVPixelBufferGetBytesPerRow(input)+4*x;
            p[0]=(vertical?x:y)<16 ? 24:232;
            p[1]=256-p[0]; p[2]=100; p[3]=255;
        }
        CVPixelBufferUnlockBaseAddress(input,0);
        CVPixelBufferRef out=[scaler scaleBuffer:input error:NULL];
        CVPixelBufferRelease(input);
        if (!out) return @{@"case":@"Cubic output missing", @"ok":@NO};
        CVPixelBufferLockBaseAddress(out,kCVPixelBufferLock_ReadOnly);
        for (int y=0; y<64; ++y) for (int x=0; x<64; ++x) {
            auto p=(uint8_t*)CVPixelBufferGetBaseAddress(out)+y*CVPixelBufferGetBytesPerRow(out)+4*x;
            int pos=vertical?x:y;
            if (pos==31 || pos==32) {
                int value=pos==31 ? 66:190;
                cubic &= abs(p[0]-value)<=1 && abs(p[1]-(256-value))<=1;
            } else {
                int value=pos<31 ? 24:232;
                bounded &= p[0]==value && p[1]==256-value;
            }
            bounded &= p[2]==100 && p[3]==255;
        }
        CVPixelBufferUnlockBaseAddress(out,kCVPixelBufferLock_ReadOnly);
        CVPixelBufferRelease(out);
    }
    return @{@"case":@"Catmull-Rom horizontal and vertical steps", @"ok":@(bounded&&cubic),
             @"plateausExact":@(bounded), @"quarterWeights":@(cubic)};
}

// Stop can discard the scaler while its GPU commands are still running.
// The source outlives those commands, as it does in the live job queue.
static NSDictionary *runSpatialTeardown(SPLiveScaleEngine engine) {
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    Class scalerClass = NSClassFromString(@"SPSpatialScaler");
    const int rounds = 16;
    auto received = std::make_shared<std::atomic<int>>(0);
    int submitted = 0;
    for (int round = 0; round < rounds; ++round) {
        dispatch_group_t jobs = dispatch_group_create();
        @autoreleasepool {
            SPSpatialScaler *scaler = [[scalerClass alloc] initWithDevice:device inputW:1920 inputH:1080
                outputW:3840 outputH:2160 engine:engine error:NULL];
            for (int i = 0; i < 2; ++i) {
                CVPixelBufferRef input = source(1920,1080,2*round+i);
                if (!input) continue;
                dispatch_group_enter(jobs);
                BOOL accepted = [scaler encodeSource:input result:NULL token:i
                    completion:^(uint64_t token, CVPixelBufferRef output, double, NSError *error) {
                        if (output && !error && token == (uint64_t)i &&
                            CVPixelBufferGetWidth(output) == 3840 && CVPixelBufferGetHeight(output) == 2160)
                            ++*received;
                        if (output) CVPixelBufferRelease(output);
                        CVPixelBufferRelease(input);
                        dispatch_group_leave(jobs);
                    } error:NULL];
                if (accepted) ++submitted;
                else { CVPixelBufferRelease(input); dispatch_group_leave(jobs); }
            }
            scaler = nil;
        }
        if (dispatch_group_wait(jobs, dispatch_time(DISPATCH_TIME_NOW, 3*NSEC_PER_SEC))) break;
    }
    return @{@"case":@"Spatial stop while busy", @"engine":@(engine),
             @"ok":@(submitted == rounds*2 && received->load() == submitted),
             @"submitted":@(submitted), @"completed":@(received->load())};
}

// The automatic spatial plan must survive a source resize, including a window
// already at the output ceiling. Use the same processor and the original request.
static NSDictionary *runSpatialResizes(SPLiveScaleEngine engine) {
    SPLiveProcessor *p=[NSClassFromString(@"SPLiveProcessor") new];
    [p adoptSourceGeneration:1];
    SPLivePlanRequest *r=[NSClassFromString(@"SPLivePlanRequest") new];
    r.scaleEnabled=YES; r.scaleEngine=engine; r.captureSourceKind=SPLiveCaptureSourceKindWindow;
    [p updateRequest:r];
    int pts=0;
    auto verify = [&](int w, int h, int outW, int outH) {
        CVPixelBufferRef frame=source(w,h,0);
        if (!frame) return false;
        const bool scales=w<outW || h<outH;
        bool ok=false;
        for (int i=0;i<100 && !ok;++i) {
            [p pushPixelBuffer:frame ptsNum:pts++ ptsDen:30 host:mach_absolute_time() generation:1];
            usleep(33000);
            NSDictionary *s=p.stats;
            ok=[s[@"sourceWidth"] intValue]==w && [s[@"sourceHeight"] intValue]==h &&
                [s[@"resolvedOutputWidth"] intValue]==outW && [s[@"resolvedOutputHeight"] intValue]==outH &&
                [s[@"scaleActive"] boolValue]==scales && [s[@"sourceDetailPreserved"] boolValue]!=scales &&
                !p.resolvedPlan.interpolationActive && (!scales || [s[@"scaleP95ms"] doubleValue]>0);
        }
        CVPixelBufferRelease(frame);
        return ok;
    };
    const bool integer=engine==SPLiveScaleInteger;
    BOOL wide=integer ? verify(2560,1600,2560,1600) : verify(2560,1600,3456,2160);
    BOOL kept=verify(3840,2160,3840,2160);
    BOOL portrait=integer ? verify(720,1440,720,1440) : verify(720,1440,1080,2160);
    BOOL doubled=verify(1280,720,2560,1440);
    [p stop];
    return @{@"case":@"Spatial resize", @"engine":@(engine),
             @"ok":@(wide && kept && portrait && doubled && !r.outputWidth && !r.outputHeight),
             @"wide":@(wide), @"kept4K":@(kept), @"portrait":@(portrait), @"doubled":@(doubled)};
}

static NSArray *runUpscales(void) {
    BOOL (^enlarged)(SPLiveResolvedPlan *)=^BOOL(SPLiveResolvedPlan *plan) {
        // A slower Mac keeps the size, but never without a reason.
        return plan.scaleActive ? plan.outputWidth==2880 && plan.outputHeight==1620 && !plan.scaleNote.length
                                : plan.sourceDetailPreserved && plan.scaleNote.length;
    };
    BOOL (^kept)(SPLiveResolvedPlan *)=^BOOL(SPLiveResolvedPlan *plan) { return plan.sourceDetailPreserved && !plan.scaleActive; };
    NSDictionary *window=runUpscale(@"1080p input in a 1440p window",2560,1440,1080,0,0,24,YES,NO,enlarged);
    return @[
        window,
        runUpscale(@"large original input keeps its detail",2560,1440,0,0,0,24,YES,NO,^BOOL(SPLiveResolvedPlan *plan) {
            return plan.scaleActive ? plan.outputWidth>2560 && plan.outputHeight>1440 : kept(plan) && plan.scaleNote.length;
        }),
        runUpscale(@"ordinary live X2 with a 1080p movie",1920,1080,-1,0,0,30,YES,NO,^BOOL(SPLiveResolvedPlan *plan) {
            return plan.scaleActive && plan.outputWidth==2880 && plan.outputHeight==1620 &&
                ([plan.scaleEngineID isEqual:@"apple.low-sr"] || [plan.scaleEngineID isEqual:@"metalfx.spatial"]);
        },SPLiveScaleAppleLowLatencySR,NO),
        runUpscale(@"smart input keeps 1440p detail",2560,1440,-1,0,0,24,YES,NO,^BOOL(SPLiveResolvedPlan *plan) {
            return plan.scaleActive ? plan.outputWidth>2560 && plan.outputHeight>1440 : kept(plan) && plan.scaleNote.length;
        }),
        runUpscale(@"smart input keeps 900p detail",1600,900,-1,0,0,24,YES,NO,^BOOL(SPLiveResolvedPlan *plan) {
            return plan.scaleActive ? plan.outputWidth>1600 && plan.outputHeight>900 : kept(plan) && plan.scaleNote.length;
        }),
        runUpscale(@"automatic MetalFX with interpolation",2560,1440,0,0,0,24,YES,NO,^BOOL(SPLiveResolvedPlan *plan) {
            return plan.scaleActive && [plan.scaleEngineID isEqual:@"metalfx.spatial"] && plan.outputWidth==3840 && plan.outputHeight==2160;
        },SPLiveScaleMetalFX),
        runUpscale(@"light MetalFX keeps a full 1080p input",1920,1080,0,0,0,24,YES,NO,^BOOL(SPLiveResolvedPlan *plan) {
            return plan.scaleActive && [plan.scaleEngineID isEqual:@"metalfx.spatial"] &&
                   plan.outputWidth==3840 && plan.outputHeight==2160;
        },SPLiveScaleMetalFX,YES,YES),
        runUpscale(@"light MetalFX budgets the full burst",2560,1440,0,0,0,24,YES,NO,^BOOL(SPLiveResolvedPlan *plan) {
            return plan.scaleActive && [plan.scaleEngineID isEqual:@"metalfx.spatial"] &&
                   plan.outputWidth==3840 && plan.outputHeight==2160 &&
                   plan.targetNumerator==2 && plan.targetDenominator==1;
        },SPLiveScaleMetalFX,YES,YES),
        runUpscale(@"automatic Lanczos with interpolation",1280,720,0,0,0,24,YES,NO,^BOOL(SPLiveResolvedPlan *plan) {
            return plan.scaleActive && [plan.scaleEngineID isEqual:@"lanczos"] && plan.outputWidth==2560 && plan.outputHeight==1440;
        },SPLiveScaleLanczos),
        runSpatialTeardown(SPLiveScaleMetalFX),
        runSpatialTeardown(SPLiveScaleLanczos),
        runSpatialResizes(SPLiveScaleMetalFX),
        runSpatialResizes(SPLiveScaleLanczos),
        runUpscale(@"720p input cannot enlarge it",2560,1440,720,0,0,24,YES,NO,^BOOL(SPLiveResolvedPlan *plan) { return kept(plan) && !plan.scaleNote.length; }),
        runUpscale(@"720p window",1280,720,1080,0,0,24,YES,NO,^BOOL(SPLiveResolvedPlan *plan) { return plan.scaleActive && plan.outputWidth==1920; }),
        runUpscale(@"impossible output size",2560,1440,1080,2560,1440,24,YES,NO,^BOOL(SPLiveResolvedPlan *plan) { return kept(plan) && plan.scaleNote.length; }),
        runUpscale(@"impossible output size alone",2560,1440,1080,2560,1440,24,NO,NO,^BOOL(SPLiveResolvedPlan *plan) { return !plan.committed && plan.unavailableReason.length; }),
        runUpscale(@"60 FPS doubled",2560,1440,1080,0,0,60,YES,NO,enlarged),
        runUpscale(@"upscaler fails during playback",2560,1440,1080,0,0,24,YES,YES,^BOOL(SPLiveResolvedPlan *plan) { return kept(plan) && plan.scaleNote.length; }),
        runUpscale(@"upscaler alone fails during playback",1280,720,720,0,0,24,NO,YES,^BOOL(SPLiveResolvedPlan *plan) { return kept(plan) && plan.scaleNote.length; }),
        runUpscaleChanges([window[@"scaleActive"] boolValue]),
        runFastVideo(NO),
        runFastVideo(YES),
        runUnrecognizedRate(),
        runBusyMac(),
    ];
}

static NSDictionary *runLivePlan(void) {
    SPLiveProcessor *processor=[NSClassFromString(@"SPLiveProcessor") new];
    [processor adoptSourceGeneration:7];
    SPLivePlanRequest *request=[NSClassFromString(@"SPLivePlanRequest") new];
    request.interpolationEnabled=YES; request.engineID=@"apple.lowlatency"; request.modelID=@"vt.llfi.temporal.1";
    request.rateKind=SPLiveRateMultiplier; request.multiplier=2; request.displayRefreshHz=60;
    request.captureSourceKind=SPLiveCaptureSourceKindWindow;
    request.lowLatencyProcessingPreset=720;
    [processor updateRequest:request];
    CVPixelBufferRef first=source(2560,1410,0);
    [processor pushPixelBuffer:first ptsNum:0 ptsDen:30 host:mach_absolute_time() generation:7];
    CVPixelBufferRelease(first);
    for(int i=0;i<1000 && !processor.resolvedPlan.committed && !processor.resolvedPlan.unavailableReason.length;++i) usleep(10000);
    for(int frame=1;frame<5;++frame) {
        CVPixelBufferRef buffer=source(2560,1410,frame*6);
        [processor pushPixelBuffer:buffer ptsNum:frame ptsDen:30 host:mach_absolute_time() generation:7];
        CVPixelBufferRelease(buffer); usleep(33333);
    }
    NSDictionary *stats=processor.stats;
    for(int i=0;i<100 && [stats[@"syntheticOK"] intValue]==0;++i) { usleep(10000); stats=processor.stats; }
    BOOL ok=processor.resolvedPlan.committed && processor.resolvedPlan.interpolationActive &&
        [stats[@"syntheticOK"] intValue]>0 && [stats[@"syntheticFail"] intValue]==0 &&
        fabs([stats[@"estimatedRequestedFPS"] doubleValue]-60)<0.1 &&
        [stats[@"sourceWidth"] intValue]==2560 && [stats[@"sourceHeight"] intValue]==1410 &&
        [stats[@"processingWidth"] intValue]<=1280 && [stats[@"processingHeight"] intValue]<=1280 &&
        [stats[@"lowLatencyProcessingPreset"] intValue]==720 &&
        processor.resolvedPlan.outputWidth==2560 && processor.resolvedPlan.outputHeight==1410;
    NSDictionary *result=@{@"ok":@(ok), @"targetFPS":stats[@"estimatedRequestedFPS"] ?: @(-1),
        @"generated":stats[@"syntheticOK"] ?: @0, @"error":processor.resolvedPlan.unavailableReason ?: @""};
    [processor stop]; return result;
}

int main(int argc,const char **argv) { @autoreleasepool {
    if(argc<2 || !dlopen(argv[1],RTLD_NOW|RTLD_LOCAL)) { fprintf(stderr,"dlopen: %s\n",dlerror()); return 2; }
    const BOOL spatial = argc>2 && !strcmp(argv[2],"spatial");
    if(!spatial && ![NSClassFromString(@"SPLowLatencyEngine") isSupported]) { puts("SKIP: Apple low latency is unavailable on this Mac"); return 0; }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{ @autoreleasepool {
        if (argc>2 && !strcmp(argv[2],"guide")) {
            NSDictionary *fit=@{@"ok":@(runFittedGameInput()),@"multiplier":@2};
            auto a=runFittedGameGuide(3), b=runFittedGameGuide(4);
            auto result=[NSJSONSerialization dataWithJSONObject:@[fit,a,b] options:NSJSONWritingSortedKeys error:nil];
            fwrite(result.bytes,1,result.length,stdout); putchar('\n');
            exit([fit[@"ok"] boolValue] && [a[@"ok"] boolValue] && [b[@"ok"] boolValue] ? 0 : 1);
        }
        if (argc>2 && !strcmp(argv[2],"game")) {
            NSMutableDictionary *result=[runGameRate() mutableCopy];
            result[@"slowPrediction"]=runGameRate(true);
            NSDictionary *scaled=runGameSpatialReuse(2);
            NSDictionary *quadScale=runGameSpatialReuse(4);
            result[@"spatialQuad"]=quadScale;
            result[@"spatialReuse"]=scaled;
            result[@"cacheGuards"]=@(runLiveInputReuse());
            result[@"ok"]=@([result[@"ok"] boolValue] && [scaled[@"ok"] boolValue] && [quadScale[@"ok"] boolValue] && [result[@"slowPrediction"][@"ok"] boolValue] && [result[@"cacheGuards"] boolValue]);
            NSData *json=[NSJSONSerialization dataWithJSONObject:result options:NSJSONWritingSortedKeys error:nil];
            fwrite(json.bytes,1,json.length,stdout); putchar('\n');
            exit([result[@"ok"] boolValue]?0:1);
        }
        const BOOL teardown = argc>2 && !strcmp(argv[2],"teardown");
        const BOOL detail = argc>2 && !strcmp(argv[2],"detail");
        if (spatial || teardown || detail || (argc>2 && !strcmp(argv[2],"upscale"))) {
            BOOL ok=YES;
            NSArray *cases=detail ? @[
                runVideoDetail(2880,1800,SPLiveCaptureSourceKindDisplay,(SPLiveScaleEngine)0,NO),
                runVideoDetail(1600,900,SPLiveCaptureSourceKindWindow,(SPLiveScaleEngine)0,YES),
                runVideoDetail(1600,900,SPLiveCaptureSourceKindWindow,SPLiveScaleAppleLowLatencySR,NO),
                runVideoDetail(2560,1440,SPLiveCaptureSourceKindDisplay,SPLiveScaleAppleLowLatencySR,NO,0),
                runVideoDetail(1920,1080,SPLiveCaptureSourceKindWindow,SPLiveScaleMetalFX,NO),
                runLivePlan()] : spatial ? @[runSpatialPixels(), runCubicSteps(), runFSRTiles(),
                runSpatialResizes(SPLiveScaleInteger), runSpatialResizes(SPLiveScaleBilinear), runSpatialResizes(SPLiveScaleEdgeAdaptive), runSpatialResizes(SPLiveScaleCatmullRom), runSpatialResizes(SPLiveScaleFSR1),
                runSpatialTeardown(SPLiveScaleInteger), runSpatialTeardown(SPLiveScaleBilinear), runSpatialTeardown(SPLiveScaleEdgeAdaptive), runSpatialTeardown(SPLiveScaleCatmullRom), runSpatialTeardown(SPLiveScaleFSR1)] :
                teardown ? @[runSpatialTeardown(SPLiveScaleMetalFX), runSpatialTeardown(SPLiveScaleLanczos)] : runUpscales();
            for (NSDictionary *item in cases) {
                ok=ok && [item[@"ok"] boolValue];
                NSData *json=[NSJSONSerialization dataWithJSONObject:item options:NSJSONWritingSortedKeys error:nil];
                fwrite(json.bytes,1,json.length,stdout); putchar('\n');
            }
            exit(ok?0:1);
        }
        NSMutableArray *cases=[NSMutableArray array];
        for(NSArray *size in @[@[@1280,@720,@1],@[@2560,@1410,@1],@[@5120,@2820,@2],@[@1410,@2560,@1]])
            [cases addObject:runSize([size[0] intValue],[size[1] intValue],[size[2] integerValue])];
        [cases addObject:runSize(2560,1440,1,720)];
        [cases addObject:runSize(1410,2560,1,720)];
        // 16:10 displays and a window just inside the limits: sizes the session starts at but
        // inference rejected (-19730) before preparation verified each candidate.
        for(NSArray *size in @[@[@1920,@1200,@1],@[@3024,@1890,@1],@[@3024,@1890,@2],@[@1918,@1078,@1]])
            [cases addObject:runSize([size[0] intValue],[size[1] intValue],[size[2] integerValue])];
        // Unpadded 420v window captures whose width is not a multiple of 16 (-19740 when passed through),
        // and one that is.
        for(NSArray *size in @[@[@1276,@544,@1],@[@1278,@544,@1],@[@1276,@544,@2],@[@1000,@562,@1],@[@1280,@544,@1]])
            [cases addObject:runSize([size[0] intValue],[size[1] intValue],[size[2] integerValue],0,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)];
        SPLowLatencyEngine *invalid=[NSClassFromString(@"SPLowLatencyEngine") new];
        NSError *error=nil;
        BOOL oddRejected=![invalid prepareLiveWidth:1279 height:720 frames:1 error:&error] && error!=nil;
        NSArray *slow=@[runSlowVerification(3.0,NO), runSlowVerification(0.3,YES)];
        NSArray *retained = @[runRetainedOutput(640,360), runRetainedOutput(1440,810)];
        NSDictionary *live=runLivePlan(), *moves=runDisplayMoves();
        BOOL budget=runVideoBudget();
        BOOL reuse=runLiveInputReuse();
        NSDictionary *off=runPreservedPlan(NO), *preserved=runPreservedPlan(YES);
        BOOL matching=[off[@"ok"] boolValue] && [preserved[@"ok"] boolValue] &&
            [off[@"delay"] doubleValue]>100 && fabs([off[@"delay"] doubleValue]-[preserved[@"delay"] doubleValue])<0.1;
        BOOL ok=budget && reuse && matching && oddRejected && [live[@"ok"] boolValue] && [moves[@"ok"] boolValue];
        for (NSDictionary *item in retained) ok=ok && [item[@"ok"] boolValue];
        for(NSDictionary *item in [cases arrayByAddingObjectsFromArray:slow]) ok=ok && [item[@"ok"] boolValue];
        NSDictionary *result=@{@"ok":@(ok), @"displayMoves":moves, @"cases":cases, @"videoBudget":@(budget), @"adjacentReuse":@(reuse), @"preservedPlans":@[off,preserved], @"retainedOutputs":retained, @"slowVerification":slow, @"oddRejected":@(oddRejected), @"livePlan":live,
            @"scope":@"Real Apple inference and live plan; synthetic inputs. No capture permission, window, drawable or physical FPS measurement."};
        NSData *json=[NSJSONSerialization dataWithJSONObject:result options:NSJSONWritingSortedKeys error:nil];
        fwrite(json.bytes,1,json.length,stdout); putchar('\n'); exit(ok?0:1);
    }}); dispatch_main();
}}
