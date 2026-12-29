#import "SPGamePredictor.h"
#include <cassert>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <initializer_list>

// Synthetic, nonperiodic scenery. Only the test sees the half-step reference.
static uint8_t luma(int x, int y) {
    auto cell=[](unsigned x, unsigned y) {
        uint32_t a=x*0x85ebca6bu+y*0x9e3779b9u;
        return ((a^(a>>16))*0xc2b2ae35u>>24)&63u;
    };
    x+=128; y+=128;
    return 32+cell(x/4,y/4)+cell(x/9,y/9)+cell(x/31,y/31);
}

static CVPixelBufferRef image(int w, int h, OSType format, int dx, int dy, bool cut=false, bool split=false) {
    CVPixelBufferRef buffer=nullptr;
    CVReturn created=CVPixelBufferCreate(nullptr,w,h,format,(__bridge CFDictionaryRef)@{
        (id)kCVPixelBufferIOSurfacePropertiesKey:@{}, (id)kCVPixelBufferMetalCompatibilityKey:@YES},&buffer);
    assert(created==kCVReturnSuccess && buffer);
    CVPixelBufferLockBaseAddress(buffer,0);
    const bool nv12=CVPixelBufferIsPlanar(buffer);
    for(int y=0;y<h;++y) {
        uint8_t *row=nv12 ? (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(buffer,0)+y*CVPixelBufferGetBytesPerRowOfPlane(buffer,0)
                           : (uint8_t *)CVPixelBufferGetBaseAddress(buffer)+y*CVPixelBufferGetBytesPerRow(buffer);
        for(int x=0;x<w;++x) {
            int motion=split && x>=w/2 ? -dx : dx;
            uint8_t v=cut ? 0 : luma(x+motion,y+dy);
            if (!nv12) ((uint32_t *)row)[x]=0xff000000u | (0x10101u*v);
            else row[x]=format==kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ? 16+(219*v+127)/255 : v;
        }
    }
    if(nv12) {
        memset(CVPixelBufferGetBaseAddressOfPlane(buffer,1),128,CVPixelBufferGetBytesPerRowOfPlane(buffer,1)*h/2);
        CVBufferSetAttachment(buffer,kCVImageBufferYCbCrMatrixKey,kCVImageBufferYCbCrMatrix_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    }
    CVPixelBufferUnlockBaseAddress(buffer,0);
    return buffer;
}

struct Pan {
    int w,h,dx,dy;
    bool split;
    CVPixelBufferRef a,b;
    Pan(int width, int height, OSType format, int x, int y, bool opposing=false)
        : w(width), h(height), dx(x), dy(y), split(opposing),
          a(image(w,h,format,x,y,false,split)), b(image(w,h,format,0,0)) {}
    ~Pan() { CVPixelBufferRelease(a); CVPixelBufferRelease(b); }

    CVPixelBufferRef predict(SPGamePredictor *p) const {
        NSError *error=nil;
        auto out=[p copyPredictionFrom:a current:b error:&error];
        if(error) NSLog(@"%@",error);
        assert(out && !error && p.lastConfidence>0 && p.lastConfidence<=1);
        assert(CVPixelBufferGetWidth(out)==size_t(w) && CVPixelBufferGetHeight(out)==size_t(h));
        assert(CVPixelBufferGetPixelFormatType(out)==kCVPixelFormatType_32BGRA);
        // Full scene displacement, in capture pixels, not the half-step warp.
        if(!split) assert(p.lastSceneMotion.x==dx && p.lastSceneMotion.y==dy);
        assert([p.motionBackend isEqual:@"metal"] || [p.motionBackend isEqual:@"coreml"]);
        return out;
    }

    double measure(CVPixelBufferRef out) const {
        CVPixelBufferLockBaseAddress(out,kCVPixelBufferLock_ReadOnly);
        double hold[2]={}, forecast[2]={};
        unsigned samples[2]={};
        for(int y=32;y<h-32;++y) {
            const auto *row=(const uint8_t *)CVPixelBufferGetBaseAddress(out)+y*CVPixelBufferGetBytesPerRow(out);
            for(int x=32;x<w-32;++x) {
                // No single camera translation can explain both halves.
                // Exclude the newly exposed seam from the matching check.
                if(split && abs(x-w/2)<32) continue;
                const int side=split && x>=w/2;
                const int x0=(int)floor(x-.5*(side ? -dx : dx)), y0=(int)floor(y-.5*dy);
                const int x1=x0+(abs(dx)%2), y1=y0+(abs(dy)%2);
                double truth=.25*(luma(x0,y0)+luma(x0,y1)+luma(x1,y0)+luma(x1,y1));
                hold[side]+=fabs(truth-luma(x,y));
                forecast[side]+=fabs(truth-row[4*x]);
                ++samples[side];
            }
        }
        CVPixelBufferUnlockBaseAddress(out,kCVPixelBufferLock_ReadOnly);
        CVPixelBufferRelease(out);
        for(int i=0;i<(split ? 2 : 1);++i)
            assert(samples[i] && hold[i]>0 && forecast[i]<.6*hold[i]);
        return (forecast[0]+forecast[1])/(samples[0]+samples[1]);
    }
};

// The model loads off the inference queue. A preference, a successful load
// or a fast Metal fallback is not evidence that a frame used Core ML.
static bool compare(SPGamePredictor *p, OSType format, int dx, int dy, bool split=false) {
    Pan scene(1920,1080,format,dx,dy,split);
    p.usesNeuralMotion=NO;
    double baseline=scene.measure(scene.predict(p));
    assert([p.motionBackend isEqual:@"metal"]);
    p.usesNeuralMotion=YES;
    bool used=false;
    double mae=-1;
    for(int i=0;i<150;++i) @autoreleasepool {
        auto out=scene.predict(p);
        used=[p.motionBackend isEqual:@"coreml"];
        if(used || i==149) { mae=scene.measure(out); break; }
        CVPixelBufferRelease(out);
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:.02]];
    }
    printf("1080p %c%c%c%c %s %d,%d Metal MAE %.3f, %s MAE %.3f\n",
           format>>24,format>>16,format>>8,format,split?"opposing pans":"pan",
           dx,dy,baseline,used?"Core ML":"Metal fallback",mae);
    fflush(stdout);
    assert(mae<=baseline+1);
    auto cut=image(scene.w,scene.h,format,0,0,true);
    NSError *error=nil;
    auto held=[p copyPredictionFrom:scene.b current:cut error:&error];
    assert(!held && !error && p.lastConfidence==0);
    assert(p.lastSceneMotion.x==0 && p.lastSceneMotion.y==0);
    CVPixelBufferRelease(cut);
    return used;
}

static void metalOnly(SPGamePredictor *p, int w, int h) {
    Pan scene(w,h,kCVPixelFormatType_32BGRA,4,0);
    scene.measure(scene.predict(p));
    assert([p.motionBackend isEqual:@"metal"]);
}

static void testBudgetRecovery(SPGamePredictor *p) {
    Pan scene(1920,1080,kCVPixelFormatType_32BGRA,4,0);
    auto check=[&](NSString *backend) {
        CVPixelBufferRelease(scene.predict(p));
        assert([p.motionBackend isEqual:backend]);
    };
    // The quality samples above may already have consumed part of the
    // eight-search window or increased the retry interval. Establish the
    // initial state with measured on-time Core ML results, including warp.
    int onTime=0;
    for(int i=0;i<160 && onTime<8;++i) @autoreleasepool {
        CVPixelBufferRelease(scene.predict(p));
        const bool neural=[p.motionBackend isEqual:@"coreml"];
        onTime=neural && p.lastMilliseconds<=p.motionBudgetMilliseconds ? onTime+1 : 0;
        if(!neural) [NSThread sleepForTimeInterval:.05];
    }
    assert(onTime==8);
    p.motionBudgetMilliseconds=.001;
    for(int i=0;i<3;++i) check(@"coreml");
    p.motionBudgetMilliseconds=50;
    check(@"metal");
    [NSThread sleepForTimeInterval:2.1];
    check(@"coreml");
    puts("Three over-budget searches, Metal fallback and Core ML recovery passed");
}

int main(int argc, char **argv) { @autoreleasepool {
    const bool missing=argc>1 && strcmp(argv[1],"--missing")==0;
    const bool required=argc>1 && strcmp(argv[1],"--require-coreml")==0;
    bool bundled=[[NSBundle bundleForClass:SPGamePredictor.class] URLForResource:@"ODFGameMotion" withExtension:@"mlmodelc"]!=nil;
    assert(bundled!=missing);
    NSError *error=nil;
    auto p=[[SPGamePredictor alloc] initWithDevice:MTLCreateSystemDefaultDevice() error:&error];
    if(!p) { NSLog(@"%@",error); return 1; }
    p.motionBudgetMilliseconds=50; // Isolate quality checks from pacing.
    p.usesNeuralMotion=YES;
    if(missing) {
        metalOnly(p,1920,1080);
        puts("Missing motion model: Metal fallback passed");
        return 0;
    }
    p.usesNeuralMotion=NO;
    metalOnly(p,1920,1080);
    // Include the dense/wide boundary, sub-grid refinement, and the
    // outermost search sample. Assert actual motion as well as image error.
    const int movements[][2]={{33,0},{-35,12},{42,6},{-48,3},{60,-19},{0,56},
                              {64,32},{-60,-42},{58,18},{-45,9},{0,-39},{-56,52}};
    for (OSType format : {kCVPixelFormatType_32BGRA, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange}) {
        for (auto [dx,dy] : movements) {
            Pan scene(640,360,format,dx,dy);
            double mae=scene.measure(scene.predict(p));
            printf("Wide camera pan %d,%d MAE %.3f\n",dx,dy,mae);
            assert(mae<6);
        }
    }
    int coreML=0;
    for(OSType format : {kCVPixelFormatType_32BGRA, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                          kCVPixelFormatType_420YpCbCr8BiPlanarFullRange}) {
        coreML+=compare(p,format,4,0);
        coreML+=compare(p,format,-27,7);
    }
    coreML+=compare(p,kCVPixelFormatType_32BGRA,8,0,true);
    metalOnly(p,2050,1080);
    metalOnly(p,1920,1154);
    if(coreML==7) testBudgetRecovery(p);
    p.usesNeuralMotion=NO;
    metalOnly(p,1920,1080);
    printf("Core ML motion results: %d/7 (not a hardware execution trace)\n",coreML);
    if(coreML!=7) {
        fprintf(stderr,"%s: incomplete Core ML coverage; Metal fallback exercised\n",required?"FAIL":"SKIP");
        return required ? 1 : 0;
    }
    puts("Game motion model and fallback tests passed");
    return 0;
} }
