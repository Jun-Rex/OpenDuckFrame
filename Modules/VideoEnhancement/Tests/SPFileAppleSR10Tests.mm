#import "SPFileAppleSRScaler.h"
#import "SPFileLowLatencyEngine.h"
#include "SPFilePrecision.hpp"
#include <cstdlib>
#include <cstdio>

static void require(bool ok,const char *what) {
    if (!ok) { fprintf(stderr,"FAIL %s\n",what); exit(1); }
}

static CVPixelBufferRef ramp(int w,int h,OSType format,bool plain=false) {
    SPFileOutputPool pool;
    CVPixelBufferRef b = nullptr;
    if (plain) CVPixelBufferCreate(nullptr,w,h,format,nullptr,&b);
    else b = pool.createRaw(format,w,h);
    require(b && CVPixelBufferLockBaseAddress(b,0)==noErr,"allocate ramp");
    CVBufferSetAttachment(b,kCVImageBufferColorPrimariesKey,kCVImageBufferColorPrimaries_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(b,kCVImageBufferYCbCrMatrixKey,kCVImageBufferYCbCrMatrix_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(b,kCVImageBufferTransferFunctionKey,kCVImageBufferTransferFunction_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(b,kCVImageBufferChromaLocationTopFieldKey,kCVImageBufferChromaLocation_Left,kCVAttachmentMode_ShouldNotPropagate);
    for (int p=0;p<2;++p) {
        auto *row=static_cast<uint16_t *>(CVPixelBufferGetBaseAddressOfPlane(b,p));
        for (int y=0;y<h>>p;++y) {
            for (int x=0;x<w;++x) {
                const int step=x*16/w;
                row[x]=(p ? (x%2 ? 528-step : 496+step) : (y<h/2 ? 72+step : 480+step))<<6;
            }
            row+=CVPixelBufferGetBytesPerRowOfPlane(b,p)/2;
        }
    }
    CVPixelBufferUnlockBaseAddress(b,0);
    return b;
}

// Mirror the renderer, including its conversion for older 8-bit adapters.
static CVPixelBufferRef scale(SPFileAppleSRScaler *sr,CVPixelBufferRef b,bool reject=false) {
    static sp::FileSDRInput adapter;
    auto input=sr.acceptsNativeFile10Bit ? CVPixelBufferRetain(b) : adapter.copy(b);
    require(input,"prepare scale input");
    __block CVPixelBufferRef result=nullptr;
    __block BOOL failed=NO;
    dispatch_semaphore_t done=dispatch_semaphore_create(0);
    static int64_t pts=0;
    bool ok=[sr submit:input ptsUs:(pts+=20000) completion:^(CVPixelBufferRef out,NSError *error) {
        result=out; failed=error!=nil;
        dispatch_semaphore_signal(done);
    }];
    CVPixelBufferRelease(input);
    require(ok && !dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,20*NSEC_PER_SEC)),"submit");
    require(reject ? (failed&&!result) : (!failed&&result),"callback");
    return result;
}

static void check(CVPixelBufferRef b,OSType format,int width,int height) {
    require(sp::FileSDRInput::accepts10Bit(b) && CVPixelBufferGetPixelFormatType(b)==format,"SDR P010 output and tags");
    require(CVPixelBufferGetWidth(b)==size_t(width) && CVPixelBufferGetHeight(b)==size_t(height),"output geometry");
    CVAttachmentMode mode;
    auto tag=CVBufferCopyAttachment(b,kCVImageBufferChromaLocationTopFieldKey,&mode);
    require(tag && CFEqual(tag,kCVImageBufferChromaLocation_Left) && mode==kCVAttachmentMode_ShouldNotPropagate,"chroma siting");
    CFRelease(tag);
    require(CVPixelBufferLockBaseAddress(b,kCVPixelBufferLock_ReadOnly)==noErr,"lock output");
    for (int p=0;p<2;++p) {
        auto *plane=static_cast<uint16_t *>(CVPixelBufferGetBaseAddressOfPlane(b,p));
        for (int y : {height/4,3*height/4}) {
            auto *row=plane+(y>>p)*CVPixelBufferGetBytesPerRowOfPlane(b,p)/2;
            for (int step=0;step<16;++step) {
                int x=(2*step+1)*width/32;
                require(row[x]==(p?496+step:(y<height/2?72:480)+step)<<6,"16 adjacent luma and Cb codes");
                if (p) require(row[x+1]==(528-step)<<6,"16 adjacent Cr codes");
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(b,kCVPixelBufferLock_ReadOnly);
}

static CVPixelBufferRef midpoint(CVPixelBufferRef b) {
    sp::FileSDRInput converter;
    auto nv12=converter.copy(b);
    auto provider=[[SPFileLowLatencyEngine alloc] initWithSourceFPS:25 pictures:2];
    dispatch_semaphore_t done=dispatch_semaphore_create(0);
    __block BOOL ready=NO;
    [provider prepareWithSample:nv12 completion:^(BOOL ok,NSString *) {ready=ok; dispatch_semaphore_signal(done);}];
    require(!dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,20*NSEC_PER_SEC)) && ready,"prepare interpolation");
    __block CVPixelBufferRef frame=nullptr;
    bool ok=[provider submitPrevious:nv12 current:nv12 previousPTSUs:0 currentPTSUs:40000 phases:@[@0.5] token:1
        completion:^(uint64_t, NSArray<SPOwnedPixelBuffer *> *images, double, NSError *error) {
            if (!error && images.count==1) frame=CVPixelBufferRetain(images[0].buffer);
            dispatch_semaphore_signal(done);
        }];
    require(ok && !dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,20*NSEC_PER_SEC)) && frame,"interpolation");
    [provider invalidate];
    auto out=sp::FilePrecision().copyAtPhase(b,b,frame,.5);
    CVPixelBufferRelease(frame); CVPixelBufferRelease(nv12);
    require(out,"midpoint precision");
    return out;
}

// On a fine pattern the residual pass must preserve Apple's response,
// rather than quietly substituting a different scaler. Equal low bits give
// an exact independent reference at every fractional sampling location.
static void texture(SPFileAppleSRScaler *sr,CVPixelBufferRef source) {
    require(CVPixelBufferLockBaseAddress(source,0)==noErr,"map texture");
    auto *row=static_cast<uint16_t *>(CVPixelBufferGetBaseAddressOfPlane(source,0));
    for (int y=0;y<720;++y) {
        for (int x=0;x<1280;++x) row[x]=((x&1)?646:350)<<6;
        row+=CVPixelBufferGetBytesPerRowOfPlane(source,0)/2;
    }
    CVPixelBufferUnlockBaseAddress(source,0);
    sp::FileSDRInput converter;
    auto adapted=converter.copy(source);
    require(adapted,"working image");
    auto reference=scale(sr,adapted);
    auto output=scale(sr,source);
    require(sp::FileSDRInput::accepts10Bit(output),"texture format");
    require(CVPixelBufferLockBaseAddress(output,kCVPixelBufferLock_ReadOnly)==noErr,"map output");
    require(CVPixelBufferLockBaseAddress(reference,kCVPixelBufferLock_ReadOnly)==noErr,"map reference");
    for (int y : {120,540,900}) {
        auto *actual=static_cast<const uint16_t *>(CVPixelBufferGetBaseAddressOfPlane(output,0))
                     + y*CVPixelBufferGetBytesPerRowOfPlane(output,0)/2;
        auto *model=static_cast<const uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(reference,0))
                    + y*CVPixelBufferGetBytesPerRowOfPlane(reference,0);
        for (int x=32;x<1888;++x)
            require(actual[x]==((model[x]<<2)+2)<<6,"Apple texture and two low bits");
    }
    CVPixelBufferUnlockBaseAddress(reference,kCVPixelBufferLock_ReadOnly);
    CVPixelBufferUnlockBaseAddress(output,kCVPixelBufferLock_ReadOnly);
    CVPixelBufferRelease(output);
    CVPixelBufferRelease(reference);
    CVPixelBufferRelease(adapted);
}

int main() { @autoreleasepool {
    auto sr=[[SPFileAppleSRScaler alloc] initWithSourceWidth:1280 sourceHeight:720 outputWidth:1920 outputHeight:1080 error:nil];
    require(sr,"prepare SR");
    for (OSType format : {kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,kCVPixelFormatType_420YpCbCr10BiPlanarFullRange}) {
        auto source=ramp(1280,720,format);
        auto out=scale(sr,source);
        check(out,format,1920,1080);
        auto mid=midpoint(source);
        auto enlarged=scale(sr,mid);
        check(enlarged,format,1920,1080);
        CVPixelBufferRelease(mid); CVPixelBufferRelease(enlarged);
        // A two-dimensional ramp detects transposed or flipped sampling taps.
        require(CVPixelBufferLockBaseAddress(source,0)==noErr,"map ramp");
        auto *row=static_cast<uint16_t *>(CVPixelBufferGetBaseAddressOfPlane(source,0));
        for (int y=0;y<720;++y) {
            for (int x=0;x<1280;++x) row[x]=(64+((x+2*y)%800))<<6;
            row+=CVPixelBufferGetBytesPerRowOfPlane(source,0)/2;
        }
        CVPixelBufferUnlockBaseAddress(source,0);
        auto linear=scale(sr,source);
        require(CVPixelBufferLockBaseAddress(linear,kCVPixelBufferLock_ReadOnly)==noErr,"read ramp");
        auto *base=static_cast<const uint16_t *>(CVPixelBufferGetBaseAddressOfPlane(linear,0));
        for (int y=4;y<200;y+=7) for (int x=4;x<500;x+=7) {
            const int expected=64+(2*x+4*y)/3;
            const int code=base[y*CVPixelBufferGetBytesPerRowOfPlane(linear,0)/2+x]>>6;
            require(std::abs(code*6-(expected*6+((2*x+4*y)%3)*2-3))<=3,"bilinear ramp");
        }
        CVPixelBufferUnlockBaseAddress(linear,kCVPixelBufferLock_ReadOnly);
        CVPixelBufferRelease(linear);
        texture(sr,source);
        auto plain=ramp(1280,720,format,true);
        auto staged=scale(sr,plain);
        check(staged,format,1920,1080);
        CVPixelBufferRelease(staged);
        CVPixelBufferRelease(plain);
        CVBufferSetAttachment(source,kCVImageBufferTransferFunctionKey,kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ,kCVAttachmentMode_ShouldPropagate);
        scale(sr,source,true);
        CVBufferSetAttachment(source,kCVImageBufferTransferFunctionKey,kCVImageBufferTransferFunction_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(source,kCVImageBufferChromaLocationBottomFieldKey,kCVImageBufferChromaLocation_Center,kCVAttachmentMode_ShouldPropagate);
        scale(sr,source,true);
        CVPixelBufferRelease(source);
        check(out,format,1920,1080);
        CVPixelBufferRelease(out);
        printf("PASS format=%u, 16/16 dark, mid-tone and CbCr codes on original and generated, HDR/siting rejected\n",format);
    }
}}
