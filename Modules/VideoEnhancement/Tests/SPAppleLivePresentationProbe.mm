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
- (int64_t)presentationSelectionLeadNs;
@end


// An identical textured world for both arms. Prepare it outside the timed
// loop so drawing the fixture does not compete with the predictor.
static NSData *panTexture(int width,int height) {
    NSMutableData *pixels=[NSMutableData dataWithLength:size_t(width)*height*sizeof(uint32_t)];
    auto cell=[](unsigned x,unsigned y) {
        uint32_t v=x*0x85ebca6bu+y*0x9e3779b9u;
        v=(v^(v>>16))*0xc2b2ae35u;
        return (v^(v>>13))&63u;
    };
    auto dst=(uint32_t *)pixels.mutableBytes;
    for(int y=0;y<height;++y) for(int x=0;x<width;++x) {
        const auto luma=32+cell(x/4,y/4)+cell(x/17,y/17)+cell(x/49,y/49);
        *dst++=0xff000000u | (luma*0x010101u);
    }
    return pixels;
}

static CVPixelBufferRef image(int width,int height,int frame,bool timingPattern,CVPixelBufferPoolRef pool,NSData *pan) {
    CVPixelBufferRef b=NULL;
    if (pool) CVPixelBufferPoolCreatePixelBuffer(NULL,pool,&b);
    else CVPixelBufferCreate(NULL,width,height,kCVPixelFormatType_32BGRA,(__bridge CFDictionaryRef)@{
        (id)kCVPixelBufferIOSurfacePropertiesKey:@{},(id)kCVPixelBufferMetalCompatibilityKey:@YES},&b);
    if(!b)return NULL;
    CVPixelBufferLockBaseAddress(b,0);
    uint8_t *base=(uint8_t *)CVPixelBufferGetBaseAddress(b); size_t stride=CVPixelBufferGetBytesPerRow(b);
    const auto texture=(const uint32_t *)pan.bytes;
    const int shift=(frame*4)%width;
    for(int y=0;y<height;++y) {
        uint32_t *row=(uint32_t *)(base+y*stride);
        if(texture) {
            const auto src=texture+y*width;
            std::copy_n(src+width-shift,shift,row);
            std::copy_n(src,width-shift,row+shift);
            if(y>=28 && y<44)std::fill(row+32,row+256,0xff28ce74u);
            if(abs(y-height/2)<=14) {
                int radius=abs(y-height/2)<=1 ? 14 : 1;
                std::fill(row+width/2-radius,row+width/2+radius+1,0xffffffffu);
            }
            continue;
        }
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

static NSDictionary *distribution(std::vector<double> &values) {
    std::sort(values.begin(),values.end());
    auto percentile=[&](double p) { return values.empty() ? -1 : values[size_t(ceil(p*values.size()))-1]; };
    return @{@"count":@(values.size()),@"medianMs":@(percentile(.50)),@"p95Ms":@(percentile(.95)),
             @"p99Ms":@(percentile(.99)),@"maxMs":@(values.empty() ? -1 : values.back())};
}

static NSDictionary *counterChanges(NSDictionary *start, NSDictionary *end, NSArray *keys) {
    NSMutableDictionary *changes=[NSMutableDictionary dictionary];
    for(NSString *key in keys) changes[key]=@([end[key] longLongValue]-[start[key] longLongValue]);
    return changes;
}

int main(int argc,char **argv) { @autoreleasepool {
    if((argc<4 || argc>6) || !dlopen(argv[1],RTLD_NOW|RTLD_LOCAL)){fprintf(stderr,"dlopen: %s\n",dlerror());return 2;}
    NSString *dest=@(argv[2]);
    // Optional cases beyond the fixed profile, read from the environment.
    auto option=^int(const char *name,int fallback){const char *v=getenv(name);return v?atoi(v):fallback;};
    NSString *profile=@(argv[3]);
    const BOOL fast=[profile isEqual:@"fast120"];
    const int matchHz=fast || [profile isEqual:@"match120"] ? 120 : ([profile isEqual:@"match60"] ? 60 : 0);
    const BOOL displaySource=[profile isEqual:@"display58"];
    const BOOL game=displaySource || [profile hasPrefix:@"game"], spike=[profile isEqual:@"gamespike"];
    const int gameFPS=displaySource ? 58 : [profile isEqual:@"game30"] ? 30 : ([profile isEqual:@"game40"] ? 40 : 60);
    const int sourceW=option("ODF_PROBE_WIDTH",game ? 1920 : 2560), sourceH=option("ODF_PROBE_HEIGHT",game ? 1080 : 1410);
    const int multiplier=matchHz ? (matchHz==120 ? 4 : 2) : option("ODF_PROBE_MULTIPLIER",2);
    const int srInput=option("ODF_PROBE_SR_INPUT",0), maximumHz=matchHz ?: option("ODF_PROBE_HZ",game ? 120 : 60);
    const BOOL predict=option("ODF_PROBE_PREDICT",0);
    NSData *pan=option("ODF_PROBE_PAN",0) ? panTexture(sourceW,sourceH) : nil;
    const int lateStart=option("ODF_PROBE_LATE_START_MS",0);
    // 0 leaves only the video changing, as in full-screen playback.
    const BOOL animated=option("ODF_PROBE_ANIMATION",matchHz ? 0 : 1)!=0;
    const BOOL automatic=matchHz || [profile hasPrefix:@"auto"];
    const int videoFPS=fast ? 60 : (matchHz || [profile isEqualToString:@"auto24"]?24:([profile isEqualToString:@"auto30"]?30:25));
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
    if (option("ODF_PROBE_EDGE",0)) {
        // Preserve the full drawable while leaving the desktop available.
        NSRect screen=NSScreen.mainScreen.frame;
        [window setFrameOrigin:NSMakePoint(NSMaxX(screen)-160,NSMinY(screen)+90-NSHeight(canvas))];
        window.ignoresMouseEvents=YES;
    }
    [window orderFrontRegardless];
    const double requestedDisplayHz=MIN(maximumHz,window.screen.maximumFramesPerSecond);
    [view setGeneration:1];[view refreshVisibilitySnapshot];
    SPLiveProcessor *p=[NSClassFromString(@"SPLiveProcessor") new];
    p.outputPreview=view; [p installPresentationHooks]; [p adoptSourceGeneration:1];
    NSMutableArray *presentations=[NSMutableArray array];NSLock *recordLock=[NSLock new];
    // Keep a bounded sample of failures for the same input window as the
    // game counts. An earlier capture may complete during the measured run.
    NSMutableArray *gameFailures=game ? [NSMutableArray array] : nil;
    __block uint64_t firstMeasuredHost=0;
    __block NSUInteger failureCount=0;
    if(game) {
        void (^productionFailure)(NSDictionary *)=[view.presentationFailure copy];
        view.presentationFailure=^(NSDictionary *event) {
            if(productionFailure)productionFailure(event);
            [recordLock lock];
            if(firstMeasuredHost && [event[@"captureHost"] unsignedLongLongValue]>=firstMeasuredHost) {
                ++failureCount;
                if(gameFailures.count<128)[gameFailures addObject:event];
            }
            [recordLock unlock];
        };
    }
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
    if(displaySource) request.captureSourceKind=SPLiveCaptureSourceKindDisplay;
    request.favorsLatency=game && option("ODF_PROBE_GAME",displaySource ? 0 : 1);
    if(predict) {
        if(![request respondsToSelector:@selector(setPredictsGameFrames:)]) {
            fprintf(stderr,"This build does not support game prediction.\n");return 2;
        }
        request.predictsGameFrames=YES;
    }
    // A game request must override any movie settings retained by the workbench.
    request.automaticVideoCadence=automatic || request.favorsLatency;
    request.matchesDisplayRate=request.favorsLatency;
    if(game) [p setRawCadenceRefreshHz:requestedDisplayHz captureLimit:0 displayID:1];
    if(matchHz) {
        request.matchesDisplayRate=YES;
        request.displayMatchRatio=matchHz==120 ? 5 : 2.5;
        request.followsDisplayRate=matchHz==120;
    }
    request.lowLatencyProcessingPreset=argc>=5 ? atoi(argv[4]) : 0;
    request.displayRefreshHz=requestedDisplayHz>0?requestedDisplayHz:window.screen.maximumFramesPerSecond;
    request.scaleEnabled=srInput!=0;
    if(request.scaleEnabled) {
        request.scaleEngine=option("ODF_PROBE_ARTCNN",0)?SPLiveScaleArtCNN16:SPLiveScaleAppleLowLatencySR;
        request.scaleQualityID=@"none";request.srInputPreset=srInput;request.efficientSuperResolution=srInput==480;
    }
    if (const char *spatial = getenv("ODF_PROBE_SPATIAL"); spatial && *spatial) {
        if (strcmp(spatial, "metalfx") == 0) request.scaleEngine = SPLiveScaleMetalFX;
        else if (strcmp(spatial, "lanczos") == 0) request.scaleEngine = SPLiveScaleLanczos;
        else return 2;
        if (predict || !request.scaleEnabled) return 2;
        request.srInputPreset = 0;
        request.efficientSuperResolution = NO;
    }
    // Exercise a Match display request on a light tier with a strict 2x
    // expected schedule. The separate match60 probe still requires 60 Hz.
    const BOOL lightBurst=option("ODF_PROBE_LIGHT_BURST",0);
    if (lightBurst) {
        if (![profile isEqual:@"auto24"] || !request.startsLight || !request.scaleEnabled ||
            request.scaleEngine!=SPLiveScaleMetalFX || multiplier!=2) return 2;
        request.matchesDisplayRate=YES;
        request.displayMatchRatio=2.5;
    }
    request.requestID=1;
    [p updateRequest:request];
    __block int frame=0,tick=0,lastVideo=-1;__block NSDictionary *baseline=nil; NSMutableArray *samples=[NSMutableArray array];
    // Like capture, recycle surfaces only when all consumers have released
    // them. Allocating a fresh IOSurface on every tick can stall the feed.
    CVPixelBufferPoolRef pool = nullptr;
    if ((displaySource || pan) && CVPixelBufferPoolCreate(NULL, NULL, (__bridge CFDictionaryRef)@{
        (id)kCVPixelBufferWidthKey:@(sourceW), (id)kCVPixelBufferHeightKey:@(sourceH),
        (id)kCVPixelBufferPixelFormatTypeKey:@(kCVPixelFormatType_32BGRA),
        (id)kCVPixelBufferIOSurfacePropertiesKey:@{}, (id)kCVPixelBufferMetalCompatibilityKey:@YES}, &pool)) return 2;
    id poolOwner = CFBridgingRelease(pool);
    NSTimeInterval began=CACurrentMediaTime();
    const double observationSeconds=argc==6 ? atof(argv[5]) : 20;
    if(observationSeconds!=20 && observationSeconds!=90)return 2;
    // Absolute 60 kHz PTS keep both runs identical, including jitter and the missing callbacks.
    auto gamePTS=^int64_t(int index) {
        int64_t pts=(index+1)*60000LL/gameFPS;
        if(gameFPS==40) pts+=(index%4*48-72);
        if(spike && index>=int((warmup+5)*gameFPS)) pts+=6000;
        return pts;
    };
    __block NSDictionary *startStats=nil;
    NSMutableArray *captures=[NSMutableArray array];
    NSMutableDictionary *measuredPTS=[NSMutableDictionary dictionary];
    NSTimer *feed=[NSTimer timerWithTimeInterval:1.0/(game?gameFPS:(jitter?60.0:30.0)) repeats:YES block:^(NSTimer *t) {
        int video=frame;
        // The capture that starts the clock, held up as if an engine were still loading.
        if(!frame && lateStart) usleep(lateStart*1000);
        if(jitter) {
            // A delayed timer skips a callback, not elapsed capture time.
            // Tick-count PTS drift behind the host clock under load and can
            // make a healthy model's later results appear permanently stale.
            ++tick;video=(int)floor((CACurrentMediaTime()-began)*(videoFixture?videoFPS:24));
            if(video==lastVideo && (!animated || tick%12!=(videoFixture?1:0)))return;
            lastVideo=video;
        }
        double drawStart=CACurrentMediaTime();
        CVPixelBufferRef b=image(sourceW,sourceH,video,videoFixture,(__bridge CVPixelBufferPoolRef)poolOwner,pan);
        if(!b){fprintf(stderr,"pixel buffer allocation failed\n");exit(1);}
        if(jitter){CVPixelBufferLockBaseAddress(b,0);uint32_t *pixels=(uint32_t*)CVPixelBufferGetBaseAddress(b);for(int x=0;x<32;++x)pixels[x]=0xff000000 | (frame&1?0xffffff:0x888888);CVPixelBufferUnlockBaseAddress(b,0);}
        const int64_t pts=game ? gamePTS(frame) : (int64_t)llround((CACurrentMediaTime()-began)*60000);
        if(game && !startStats && pts>60000*warmup) startStats=p.stats;
        const int64_t host=mach_absolute_time();
        if(game) {
            [p noteRawCapturePTSNum:pts ptsDen:60000 host:host width:sourceW height:sourceH generation:1];
            if(startStats) {
                if(!captures.count){[recordLock lock];firstMeasuredHost=host;[recordLock unlock];}
                measuredPTS[@(host)]=@(pts);
                [captures addObject:@{@"pts60000":@(pts),@"captureHost":@(host),
                    @"fixtureMs":@((CACurrentMediaTime()-drawStart)*1000)}];
            }
            const double next=gamePTS(frame+1)/60000.;
            if(next>warmup+observationSeconds) [t invalidate];
            else t.fireDate=[NSDate dateWithTimeIntervalSinceNow:began+next-CACurrentMediaTime()];
        }
        [p pushPixelBuffer:b ptsNum:pts ptsDen:60000 host:host generation:1];++frame;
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
        if(game || matchHz) v[@"displayToSelectionMs"]=@([view presentationSelectionLeadNs]/1e6);
        if(srInput) for(NSString *k in @[@"scaleActive",@"scaleEngineID",@"lowLatencyProcessingWidth",@"lowLatencyProcessingHeight",@"scaleNote",@"srInputWidth",@"srInputHeight",
            @"srOutputWidth",@"srOutputHeight",@"sourceDetailPreserved",@"resolvedOutputWidth",@"resolvedOutputHeight"])
            if(s[k])v[k]=s[k];
        if(fast) {
            v[@"fastVideoFPS"]=s[@"fastVideoFPS"] ?: @0;
            v[@"fastVideoMultiplier"]=s[@"fastVideoMultiplier"] ?: @0;
        }
        if(game) for(NSString *k in @[@"favorsLatency",@"livePacing",@"captureToDisplayP95ms",@"liveDetailSwitches",
            @"sourceDueMergeDrops",@"pendingExpiredDrops",@"lateReadyDrops",@"inflightLimitDropsLifetime",
            @"predictionEnabled",@"predictedFrames",@"predictionSkipped",@"predictionFailures",@"predictionLastMs",@"predictionConfidence"])
            if(s[k])v[k]=s[k];
        v[@"elapsed"]=@(CACurrentMediaTime()-began);v[@"visible"]=@(view.windowVisibleSnapshot);
        v[@"drawableVisible"]=@(view.drawableVisibleSnapshot);v[@"exposed"]=@(view.exposedSnapshot);
        const double elapsed=CACurrentMediaTime()-began;
        if(elapsed>=warmup && (!game || elapsed<=warmup+observationSeconds)) {if(!baseline)baseline=v;[samples addObject:v];}
        // Include the last input's physical callback, without feeding extra pictures.
        if(elapsed<warmup+observationSeconds+(game ? .25 : 0))return;
        const BOOL inputComplete=!feed.valid;
        [feed invalidate];[t invalidate];
        [recordLock lock];
        NSArray *recorded=[presentations copy], *failuresRecorded=[gameFailures copy];
        const NSUInteger failureTotal=failureCount;
        [recordLock unlock];
        NSArray *ordered=[recorded sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a,NSDictionary *b) {
            return [a[@"presentedTime"] compare:b[@"presentedTime"]];
        }];
        NSUInteger reversals=0,duplicates=0,onTime=0;
        NSDictionary *previous=nil;
        std::vector<double> gaps, sourceAges, syntheticAges, predictedAges, interpolatedAges;
        const double target=game ? MIN(requestedDisplayHz,gameFPS*multiplier) : (matchHz ?: (videoFixture?videoFPS:(jitter?24:30))*multiplier);
        const BOOL native=game && gameFPS>=requestedDisplayHz;
        mach_timebase_info_data_t clock;
        mach_timebase_info(&clock);
        NSMutableDictionary *histogram=[NSMutableDictionary dictionary];
        for(NSDictionary *event in ordered) {
            NSNumber *sourcePTS=game ? measuredPTS[event[@"captureHost"]] : nil;
            if(game ? !sourcePTS : [event[@"presentedTime"] doubleValue]<began+warmup)continue;
            if(previous && [event[@"generation"] isEqual:previous[@"generation"]] &&
                [event[@"configVersion"] isEqual:previous[@"configVersion"]] &&
                (long double)[event[@"ptsNum"] longLongValue]*[previous[@"ptsDen"] longLongValue] <
                (long double)[previous[@"ptsNum"] longLongValue]*[event[@"ptsDen"] longLongValue])++reversals;
            if((matchHz || game) && [event[@"captureHost"] longLongValue]>0) {
                const double capture=[event[@"captureHost"] doubleValue]*clock.numer/clock.denom/1e9;
                auto &ages=[event[@"synthetic"] boolValue] ? syntheticAges : sourceAges;
                const double age=1000*([event[@"presentedTime"] doubleValue]-capture);
                ages.push_back(age);
                // Both paths stamp the newest real input B. Classify the
                // displayed phase by its position relative to B, not by a
                // setting, submission count or callback completion.
                if(game && [event[@"synthetic"] boolValue]) {
                    const __int128 delta=(__int128)[event[@"ptsNum"] longLongValue]*60000-
                        (__int128)sourcePTS.longLongValue*[event[@"ptsDen"] longLongValue];
                    if(delta>0)predictedAges.push_back(age);
                    if(delta<0)interpolatedAges.push_back(age);
                }
            }
            if((matchHz || game) && previous) {
                const double gap=1000*([event[@"presentedTime"] doubleValue]-[previous[@"presentedTime"] doubleValue]);
                gaps.push_back(gap);
                NSString *key=[NSString stringWithFormat:@"%.1f",gap];
                histogram[key]=@([histogram[key] integerValue]+1);
                const double ticks=gap*requestedDisplayHz/1000, expected=requestedDisplayHz/target;
                if(game ? (fabs(ticks-floor(expected))<=.20 || fabs(ticks-ceil(expected))<=.20)
                        : fabs(gap*matchHz/1000-1)<=.20) ++onTime;
                if((__int128)[event[@"ptsNum"] longLongValue]*[previous[@"ptsDen"] longLongValue] ==
                   (__int128)[previous[@"ptsNum"] longLongValue]*[event[@"ptsDen"] longLongValue]) ++duplicates;
            }
            previous=event;
        }
        BOOL visible=samples.count>0;
        for(NSDictionary *v in samples)visible=visible && [v[@"drawableVisible"] boolValue];
        NSDictionary *last=samples.lastObject ?: @{};
        BOOL cadenceOK=!automatic || [last[fast ? @"fastVideoFPS" : @"detectedVideoFPS"] intValue]==videoFPS;
        NSUInteger observedPresents=0;
        for(NSDictionary *event in ordered) if([event[@"presentedTime"] doubleValue]>=began+warmup)++observedPresents;
        if(game) observedPresents=sourceAges.size()+syntheticAges.size();
        const double observedSeconds=game ? observationSeconds : CACurrentMediaTime()-began-warmup;
        const double observedFPS=observedSeconds>0?observedPresents/observedSeconds:0;
        const BOOL rateOK=observedFPS>=target*0.95;
        if(matchHz) {
            for(NSDictionary *sample in samples) {
                BOOL matched=fast ? [sample[@"fastVideoFPS"] intValue]==60 && [sample[@"fastVideoMultiplier"] intValue]==2
                                  : [sample[@"detectedVideoFPS"] intValue]==24 && [sample[@"matchedTargetFPS"] doubleValue]==target;
                cadenceOK=cadenceOK && matched && [sample[@"estimatedRequestedFPS"] doubleValue]==target;
            }
            cadenceOK=cadenceOK && rateOK && !duplicates && !gaps.empty() && onTime>=0.95*gaps.size();
        }
        CAMetalLayer *outputLayer=(CAMetalLayer *)view.layer;
        BOOL ok=cadenceOK && p.resolvedPlan.committed && p.resolvedPlan.interpolationActive &&
            [last[@"syntheticFail"] intValue]==0 && visible && reversals==0 &&
            (native ? [last[@"nativeBudgetActive"] boolValue] :
                ([last[@"syntheticOK"] unsignedLongLongValue]>0 && [last[@"presentedSynthetic"] unsignedLongLongValue]>0 &&
                 [last[@"actualRuleB"][@"enabled"] boolValue] &&
                 [last[@"actualRuleB"][@"decisionCountInContext"] unsignedLongLongValue]>0));
        if(game) ok=ok && [last[@"favorsLatency"] boolValue]==request.favorsLatency && !duplicates &&
            ![last[@"automaticVideoCadence"] boolValue] && ![last[@"matchedTargetFPS"] doubleValue] &&
            !sourceAges.empty() && (native ? (syntheticAges.empty() && (!request.favorsLatency || [last[@"delayMs"] doubleValue]==0))
                                           : !syntheticAges.empty()) && rateOK && inputComplete;
        if(predict) ok=ok && [s[@"predictionEnabled"] boolValue] && ![s[@"predictionFailures"] unsignedLongLongValue] &&
            (native || (!predictedAges.empty() && [s[@"predictedFrames"] unsignedLongLongValue]>0));
        NSDictionary *result=@{@"ok":@(ok),@"ptsReversals":@(reversals),@"allMeasuredDrawableVisible":@(visible),
            @"displayLinkRequestedHz":@(request.displayRefreshHz),@"physicalMaximumHz":@(window.screen.maximumFramesPerSecond),
            @"backingScale":@(backingScale),@"windowPoints":@[@(canvas.size.width),@(canvas.size.height)],
            @"lastDisplayDiagnostics":[view displaySlotDiagnostics],
            @"finalProcessorStats":s,
            @"observedFPS":@(observedFPS),@"targetFPSMet":@(rateOK),
            @"observationStartMediaTime":@(began+warmup),@"observationSeconds":@(observedSeconds),
            @"actualDrawablePixels":@[@(outputLayer.drawableSize.width),@(outputLayer.drawableSize.height)],
            @"sourceSize":@[@(sourceW),@(sourceH)],@"processingPreset":@(request.lowLatencyProcessingPreset),@"sourceFPS":@(game?gameFPS:(videoFixture?videoFPS:(jitter?24:30))),@"profile":profile,@"warmupSeconds":@(warmup),@"windowAnimationHz":@(jitter&&animated?5:0),
            @"sourceFrames":@(frame),@"baseline":baseline?:@{},@"samples":samples,@"presentations":recorded,
            @"scope":@"Synthetic timed input through the production Apple low-latency processor and display-link presenter in an owned visible window. Timestamps follow actual elapsed capture time. Source size, drawable pixels, warmup and measured observation duration are recorded above. No ScreenCaptureKit, foreground-selection policy, audiovisual or subjective quality acceptance. Display-link requests do not change physical screen refresh."};
        [p stop];
        NSDictionary *stopped=p.stats;
        const BOOL released=![stopped[@"videoPendingInput"] boolValue];
        NSMutableDictionary *final=[result mutableCopy];final[@"stopPendingInputReleased"]=@(released);
        if(lightBurst) {
            for (NSDictionary *sample in samples) {
                ok = ok && [sample[@"matchedTargetFPS"] doubleValue]==0 &&
                     [sample[@"estimatedRequestedFPS"] doubleValue]==2*videoFPS &&
                     [sample[@"scaleEngineID"] isEqual:@"metalfx.spatial"];
            }
            final[@"lightBurst"]=@YES;
            final[@"ok"]=@(ok);
        }
        if(srInput) {
            NSUInteger scaled=0;
            for(NSDictionary *v in samples) if([v[@"scaleActive"] boolValue])++scaled;
            final[@"srInputPresetRequested"]=@(srInput);
            final[@"scaleActiveSamples"]=@(scaled);
            final[@"allMeasuredScaleActive"]=@(samples.count>0 && scaled==samples.count && [s[@"scaleActive"] boolValue]);
            // Smart dual and the spatial profiles are end-to-end checks:
            // reaching cadence with the scaler off must never pass.
            if (srInput == -1) {
                ok = ok && rateOK && [final[@"allMeasuredScaleActive"] boolValue];
                final[@"ok"] = @(ok);
            }
        }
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
        if(game) {
            final[@"scope"]=@"Fixed synthetic PTS through the live processor and drawable presenter, no ScreenCaptureKit. "
                "Observation includes captures after warmup and their presentations through drain. Synthetic age starts at B. "
                "Misses compare delivered captures and requested phases with actual presentations. Reason counters overlap and include pipeline boundary effects.";
            final[@"favorsLatency"]=@(request.favorsLatency);
            final[@"predictionRequested"]=@(predict);
            final[@"gameFixture"]=pan ? @"pan4-hud-pooled" : @"moving-bar";
            final[@"predictedCaptureToDisplay"]=distribution(predictedAges);
            final[@"interpolatedCaptureToDisplay"]=distribution(interpolatedAges);
            std::vector<double> inputGaps, drawTimes;
            uint64_t lastHost=0;
            for(NSDictionary *sample in captures) {
                uint64_t host=[sample[@"captureHost"] unsignedLongLongValue];
                if(lastHost) inputGaps.push_back(double(host-lastHost)*clock.numer/clock.denom/1e6);
                lastHost=host;
                drawTimes.push_back([sample[@"fixtureMs"] doubleValue]);
            }
            final[@"captureIntervals"]=distribution(inputGaps);
            final[@"fixtureTime"]=distribution(drawTimes);
            final[@"captures"]=captures;
            final[@"presentationFailureEvents"]=failuresRecorded;
            final[@"presentationFailureEventCount"]=@(failureTotal);
            final[@"inputComplete"]=@(inputComplete);
            final[@"sourceCaptureToDisplay"]=distribution(sourceAges);
            final[@"syntheticCaptureToDisplay"]=distribution(syntheticAges);
            NSMutableDictionary *intervals=[distribution(gaps) mutableCopy];
            [intervals addEntriesFromDictionary:@{@"targetHz":@(target),@"histogramMs":histogram,@"duplicatePTS":@(duplicates),
                @"uneven":@(gaps.size()-onTime),@"toleranceTicks":@0.2}];
            final[@"presentationIntervals"]=intervals;
            const NSInteger expectedPhases=native ? 0 : captures.count*(multiplier-1);
            NSArray *keys=@[@"sourceMissingDrops",@"sourceConversionDrops",@"sourcePolicyDrops",@"sourceStaleDrops",
                @"sourceDueMergeDrops",@"sourceSlotEvictionDrops",@"lateReadyDrops",@"staleReadyDrops",@"missedSlotDrops",@"pendingExpiredDrops",
                @"dueMergeDrops",@"slotEvictionDrops",@"queueDrops",@"inflightLimitDropsLifetime",@"engineUnavailableDropsLifetime",
                @"engineSubmissionRejectedDropsLifetime",@"clockRetiredPhaseDropsLifetime",@"syntheticFail",@"sceneSkips",@"staticHoldPhases"];
            NSDictionary *failures=s[@"presentationFailuresLifetime"];
            final[@"misses"]=@{@"expectedSource":@(captures.count),@"expectedSynthetic":@(expectedPhases),
                @"source":@((NSInteger)captures.count-(NSInteger)sourceAges.size()),
                @"synthetic":@(expectedPhases-(NSInteger)syntheticAges.size()),
                @"processorReasons":counterChanges(startStats,s,keys),
                @"presentationReasons":counterChanges(startStats[@"presentationFailuresLifetime"],failures,failures.allKeys)};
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
