#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>
#import <VideoToolbox/VideoToolbox.h>
#import "SPFrameBudgetMetal.h"
#import "SPFRCEngine.h"
#import "SPPlanarPixelFormat.h"
#import "SPFileRifeEngine.h"
#import "SPFileLowLatencyEngine.h"
#import "SPLowLatencyEngine.h"
#import "SPRifeBridge.h"
#import "SPGamePredictor.h"
#import "SPStaticTileRestorer.h"
#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <dlfcn.h>
#include <string>
#include <thread>
#include <atomic>
#include <chrono>
#import <objc/runtime.h>
#include <unistd.h>

@interface SPLowLatencyEngine (PictureProbe)
- (double)prepareLiveGuideForPhases:(int)count direct:(double)direct;
- (BOOL)retainsLiveMotionPhases;
- (uint64_t)liveGuidePairs;
@end

using PB = CVPixelBufferRef;
static int W = 1920;
static constexpr int AH = 800;
static constexpr OSType NV =
    kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
static constexpr OSType P10 =
    kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange;
static constexpr OSType RGB = kCVPixelFormatType_32BGRA;

static void check(bool ok, const char *where, NSError *e = nil) {
    if (ok) return;
    fprintf(stderr, "%s: %s\n", where,
            e ? e.localizedDescription.UTF8String : "failed");
    exit(2);
}

static void waitDone(dispatch_semaphore_t s, int seconds=3) {
    check(dispatch_semaphore_wait(
        s, dispatch_time(DISPATCH_TIME_NOW, seconds*NSEC_PER_SEC)) == 0,
        "timeout");
}

static PB allocFrame(int h, OSType fmt) {
    NSDictionary *attrs = @{
        (id)kCVPixelBufferIOSurfacePropertiesKey:@{},
        (id)kCVPixelBufferMetalCompatibilityKey:@YES
    };
    PB b = nullptr;
    check(CVPixelBufferCreate(nullptr, W, h, fmt,
        (__bridge CFDictionaryRef)attrs, &b) == 0, "allocate");
    auto tag = [&](CFStringRef key, CFStringRef value) {
        CVBufferSetAttachment(b,key,value,
                              kCVAttachmentMode_ShouldPropagate);
    };
    tag(kCVImageBufferColorPrimariesKey,
        kCVImageBufferColorPrimaries_ITU_R_709_2);
    tag(kCVImageBufferTransferFunctionKey,
        kCVImageBufferTransferFunction_ITU_R_709_2);
    if (fmt != RGB)
        tag(kCVImageBufferYCbCrMatrixKey,
            kCVImageBufferYCbCrMatrix_ITU_R_709_2);
    return b;
}

static PB fixture(int n, int bar, int h, OSType format) {
    constexpr int speed=48;
    bool ten=spPixelFormatIsTenBit(format), planar=spPixelFormatIsPlanar3(format);
    PB b = allocFrame(h,format);
    check(!CVPixelBufferLockBaseAddress(b,0),"write lock");
    for (int p=0;p<(planar ? 3:2);p++) {
        auto base = (uint8_t*)CVPixelBufferGetBaseAddressOfPlane(b,p);
        size_t stride = CVPixelBufferGetBytesPerRowOfPlane(b,p);
        for (int y=0;y<(p ? h/2:h);y++) {
            uint8_t *row = base + y*stride;
            for (int x=0;x<(planar && p ? W/2:W);x++) {
                int v = 128;
                if (p==0) {
                    v = 16;
                    if (y>=bar && y<h-bar) {
                        unsigned u = (x+n*speed)/9;
                        unsigned z = (y-bar+n*speed/2)/7;
                        unsigned q = u*2654435761u ^ z*2246822519u;
                        q ^= q>>15;
                        q *= 3266489917u;
                        v = 96 + ((q>>16)&127);
                    }
                }
                if (ten) ((uint16_t*)row)[x] = uint16_t(v<<(planar ? 2:8));
                else row[x] = uint8_t(v);
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(b,0);
    return b;
}

static PB asRGB(PB in, VTPixelTransferSessionRef tx) {
    if (CVPixelBufferGetPixelFormatType(in)==RGB)
        return CVPixelBufferRetain(in);
    PB out = allocFrame((int)CVPixelBufferGetHeight(in), RGB);
    check(!VTPixelTransferSessionTransferImage(tx,in,out),"to BGRA");
    return out;
}

// Observe actual VT starts in this process. Do not replace preparation,
// validation, submission, or completion with a test implementation.
static std::atomic<int> starts, pictureStarts;
static std::atomic<bool> cropped;
static void observeSessions() {
    SEL sel=@selector(startSessionWithConfiguration:error:);
    Method method=class_getInstanceMethod(VTFrameProcessor.class,sel);
    auto original=(BOOL(*)(id,SEL,id,NSError **))method_getImplementation(method);
    method_setImplementation(method,imp_implementationWithBlock(^BOOL(id processor,id config,NSError **error) {
        BOOL ok=original(processor,sel,config,error);
        if (ok) {
            ++starts;
            if ([config isKindOfClass:VTFrameRateConversionConfiguration.class] &&
                [config frameWidth]==W && [config frameHeight]==AH) ++pictureStarts;
        }
        return ok;
    }));

    // A successful start can still be verifying. Inspect the source used by
    // the actual pair, excluding low-latency preflights at 1/30 or 33333 us.
    SEL process=@selector(processWithParameters:completionHandler:);
    Method inference=class_getInstanceMethod(VTFrameProcessor.class,process);
    using Done=void (^)(id,NSError *);
    auto submit=(void(*)(id,SEL,id,Done))method_getImplementation(inference);
    method_setImplementation(inference,imp_implementationWithBlock(^(id processor,id params,Done done) {
        VTFrameProcessorFrame *source=[params sourceFrame];
        double pts=CMTimeGetSeconds(source.presentationTimeStamp);
        if (pts==0 || pts>=1./24)
            cropped=CVPixelBufferGetWidth(source.buffer)>2*CVPixelBufferGetHeight(source.buffer);
        submit(processor,process,params,done);
    }));
}

static void measure(PB b,int bar,int h,int w,bool checkEdge,bool rife) {
    OSType fmt = CVPixelBufferGetPixelFormatType(b);
    check(CVPixelBufferGetWidth(b)==size_t(w) &&
          CVPixelBufferGetHeight(b)==size_t(h),"output geometry");
    check(fmt==NV || fmt==P10 || fmt==RGB,"unexpected pixel format");
    int k = fmt==P10 ? 4 : 1;
    check(!CVPixelBufferLockBaseAddress(
        b,kCVPixelBufferLock_ReadOnly),"read lock");
    auto base = (uint8_t*)(fmt==RGB
        ? CVPixelBufferGetBaseAddress(b)
        : CVPixelBufferGetBaseAddressOfPlane(b,0));
    size_t stride = fmt==RGB
        ? CVPixelBufferGetBytesPerRow(b)
        : CVPixelBufferGetBytesPerRowOfPlane(b,0);
    int peak=-1, leak=0, eat=0, ld=0, ed=0;
    for (int y=0;y<h;y++) {
        int d = std::min(y-bar,h-bar-1-y);
        if (d>=16) continue;
        auto r = base+y*stride;
        for (int x=0;x<w;x++) {
            int v;
            if (fmt==RGB) {
                auto c=r+4*x;
                v=16+(219*(2126*c[2]+7152*c[1]+722*c[0])
                      +1275000)/2550000;
            } else if (fmt==P10) {
                v=((uint16_t*)r)[x]>>6;
            } else v=r[x];
            if (d<0) {
                peak=std::max(peak,v);
                if (v>24*k) {
                    leak++;
                    ld=std::max(ld,-d);
                }
            } else if (v<48*k) {
                eat++;
                ed=std::max(ed,d+1);
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(b,kCVPixelBufferLock_ReadOnly);
    if (leak || (checkEdge && (rife ? ed>3 : eat!=0))) {
        fprintf(stderr,"peak=%d leak=%d depth=%d eat=%d depth=%d\n",peak,leak,ld,eat,ed);
        check(false,"edge damage");
    }
}

static void run(std::string m,NSString *quality) {
    @autoreleasepool {
        bool window=m=="window";
        W=window ? 2560:1920;
        int bar=140, h=window ? 1440:AH+2*bar;
        bool rife=m=="r" || m=="vr" || window;
        bool game=m=="g";
        bool sample=m=="sample";
        int count=game || window || sample ? 24:81;
        printf("%s %s bar=%d pairs=%d\n",m.c_str(),quality.UTF8String,bar,count);
        fflush(stdout);
        starts=0; pictureStarts=0; cropped=false;
        bool guide=m=="vlg";
        bool planar=m=="fp" || m=="fp10";
        bool ten=m=="f10" || m=="fp10";
        OSType format=planar ? spPlanarPixelFormat(ten,false) : (ten ? P10:NV);
        bool frc=planar || sample || m=="f" || ten || m=="vf" || m=="vfq" ||
                 m=="fm";
        bool live=guide || m=="vf" || m=="vfq" || m=="vr" ||
                  m=="vl" || m=="vl720";
        const char *path=getenv("ODF_TEST_DEBUG_DYLIB");
        const char *app=getenv("ODF_TEST_RESOURCE_APP");
        check(path && app,"missing test environment");
        if (!dlopen(path,RTLD_NOW|RTLD_LOCAL)) {
            fprintf(stderr,"%s\n",dlerror());
            exit(2);
        }
        NSBundle *bundle=[NSBundle bundleWithPath:
            [NSString stringWithUTF8String:app]];
        id<MTLDevice> device=MTLCreateSystemDefaultDevice();
        check(device!=nil && bundle!=nil,"device or app bundle");
        NSError *e=nil;
        PB a=fixture(0,bar,h,format);
        SPFRCEngine *f=nil;
        id<SPFileFrameProvider> file=nil;
        SPLowLatencyEngine *ll=nil;
        SPRifeBridge *r=nil;
        SPGamePredictor *gameEngine=nil;
        SPStaticTileRestorer *tiles=nil;
        VTPixelTransferSessionRef tx=nullptr;
        if (frc) {
            SPFrameBudgetMetal *metal=[[SPFrameBudgetMetal alloc]
                initWithDevice:device library:nil width:W height:h
                pixelFormat:format error:&e];
            check(metal!=nil,"FRC Metal",e);
            [metal adoptColorMatrixFromFrame:a];
            if (sample) f=[[SPFRCEngine alloc] initWithMetal:metal sessions:2
                outputCapacity:8 quality:SPFRCQualityNormal sample:a error:&e];
            else f=[[SPFRCEngine alloc] initWithMetal:metal sessions:1
                outputCapacity:8
                quality:m=="vfq"?SPFRCQualityHigh:SPFRCQualityNormal
                error:&e];
            check(f!=nil,"FRC prepare",e);
        } else if (m=="r" || m=="l") {
            if (m=="r") {
                Class c=NSClassFromString(@"SPFileRifeEngine");
                file=[(SPFileRifeEngine*)[c alloc]
                    initWithModelID:@"rife-v4.25"
                    quality:quality resourceBundle:bundle];
            } else {
                Class c=NSClassFromString(@"SPFileLowLatencyEngine");
                file=(id)[c new];
            }
            check(file!=nil,"file provider");
            auto sem=dispatch_semaphore_create(0);
            __block BOOL ready=NO;
            [file prepareWithSample:a completion:^(BOOL ok,NSString *msg){
                ready=ok;
                if (!ok) fprintf(stderr,"%s\n",msg.UTF8String);
                dispatch_semaphore_signal(sem);
            }];
            waitDone(sem,rife ? 90:3);
            check(ready,"file prepare");
            if ([file respondsToSelector:@selector(fileInferenceSize)]) {
                CGSize s=[file fileInferenceSize];
                fprintf(stderr,"file inference %.0fx%.0f\n",
                        s.width,s.height);
            }
        } else if (m=="vr" || window) {
            Class c=NSClassFromString(@"SPRifeBridge");
            r=[(SPRifeBridge*)[c alloc] initWithResourceBundle:bundle];
            r.liveStreamEnabled=YES;
            BOOL ok=window ? [r prepareWindowModelID:@"rife-v4.25" quality:quality width:W height:h refreshHz:1000000 error:&e]
                           : [r prepareModelID:@"rife-v4.25" quality:quality
                width:W height:h error:&e];
            check(ok,"live RIFE",e);
        } else if (game) {
            Class c=NSClassFromString(@"SPGamePredictor");
            gameEngine=[(SPGamePredictor*)[c alloc]
                initWithDevice:device error:&e];
            check(gameEngine!=nil,"game predictor",e);

        } else {
            Class c=NSClassFromString(@"SPLowLatencyEngine");
            ll=(SPLowLatencyEngine*)[c new];
            BOOL ok=[ll prepareLiveWidth:W height:h frames:guide?3:1
                processingPreset:m=="vl720"?720:0 error:&e];
            check(ok,"live low latency",e);
            if (guide) {
                [ll prepareLiveGuideForPhases:3 direct:INFINITY];
                check(ll.retainsLiveMotionPhases,"live motion guide unavailable");
            }
            fprintf(stderr,"live inference %dx%d\n",ll.width,ll.height);
        }

        if (live) {
            Class c=NSClassFromString(@"SPStaticTileRestorer");
            tiles=[(SPStaticTileRestorer*)[c alloc]
                initWithDevice:device error:&e];
            check(tiles!=nil,"static tiles",e);
            check(!VTPixelTransferSessionCreate(nullptr,&tx),
                  "pixel transfer");
            if (ll) {
                double scale=double(W)/ll.width;
                tiles.detail=float(std::min(1.,.4*scale*scale));
            }
        }

        bool apple=frc || ll || m=="l";
        if (apple) check(starts>0,"no session at prepare");
        int initial=0, measured=0, slow=0, prepared=starts.load();
        bool guidedCrop=false;
        if (sample) check(prepared==2 && pictureStarts==2,"both FRC lanes must start at picture size");
        auto origin=std::chrono::steady_clock::now();
        for (int i=1;i<=count;i++) {
            @autoreleasepool {
                int nextBar=(i>=26 && i<=41) ? 0:bar;
                PB b=fixture(i,nextBar,h,format);
                CMTime ta=CMTimeMake(i-1,24), tb=CMTimeMake(i,24);
                auto sem=dispatch_semaphore_create(0);
                NSArray<NSNumber*> *phases=guide ? @[@.25,@.5,@.75] : @[@.5];
                __block NSArray<SPOwnedPixelBuffer *> *group=nil;
                __block PB image=nullptr;
                __block NSError *failure=nil;
                SPFRCPhasesCompletion done=
                    ^(uint64_t returned,NSArray<SPOwnedPixelBuffer*> *out,
                      double,NSError *err) {
                        failure=err;
                        if (returned==uint64_t(i) && !err && out.count==phases.count) {
                            group=out;
                            image=CVPixelBufferRetain(out[guide ? 1:0].buffer);
                        }
                        dispatch_semaphore_signal(sem);
                    };
                if (apple) std::this_thread::sleep_until(origin+std::chrono::nanoseconds((i-1)*1000000000LL/24));
                auto guidedBefore=guide ? ll.liveGuidePairs : 0;
                auto start=std::chrono::steady_clock::now();
                BOOL accepted=NO;
                if (gameEngine) {
                    NSError *err=nil;
                    image=[gameEngine copyPredictionFrom:a current:b
                        error:&err];
                    check(!err,"prediction",err);
                    if (!image) {
                        CVPixelBufferRelease(a);
                        a=b;
                        continue;
                    }
                } else {
                    if (f && live) {
                        accepted=[f submitLivePhasesWithFrameA:a frameB:b
                            ptsA:ta ptsB:tb frameIDA:i frameIDB:i+1
                            generation:1 clockEpoch:1 phases:phases
                            token:i completion:done];
                    } else if (m=="fm") {
                        accepted=[f submitPhasesWithFrameA:a frameB:b
                            ptsA:ta ptsB:tb phases:phases
                            sequential:NO token:i completion:done];
                    } else if (f) {
                        accepted=[f submitPairWithFrameA:a frameB:b
                            ptsA:ta ptsB:tb token:i
                            completion:^(uint64_t returned,PB out,double,NSError *err){
                                check(returned==uint64_t(i),"token");
                                image=out;
                                failure=err;
                                dispatch_semaphore_signal(sem);
                            }];
                    } else if (file) {
                        accepted=[file submitPrevious:a current:b
                            previousPTSUs:((i-1)*1000000LL+12)/24
                            currentPTSUs:(i*1000000LL+12)/24
                            phases:phases token:i completion:done];
                    } else if (r) {
                        accepted=[r submitLivePrevious:a current:b
                            previousID:i currentID:i+1
                            previousPTS:ta currentPTS:tb
                            generation:1 clockEpoch:1 timesteps:phases
                            token:i completion:done];
                    } else {
                        accepted=[ll submitPrevious:a current:b
                            previousPTS:ta currentPTS:tb phases:phases
                            token:i completion:done];
                    }
                    check(accepted,"submit");
                    waitDone(sem);
                    check(image && !failure,"generation",failure);
                }

                double elapsed=std::chrono::duration<double>(std::chrono::steady_clock::now()-start).count();
                if (frc) {
                    check(elapsed<=1,"FRC pair exceeded one second");
                    slow+=elapsed>.15;
                    if (sample) check(cropped && starts==prepared,"sample FRC switched sessions");
                } else if (apple || i>25) check(elapsed<=.15,"pair exceeded 150 ms during switch");
                if (apple && i==25) {
                    check(cropped,"no picture session after one second");
                    initial=starts.load();
                }
                if (apple && i==41) check(!cropped,"full frame session not in use");
                int w=window ? r.processingWidth:W, outH=window ? r.processingHeight:h;
                if (window) check(w<W && outH<h && r.airPerformanceEnabled,"bounded window");
                int expected=(i>=27 && i<=42) ? 0:bar; // phase .5 selects A
                bool edge=apple ? cropped && expected : rife && !window && i<=25;
                if (planar) check(CVPixelBufferGetPixelFormatType(image)==(ten ? P10:NV),"planar FRC output format");
                measure(image,(expected*outH+h-1)/h,outH,w,edge,rife);
                if (guide) {
                    guidedCrop |= cropped && ll.liveGuidePairs>guidedBefore;
                    measure(group[0].buffer,expected,h,W,edge,false);
                    measure(group[2].buffer,nextBar,h,W,cropped && nextBar,false);
                }
                if (tiles) {
                    PB x=asRGB(a,tx), y=asRGB(b,tx), z=asRGB(image,tx);
                    uint32_t fixed=0,total=0;
                    PB restored=[tiles copyRestoringGenerated:z previous:x current:y staticTiles:&fixed totalTiles:&total];
                    measure(restored ?: z,expected,h,W,edge,rife);
                    if (restored) CVPixelBufferRelease(restored);
                    CVPixelBufferRelease(x); CVPixelBufferRelease(y); CVPixelBufferRelease(z);
                }
                ++measured;
                CVPixelBufferRelease(image);
                CVPixelBufferRelease(a);
                a=b;
            }
        }
        check(measured>0 && (game || measured==count),"missing outputs");
        if (frc) {
            printf("FRC starts during playback=%d slow pairs=%d\n",starts.load()-prepared,slow);
            // One per start on an idle Mac, and up to seven for three starts on a busy one.
            check(slow<=3*(starts.load()-prepared),"too many FRC pairs over 150 ms");
        }
        if (guide) check(guidedCrop,"no motion-guided group at picture size");
        if (apple && !sample) {
            // File LL starts a probe and a separate production session per size.
            int perSize=m=="l" ? 2:1;
            printf("VT starts through first second=%d changes=%d\n",initial,starts.load()-initial);
            check(initial==2 && cropped && starts.load()-initial==2*perSize,"expected one expansion and one shrink");
        }
        [f invalidate];
        [file invalidate];
        [r invalidate];
        [ll invalidate];
        CVPixelBufferRelease(a);
        if (tx) CFRelease(tx);
    }
}

int main() {
    @autoreleasepool {
        alarm(180);
        spRegisterPlanarPixelFormats();
        observeSessions();
        for (auto mode : {"sample","f","f10","fp","fp10","fm","vf","vfq","l","vl","vl720","vlg","r","vr","g","window"}) {
            for (NSString *quality in @[@"fast",@"balanced"]) {
                if ([quality isEqual:@"balanced"] && strcmp(mode,"r") && strcmp(mode,"vr")) continue;
                run(mode,quality);
            }
        }
        puts("Playback bars passed");
    }
}
