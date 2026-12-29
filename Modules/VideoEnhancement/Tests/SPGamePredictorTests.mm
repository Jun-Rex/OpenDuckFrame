#import "SPGamePredictor.h"
#include <algorithm>
#include <cassert>
#include <cmath>
#include <vector>

// The ground truth is sampled independently at t=+0.5. It is never an
// input to the predictor. Fixed strokes intersect the moving texture.
static bool hud(int x, int y, int w, int h) {
    return (abs(x-w/2)<2 && abs(y-h/2)<22) || (abs(y-h/2)<2 && abs(x-w/2)<22) ||
           (x>16 && x<140 && y>=28 && y<=33);
}

static uint8_t sample(double x, double y) {
    return (uint8_t)lround(128 + 41*sin(.19*x + .12*y) + 42*cos(.29*y - .13*x)
                              + 19*sin(.79*x + .05*y) + 11*cos(.47*y + .23*x));
}

static CVPixelBufferRef frame(OSType format,int w,int h,double dx,double dy,bool cut=false) {
    CVPixelBufferRef b = NULL;
    CVPixelBufferCreate(NULL,w,h,format,(__bridge CFDictionaryRef)@{
        (id)kCVPixelBufferIOSurfacePropertiesKey:@{}, (id)kCVPixelBufferMetalCompatibilityKey:@YES},&b);
    assert(b);
    bool nv12 = CVPixelBufferIsPlanar(b);
    CVPixelBufferLockBaseAddress(b,0);
    for (int y=0; y<h; ++y) {
        auto *row = nv12 ? (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(b,0)+y*CVPixelBufferGetBytesPerRowOfPlane(b,0)
                         : (uint8_t *)CVPixelBufferGetBaseAddress(b)+y*CVPixelBufferGetBytesPerRow(b);
        for (int x=0; x<w; ++x) {
            uint8_t v = cut ? uint8_t((x*137+y*31+x*y*17)&255) : hud(x,y,w,h) ? 255 : sample(x-dx,y-dy);
            if (!nv12) ((uint32_t *)row)[x] = 0xff000000u | (0x10101u*v);
            else row[x] = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ? 16+(219*v+127)/255 : v;
        }
    }
    if (nv12) {
        memset(CVPixelBufferGetBaseAddressOfPlane(b,1),128,CVPixelBufferGetBytesPerRowOfPlane(b,1)*h/2);
        CVBufferSetAttachment(b,kCVImageBufferYCbCrMatrixKey,kCVImageBufferYCbCrMatrix_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    }
    CVPixelBufferUnlockBaseAddress(b,0);
    CVBufferSetAttachment(b,kCVImageBufferColorPrimariesKey,kCVImageBufferColorPrimaries_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    return b;
}

static void test(SPGamePredictor *predictor,OSType format,int w,int h,int dx,int dy, int multiplier=2) {
    CVPixelBufferRef a = frame(format,w,h,-dx,-dy), b = frame(format,w,h,0,0);
    NSError *error = nil;
    double phase = 1.0 / multiplier;
    auto *out = multiplier == 2 ? [predictor copyPredictionFrom:a current:b error:&error]
        : [predictor copyPredictionFrom:a current:b phase:phase mouseDeltaX:0 mouseDeltaY:0 error:&error];
    if (!out) NSLog(@"Unexpected hold: %@",error);
    assert(out && !error && predictor.lastConfidence>0 && predictor.lastConfidence<=1);
    assert(CVPixelBufferGetPixelFormatType(out) == kCVPixelFormatType_32BGRA);
    assert(CVPixelBufferGetWidth(out) == size_t(w) && CVPixelBufferGetHeight(out) == size_t(h));
    assert(CVBufferHasAttachment(out,kCVImageBufferColorPrimariesKey));
    assert(!CVBufferHasAttachment(out,kCVImageBufferYCbCrMatrixKey));
    double hold=0, predicted=0;
    unsigned samples=0, fixed=0;
    CVPixelBufferLockBaseAddress(out,kCVPixelBufferLock_ReadOnly);
    for (int y=12; y<h-12; ++y) {
        auto *row = (uint8_t *)CVPixelBufferGetBaseAddress(out)+y*CVPixelBufferGetBytesPerRow(out);
        for (int x=12; x<w-12; ++x) {
            if (hud(x,y,w,h)) {
                assert(((uint32_t *)row)[x]==0xffffffff);
                ++fixed; continue;
            }
            int gt = sample(x-phase*dx,y-phase*dy);
            hold += abs(gt-sample(x,y));
            predicted += abs(gt-row[4*x]);
            ++samples;
        }
    }
    CVPixelBufferUnlockBaseAddress(out,kCVPixelBufferLock_ReadOnly);
    CVPixelBufferRelease(out);
    printf("%dx%d %c%c%c%c pan %d,%d pixels: held MAE %.3f predicted MAE %.3f fixed HUD %u gain %.3f\n",
           w,h,format>>24,format>>16,format>>8,format,dx,dy,hold/samples,predicted/samples,fixed,predictor.lastConfidence);
    fflush(stdout);
    assert(fixed && predicted < .6*hold);
    if (multiplier > 2) {
        // Reusing a midpoint would pass pointer and size checks.
        assert(predicted < .20*hold);
        for (double bad : {0., -phase, 1., double(NAN), double(INFINITY)}) {
            assert(![predictor copyPredictionFrom:a current:b phase:bad mouseDeltaX:0 mouseDeltaY:0 error:&error]);
            assert(!error && predictor.lastConfidence == 0 && predictor.lastSceneMotion.x == 0);
        }
    }
    if (w==1920) {
        std::vector<double> times;
        for (int n=0; n<34; ++n) {
            @autoreleasepool {
                auto *f = [predictor copyPredictionFrom:a current:b error:&error];
                assert(f && !error); CVPixelBufferRelease(f);
                if(n>=4) times.push_back(predictor.lastMilliseconds);
            }
        }
        std::sort(times.begin(),times.end());
        printf("30 warmed pairs; prediction time median %.3f ms P95 %.3f ms (processing only)\n",times[14],times[28]);
    }
    assert(![predictor copyPredictionFrom:b current:b error:&error] && !error && predictor.lastConfidence==0);
    CVPixelBufferRef cut = frame(format,w,h,0,0,true);
    assert(![predictor copyPredictionFrom:b current:cut error:&error] && !error);
    CVPixelBufferRelease(cut);
    CVPixelBufferRef other = frame(format,w-2,h,0,0);
    assert(![predictor copyPredictionFrom:b current:other error:&error]);
    CVPixelBufferRelease(other);
    CVBufferSetAttachment(a,kCVImageBufferColorPrimariesKey,kCVImageBufferColorPrimaries_ITU_R_2020,kCVAttachmentMode_ShouldPropagate);
    assert(![predictor copyPredictionFrom:a current:b error:&error] && !error);
    CVPixelBufferRelease(a); CVPixelBufferRelease(b);
}

// A small patch of moving scenery was hidden in the previous picture.
// Only the surrounding motion can explain how its newly visible pixels move.
static void testDisocclusion(SPGamePredictor *predictor) {
    constexpr int w=320,h=192,dx=8,dy=-4;
    auto a=frame(kCVPixelFormatType_32BGRA,w,h,-dx,-dy);
    auto b=frame(kCVPixelFormatType_32BGRA,w,h,0,0);
    CVPixelBufferLockBaseAddress(a,0);
    for (int y=80-dy; y<96-dy; ++y) {
        auto *row=(uint8_t *)CVPixelBufferGetBaseAddress(a)+y*CVPixelBufferGetBytesPerRow(a);
        for (int x=80-dx; x<96-dx; ++x)
            ((uint32_t *)row)[x]=0xff000000u;
    }
    CVPixelBufferUnlockBaseAddress(a,0);
    NSError *error=nil;
    auto out=[predictor copyPredictionFrom:a current:b error:&error];
    assert(out && !error);
    double hold=0, predicted=0;
    CVPixelBufferLockBaseAddress(out,kCVPixelBufferLock_ReadOnly);
    for (int y=80; y<96; ++y) {
        auto *row=(uint8_t *)CVPixelBufferGetBaseAddress(out)+y*CVPixelBufferGetBytesPerRow(out);
        for (int x=80; x<96; ++x) {
            int gt=sample(x-.5*dx,y-.5*dy);
            hold+=abs(gt-sample(x,y));
            predicted+=abs(gt-row[4*x]);
        }
    }
    CVPixelBufferUnlockBaseAddress(out,kCVPixelBufferLock_ReadOnly);
    printf("Disocclusion 16x16: held MAE %.3f predicted MAE %.3f\n",hold/256,predicted/256);
    fflush(stdout);
    assert(predicted<.25*hold);
    CVPixelBufferRelease(out);
    CVPixelBufferRelease(a);
    CVPixelBufferRelease(b);
}

// A hint is a prediction of the total half-step displacement. It should
// correct acceleration, leave steady motion alone, and never invent a turn.
static void testMouseHint(SPGamePredictor *predictor) {
    constexpr int w=640,h=360;
    auto a=frame(kCVPixelFormatType_32BGRA,w,h,-8,0);
    auto b=frame(kCVPixelFormatType_32BGRA,w,h,0,0);
    auto evaluate = [&](double hintX, double hintY, bool corrected) {
        NSError *error = nil;
        auto result=[predictor copyPredictionFrom:a current:b mouseDeltaX:hintX mouseDeltaY:hintY error:&error];
        assert(result && !error && predictor.lastMouseCompensated == corrected);
        double total=0;
        CVPixelBufferLockBaseAddress(result,kCVPixelBufferLock_ReadOnly);
        for (int y=16; y<h-16; ++y) {
            auto *row=(uint8_t *)CVPixelBufferGetBaseAddress(result)+y*CVPixelBufferGetBytesPerRow(result);
            for (int x=16; x<w-16; ++x) {
                if (hud(x,y,w,h)) assert(((uint32_t *)row)[x]==0xffffffff);
                else total+=abs(sample(x-6,y)-row[4*x]);
            }
        }
        CVPixelBufferUnlockBaseAddress(result,kCVPixelBufferLock_ReadOnly);
        CVPixelBufferRelease(result);
        return total/((w-32)*(h-32));
    };
    double baseline = evaluate(0,0,false);
    assert(evaluate(4,0,false)==baseline);
    assert(evaluate(-6,0,false)==baseline);
    assert(evaluate(0,6,false)==baseline);
    assert(evaluate(500,0,false)==baseline);
    assert(evaluate(NAN,0,false)==baseline);
    double assisted = evaluate(6,0,true);
    printf("Accelerating pan 8px, next half-step 6px: MAE %.3f, mouse-assisted %.3f\n",baseline,assisted);
    assert(assisted < .6*baseline);
    NSError *error = nil;
    assert(![predictor copyPredictionFrom:b current:b mouseDeltaX:6 mouseDeltaY:0 error:&error]);
    assert(!error && !predictor.lastMouseCompensated);
    CVPixelBufferRelease(a);
    CVPixelBufferRelease(b);
}

// Transparent screen-space strokes and a changing digit over scrolling
// scenery. Keep the latest digit when the camera pushes past a menu change.
static int overlay(int x, int y, int w, int h, bool old, int &part) {
    int dx=x-w/2, dy=y-h/2;
    if ((abs(dx)<=1 && abs(dy)<=17) || (abs(dy)<=1 && abs(dx)<=17)) {
        part=1; return 247;
    }
    int u=x-65,v=y-64;
    if (u*u+v*v<44*44) {
        part=2;
        return u*u+v*v>=41*41 || abs(v*2-u-3)<3 || abs(u+9)<=1 ? 238 : 27;
    }
    int a=x-165,b=y-36;
    if (a>=0 && a<54 && b>=0 && b<24 &&
        (a%18<3 || a%18>=12 || b<3 || b>=21 || (b>=10 && b<13 && (a<36 || !old)))) {
        part=3;
        return 240;
    }
    part=0; return 0;
}

static void testOverlay(SPGamePredictor *predictor, OSType format, int dx, int dy) {
    constexpr int w=640,h=360;
    const bool nv12=format!=kCVPixelFormatType_32BGRA;
    auto tone = [&](int x,int y,double t,int &part) -> int {
        int scene=sample(x-t*dx,y-t*dy);
        int ink=overlay(x,y,w,h,t<0,part);
        return part ? (3*ink+scene+2)/4 : scene;
    };
    auto make = [&](double t){
        auto b=frame(format,w,h,0,0);
        CVPixelBufferLockBaseAddress(b,0);
        for(int y=0;y<h;++y) {
            auto *row = nv12 ? (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(b,0)+y*CVPixelBufferGetBytesPerRowOfPlane(b,0)
                             : (uint8_t *)CVPixelBufferGetBaseAddress(b)+y*CVPixelBufferGetBytesPerRow(b);
            for(int x=0;x<w;++x) {
                int part=0, v=tone(x,y,t,part);
                if (!nv12) ((uint32_t *)row)[x]=0xff000000u | (0x10101u*v);
                else row[x]=16+(219*v+127)/255;
            }
        }
        CVPixelBufferUnlockBaseAddress(b,0);
        return b;
    };
    auto a=make(-1),b=make(0);
    NSError *error=nil;
    auto out=[predictor copyPredictionFrom:a current:b error:&error];
    assert(out && !error);
    double held[5]={}, predicted[5]={};
    unsigned count[5]={};
    CVPixelBufferLockBaseAddress(out,kCVPixelBufferLock_ReadOnly);
    for(int y=12;y<h-12;++y) {
        auto *row=(uint8_t *)CVPixelBufferGetBaseAddress(out)+y*CVPixelBufferGetBytesPerRow(out);
        for(int x=12;x<w-12;++x) {
            int part=0, unused=0;
            const int gt=tone(x,y,.5,part);
            overlay(x-dx/2,y-dy/2,w,h,false,unused);
            if (!part && unused) part=4; // a displaced copy of the overlay would land here
            ++count[part];
            held[part]+=abs(tone(x,y,0,unused)-gt);
            predicted[part]+=abs(int(row[4*x])-gt);
        }
    }
    CVPixelBufferUnlockBaseAddress(out,kCVPixelBufferLock_ReadOnly);
    const char *names[]={"scenery","reticle","minimap","digits","trailing edge"};
    // Keep the scenery moving. HUD error is measured against the actual
    // blended future, so holding the current overlay still has a cost.
    const double limit[]={.2,1.7,1.8,2.1,1.2};
    for(int i=0;i<5;++i) {
        assert(count[i] && held[i]>0);
        printf("Overlay %d,%d %s (%u): hold %.3f predicted %.3f\n",
               dx,dy,names[i],count[i],held[i]/count[i],predicted[i]/count[i]);
        fflush(stdout);
        assert(predicted[i]<limit[i]*held[i]);
    }
    CVPixelBufferRelease(out); CVPixelBufferRelease(a); CVPixelBufferRelease(b);
}

// Fast camera pan across an independently moving foreground. Sample
// a held-out half-step for both sides of a crossing, varying tile phase.
static void testCrossing(SPGamePredictor *predictor, bool textured) {
    constexpr int w=480, h=240;
    double error=0, held=0, entering=0;
    unsigned count=0, edge=0;
    for (int i=0; i<6; ++i) {
        int x0=180+(i*7)%16, y0=74+(i*13)%16;
        int width=i<4 ? 97 : 39, height=i<4 ? 80 : 112;
        auto inside = [&](int x, int y, double t) {
            return x>=x0+8*t && x<x0+8*t+width && y>=y0-4*t && y<y0-4*t+height;
        };
        auto value = [&](int x, int y, double t) -> int {
            if (!inside(x,y,t)) return sample(x+24*t,y-8*t);
            return textured ? sample(y-y0+4*t,x-x0-8*t) : 210;
        };
        auto make = [&](double t) {
            auto b=frame(kCVPixelFormatType_32BGRA,w,h,0,0);
            CVPixelBufferLockBaseAddress(b,0);
            for (int y=0; y<h; ++y) {
                auto *row=(uint8_t *)CVPixelBufferGetBaseAddress(b)+y*CVPixelBufferGetBytesPerRow(b);
                for (int x=0; x<w; ++x) ((uint32_t *)row)[x]=0xff000000u | value(x,y,t)*0x10101u;
            }
            CVPixelBufferUnlockBaseAddress(b,0);
            return b;
        };
        auto a=make(-1), b=make(0);
        NSError *failure=nil;
        auto next=[predictor copyPredictionFrom:a current:b error:&failure];
        assert(next && !failure);
        CVPixelBufferLockBaseAddress(next,kCVPixelBufferLock_ReadOnly);
        for (int y=y0-22; y<y0+height+22; ++y) {
            auto *row=(uint8_t *)CVPixelBufferGetBaseAddress(next)+y*CVPixelBufferGetBytesPerRow(next);
            for (int x=x0-22; x<x0+width+22; ++x) {
                int truth=value(x,y,.5), delta=abs(truth-row[4*x]);
                ++count;
                error+=delta;
                held+=abs(truth-value(x,y,0));
                if (inside(x,y,.5) && !inside(x,y,0)) { ++edge; entering+=delta; }
            }
        }
        CVPixelBufferUnlockBaseAddress(next,kCVPixelBufferLock_ReadOnly);
        CVPixelBufferRelease(next); CVPixelBufferRelease(a); CVPixelBufferRelease(b);
    }
    printf("Crossing %s: hold %.3f predicted %.3f entering %.3f\n",
           textured ? "texture" : "solid",held/count,error/count,entering/edge);
    fflush(stdout);
    assert(error < .65*held);
    assert(entering/edge < 36.);
}

// The colored strip moves with the textured background but has
// constant luma. The block on its left is a fixed HUD of the same
// brightness. Compare the red or blue channel to the actual future position.
static void testIsoluminantPan(SPGamePredictor *predictor, OSType format, bool left, int dx, int rate,
                               bool red, bool sd) {
    const int w=640, h=360;
    const bool limited = format==kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    auto stripe=[](int x) { return 128 + int(std::round(37*std::sin(x*.47)+12*std::cos(x*.19))); };
    auto input=[&](int at) {
        auto b=frame(format,w,h,at,0);
        if (sd) CVBufferSetAttachment(b,kCVImageBufferYCbCrMatrixKey,
            kCVImageBufferYCbCrMatrix_ITU_R_601_4,kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(b,kCVImageBufferChromaLocationTopFieldKey,
            left ? kCVImageBufferChromaLocation_Left : kCVImageBufferChromaLocation_Center,
            kCVAttachmentMode_ShouldPropagate);
        assert(!CVPixelBufferLockBaseAddress(b,0));
        auto plane=[&](int p,int y) {
            return static_cast<uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(b,p))+
                y*CVPixelBufferGetBytesPerRowOfPlane(b,p);
        };
        for (int y=80;y<144;++y) {
            memset(plane(0,y),128,w);
            if (y&1) continue;
            for (int x=0;x<w;x+=2)
                plane(1,y/2)[x+red]=(x>=48 && x<128) ? stripe(x/2+83) : stripe((x-at)/2);
        }
        CVPixelBufferUnlockBaseAddress(b,0);
        return b;
    };
    auto a=input(-dx), b=input(0);
    NSError *error=nil;
    auto output=[predictor copyPredictionFrom:a current:b phase:1./rate mouseDeltaX:0 mouseDeltaY:0 error:&error];
    assert(output && !error && std::abs(predictor.lastSceneMotion.x-dx)<.1);
    assert(!CVPixelBufferLockBaseAddress(output,kCVPixelBufferLock_ReadOnly));
    const auto row=static_cast<const uint8_t *>(CVPixelBufferGetBaseAddress(output))+
        110*CVPixelBufferGetBytesPerRow(output);
    auto channel=[&](int x,int shift) {
        double p=(x+.5+(left?.5:0)-shift)*.5-.5;
        int i=int(std::floor(p));
        double u=stripe(i)+(p-i)*(stripe(i+1)-stripe(i));
        double luma=limited ? (128.-16)/219 : 128./255;
        double gain=red ? (sd ? 1.402 : 1.5748) : (sd ? 1.772 : 1.8556);
        return int(std::lround(255*(luma+gain*(u-128)/(limited?224:255))));
    };
    double hold=0, predicted=0;
    int hudError=0;
    for (int x=176;x<608;++x) {
        hold+=std::abs(channel(x,dx/rate)-channel(x,0));
        predicted+=std::abs(channel(x,dx/rate)-row[x*4+(red?2:0)]);
    }
    for (int x=52;x<124;++x) hudError=std::max(hudError,std::abs(channel(x,-166)-row[x*4+(red?2:0)]));
    CVPixelBufferUnlockBaseAddress(output,kCVPixelBufferLock_ReadOnly);
    for (auto p:{a,b,output}) CVPixelBufferRelease(p);
    std::printf("Same luma, %u %s %d left=%d move=%d %dx hold %.3f predicted %.3f HUD max %d\n",
               format,red?"Cr":"Cb",sd?601:709,left,dx,rate,hold/432,predicted/432,hudError);
    fflush(stdout);
    assert(hold>432*10 && predicted<hold*.15 && hudError<=1);
}

int main() { @autoreleasepool {
    NSError *error=nil;
    auto *predictor = [[SPGamePredictor alloc] initWithDevice:MTLCreateSystemDefaultDevice() error:&error];
    if(!predictor) { NSLog(@"%@",error); return 1; }
    test(predictor,kCVPixelFormatType_32BGRA,1920,1080,4,0);
    test(predictor,kCVPixelFormatType_32BGRA,637,353,-7,3);
    test(predictor,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,640,364,8,-4);
    test(predictor,kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,640,364,-4,-8);
    test(predictor,kCVPixelFormatType_32BGRA,640,360,12,-12,3);
    test(predictor,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,640,360,-12,12,4);
    for (auto format:{kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,kCVPixelFormatType_420YpCbCr8BiPlanarFullRange})
        for (int rate:{2,3,4}) for (bool left:{false,true})
            for (bool red:{false,true}) for (bool sd:{false,true})
                testIsoluminantPan(predictor,format,left,left ? -12 : 12,rate,red,sd);
    testDisocclusion(predictor);
    testCrossing(predictor,false);
    testCrossing(predictor,true);
    test(predictor,kCVPixelFormatType_32BGRA,640,360,27,-7);
    test(predictor,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,640,360,-24,4);
    test(predictor,kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,640,360,-5,29);
    testMouseHint(predictor);
    testOverlay(predictor,kCVPixelFormatType_32BGRA,12,-4);
    testOverlay(predictor,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,-24,8);
    testOverlay(predictor,kCVPixelFormatType_32BGRA,7,3);
    printf("Game prediction GPU tests passed\n");
} }
