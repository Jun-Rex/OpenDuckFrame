#import <AppKit/AppKit.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>
#import <QuartzCore/QuartzCore.h>
#import <mach/mach_time.h>
#import <dlfcn.h>
#import "SPLiveProcessor.h"
#include <algorithm>
#include <vector>

@interface SPLivePreviewView (PresentationProbe)
- (NSDictionary *)displaySlotDiagnostics;
@end


static CVPixelBufferRef image(int width,int height,int frame,bool timingPattern) {
    CVPixelBufferRef b=NULL;
    CVPixelBufferCreate(NULL,width,height,kCVPixelFormatType_32BGRA,(__bridge CFDictionaryRef)@{
        (id)kCVPixelBufferIOSurfacePropertiesKey:@{},(id)kCVPixelBufferMetalCompatibilityKey:@YES},&b);
    if(!b)return NULL;
    CVPixelBufferLockBaseAddress(b,0);
    uint8_t *base=(uint8_t *)CVPixelBufferGetBaseAddress(b); size_t stride=CVPixelBufferGetBytesPerRow(b);
    for(int y=0;y<height;++y) {
        uint32_t *row=(uint32_t *)(base+y*stride);
        for(int x=0;x<width;++x) row[x]=timingPattern ? (0xff000000u | (uint32_t(32+(((x/32+y/32+frame)&1)*12))*0x010101)) : 0xff202020;
        int left=(frame*4)%(width-100);
        if(y>height/3 && y<height*2/3) for(int x=left;x<left+100;++x) row[x]=0xffdddddd;
    }
    CVPixelBufferUnlockBaseAddress(b,0);
    CVBufferSetAttachment(b,kCVImageBufferColorPrimariesKey,kCVImageBufferColorPrimaries_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(b,kCVImageBufferTransferFunctionKey,kCVImageBufferTransferFunction_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(b,kCVImageBufferYCbCrMatrixKey,kCVImageBufferYCbCrMatrix_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    return b;
}

int main(int argc,char **argv) { @autoreleasepool {
    if((argc<4 || argc>6) || !dlopen(argv[1],RTLD_NOW|RTLD_LOCAL)){fprintf(stderr,"dlopen: %s\n",dlerror());return 2;}
    NSString *dest=@(argv[2]);
    // Optional cases beyond the fixed profile, read from the environment.
    auto option=^int(const char *name,int fallback){const char *v=getenv(name);return v?atoi(v):fallback;};
    NSString *profile=@(argv[3]);
    const int matchHz=[profile isEqual:@"match120"] ? 120 : ([profile isEqual:@"match60"] ? 60 : 0);
    const int sourceW=option("ODF_PROBE_WIDTH",2560), sourceH=option("ODF_PROBE_HEIGHT",1410);
    const int multiplier=matchHz ? (matchHz==120 ? 4 : 2) : option("ODF_PROBE_MULTIPLIER",2);
    const int srInput=option("ODF_PROBE_SR_INPUT",0), maximumHz=matchHz ?: option("ODF_PROBE_HZ",60);
    // 0 leaves only the video changing, as in full-screen playback.
    const BOOL animated=option("ODF_PROBE_ANIMATION",matchHz ? 0 : 1)!=0;
    const BOOL automatic=matchHz || [profile hasPrefix:@"auto"];
    const int videoFPS=matchHz || [profile isEqualToString:@"auto24"]?24:([profile isEqualToString:@"auto30"]?30:25);
    const BOOL videoFixture=automatic || [profile isEqualToString:@"source25"];
    const BOOL jitter=videoFixture || [profile isEqualToString:@"jitter"];
    const double warmup=matchHz ? 12 : (videoFixture?6:3);
    [NSApplication sharedApplication];[NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    // Source dimensions are pixels, while AppKit window geometry uses points.
    // Match a Retina drawable to the source instead of testing a 2x larger canvas.
    CGFloat backingScale=MAX(1,NSScreen.mainScreen.backingScaleFactor);
    NSRect canvas=NSMakeRect(0,0,sourceW/backingScale,sourceH/backingScale);
    Class viewClass=NSClassFromString(@"SPLivePreviewView");
    SPLivePreviewView *view=[[viewClass alloc] initWithFrame:canvas];
    NSWindow *window=[[NSWindow alloc] initWithContentRect:canvas
        styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    window.title=@"OpenDuckFrame — timed presentation component test";
    window.collectionBehavior=NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
    window.contentView=view;window.level=NSFloatingWindowLevel; window.releasedWhenClosed=NO;
    [window orderFrontRegardless];
    const double requestedDisplayHz=MIN(maximumHz,window.screen.maximumFramesPerSecond);
    [view setGeneration:1];[view refreshVisibilitySnapshot];
    SPLiveProcessor *p=[NSClassFromString(@"SPLiveProcessor") new];
    p.outputPreview=view; [p installPresentationHooks]; [p adoptSourceGeneration:1];
    NSMutableArray *presentations=[NSMutableArray array];NSLock *recordLock=[NSLock new];
    void (^productionPresented)(NSDictionary *)=[view.presented copy];
    view.presented=^(NSDictionary *event) {
        if(productionPresented)productionPresented(event);
        if([event[@"presentedTime"] doubleValue]>0 && [event[@"counts"] boolValue]) {
            NSMutableDictionary *entry=[NSMutableDictionary dictionary];
            for(NSString *key in @[@"ptsNum",@"ptsDen",@"frameID",@"synthetic",@"captureHost",@"presentedTime",@"logicalTargetHost",@"generation",@"configVersion",@"actualMinusLogicalTargetNs",@"presentRequestMethod"])if(event[key])entry[key]=event[key];
            [recordLock lock];[presentations addObject:entry];[recordLock unlock];
        }
    };
    SPLivePlanRequest *request=[NSClassFromString(@"SPLivePlanRequest") new];
    request.interpolationEnabled=YES;request.engineID=@"apple.lowlatency";request.modelID=multiplier==4?@"vt.llfi.temporal.2":@"vt.llfi.temporal.1";
    request.rateKind=SPLiveRateMultiplier;request.multiplier=multiplier;request.startsLight=option("ODF_PROBE_LIGHT",0)!=0;request.captureSourceKind=SPLiveCaptureSourceKindWindow;
    request.automaticVideoCadence=automatic;
    if(matchHz) {
        request.matchesDisplayRate=YES;
        request.displayMatchRatio=matchHz==120 ? 5 : 2.5;
        request.followsDisplayRate=matchHz==120;
    }
    request.lowLatencyProcessingPreset=argc>=5 ? atoi(argv[4]) : 0;
    request.displayRefreshHz=requestedDisplayHz>0?requestedDisplayHz:window.screen.maximumFramesPerSecond;request.scaleEnabled=srInput>0;if(srInput>0){request.scaleEngine=SPLiveScaleAppleLowLatencySR;request.scaleQualityID=@"none";request.srInputPreset=srInput;request.efficientSuperResolution=srInput==480;}request.requestID=1;
    [p updateRequest:request];
    __block int frame=0,tick=0,lastVideo=-1;__block NSDictionary *baseline=nil; NSMutableArray *samples=[NSMutableArray array];
    NSTimeInterval began=CACurrentMediaTime();
    const double observationSeconds=argc==6 ? atof(argv[5]) : 20;
    if(observationSeconds!=20 && observationSeconds!=90)return 2;
    NSTimer *feed=[NSTimer timerWithTimeInterval:1.0/(jitter?60.0:30.0) repeats:YES block:^(NSTimer *t) {
        (void)t;
        int video=frame;
        if(jitter) {
            // A delayed timer skips a callback, not elapsed capture time.
            // Tick-count PTS drift behind the host clock under load and can
            // make a healthy model's later results appear permanently stale.
            ++tick;video=(int)floor((CACurrentMediaTime()-began)*(videoFixture?videoFPS:24));
            if(video==lastVideo && (!animated || tick%12!=(videoFixture?1:0)))return;
            lastVideo=video;
        }
        CVPixelBufferRef b=image(sourceW,sourceH,video,videoFixture);
        if(!b){fprintf(stderr,"pixel buffer allocation failed\n");exit(1);}
        if(jitter){CVPixelBufferLockBaseAddress(b,0);uint32_t *pixels=(uint32_t*)CVPixelBufferGetBaseAddress(b);for(int x=0;x<32;++x)pixels[x]=0xff000000 | (frame&1?0xffffff:0x888888);CVPixelBufferUnlockBaseAddress(b,0);}
        const int64_t pts=(int64_t)llround((CACurrentMediaTime()-began)*60000);
        [p pushPixelBuffer:b ptsNum:pts ptsDen:60000 host:mach_absolute_time() generation:1];++frame;
        CVPixelBufferRelease(b);
    }];
    [[NSRunLoop mainRunLoop] addTimer:feed forMode:NSRunLoopCommonModes];
    NSTimer *sample=[NSTimer timerWithTimeInterval:1 repeats:YES block:^(NSTimer *t) {
        [view refreshVisibilitySnapshot];
        if(requestedDisplayHz>0) {
            CAMetalDisplayLink *link=[view valueForKey:@"displayLink"];
            link.preferredFrameRateRange=CAFrameRateRangeMake(requestedDisplayHz,requestedDisplayHz,requestedDisplayHz);
        }
        NSDictionary *s=p.stats;
        NSMutableDictionary *v=[NSMutableDictionary dictionary];
        NSDictionary *display=[view displaySlotDiagnostics];
        v[@"actualSelectionLeadNs"]=@([view selectionGuardNs]);v[@"actualRuleB"]=display[@"ruleB"] ?: @{};
        for(NSString *k in @[@"overlayInputEstimateFPS",@"overlayPresentedFPS",@"estimatedRequestedFPS",@"matchedTargetFPS",@"syntheticOK",@"syntheticFail",@"presentedSource",@"presentedSynthetic",@"presentationFailuresEpoch",@"sourceGeneration",@"configVersion",@"frcEwmaMs",@"delayMs",@"captureToOutputReadyP95ms",@"outputWidth",@"outputHeight",@"lowLatencyProcessingWidth",@"lowLatencyProcessingHeight",@"renderDrops",@"nativeBudgetActive",@"snapshotStale",@"automaticVideoCadence",@"detectedVideoFPS",@"videoRetimedFrames",@"videoCoalescedInputs",@"videoPendingInput",@"processingWidth",@"processingHeight",@"lowLatencyProcessingPreset"])
            if(s[k])v[k]=s[k];
        v[@"elapsed"]=@(CACurrentMediaTime()-began);v[@"visible"]=@(view.windowVisibleSnapshot);
        v[@"drawableVisible"]=@(view.drawableVisibleSnapshot);v[@"exposed"]=@(view.exposedSnapshot);
        if(CACurrentMediaTime()-began>=warmup) {if(!baseline)baseline=v;[samples addObject:v];}
        if(CACurrentMediaTime()-began<warmup+observationSeconds)return;
        [feed invalidate];[t invalidate];
        [recordLock lock];NSArray *recorded=[presentations copy];[recordLock unlock];
        NSArray *ordered=[recorded sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a,NSDictionary *b) {
            return [a[@"presentedTime"] compare:b[@"presentedTime"]];
        }];
        NSUInteger reversals=0,duplicates=0,onTime=0;
        NSDictionary *previous=nil;
        std::vector<double> gaps, sourceAges;
        mach_timebase_info_data_t clock;
        mach_timebase_info(&clock);
        NSMutableDictionary *histogram=[NSMutableDictionary dictionary];
        for(NSDictionary *event in ordered) {
            if([event[@"presentedTime"] doubleValue]<began+warmup)continue;
            if(previous && [event[@"generation"] isEqual:previous[@"generation"]] &&
                [event[@"configVersion"] isEqual:previous[@"configVersion"]] &&
                (long double)[event[@"ptsNum"] longLongValue]*[previous[@"ptsDen"] longLongValue] <
                (long double)[previous[@"ptsNum"] longLongValue]*[event[@"ptsDen"] longLongValue])++reversals;
            if(matchHz && ![event[@"synthetic"] boolValue] && [event[@"captureHost"] longLongValue]>0) {
                const double capture=[event[@"captureHost"] doubleValue]*clock.numer/clock.denom/1e9;
                sourceAges.push_back(1000*([event[@"presentedTime"] doubleValue]-capture));
            }
            if(matchHz && previous) {
                const double gap=1000*([event[@"presentedTime"] doubleValue]-[previous[@"presentedTime"] doubleValue]);
                gaps.push_back(gap);
                NSString *key=[NSString stringWithFormat:@"%.1f",gap];
                histogram[key]=@([histogram[key] integerValue]+1);
                if(fabs(gap*matchHz/1000-1)<=0.20) ++onTime;
                if((__int128)[event[@"ptsNum"] longLongValue]*[previous[@"ptsDen"] longLongValue] ==
                   (__int128)[previous[@"ptsNum"] longLongValue]*[event[@"ptsDen"] longLongValue]) ++duplicates;
            }
            previous=event;
        }
        BOOL visible=samples.count>0;
        for(NSDictionary *v in samples)visible=visible && [v[@"drawableVisible"] boolValue];
        NSDictionary *last=samples.lastObject ?: @{};
        BOOL cadenceOK=!automatic || [last[@"detectedVideoFPS"] intValue]==videoFPS;
        NSUInteger observedPresents=0;
        for(NSDictionary *event in ordered) if([event[@"presentedTime"] doubleValue]>=began+warmup)++observedPresents;
        const double observedSeconds=CACurrentMediaTime()-began-warmup;
        const double observedFPS=observedSeconds>0?observedPresents/observedSeconds:0;
        const double target=matchHz ?: (videoFixture?videoFPS:(jitter?24:30))*multiplier;
        const BOOL rateOK=observedFPS>=target*0.95;
        if(matchHz) {
            for(NSDictionary *sample in samples)
                cadenceOK=cadenceOK && [sample[@"detectedVideoFPS"] intValue]==24 &&
                    [sample[@"matchedTargetFPS"] doubleValue]==target &&
                    [sample[@"estimatedRequestedFPS"] doubleValue]==target;
            cadenceOK=cadenceOK && rateOK && !duplicates && !gaps.empty() && onTime>=0.95*gaps.size();
        }
        CAMetalLayer *outputLayer=(CAMetalLayer *)view.layer;
        BOOL ok=cadenceOK && p.resolvedPlan.committed && p.resolvedPlan.interpolationActive &&
            [last[@"syntheticOK"] unsignedLongLongValue]>0 && [last[@"syntheticFail"] intValue]==0 &&
            [last[@"presentedSynthetic"] unsignedLongLongValue]>0 && visible && reversals==0 &&
            [last[@"actualRuleB"][@"enabled"] boolValue] &&
            [last[@"actualRuleB"][@"decisionCountInContext"] unsignedLongLongValue]>0;
        NSDictionary *result=@{@"ok":@(ok),@"ptsReversals":@(reversals),@"allMeasuredDrawableVisible":@(visible),
            @"displayLinkRequestedHz":@(request.displayRefreshHz),@"physicalMaximumHz":@(window.screen.maximumFramesPerSecond),
            @"backingScale":@(backingScale),@"windowPoints":@[@(canvas.size.width),@(canvas.size.height)],
            @"lastDisplayDiagnostics":[view displaySlotDiagnostics],
            @"finalProcessorStats":s,
            @"observedFPS":@(observedFPS),@"targetFPSMet":@(rateOK),
            @"observationStartMediaTime":@(began+warmup),@"observationSeconds":@(observedSeconds),
            @"actualDrawablePixels":@[@(outputLayer.drawableSize.width),@(outputLayer.drawableSize.height)],
            @"sourceSize":@[@(sourceW),@(sourceH)],@"processingPreset":@(request.lowLatencyProcessingPreset),@"sourceFPS":@(videoFixture?videoFPS:(jitter?24:30)),@"profile":profile,@"warmupSeconds":@(warmup),@"windowAnimationHz":@(jitter&&animated?5:0),
            @"sourceFrames":@(frame),@"baseline":baseline?:@{},@"samples":samples,@"presentations":recorded,
            @"scope":@"Synthetic timed input through the production Apple low-latency processor and display-link presenter in an owned visible window. Timestamps follow actual elapsed capture time. Source size, drawable pixels, warmup and measured observation duration are recorded above. No ScreenCaptureKit, foreground-selection policy, audiovisual or subjective quality acceptance. Display-link requests do not change physical screen refresh."};
        [p stop];
        NSDictionary *stopped=p.stats;
        const BOOL released=![stopped[@"videoPendingInput"] boolValue];
        NSMutableDictionary *final=[result mutableCopy];final[@"stopPendingInputReleased"]=@(released);
        if(matchHz) {
            std::sort(gaps.begin(),gaps.end());
            std::sort(sourceAges.begin(),sourceAges.end());
            final[@"sourceCaptureToDisplay"]=@{@"count":@(sourceAges.size()),
                @"medianMs":@(sourceAges.empty() ? -1 : sourceAges[sourceAges.size()/2]),
                @"p95Ms":@(sourceAges.empty() ? -1 : sourceAges[size_t(ceil(0.95*sourceAges.size()))-1])};
            final[@"presentationIntervals"]=@{@"targetHz":@(matchHz),@"histogramMs":histogram,
                @"count":@(gaps.size()),@"within20Percent":@(onTime),@"duplicatePTS":@(duplicates),
                @"medianMs":@(gaps.empty() ? -1 : gaps[gaps.size()/2]),
                @"p95Ms":@(gaps.empty() ? -1 : gaps[size_t(ceil(0.95*gaps.size()))-1]),
                @"maxMs":@(gaps.empty() ? -1 : gaps.back())};
        }
        final[@"ok"]=@(ok && released);
        NSData *json=[NSJSONSerialization dataWithJSONObject:final options:NSJSONWritingPrettyPrinted|NSJSONWritingSortedKeys error:nil];
        BOOL written=[json writeToFile:dest atomically:YES];
        printf("Apple presentation probe: %s; report: %s\n",ok && released && written?"PASS":"FAIL",dest.UTF8String);
        [window orderOut:nil];[NSApp stop:nil];exit(ok && released && written?0:1);
    }];
    [[NSRunLoop mainRunLoop] addTimer:sample forMode:NSRunLoopCommonModes];
    [NSApp run];return 0;
}}
