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

static void test(SPGamePredictor *predictor,OSType format,int w,int h,int dx,int dy) {
    CVPixelBufferRef a = frame(format,w,h,-dx,-dy), b = frame(format,w,h,0,0);
    NSError *error = nil;
    auto *out = [predictor copyPredictionFrom:a current:b error:&error];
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
            int gt = sample(x-.5*dx,y-.5*dy);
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

int main() { @autoreleasepool {
    NSError *error=nil;
    auto *predictor = [[SPGamePredictor alloc] initWithDevice:MTLCreateSystemDefaultDevice() error:&error];
    if(!predictor) { NSLog(@"%@",error); return 1; }
    test(predictor,kCVPixelFormatType_32BGRA,1920,1080,4,0);
    test(predictor,kCVPixelFormatType_32BGRA,637,353,-7,3);
    test(predictor,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,640,364,8,-4);
    test(predictor,kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,640,364,-4,-8);
    testDisocclusion(predictor);
    printf("Game prediction GPU tests passed\n");
} }
