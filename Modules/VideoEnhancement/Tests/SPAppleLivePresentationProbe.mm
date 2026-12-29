#import <AppKit/AppKit.h>
#import <CoreVideo/CoreVideo.h>
#import <VideoToolbox/VideoToolbox.h>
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

// A corner every thirteen captures walks through all phases of an 80%
// prediction schedule. The HUD stays at fixed display coordinates.
static constexpr int leg = 13;
static CVPixelBufferRef image(int width,int height,int frame,bool timingPattern,CVPixelBufferPoolRef pool,NSData *pan,bool turns) {
    CVPixelBufferRef b=NULL;
    if (pool) CVPixelBufferPoolCreatePixelBuffer(NULL,pool,&b);
    else CVPixelBufferCreate(NULL,width,height,kCVPixelFormatType_32BGRA,(__bridge CFDictionaryRef)@{
        (id)kCVPixelBufferIOSurfacePropertiesKey:@{},(id)kCVPixelBufferMetalCompatibilityKey:@YES},&b);
    if(!b)return NULL;
    CVPixelBufferLockBaseAddress(b,0);
    uint8_t *base=(uint8_t *)CVPixelBufferGetBaseAddress(b); size_t stride=CVPixelBufferGetBytesPerRow(b);
    const auto texture=(const uint32_t *)pan.bytes;
    int shift=(frame*4)%width, vertical=0;
    if (turns) {
        const int k = frame % (4*leg);
        shift = 8 * (k < leg ? k : k < 2*leg ? leg : k < 3*leg ? 3*leg-k : 0);
        vertical = 8 * (k < leg ? 0 : k < 2*leg ? k-leg : k < 3*leg ? leg : 4*leg-k);
    }
    for(int y=0;y<height;++y) {
        uint32_t *row=(uint32_t *)(base+y*stride);
        if(texture) {
            const auto src=texture+((y+height-vertical)%height)*width;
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

// Start and drain must see the current counters. The UI's best-effort
// snapshot can otherwise fall back to a sample from before warmup.
static NSDictionary *gameBoundary(SPLiveProcessor *processor) {
    dispatch_semaphore_t done=dispatch_semaphore_create(0);
    __block NSDictionary *snapshot=nil;
    [processor requestStatsSnapshotOnQueue:dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0)
                                completion:^(NSDictionary *stats) {
        snapshot=stats;
        dispatch_semaphore_signal(done);
    }];
    if(dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC))) {
        fprintf(stderr,"Timed out reading game presentation counters.\n");
        exit(1);
    }
    return snapshot;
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
    const BOOL cycle=[profile isEqual:@"gamecycle"];
    const int gameFPS=displaySource ? 58 : ([profile isEqual:@"game30"] || cycle) ? 30 :
        [profile isEqual:@"game15"] ? 15 : [profile isEqual:@"game20"] ? 20 :
        [profile isEqual:@"game90"] ? 90 : [profile isEqual:@"game40"] ? 40 : 60;
    const BOOL adaptive=option("ODF_PROBE_ADAPTIVE",0)!=0;
    const BOOL autoPrediction=option("ODF_PROBE_AUTOPREDICT",0)!=0;
    const BOOL neural=option("ODF_PROBE_NEURAL",0)!=0;
    const int cap=option("ODF_PROBE_GAME_TARGET",0);
    // Test ordinary 15 FPS captures as integer timestamps. A 60 kHz
    // fixture alone cannot expose 66,666 / 66,667 us interval rounding.
    const int captureScale=option("ODF_PROBE_GAME_TIMESCALE",60000);
    if(captureScale!=60000 && (gameFPS!=15 || (captureScale!=1000000 && captureScale!=1000000000))) return 2;
    const int sourceW=option("ODF_PROBE_WIDTH",game ? 1920 : 2560), sourceH=option("ODF_PROBE_HEIGHT",game ? 1080 : 1410);
    const int multiplier=matchHz ? (matchHz==120 ? 4 : 2) : option("ODF_PROBE_MULTIPLIER",2);
    const int srInput=option("ODF_PROBE_SR_INPUT",0), maximumHz=matchHz ?: option("ODF_PROBE_HZ",game ? 120 : 60);
    const int percent=option("ODF_PROBE_PREDICTION_PERCENT",option("ODF_PROBE_PREDICT",0)?100:0);
    if(percent<0 || percent>100)return 2;
    const BOOL predict=percent>0;
    // Reuse the same input timestamps and visibility checks to isolate
    // the cost of scaling, without submitting any interpolation work.
    const BOOL scaleOnly=option("ODF_PROBE_SCALE_ONLY",0)!=0;
    if (scaleOnly && (!([profile isEqual:@"game20"] || [profile isEqual:@"game30"] ||
                        [profile isEqual:@"game60"]) || predict || adaptive || autoPrediction || neural ||
                       srInput || gameFPS>maximumHz)) return 2;
    NSData *pan=option("ODF_PROBE_PAN",0) ? panTexture(sourceW,sourceH) : nil;
    const bool turns=option("ODF_PROBE_TURNS",0)!=0;
    const bool layers=option("ODF_PROBE_LAYERS",0)!=0;
    if (layers && (!game || !pan || turns)) return 2;
    if(turns && (!pan || !([profile isEqual:@"game30"] || [profile isEqual:@"game60"]) || multiplier!=2)) {
        fprintf(stderr,"turns require game30 or game60, pan and multiplier 2\n");return 2;
    }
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
    if (adaptive && (!game || multiplier!=2)) return 2;
    if ((predict || autoPrediction || neural) && (!game || multiplier<2 || multiplier>4)) return 2;
    if ((autoPrediction || neural) && !predict) return 2;
    if(cycle && (requestedDisplayHz!=60 || multiplier!=2 || !pan || (cap && cap<60))) {
        fprintf(stderr,"gamecycle requires a 60 Hz target, 2x and pan input\n");return 2;
    }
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
            for(NSString *key in @[@"ptsNum",@"ptsDen",@"frameID",@"synthetic",@"captureHost",@"presentedTime",@"logicalTargetHost",@"generation",@"configVersion",@"actualMinusLogicalTargetNs",@"presentRequestMethod",@"metalFXAtDisplay",@"fsrAtDisplay",@"displayScalePassNs",@"renderInputWidth",@"renderInputHeight"])if(event[key])entry[key]=event[key];
            [recordLock lock];[presentations addObject:entry];[recordLock unlock];
        }
    };
    SPLivePlanRequest *request=[NSClassFromString(@"SPLivePlanRequest") new];
    request.interpolationEnabled=!scaleOnly;request.engineID=@"apple.lowlatency";request.modelID=multiplier>=3?@"vt.llfi.temporal.2":@"vt.llfi.temporal.1";
    request.rateKind=SPLiveRateMultiplier;request.multiplier=multiplier;request.startsLight=option("ODF_PROBE_LIGHT",0)!=0;request.captureSourceKind=SPLiveCaptureSourceKindWindow;
    if(displaySource) request.captureSourceKind=SPLiveCaptureSourceKindDisplay;
    request.favorsLatency=game && !scaleOnly && option("ODF_PROBE_GAME",displaySource ? 0 : 1);
    if(game && request.favorsLatency) {
        if(![request respondsToSelector:@selector(setPredictionPercent:)]) {
            fprintf(stderr,"This build does not support measuring the game prediction mix.\n");return 2;
        }
        request.predictionPercent=percent;
        request.predictsGameFrames=predict;
        if(adaptive || autoPrediction || neural) {
            if(![request respondsToSelector:@selector(setGameAdaptiveRate:)]) return 2;
            request.gameAdaptiveRate=adaptive;
            request.gameTargetFPS=cap;
            request.automaticPrediction=autoPrediction;
            request.neuralMotion=neural;
        }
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
    NSString *spatialID=nil;
    if (const char *spatial = getenv("ODF_PROBE_SPATIAL"); spatial && *spatial) {
        if (strcmp(spatial, "metalfx") == 0) request.scaleEngine = SPLiveScaleMetalFX;
        else if (strcmp(spatial, "lanczos") == 0) request.scaleEngine = SPLiveScaleLanczos;
        else if (strcmp(spatial, "integer") == 0) request.scaleEngine = SPLiveScaleInteger;
        else if (strcmp(spatial, "bilinear") == 0) request.scaleEngine = SPLiveScaleBilinear;
        else if (strcmp(spatial, "edge-adaptive") == 0) request.scaleEngine = SPLiveScaleEdgeAdaptive;
        else if (strcmp(spatial, "catmull-rom") == 0) request.scaleEngine = SPLiveScaleCatmullRom;
        else if (strcmp(spatial, "fsr1") == 0) request.scaleEngine = SPLiveScaleFSR1;
        else return 2;
        if (!game && !request.scaleEnabled) return 2;
        spatialID=request.scaleEngine==SPLiveScaleMetalFX ? @"metalfx.spatial" : @(spatial);
        request.scaleEnabled=YES;
        request.scaleQualityID=@"none";
        if (const char *level = getenv("ODF_PROBE_DENOISE"); level && *level && strcmp(level,"none")) {
            if (request.scaleEngine!=SPLiveScaleMetalFX ||
                (strcmp(level,"light") && strcmp(level,"medium") && strcmp(level,"strong"))) return 2;
            request.scaleQualityID = @(level);
        }
        request.srInputPreset = 0;
        request.efficientSuperResolution = NO;
    }
    if (scaleOnly && (!spatialID || request.scaleEngine!=SPLiveScaleMetalFX)) return 2;
    // Use a capture whose 4-frame scale burst exceeds the light queue
    // (e.g. 2048×1152 to 4K). At 1080p it fits and match60 requires 60 Hz.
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
    // Window capture prefers video-range NV12. Convert the same fixture
    // before stamping capture time, so the input cost stays measurable.
    const BOOL nv12 = option("ODF_PROBE_NV12",0) != 0;
    CVPixelBufferPoolRef yuv = nullptr;
    VTPixelTransferSessionRef convert = nullptr;
    if (nv12 && (!game || !pan || CVPixelBufferPoolCreate(NULL, NULL, (__bridge CFDictionaryRef)@{
        (id)kCVPixelBufferWidthKey:@(sourceW), (id)kCVPixelBufferHeightKey:@(sourceH),
        (id)kCVPixelBufferPixelFormatTypeKey:@(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
        (id)kCVPixelBufferIOSurfacePropertiesKey:@{}, (id)kCVPixelBufferMetalCompatibilityKey:@YES}, &yuv)
        || VTPixelTransferSessionCreate(NULL,&convert))) return 2;
    id yuvOwner = CFBridgingRelease(yuv), transferOwner = CFBridgingRelease(convert);
    NSTimeInterval began=CACurrentMediaTime();
    const double observationSeconds=argc==6 ? atof(argv[5]) : 20;
    if(observationSeconds!=20 && observationSeconds!=90)return 2;
    // Absolute 60 kHz PTS keep both runs identical, including jitter and the missing callbacks.
    // Spend the middle half at native rate. Both outer quarters must
    // add pictures and the stable native section must show originals only.
    const int64_t nativeStart=llround((warmup+observationSeconds/4)*60000);
    const int64_t nativeEnd=llround((warmup+3*observationSeconds/4)*60000);
    auto gamePTS=^int64_t(int index) {
        if (cycle) {
            const int64_t middle=index+1-nativeStart/2000;
            const int64_t nativeFrames=(nativeEnd-nativeStart)/1000;
            if(middle>nativeFrames) return nativeEnd+(middle-nativeFrames)*2000;
            if(middle>0) return nativeStart+middle*1000;
        }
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
        CVPixelBufferRef b=image(sourceW,sourceH,video,videoFixture,(__bridge CVPixelBufferPoolRef)poolOwner,pan,turns);
        if(!b){fprintf(stderr,"pixel buffer allocation failed\n");exit(1);}
        if(jitter){CVPixelBufferLockBaseAddress(b,0);uint32_t *pixels=(uint32_t*)CVPixelBufferGetBaseAddress(b);for(int x=0;x<32;++x)pixels[x]=0xff000000 | (frame&1?0xffffff:0x888888);CVPixelBufferUnlockBaseAddress(b,0);}
        if (layers) {
            // Moving foreground at a different speed. Expose and hide
            // texture on both sides while the rest of the camera pans.
            CVPixelBufferLockBaseAddress(b,0);
            uint8_t *base=(uint8_t *)CVPixelBufferGetBaseAddress(b);
            const size_t stride=CVPixelBufferGetBytesPerRow(b);
            const int distance=sourceW*2/3;
            const int left=sourceW/16+abs((frame*11)%(2*distance)-distance);
            for (int y=sourceH/6;y<sourceH*5/12;y++) {
                auto row=(uint32_t *)(base+stride*y);
                for (int x=0;x<sourceW/5;x++)
                    row[left+x]=((x/9+y/11)&1) ? 0xffde6c32u : 0xff004f77u;
            }
            CVPixelBufferUnlockBaseAddress(b,0);
        }
        if (nv12) {
            CVPixelBufferRef input = NULL;
            if (CVPixelBufferPoolCreatePixelBuffer(NULL,(__bridge CVPixelBufferPoolRef)yuvOwner,&input)
                || VTPixelTransferSessionTransferImage((__bridge VTPixelTransferSessionRef)transferOwner,b,input)) {
                fprintf(stderr,"NV12 fixture conversion failed\n");exit(1);
            }
            CVPixelBufferRelease(b);
            b = input;
        }
        const int64_t pts=game ? gamePTS(frame) : (int64_t)llround((CACurrentMediaTime()-began)*60000);
        const int64_t capturePTS=captureScale==60000 ? pts : (pts*captureScale+30000)/60000;
        if(game && !startStats && pts>60000*warmup) startStats=gameBoundary(p);
        const int64_t host=mach_absolute_time();
        if(game) {
            [p noteRawCapturePTSNum:capturePTS ptsDen:captureScale host:host width:sourceW height:sourceH generation:1];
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
        [p pushPixelBuffer:b ptsNum:capturePTS ptsDen:captureScale host:host generation:1];++frame;
        CVPixelBufferRelease(b);
    }];
    [[NSRunLoop mainRunLoop] addTimer:feed forMode:NSRunLoopCommonModes];
    NSTimer *sample=[NSTimer timerWithTimeInterval:1 repeats:YES block:^(NSTimer *t) {
        [view refreshVisibilitySnapshot];
        if(requestedDisplayHz>0) {
            CAMetalDisplayLink *link=[view valueForKey:@"displayLink"];
            link.preferredFrameRateRange=CAFrameRateRangeMake(requestedDisplayHz,requestedDisplayHz,requestedDisplayHz);
        }
        const double elapsed=CACurrentMediaTime()-began;
        const BOOL drain=elapsed>=warmup+observationSeconds+(game ? .25 : 0);
        NSDictionary *s=game && drain ? gameBoundary(p) : p.stats;
        NSMutableDictionary *v=[NSMutableDictionary dictionary];
        NSDictionary *display=[view displaySlotDiagnostics];
        v[@"actualSelectionLeadNs"]=@([view selectionGuardNs]);v[@"actualRuleB"]=display[@"ruleB"] ?: @{};
        for(NSString *k in @[@"overlayInputEstimateFPS",@"overlayPresentedFPS",@"estimatedRequestedFPS",@"matchedTargetFPS",@"syntheticOK",@"syntheticFail",@"presentedSource",@"presentedSynthetic",@"presentationFailuresEpoch",@"sourceGeneration",@"configVersion",@"frcEwmaMs",@"delayMs",@"captureToOutputReadyP95ms",@"outputWidth",@"outputHeight",@"lowLatencyProcessingWidth",@"lowLatencyProcessingHeight",@"renderDrops",@"nativeBudgetActive",@"snapshotStale",@"automaticVideoCadence",@"detectedVideoFPS",@"liveGuidePairs",@"spatialGroupMs",@"videoRetimedFrames",@"videoCoalescedInputs",@"videoPendingInput",@"processingWidth",@"processingHeight",@"lowLatencyProcessingPreset"])
            if(s[k])v[k]=s[k];
        if(game || matchHz) v[@"displayToSelectionMs"]=@([view presentationSelectionLeadNs]/1e6);
        if(request.scaleEnabled) for(NSString *k in @[@"scaleActive",@"scaleEngineID",@"scaleQualityID",@"lowLatencyProcessingWidth",@"lowLatencyProcessingHeight",@"scaleNote",@"srInputWidth",@"srInputHeight",
            @"srOutputWidth",@"srOutputHeight",@"sourceDetailPreserved",@"resolvedOutputWidth",@"resolvedOutputHeight"])
            if(s[k])v[k]=s[k];
        if(fast) {
            v[@"fastVideoFPS"]=s[@"fastVideoFPS"] ?: @0;
            v[@"fastVideoMultiplier"]=s[@"fastVideoMultiplier"] ?: @0;
        }
        if(game) for(NSString *k in @[@"favorsLatency",@"livePacing",@"captureToDisplayP95ms",@"liveDetailSwitches",
            @"sourceDueMergeDrops",@"pendingExpiredDrops",@"lateReadyDrops",@"inflightLimitDropsLifetime",
            @"predictionEnabled",@"predictedFrames",@"predictionSkipped",@"predictionFailures",@"predictionLastMs",@"predictionConfidence",
            @"gameAdaptiveRate",@"gameAdaptiveAvailable",@"gameTargetFPS",@"gameAdaptiveFPS",
            @"gameAdaptiveSourceFPS",@"gameAdaptiveMultiplier",@"gameAdaptivePredicting",
            @"verifiedPanPhases",@"localPanPhases",@"localPanGuidePairs",@"gameOriginalShortfall",
            @"gameMixedRelief",@"gameSinglePhaseRelief",@"gameTailRelief",@"gameScalePaused",@"gameEarlyQuarters",@"gameMixedSkippedPhases",@"rateEffectiveMultiplier",@"rateBudgetLimit",
            @"automaticPrediction",@"predictionCurrentTarget",@"motionBackend",@"visualTurnRetractions",@"mouseTurnRetractions",
            @"predictionPercent",@"predictedPresented",@"interpolatedPresented",@"recentPredictedPresented",
            @"recentInterpolatedPresented",@"mouseToPresentMs",@"gameClickToChangeMs",
            @"gameClickToChangeP95Ms",@"gameChangeSamples",@"gameProcessingMs",@"mouseMonitorActive",@"mouseWarpedFrames",
            @"gameSourceToDisplayMs",@"gameSourceToDisplayP95Ms",@"gameSourceSamples"])
            if(s[k])v[k]=s[k];
        v[@"elapsed"]=@(CACurrentMediaTime()-began);v[@"visible"]=@(view.windowVisibleSnapshot);
        v[@"drawableVisible"]=@(view.drawableVisibleSnapshot);v[@"exposed"]=@(view.exposedSnapshot);
        if(elapsed>=warmup && (!game || elapsed<=warmup+observationSeconds)) {if(!baseline)baseline=v;[samples addObject:v];}
        // Include the last input's physical callback, without feeding extra pictures.
        if(!drain)return;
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
        const double goal=adaptive && cap ? MIN(cap,requestedDisplayHz) : requestedDisplayHz;
        // A lower fill goal never discards authentic game frames.
        const double gameRate=scaleOnly ? gameFPS : adaptive ? MAX(gameFPS,MIN(goal,gameFPS*4)) : gameFPS*multiplier;
        const double target=game ? MIN(requestedDisplayHz,gameRate) : (matchHz ?: (videoFixture?videoFPS:(jitter?24:30))*multiplier);
        const BOOL native=scaleOnly || (game && gameFPS>=goal);
        const double ratio=target/gameFPS;
        const int multiple=adaptive ? int(llround(ratio)) : multiplier;
        const BOOL predictiveGrid=game && !native && multiple>=2 && multiple<=4 &&
            (!adaptive || fabs(ratio-multiple)<.01*multiple);
        mach_timebase_info_data_t clock;
        mach_timebase_info(&clock);
        NSMutableDictionary *histogram=[NSMutableDictionary dictionary];
        NSMutableSet<NSNumber *> *turnPTS=[NSMutableSet set];
        NSMutableSet<NSNumber *> *shownOriginals=[NSMutableSet set];
        NSUInteger exactOriginals=0;
        NSInteger turnsPredicted=0, turnsInterpolated=0;
        if(turns) {
            const int step = 60000/gameFPS;
            for(NSDictionary *entry in captures) {
                const int pts=[entry[@"pts60000"] intValue], index=pts/step-1;
                if(index%leg==0 && pts+step<=(warmup+observationSeconds)*60000)
                    [turnPTS addObject:@(pts+step/2)];
            }
        }
        NSInteger beforeAdded=0, settlingAdded=0, nativeAdded=0, nativeOriginals=0, afterAdded=0;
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
                if (game && ![event[@"synthetic"] boolValue]) {
                    [shownOriginals addObject:event[@"captureHost"]];
                    // Compare against the exact time submitted, including
                    // microsecond and nanosecond capture clocks.
                    const int64_t input=(sourcePTS.longLongValue*captureScale+30000)/60000;
                    if ((__int128)[event[@"ptsNum"] longLongValue]*captureScale ==
                        (__int128)input*[event[@"ptsDen"] longLongValue]) ++exactOriginals;
                }
                if(cycle) {
                    const int64_t pts=sourcePTS.longLongValue;
                    const bool added=[event[@"synthetic"] boolValue];
                    if(pts<=nativeStart) beforeAdded+=added;
                    else if(pts>nativeEnd) afterAdded+=added;
                    else if(pts<=nativeStart+60000) settlingAdded+=added;
                    else {
                        nativeAdded+=added;
                        nativeOriginals+=!added;
                    }
                }
                // Both paths stamp the newest real input B. Classify the
                // displayed phase by its position relative to B, not by a
                // setting, submission count or callback completion.
                if(game && [event[@"synthetic"] boolValue]) {
                    const __int128 delta=(__int128)[event[@"ptsNum"] longLongValue]*60000-
                        (__int128)sourcePTS.longLongValue*[event[@"ptsDen"] longLongValue];
                    if(turns) {
                        const int64_t n=[event[@"ptsNum"] longLongValue]*60000, d=[event[@"ptsDen"] longLongValue];
                        if(d>0 && n%d==0 && [turnPTS containsObject:@(n/d)]) {
                            if(delta>0)++turnsPredicted;
                            if(delta<0)++turnsInterpolated;
                        }
                    }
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
        BOOL ok=cadenceOK && p.resolvedPlan.committed &&
            p.resolvedPlan.interpolationActive==!scaleOnly &&
            [last[@"syntheticFail"] intValue]==0 && visible && reversals==0 &&
            (scaleOnly ? (![last[@"syntheticOK"] unsignedLongLongValue] && !gaps.empty() &&
                          onTime>=0.95*gaps.size()) :
             native ? [last[@"nativeBudgetActive"] boolValue] :
                ([last[@"syntheticOK"] unsignedLongLongValue]>0 && [last[@"presentedSynthetic"] unsignedLongLongValue]>0 &&
                 [last[@"actualRuleB"][@"enabled"] boolValue] &&
                 [last[@"actualRuleB"][@"decisionCountInContext"] unsignedLongLongValue]>0));
        if(game) ok=ok && [last[@"favorsLatency"] boolValue]==request.favorsLatency && !duplicates &&
            ![last[@"automaticVideoCadence"] boolValue] && ![last[@"matchedTargetFPS"] doubleValue] &&
            !sourceAges.empty() && (native ? (syntheticAges.empty() && (!request.favorsLatency || [last[@"delayMs"] doubleValue]==0))
                                           : !syntheticAges.empty()) && rateOK && inputComplete;
        if(predict) ok=ok && [s[@"predictionEnabled"] boolValue] && ![s[@"predictionFailures"] unsignedLongLongValue] &&
            (!predictiveGrid || (!predictedAges.empty() && [s[@"predictedFrames"] unsignedLongLongValue]>0));
        if(adaptive) ok=ok && [s[@"gameAdaptiveRate"] boolValue] && [s[@"gameAdaptiveAvailable"] boolValue] &&
            [s[@"gameTargetFPS"] intValue]==cap;
        if(autoPrediction) ok=ok && [s[@"automaticPrediction"] boolValue];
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
        if(request.scaleEnabled) {
            NSUInteger scaled=0;
            for(NSDictionary *v in samples) if([v[@"scaleActive"] boolValue])++scaled;
            final[@"srInputPresetRequested"]=@(srInput);
            final[@"scaleActiveSamples"]=@(scaled);
            final[@"allMeasuredScaleActive"]=@(samples.count>0 && scaled==samples.count && [s[@"scaleActive"] boolValue]);
            // Smart dual and the spatial profiles are end-to-end checks:
            // reaching cadence with the scaler off must never pass.
            if ((game || automatic) && spatialID) {
                BOOL full=YES;
                for(NSDictionary *v in [samples arrayByAddingObject:s]) {
                    full=full && [v[@"scaleActive"] boolValue] && [v[@"scaleEngineID"] isEqual:spatialID] &&
                        [v[@"scaleQualityID"] isEqual:([request.scaleQualityID isEqual:@"none"] ? @"" : request.scaleQualityID)] &&
                        [v[@"srInputWidth"] intValue]==sourceW && [v[@"srInputHeight"] intValue]==sourceH &&
                        [v[@"srOutputWidth"] intValue]>sourceW && [v[@"srOutputHeight"] intValue]>sourceH;
                }
                // Count the actual input texture of the final draw, not
                // just the enabled flag or the planned scale dimensions.
                NSUInteger checked=0,deferred=0,fsr=0;
                for (NSDictionary *e in ordered) {
                    if (game ? !measuredPTS[e[@"captureHost"]] : [e[@"presentedTime"] doubleValue]<began+warmup) continue;
                    if (!e[@"renderInputWidth"]) continue;
                    ++checked;
                    if ([e[@"metalFXAtDisplay"] boolValue]) ++deferred;
                    if ([e[@"fsrAtDisplay"] boolValue]) ++fsr;
                    full=full && [e[@"renderInputWidth"] intValue]==[s[@"srOutputWidth"] intValue] &&
                        [e[@"renderInputHeight"] intValue]==[s[@"srOutputHeight"] intValue];
                }
                if (scaleOnly) full=full && checked>0 && checked==deferred &&
                    [s[@"displayScaleDrawSamples"] unsignedIntegerValue]>0 &&
                    [s[@"displayScaleDrawP95ms"] doubleValue]>0;
                final[@"verifiedRenderInputs"]=@(checked);
                final[@"displayMetalFXFrames"]=@(deferred);
                final[@"displayFSRFrames"]=@(fsr);
                if (s[@"verifiedPanPhases"]) {
                    full=full && checked>0 && checked==observedPresents;
                    if (deferred || fsr) full=full && [s[@"presentedWidth"] intValue]==[s[@"srOutputWidth"] intValue] &&
                        [s[@"presentedHeight"] intValue]==[s[@"srOutputHeight"] intValue];
                }
                final[@"requestedSpatialEngine"]=spatialID;
                final[@"allMeasuredSpatialFullInput"]=@(full);
                ok=ok && full;
            }
            if (srInput == -1 || ((game || automatic) && spatialID)) {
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
            final[@"scaleOnly"]=@(scaleOnly);
            final[@"favorsLatency"]=@(request.favorsLatency);
            final[@"predictionRequested"]=@(predict);
            final[@"predictionPercentRequested"]=@(percent);
            final[@"gameAdaptiveRequested"]=@(adaptive);
            final[@"gameTargetRequested"]=@(cap);
            final[@"autoPredictionRequested"]=@(autoPrediction);
            final[@"neuralMotionRequested"]=@(neural);
            if(turns) final[@"turnMidpoints"]=@{@"expected":@(turnPTS.count),
                @"predicted":@(turnsPredicted), @"interpolated":@(turnsInterpolated),
                @"missing":@((NSInteger)turnPTS.count-turnsPredicted-turnsInterpolated)};
            if(request.favorsLatency) {
                // The counters use presentation boundaries. They may include a
                // warmup capture still in flight when observation began. Keep
                // the independent, capture-scoped PTS counts below as well.
                NSArray *keys=@[@"predictedPresented",@"interpolatedPresented"];
                NSDictionary *counts=counterChanges(startStats,s,keys);
                long long predicted=[counts[@"predictedPresented"] longLongValue];
                long long interpolated=[counts[@"interpolatedPresented"] longLongValue];
                BOOL valid=YES;
                for(NSString *key in keys)
                    valid=valid && startStats[key] && s[key] && [counts[key] longLongValue]>=0;
                valid=valid && [s[@"predictionPercent"] isEqual:@(percent)] &&
                    [s[@"predictionEnabled"] boolValue]==predict &&
                    predictedAges.size()+interpolatedAges.size()==syntheticAges.size();
                if (native) valid=valid && !predicted && !interpolated;
                else if(percent==0 || !predictiveGrid) valid=valid && !predicted && interpolated>0 &&
                         predictedAges.empty() && !interpolatedAges.empty();
                else if(multiple>2) valid=valid && predicted>0 && interpolated>0 &&
                         !predictedAges.empty() && !interpolatedAges.empty();
                else if(autoPrediction) valid=valid && predicted>0 && !predictedAges.empty();
                else if(percent==100) valid=valid && predicted>0 && !interpolated &&
                         !predictedAges.empty() && interpolatedAges.empty();
                else if(pan) valid=valid && predicted>0 && interpolated>0 &&
                         !predictedAges.empty() && !interpolatedAges.empty();
                final[@"presentationMixDelta"]=counts;
                final[@"presentationMixValid"]=@(valid);
                final[@"predictionSharePresented"]=syntheticAges.empty() ? NSNull.null :
                    @(double(predictedAges.size())/syntheticAges.size());
                ok=ok && valid;
            }
            final[@"fixturePixelFormat"]=nv12 ? @"420v" : @"BGRA";
            final[@"gameFixture"]=layers ? @"pan-hud-occlusion" : pan ? @"pan4-hud-pooled" : @"moving-bar";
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
            final[@"captureTimescale"]=@(captureScale);
            // A good average refresh rate cannot hide an original that
            // never reached the display. Adaptive and jitter profiles can
            // retime the original without losing its capture identity.
            const BOOL allOriginals=shownOriginals.count==captures.count && sourceAges.size()==captures.count;
            const BOOL steady=request.favorsLatency && !adaptive && !cycle && !spike &&
                gameFPS!=40 && gameFPS<=requestedDisplayHz;
            final[@"uniqueOriginals"]=@(shownOriginals.count);
            final[@"exactOriginalPTS"]=@(exactOriginals);
            final[@"allOriginalsPresented"]=@(allOriginals);
            if (steady) ok=ok && allOriginals && exactOriginals==captures.count;
            final[@"inputComplete"]=@(inputComplete);
            final[@"sourceCaptureToDisplay"]=distribution(sourceAges);
            final[@"syntheticCaptureToDisplay"]=distribution(syntheticAges);
            NSMutableDictionary *intervals=[distribution(gaps) mutableCopy];
            [intervals addEntriesFromDictionary:@{@"targetHz":@(target),@"histogramMs":histogram,@"duplicatePTS":@(duplicates),
                @"uneven":@(gaps.size()-onTime),@"toleranceTicks":@0.2}];
            final[@"presentationIntervals"]=intervals;
            if(cycle) {
                const double nativeExpected=(observationSeconds/2-1)*60;
                const double extraExpected=observationSeconds/4*30;
                BOOL recovered=beforeAdded>=extraExpected*.90 && afterAdded>=extraExpected*.90 &&
                    !nativeAdded && nativeOriginals>=nativeExpected*.95;
                final[@"sourceFPS"]=@45;
                final[@"gameCycle"]=@{@"inputFPS":@[@30,@60,@30],@"beforeAdded":@(beforeAdded),
                    @"nativeSettleSeconds":@1,@"settlingAdded":@(settlingAdded),@"nativeOriginals":@(nativeOriginals),
                    @"nativeAdded":@(nativeAdded),@"afterAdded":@(afterAdded),@"ok":@(recovered)};
                ok=ok && recovered;
            }
            const NSInteger expectedPhases=cycle ? (NSInteger)(observationSeconds*15) :
                (native ? 0 : adaptive ? (NSInteger)llround(captures.count*(target/gameFPS-1))
                                        : (NSInteger)captures.count*(multiplier-1));
            NSArray *keys=@[@"sourceMissingDrops",@"sourceConversionDrops",@"sourcePolicyDrops",@"sourceStaleDrops",
                @"sourceDueMergeDrops",@"sourceSlotEvictionDrops",@"lateReadyDrops",@"staleReadyDrops",@"missedSlotDrops",@"pendingExpiredDrops",
                @"dueMergeDrops",@"slotEvictionDrops",@"queueDrops",@"inflightLimitDropsLifetime",@"engineUnavailableDropsLifetime",
                @"engineSubmissionRejectedDropsLifetime",@"clockRetiredPhaseDropsLifetime",@"syntheticFail",@"sceneSkips",@"staticHoldPhases"];
            NSDictionary *failures=s[@"presentationFailuresLifetime"];
            final[@"misses"]=@{@"expectedSource":@(captures.count),@"expectedSynthetic":@(expectedPhases),
                @"source":@((NSInteger)captures.count-(NSInteger)shownOriginals.count),
                @"synthetic":@(expectedPhases-(cycle ? beforeAdded+afterAdded : (NSInteger)syntheticAges.size())),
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
