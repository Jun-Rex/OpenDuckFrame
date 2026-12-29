#import <AppKit/AppKit.h>
#include <cmath>
#import <QuartzCore/QuartzCore.h>
#import "SPPlayerCore.h"
#import "SPFileRifeEngine.h"
#import "SPFileDistilEngine.h"
#import "SPFileAppleVideoSRScaler.h"
#import <dlfcn.h>
#include <initializer_list>

@interface HeadlessFileProvider : NSObject <SPFileFrameProvider>
@property BOOL shouldFail;
@property (atomic, copy) NSArray<NSNumber *> *firstPair;
@end
@implementation HeadlessFileProvider
- (void)prepareWithSample:(CVPixelBufferRef)sample completion:(void (^)(BOOL,NSString *))completion {(void)sample;dispatch_after(dispatch_time(DISPATCH_TIME_NOW,30*NSEC_PER_MSEC),dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{completion(!self.shouldFail,self.shouldFail?@"test failure":@"");});}
- (BOOL)submitPrevious:(CVPixelBufferRef)previous current:(CVPixelBufferRef)current previousPTSUs:(int64_t)previousPTSUs currentPTSUs:(int64_t)currentPTSUs phases:(NSArray<NSNumber *> *)phases token:(uint64_t)token completion:(SPFRCPhasesCompletion)completion {
    if (!self.firstPair) self.firstPair=@[@(previousPTSUs),@(currentPTSUs)];
    (void)current;CVPixelBufferRetain(previous);dispatch_after(dispatch_time(DISPATCH_TIME_NOW,20*NSEC_PER_MSEC),dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{NSMutableArray *outputs=[NSMutableArray array];for(NSNumber *phase in phases){(void)phase;[outputs addObject:[[SPOwnedPixelBuffer alloc] initRetainingBuffer:previous]];}CVPixelBufferRelease(previous);completion(token,outputs,0.020,nil);});return YES;
}
- (void)invalidate {}
@end

// Exercise a pending post-seek frame deterministically: this windowless
// layer never grants a drawable, so the bounded escape must also work.
@interface SPSeekClockLayer : CAMetalLayer @end
@implementation SPSeekClockLayer
- (id<CAMetalDrawable>)nextDrawable { return nil; }
@end

@interface SPPlayerCore (FileResourceTest)
- (void)prepareFileScalerWidth:(int)width height:(int)height engine:(NSString *)engine variant:(NSString *)variant resourceBundle:(NSBundle *)bundle completion:(void (^)(BOOL, NSString *))completion;
- (void)displayLinkTick:(CADisplayLink *)link;
@end

static bool awaitCondition(BOOL (^condition)(void), NSTimeInterval seconds) {
    NSDate *end=[NSDate dateWithTimeIntervalSinceNow:seconds];
    while(!condition() && [end timeIntervalSinceNow]>0) {
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    }
    return condition();
}

int main(int argc,const char **argv) { @autoreleasepool {
    if(argc!=2 && argc!=3 && argc!=4)return 2;
    BOOL apple=argc==3 && strcmp(argv[2],"apple")==0;
    BOOL metalfx=argc==3 && strcmp(argv[2],"metalfx")==0;
    BOOL videoSR=argc==3 && strcmp(argv[2],"videosr")==0;
    BOOL videoSRAuto=argc==3 && strcmp(argv[2],"videosr-auto")==0;
    NSString *engine=argc==4?[NSString stringWithUTF8String:argv[2]]:(apple?@"apple.low-sr":(metalfx?@"metalfx.spatial":(videoSR?@"apple.video-sr":@"lanczos")));
    NSBundle *resources=argc==4?[NSBundle bundleWithPath:[NSString stringWithUTF8String:argv[3]]]:NSBundle.mainBundle;
    int outputWidth=argc==4?320:((apple||metalfx||videoSR)?1920:640), outputHeight=argc==4?192:((apple||metalfx||videoSR)?1080:384);
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
    NSView *view=[[NSView alloc] initWithFrame:NSMakeRect(0,0,320,192)];
    const bool seekClock=argc==3 && strcmp(argv[2],"seek-clock")==0;
    view.wantsLayer=YES;view.layer=seekClock ? [SPSeekClockLayer layer] : [CAMetalLayer layer];
    SPPlayerCore *core=[[SPPlayerCore alloc] initWithView:view];
    if(!core)return 3;
    [core setMuted:YES];[core setTimelinePreviewSuspended:YES];[core setWindowVisibleForRendering:YES];
    NSError *error=nil;BOOL accepted=[core openFileAtPath:[NSString stringWithUTF8String:argv[1]] error:&error];
    bool ready=accepted && awaitCondition(^BOOL { return core.hasEverPresentedThisSession || core.state==SPPlayerStateFailed; },10);
    if(!ready || core.state==SPPlayerStateFailed) {
        fprintf(stderr,"headless media did not reach a renderer admission; state=%ld error=%s\n",(long)core.state,error.localizedDescription.UTF8String?:"");
        [core stop];return 4;
    }
    if (seekClock) {
        // The generated fixture has no audio master. Withhold main-thread
        // ticks while the decoder queues frames, then inspect the very
        // first settled tick and the media clock right after it.
        __block bool ready=false, done=false;
        [core prepareFileLanczosWidth:core.videoInfo.width*2 height:core.videoInfo.height*2
            completion:^(BOOL ok,NSString *){ ready=ok; done=true; }];
        if (!awaitCondition(^BOOL{return done;},10) || !ready || ![core activatePreparedFileLanczos]) {
            [core stop]; return 13;
        }
        bool passed=true;
        [core play];
        for (double target : {1.0,.5}) {
            [core seekTo:target precise:YES];
            [NSThread sleepForTimeInterval:.35];
            bool arrived=awaitCondition(^BOOL {
                [core displayLinkTick:nil];
                return core.seekSettled || core.state==SPPlayerStateFailed;
            },3);
            const double first=core.position;
            [core displayLinkTick:nil];
            const double second=core.position;
            printf("video seek %.3f first %.3f next %.3f\n",target,first,second);
            passed=passed && arrived && core.state!=SPPlayerStateFailed &&
                std::abs(first-target)<.05 && std::abs(second-target)<.10;
            for (int tick=0;tick<6;++tick) {
                [NSThread sleepForTimeInterval:.02];
                [core displayLinkTick:nil];
            }
            printf("position before drawable %.3f\n",core.position);
            passed=passed && std::abs(core.position-target)<.05;
        }
        // A hidden or broken surface must not freeze playback forever.
        bool escaped=awaitCondition(^BOOL {
            [core displayLinkTick:nil];
            return core.position>.65;
        },1.5);
        passed=passed && escaped;
        [core stop];
        return passed ? 0 : 12;
    }
    if (argc==3 && strcmp(argv[2],"spatial-cap")==0) {
        const auto size=core.videoInfo;
        bool ok=size.width==3840 && size.height==2160;
        for (NSString *spatial in @[@"metalfx.spatial", @"lanczos"]) {
            for (bool both : {false,true}) {
                __block bool ready=false, finished=false;
                if (both) {
                    [core prepareFileFrameProvider:[HeadlessFileProvider new] completion:^(BOOL result,NSString *) {
                        ready=result; finished=true;
                    }];
                    ok=ok && awaitCondition(^BOOL{return finished;},5) && ready;
                }
                ready=finished=false;
                [core prepareFileScalerWidth:0 height:0 engine:spatial variant:@"none" completion:^(BOOL result,NSString *) {
                    ready=result; finished=true;
                }];
                ok=ok && awaitCondition(^BOOL{return finished;},5) && ready &&
                    [core commitFilePlanWithInterpolation:both usePreparedProvider:both cadence:2
                         numerator:0 denominator:1 usePreparedScaler:YES] &&
                    !core.fileLanczosActive && core.fileSourceDetailPreserved && !core.fileScaleTooSlow &&
                    !core.fileScalerID.length && core.fileLanczosWidth==size.width && core.fileLanczosHeight==size.height &&
                    core.frameInterpolationMode==(both ? SPFrameInterpolationModeDoubleRate : SPFrameInterpolationModeOff);
                if (!ok) break;
            }
            if (!ok) break;
        }
        [core stop];
        printf("automatic MetalFX and Lanczos at 4K, original size alone and with test interpolation: %s\n",ok?"PASS":"FAIL");
        return ok ? 0 : 11;
    }
    if (apple || metalfx) {
        // A hint is asynchronous and never installs an engine. Exercise the
        // display-match path as well as cancellation before the actual plan.
        const double start = CACurrentMediaTime();
        [core prewarmFileWithPictures:2.5 appleSR:apple];
        if (apple) [core prewarmFileAppleSRWithPictures:2];
        else [core prewarmFileWithPictures:2 appleSR:NO];
        const double elapsed = CACurrentMediaTime() - start;
        if (elapsed > 0.1 || core.frameInterpolationMode != SPFrameInterpolationModeOff ||
            core.fileLanczosActive || [core activatePreparedFileLanczos]) {
            fprintf(stderr, "prewarm blocked or activated an unrequested plan (%.3fs)\n", elapsed);
            [core stop]; return 10;
        }
        [core cancelPreparedFileFrameProvider];
        [core cancelPreparedFileLanczos];
    }
    __block BOOL prepared=NO,finished=NO;__block NSString *reason=@"";
    if(videoSRAuto) {
        // Apple video SR has to give way when it can't follow the movie.
        SPFileAppleVideoSRScaler *model=[[SPFileAppleVideoSRScaler alloc] initWithSourceWidth:core.videoInfo.width sourceHeight:core.videoInfo.height outputWidth:0 outputHeight:0 error:&error];
        const double needed=model.secondsPerFrame*24;model=nil;bool ok=needed>0;
        // Added frames have to be enlarged as well.
        for(double pictures:{1.0,2.0,5.0}) {
            prepared=finished=NO;core.fileScalerPictures=pictures;
            [core prepareFileScalerWidth:0 height:0 engine:@"apple.video-sr" variant:@"none" resourceBundle:resources completion:^(BOOL ok,NSString *message){prepared=ok;reason=message;finished=YES;}];
            const bool active=awaitCondition(^BOOL{return finished;},20) && prepared && [core activatePreparedFileLanczos] && core.fileLanczosActive;
            // Preparing it again may find a somewhat better time, never a worse one.
            const bool stays=[core.fileScalerID isEqualToString:@"apple.video-sr"],gives=[core.fileScalerID isEqualToString:@"apple.low-sr"];
            const bool right=active && (needed*pictures<=0.9 ? stays : needed*pictures>1.5 ? gives : stays||gives);
            printf("{\"ok\":%s,\"pictures\":%.0f,\"shareOfTimeNeeded\":%.2f,\"scaler\":\"%s\",\"output\":\"%dx%d\"}\n",right?"true":"false",pictures,needed*pictures,core.fileScalerID.UTF8String,core.fileLanczosWidth,core.fileLanczosHeight);
            ok=ok && right;
        }
        if(!ok)fprintf(stderr,"%s\n",reason.UTF8String);
        [core stop];return ok?0:6;
    }
    [core prepareFileScalerWidth:outputWidth height:outputHeight engine:engine variant:@"none" resourceBundle:resources completion:^(BOOL ok,NSString *message){prepared=ok;reason=message;finished=YES;}];
    if(!awaitCondition(^BOOL{return finished;},15) || !prepared) { fprintf(stderr,"prepare: %s\n",reason.UTF8String);[core stop];return 5; }
    bool committed=[core activatePreparedFileLanczos] && core.fileLanczosActive && core.fileLanczosWidth==outputWidth && core.fileLanczosHeight==outputHeight;
    __block BOOL invalidFinished=NO,invalidAccepted=YES;
    [core prepareFileLanczosWidth:9998 height:384 completion:^(BOOL ok,NSString *message){(void)message;invalidAccepted=ok;invalidFinished=YES;}];
    bool invalidCompleted=awaitCondition(^BOOL{return invalidFinished;},10);
    bool kept=invalidCompleted && !invalidAccepted && core.fileLanczosActive && core.fileLanczosWidth==outputWidth && core.fileLanczosHeight==outputHeight;
    __block BOOL cancelFinished=NO,cancelAccepted=YES;
    [core prepareFileScalerWidth:outputWidth height:outputHeight engine:engine variant:@"none" resourceBundle:resources completion:^(BOOL ok,NSString *message){(void)message;cancelAccepted=ok;cancelFinished=YES;}];
    [core cancelPreparedFileLanczos];
    bool cancelDone=awaitCondition(^BOOL{return cancelFinished;},15);
    bool cancelKept=cancelDone && !cancelAccepted && core.fileLanczosActive && core.fileLanczosWidth==outputWidth;
    // A cancelled preparation still runs for a while. The next request waits for it, and only the newest one starts.
    NSMutableArray<NSNumber *> *answers=[NSMutableArray array];
    for(int i=0;i<3;++i) {
        [core prepareFileScalerWidth:outputWidth height:outputHeight engine:engine variant:@"none" resourceBundle:resources completion:^(BOOL ok,NSString *message){(void)message;[answers addObject:@(ok)];}];
        if(i<2)[core cancelPreparedFileLanczos];
    }
    bool restarted=awaitCondition(^BOOL{return answers.count==3;},15) && [answers isEqual:@[@NO,@NO,@YES]];
    [core cancelPreparedFileLanczos];
    bool fakeRequested=getenv("ODF_TEST_FAKE_FILE_PROVIDER")!=nullptr, realRequested=getenv("ODF_TEST_REAL_FILE_RIFE")!=nullptr, lowRequested=getenv("ODF_TEST_REAL_FILE_LOW_LATENCY")!=nullptr, distilRequested=getenv("ODF_TEST_REAL_FILE_DISTIL")!=nullptr;
    const bool scanTest=getenv("ODF_TEST_SCAN_WAIT") && !strcmp(getenv("ODF_TEST_SCAN_WAIT"),"1");
    const bool scanReplay=getenv("ODF_TEST_SCAN_REPLAY") && !strcmp(getenv("ODF_TEST_SCAN_REPLAY"),"1");
    // The fake provider exercises the real decoder and scheduling path without
    // requiring a particular interpolation model. Preserve explicit choices.
    if ((scanTest || scanReplay) && !realRequested && !lowRequested && !distilRequested) fakeRequested=true;
    bool providerRequested=fakeRequested||realRequested||lowRequested||distilRequested;
    id<SPFileFrameProvider> provider=nil;
    if(fakeRequested) provider=[[HeadlessFileProvider alloc] init];
    if(realRequested){
        const char *path=getenv("ODF_TEST_DEBUG_DYLIB"),*app=getenv("ODF_TEST_RESOURCE_APP"),*model=getenv("ODF_TEST_REAL_FILE_RIFE");
        if(!path||!app||!dlopen(path,RTLD_NOW|RTLD_LOCAL)){fprintf(stderr,"debug dylib: %s\n",dlerror());return 7;}
        Class type=NSClassFromString(@"SPFileRifeEngine");provider=(id)[[type alloc] initWithModelID:[NSString stringWithUTF8String:model] quality:@"fast" resourceBundle:[NSBundle bundleWithPath:[NSString stringWithUTF8String:app]]];
        if(!provider)return 7;
    }
    if(lowRequested) {
        const char *path=getenv("ODF_TEST_DEBUG_DYLIB");
        if(!path||!dlopen(path,RTLD_NOW|RTLD_LOCAL)){fprintf(stderr,"debug dylib: %s\n",dlerror());return 7;}
        provider=(id)[NSClassFromString(@"SPFileLowLatencyEngine") new]; if(!provider)return 7;
    }
    if(distilRequested) {
        const char *path=getenv("ODF_TEST_DEBUG_DYLIB"),*app=getenv("ODF_TEST_RESOURCE_APP");
        if(!path||!app||!dlopen(path,RTLD_NOW|RTLD_LOCAL)){fprintf(stderr,"debug dylib: %s\n",dlerror());return 7;}
        provider=(id)[(SPFileDistilEngine *)[NSClassFromString(@"SPFileDistilEngine") alloc] initWithResourceBundle:[NSBundle bundleWithPath:[NSString stringWithUTF8String:app]]];if(!provider)return 7;
    }
    __block BOOL providerDone=NO,providerReady=NO;
    if(providerRequested) [core prepareFileFrameProvider:provider completion:^(BOOL ready,NSString *message){if(!ready)fprintf(stderr,"provider: %s\n",message.UTF8String);providerReady=ready;providerDone=YES;}];
    bool providerPrepared=!providerRequested || (awaitCondition(^BOOL{return providerDone;},30)&&providerReady);
    __block BOOL scaleDone=NO,scaleReady=NO;
    if(providerRequested) [core prepareFileScalerWidth:outputWidth height:outputHeight engine:engine variant:@"none" resourceBundle:resources completion:^(BOOL ready,NSString *message){(void)message;scaleReady=ready;scaleDone=YES;}];
    bool scalePrepared=!providerRequested || (awaitCondition(^BOOL{return scaleDone;},10)&&scaleReady);
    NSTimer *headlessTicks=nil;
    if (scanReplay || scanTest) {
        // A windowless view has no display callbacks. Drain the real player
        // queue against its media clock on main, with no predicted vsync.
        headlessTicks=[NSTimer scheduledTimerWithTimeInterval:1.0/60 repeats:YES block:^(NSTimer *timer) {
            [core displayLinkTick:nil];
        }];
    }
    if (scanReplay) {
        // A software decoder already has frame-local scan information and
        // would pass without exercising compressed VideoToolbox scan replay.
        NSString *decoder=core.mediaInfo[NSLocalizedString(@"media.decoder",nil)];
        const bool vt=[decoder isEqualToString:NSLocalizedString(@"renderer.decoder.vtHW",nil)] || [decoder isEqualToString:@"VideoToolbox"];
        if (!vt || !awaitCondition(^BOOL{return core.position>=2.5;},6) || core.position>4.0 ||
            core.frameInterpolationMode!=SPFrameInterpolationModeOff) {
            fprintf(stderr,"scan replay prerequisite failed: decoder=%s position=%.3f mode=%ld\n",
                    decoder.UTF8String?:"unknown",core.position,(long)core.frameInterpolationMode);
            [headlessTicks invalidate];[core stop];return 8;
        }
    }
    const double scanStartPosition=core.position;
    const double scanStartTime=CACurrentMediaTime();
    bool transaction=!providerRequested || (providerPrepared && scalePrepared && [core commitFilePlanWithInterpolation:YES usePreparedProvider:YES cadence:((lowRequested||distilRequested)?2:3) numerator:0 denominator:1 usePreparedScaler:YES] && core.fileLanczosActive);
    NSDictionary *videoDiagnostics=core.fileScalerDiagnostics;
    bool videoRandomOK=!videoSR || ([videoDiagnostics[@"random"] unsignedIntegerValue]>=1 && [videoDiagnostics[@"sequential"] unsignedIntegerValue]==0 && [videoDiagnostics[@"history"] unsignedIntegerValue]==0 && ![videoDiagnostics[@"temporal"] boolValue] && [videoDiagnostics[@"mode"] isEqualToString:@"Random"]);
    bool rejectedAndKept=!providerRequested || (![core commitFilePlanWithInterpolation:YES usePreparedProvider:YES cadence:((lowRequested||distilRequested)?2:3) numerator:0 denominator:1 usePreparedScaler:NO] && core.fileLanczosActive);
    // avc3 and hev1 without repeated headers must wait for fresh scan evidence.
    // AVC and HEVC replay must activate without a seek or a second keyframe.
    bool sawScanWait=!scanTest || (providerRequested && awaitCondition(^BOOL{return core.frameInterpolationAwaitingScan;},5));
    HeadlessFileProvider *probe=[provider isKindOfClass:HeadlessFileProvider.class] ? (HeadlessFileProvider *)provider : nil;
    if (scanTest) {
        const double start=CACurrentMediaTime();
        sawScanWait=sawScanWait && !awaitCondition(^BOOL{
            return !core.frameInterpolationAwaitingScan || core.frameInterpolationActive || probe.firstPair!=nil;
        },0.4);
        [headlessTicks invalidate];
        fprintf(stderr,"scan fallback: awaiting scan before seek=%d, observed for %.1fms\n",
                sawScanWait,(CACurrentMediaTime()-start)*1000);
    }
    if(providerRequested && !scanReplay)[core seekTo:scanTest?0.0:0.5];
    bool providerActive=!providerRequested || awaitCondition(^BOOL{return core.frameInterpolationActive;},scanReplay?2:8);
    if (scanReplay) {
        const double elapsed=CACurrentMediaTime()-scanStartTime;
        [headlessTicks invalidate];
        NSArray<NSNumber *> *pair=probe.firstPair;
        const long long a=pair.firstObject.longLongValue, b=pair.lastObject.longLongValue;
        const bool validPair=!probe || (pair.count==2 && a>=2500000 && a<b && b<10000000);
        if (pair) fprintf(stderr,"first provider pair (us): %lld, %lld\n",a,b);
        else if (probe) fprintf(stderr,"no provider pair submitted\n");
        fprintf(stderr,"scan replay: requested at %.3fs, observed at %.3fs after %.1fms, active=%d, next keyframe at 10s\n",
                scanStartPosition,core.position,elapsed*1000,providerActive);
        if (!transaction || !providerActive || !validPair || elapsed>2.0 || core.position<scanStartPosition || core.position>=10.0) {
            [core stop];return 8;
        }
    }
    if(providerRequested&&!providerActive)fprintf(stderr,"provider did not become active: %s\n",core.frameInterpolationStatus.UTF8String);
    __block BOOL providerCancelDone=NO,providerCancelReady=YES;
    if(providerRequested){
        HeadlessFileProvider *late=[[HeadlessFileProvider alloc] init];
        [core prepareFileFrameProvider:late completion:^(BOOL ready,NSString *message){(void)message;providerCancelReady=ready;providerCancelDone=YES;}];
        [core cancelPreparedFileFrameProvider];
    }
    bool canceledProviderKept=!providerRequested || (awaitCondition(^BOOL{return providerCancelDone;},10)&&!providerCancelReady&&core.fileLanczosActive&&core.frameInterpolationMode==SPFrameInterpolationModeDoubleRate);
    __block BOOL failedDone=NO,failedReady=YES;HeadlessFileProvider *failed=[[HeadlessFileProvider alloc] init];failed.shouldFail=YES;
    if(providerRequested)[core prepareFileFrameProvider:failed completion:^(BOOL ready,NSString *message){(void)message;failedReady=ready;failedDone=YES;}];
    bool failedKept=!providerRequested || (awaitCondition(^BOOL{return failedDone;},10)&&!failedReady&&core.fileLanczosActive&&core.frameInterpolationMode==SPFrameInterpolationModeDoubleRate);
    BOOL cadence=[core configureFileInterpolationMode:((lowRequested||distilRequested)?2:3) numerator:0 denominator:1];
    core.frameInterpolationMode=SPFrameInterpolationModeDoubleRate;
    [core seekTo:1.2];
    [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    bool seekRetained=cadence && core.fileLanczosActive && core.fileLanczosWidth==outputWidth && core.state!=SPPlayerStateFailed;
    bool compatTier=getenv("SP_TIER") && strcmp(getenv("SP_TIER"),"compat")==0;
    bool returnedFRC=true;
    if(providerRequested){
        BOOL fallback=[core commitFilePlanWithInterpolation:YES usePreparedProvider:NO cadence:2 numerator:0 denominator:1 usePreparedScaler:NO];
        returnedFRC=compatTier ? (!fallback && core.frameInterpolationMode==SPFrameInterpolationModeDoubleRate && core.fileLanczosActive) : (fallback && core.frameInterpolationMode==SPFrameInterpolationModeDoubleRate && !core.fileLanczosActive);
    }
    [core disableFileLanczos];bool disabled=!core.fileLanczosActive;[core stop];
    // A second open used to inherit the previous movie's ready flag. A
    // client could then ask for enhancement before any new frame existed.
    bool stoppedEmpty=!core.hasEverPresentedThisSession;
    BOOL reopened=[core openFileAtPath:[NSString stringWithUTF8String:argv[1]] error:&error];
    bool fresh=reopened && !core.hasEverPresentedThisSession &&
        awaitCondition(^BOOL { return core.hasEverPresentedThisSession || core.state==SPPlayerStateFailed; },10) &&
        core.hasEverPresentedThisSession && core.state!=SPPlayerStateFailed;
    [core stop];
    if (!stoppedEmpty || !fresh) fprintf(stderr,"Stale frame admission: stoppedEmpty=%d fresh=%d\n",stoppedEmpty,fresh);
    bool ok=stoppedEmpty && fresh && videoRandomOK && committed && kept && cancelKept && restarted && providerPrepared && scalePrepared && transaction && rejectedAndKept && providerActive && sawScanWait && canceledProviderKept && failedKept && seekRetained && returnedFRC && disabled;
    printf("{\"ok\":%s,\"fileOpenedAndFrameAdmitted\":%s,\"preparedCurrentDecodedFrame\":%s,\"committedRequestedSize\":%s,\"invalidKeptOldPlan\":%s,\"cancelKeptOldPlan\":%s,\"newestRequestStartedAfterCancel\":%s,\"seekAndCadenceRetainedPlan\":%s,\"providerRequested\":%s,\"providerTransaction\":%s,\"providerBecameActive\":%s,\"scanWaitObserved\":%s,\"missingProviderKeptPlan\":%s,\"failedPrepareKeptPlan\":%s,\"canceledProviderKeptPlan\":%s,\"frcSelectionBehaviorCorrect\":%s,\"compatibilityTierSimulated\":%s,\"disabled\":%s,\"videoRandomNoHistory\":%s,\"scope\":\"headless real-file player core and GPU preflight; no window, actual drawable, UI or A/V sync\"}\n",ok?"true":"false",ready?"true":"false",prepared?"true":"false",committed?"true":"false",kept?"true":"false",cancelKept?"true":"false",restarted?"true":"false",seekRetained?"true":"false",providerRequested?"true":"false",transaction?"true":"false",providerActive?"true":"false",sawScanWait?"true":"false",rejectedAndKept?"true":"false",failedKept?"true":"false",canceledProviderKept?"true":"false",returnedFRC?"true":"false",compatTier?"true":"false",disabled?"true":"false",videoRandomOK?"true":"false");
    return ok?0:6;
}}
