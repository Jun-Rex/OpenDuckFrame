#import <Foundation/Foundation.h>
#import "SPFileFrameProvider.h"
#import <dlfcn.h>
#include <cmath>
#include <algorithm>
#include <unistd.h>
static CVPixelBufferRef make(int x, OSType format, bool bt601, int width=1280, int height=720) {
    NSDictionary *attrs=@{(id)kCVPixelBufferIOSurfacePropertiesKey:@{},(id)kCVPixelBufferMetalCompatibilityKey:@YES};CVPixelBufferRef b=NULL;
    if(CVPixelBufferCreate(NULL,width,height,format,(__bridge CFDictionaryRef)attrs,&b)!=kCVReturnSuccess)return NULL;
    CVBufferSetAttachment(b,kCVImageBufferYCbCrMatrixKey,bt601?kCVImageBufferYCbCrMatrix_ITU_R_601_4:kCVImageBufferYCbCrMatrix_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(b,kCVImageBufferColorPrimariesKey,bt601?kCVImageBufferColorPrimaries_SMPTE_C:kCVImageBufferColorPrimaries_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(b,kCVImageBufferTransferFunctionKey,kCVImageBufferTransferFunction_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    CVPixelBufferLockBaseAddress(b,0);uint8_t *y=(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(b,0),*uv=(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(b,1);size_t ys=CVPixelBufferGetBytesPerRowOfPlane(b,0),us=CVPixelBufferGetBytesPerRowOfPlane(b,1);
    memset(y,format==kCVPixelFormatType_420YpCbCr8BiPlanarFullRange?0:16,ys*height);memset(uv,128,us*(height/2));
    for(int yy=320;yy<400;yy++)for(int xx=x-40;xx<x+40;xx++)y[yy*ys+xx]=(((xx-x)/6)^(yy/6))&1?220:60;
    CVPixelBufferUnlockBaseAddress(b,0);return b;
}
// A stationary band of hard edges and chroma changes across the bottom,
// including the last partial 32-pixel tile. The motion probe above it is
// unchanged. Check both original inputs and the retained midpoint.
static bool detailBand(CVPixelBufferRef frame, bool paint) {
    const CVPixelBufferLockFlags flags = paint ? 0 : kCVPixelBufferLock_ReadOnly;
    if (!frame || CVPixelBufferLockBaseAddress(frame,flags)!=kCVReturnSuccess) return false;
    bool exact=true;
    int width=(int)CVPixelBufferGetWidth(frame), height=(int)CVPixelBufferGetHeight(frame);
    for (int p=0;p<2;p++) {
        auto *data=(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(frame,p);
        const size_t stride=CVPixelBufferGetBytesPerRowOfPlane(frame,p);
        for (int y=(height-80)>>p;y<(height>>p);y++) {
            for (int x=0;x<width;x++) {
                const uint8_t code=p ? (((x/8+y/4)^(x&1))&1 ? 84 : 172)
                                     : ((x%9==0 || y%7==0) ? 235 : 16);
                if (paint) data[y*stride+x]=code;
                else if (data[y*stride+x]!=code) exact=false;
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(frame,flags);
    return exact;
}
// Feed a known-correct midpoint into the restoration step, independent of
// whether this OS's optical flow can track the entire displacement.
@protocol SPFileStillRestoration
+ (void)restoreStillFrom:(CVPixelBufferRef)previous current:(CVPixelBufferRef)current
                midpoint:(CVPixelBufferRef)output;
@end
static bool brightSquare(CVPixelBufferRef frame, int x, int y, bool paint) {
    const CVPixelBufferLockFlags flags=paint ? 0 : kCVPixelBufferLock_ReadOnly;
    if (!frame || CVPixelBufferLockBaseAddress(frame,flags)!=kCVReturnSuccess) return false;
    auto *pixels=(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(frame,0);
    const size_t stride=CVPixelBufferGetBytesPerRowOfPlane(frame,0);
    bool exact=true;
    for (int r=y;r<y+16;r++) {
        for (int c=x;c<x+16;c++) {
            if (paint) pixels[r*stride+c]=235;
            else if (pixels[r*stride+c]!=235) exact=false;
        }
    }
    CVPixelBufferUnlockBaseAddress(frame,flags);
    return exact;
}
static bool motionPath(Class<SPFileStillRestoration> type,int dx,int dy,bool missing=false) {
    const OSType format=kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    CVPixelBufferRef a=make(500,format,false), b=make(500,format,false), m=make(500,format,false);
    bool ok=brightSquare(a,40,40,true) && brightSquare(b,40+dx,40+dy,true)
        && (missing || brightSquare(m,40+dx/2,40+dy/2,true)) && detailBand(a,true) && detailBand(b,true);
    if (ok) {
        [type restoreStillFrom:a current:b midpoint:m];
        ok=brightSquare(m,40+dx/2,40+dy/2,false) && detailBand(m,false);
    }
    CVPixelBufferRelease(a); CVPixelBufferRelease(b); CVPixelBufferRelease(m);
    return ok;
}
// The middle image is deliberately soft or missing. The 80-pixel pan has
// known corresponding texture on both sides, a stationary title and a
// disocclusion with no reliable correspondence.
static bool cameraOrFade(Class<SPFileStillRestoration> type,bool fade) {
    const OSType format=kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    CVPixelBufferRef frames[]={make(500,format,false),make(500,format,false),make(500,format,false)};
    auto finish=[&](bool success){
        for(auto b:frames)if(b)CVPixelBufferRelease(b);
        return success;
    };
    auto texture=[](int x,int y) {
        uint32_t seed=uint32_t(x+640+y*1759);
        seed=(seed^(seed>>16))*0x7feb352du;
        return 64+int((seed^(seed>>15))%104);
    };
    auto title=[](int x,int y){ return y>=560 && y<576 && x>=320 && x<400; };
    auto occluded=[](int x,int y){ return x>=104 && x<112 && y>=112 && y<116; };
    auto foreground=[](int x,int y){ return x>=208 && x<216 && y>=208 && y<212; };
    // A 12-pixel displacement puts an 8-pixel moving foreground across
    // part of a stationary striped block. Each endpoint sees only one edge.
    auto crossing=[](int x,int y,int f) {
        if (x<192 || x>=224 || y<440 || y>=480) return -1;
        int start=194+6*f;
        return x>=start && x<start+8 ? 218 : ((x&1)?235:16);
    };
    // A screen-fixed stroke may be much narrower than one projection block.
    auto ink=[](int x,int y) {
        if (x<400 || x>=592 || y<280 || y>=400) return -1;
        int width=1+(x-400)/24;
        if ((x-400)%24>=width) return -1;
        return y<320 ? 235 : (y<360 ? 128 : ((x&1)?235:16));
    };
    for(int f=0;f<3;f++) {
        auto frame=frames[f];
        if (!frame || CVPixelBufferLockBaseAddress(frame,0)!=kCVReturnSuccess) return finish(false);
        auto *data=(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(frame,0);
        size_t stride=CVPixelBufferGetBytesPerRowOfPlane(frame,0);
        for(int y=0;y<720;y++)for(int x=0;x<1280;x++){
            int v=f==1 ? 120 : (fade ? texture(x,y)+9*f : texture(x-40*f,y));
            if(title(x,y))v=(x&1) ? (f==1?180:235) : (f==1?68:16);
            if(f==2 && occluded(x-(fade?0:40),y))v=16;
            if(foreground(x,y))v=f==1 ? 218 : ((x&1)?235:16);
            if (fade && crossing(x,y,f)>=0) v=crossing(x,y,f);
            if (!fade && ink(x,y)>=0) v=ink(x,y);
            // A softened fixed outline with white and black strokes on
            // opposite sides of the 8-pixel block boundary.
            if (!fade && y>=480 && y<520) {
                if (x==727) v=f==1 ? 215 : 235;
                if (x==728) v=f==1 ? 36 : 16;
            }
            // Projection lands 40 px earlier. The first pair of deviations
            // occupies one UV cell, the second pair spans two cells.
            if (!fade && f==2 && y==121 && (x==363 || x==362 || x==387 || x==390)) v+=10;
            data[y*stride+x]=uint8_t(v);
        }
        if (!fade) {
            auto *uv=(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(frame,1);
            auto uvStride=CVPixelBufferGetBytesPerRowOfPlane(frame,1);
            for(int y=140;y<160;y++) { uv[y*uvStride+424]=90; uv[y*uvStride+425]=173; }
            if (f==1) {
                for (int y=240;y<260;++y) {
                    uv[y*uvStride+726]=92; uv[y*uvStride+727]=170;
                    uv[y*uvStride+728]=93; uv[y*uvStride+729]=171;
                }
                uv[60*uvStride+322]=84; uv[60*uvStride+323]=172;
            }
        }
        CVPixelBufferUnlockBaseAddress(frame,0);
    }
    [type restoreStillFrom:frames[0] current:frames[2] midpoint:frames[1]];
    auto m=frames[1];
    if (CVPixelBufferLockBaseAddress(m,kCVPixelBufferLock_ReadOnly)!=kCVReturnSuccess) return finish(false);
    auto *data=(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(m,0);
    size_t stride=CVPixelBufferGetBytesPerRowOfPlane(m,0);
    int bad=0, damaged=0;
    for(int y=0;y<720;y++)for(int x=0;x<1280;x++){
        int expected=fade ? texture(x,y)+9 : texture(x-40,y);
        if(title(x,y))expected=(x&1)?235:16;
        if(occluded(x,y))expected=120;
        if(foreground(x,y))expected=218;
        int overlay=fade ? crossing(x,y,1) : ink(x,y);
        if (overlay>=0) damaged+=data[y*stride+x]!=overlay;
        // Restrict the texture check to a region outside overlay footprints.
        if ((y<96 && x>=40 && x<1240) || title(x,y) || occluded(x,y) || foreground(x,y))
            bad+=data[y*stride+x]!=expected;
    }
    if (!fade) {
        auto *uv=(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(m,1);
        auto uvStride=CVPixelBufferGetBytesPerRowOfPlane(m,1);
        for(int y=140;y<160;y++) damaged+=uv[y*uvStride+424]!=90 || uv[y*uvStride+425]!=173;
        for (int y=480;y<520;++y) {
            damaged+=data[y*stride+727]!=215 || data[y*stride+728]!=36;
            auto *row=uv+(y/2)*uvStride;
            damaged+=row[726]!=92 || row[727]!=170 || row[728]!=93 || row[729]!=171;
        }
        for (int y=120;y<124;++y) for (int x=320;x<328;++x) {
            bool uncertain=y<122 && (x==322 || x==323);
            bad+=data[y*stride+x]!=(uncertain ? 120 : texture(x-40,y));
            bad+=data[y*stride+x+24]!=120; // two cells disagree, reject the entire block
        }
        damaged+=uv[60*uvStride+322]!=84 || uv[60*uvStride+323]!=172;
    }
    CVPixelBufferUnlockBaseAddress(m,kCVPixelBufferLock_ReadOnly);
    printf("{\"ok\":%s,\"mode\":\"%s\",\"mismatchedSamples\":%d,\"damagedOverlay\":%d}\n",
           bad||damaged?"false":"true",fade?"fade":"pan",bad,damaged);
    return finish(bad==0 && damaged==0);
}
static CVPixelBufferRef flatFrame(OSType format,uint8_t luma) {
    CVPixelBufferRef b=make(500,format,false);
    if (!b) return NULL;
    CVPixelBufferLockBaseAddress(b,0);
    memset(CVPixelBufferGetBaseAddressOfPlane(b,0),luma,CVPixelBufferGetBytesPerRowOfPlane(b,0)*720);
    uint8_t *uv=(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(b,1);
    size_t stride=CVPixelBufferGetBytesPerRowOfPlane(b,1);
    for (int r=0;r<360;r++) for (int c=0;c<1280;c+=2) {
        uv[r*stride+c]=85;
        uv[r*stride+c+1]=200;
    }
    CVPixelBufferUnlockBaseAddress(b,0);
    return b;
}
struct Color {
    int y=-1, cb=-1, cr=-1;
    bool valid() const { return abs(y-120)<=8 && abs(cb-85)<=8 && abs(cr-200)<=8; }
};
static Color midpointColor(id<SPFileFrameProvider> provider, OSType format, bool changing, bool local=false) {
    // Check stationary, uniform exposure change and local-only differences separately.
    CVPixelBufferRef a=flatFrame(format,changing?119:120);
    CVPixelBufferRef b=changing ? flatFrame(format,121) : CVPixelBufferRetain(a);
    // A localized brightness change also bypasses global fade correction.
    if (local) {
        CVPixelBufferLockBaseAddress(a,0);
        auto y=(uint8_t*)CVPixelBufferGetBaseAddressOfPlane(a,0);
        auto stride=CVPixelBufferGetBytesPerRowOfPlane(a,0);
        for(int r=0;r<720;r++)if(r<320||r>=400)memset(y+stride*r,121,1280);
        CVPixelBufferUnlockBaseAddress(a,0);
    }
    dispatch_semaphore_t done=dispatch_semaphore_create(0);
    __block Color result;
    int64_t pts=local ? 2083334 : (changing ? 2041667 : 2000000);
    uint64_t token=local ? 47 : (changing ? 46 : 45);
    BOOL accepted=[provider submitPrevious:a current:b previousPTSUs:pts currentPTSUs:pts+41667
        phases:@[@0.5] token:token completion:^(uint64_t returned,NSArray<SPOwnedPixelBuffer *> *out,double,NSError *error) {
            if (!error && out.count==1 && returned==token) {
                CVPixelBufferRef co=out[0].buffer;
                CFTypeRef tag=CVBufferCopyAttachment(co,CFSTR("detail-test"),NULL);
                if (!tag && CVPixelBufferGetPixelFormatType(co)==format &&
                    CVPixelBufferLockBaseAddress(co,kCVPixelBufferLock_ReadOnly)==kCVReturnSuccess) {
                    auto y=(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(co,0)+360*CVPixelBufferGetBytesPerRowOfPlane(co,0)+640;
                    auto uv=(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(co,1)+180*CVPixelBufferGetBytesPerRowOfPlane(co,1)+640;
                    result={y[0],uv[0],uv[1]};
                    CVPixelBufferUnlockBaseAddress(co,kCVPixelBufferLock_ReadOnly);
                }
                if (tag) CFRelease(tag);
            }
            dispatch_semaphore_signal(done);
        }];
    CVPixelBufferRelease(a);
    CVPixelBufferRelease(b);
    if (!accepted || dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,90*NSEC_PER_SEC))!=0) return {};
    return result;
}
static double center(CVPixelBufferRef b) {
    CVPixelBufferLockBaseAddress(b,kCVPixelBufferLock_ReadOnly);const uint8_t *y=(const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(b,0);size_t stride=CVPixelBufferGetBytesPerRowOfPlane(b,0);double sum=0,weight=0;
    for(int row=300;row<420;row+=2)for(int x=350;x<700;x+=2){int value=std::max(0,int(y[row*stride+x])-30);sum+=x*value;weight+=value;}
    CVPixelBufferUnlockBaseAddress(b,kCVPixelBufferLock_ReadOnly);return weight?sum/weight:-1;
}
static double pairCenter(id<SPFileFrameProvider> provider, CVPixelBufferRef previous, CVPixelBufferRef current,
                         int64_t previousPTS, int64_t currentPTS, uint64_t token) {
    dispatch_semaphore_t done=dispatch_semaphore_create(0);
    __block double midpoint=-1;
    BOOL submitted=[provider submitPrevious:previous current:current previousPTSUs:previousPTS currentPTSUs:currentPTS
        phases:@[@0.5] token:token completion:^(uint64_t returned, NSArray<SPOwnedPixelBuffer *> *out, double, NSError *error) {
            if (!error && returned==token && out.count==1) midpoint=center(out[0].buffer);
            dispatch_semaphore_signal(done);
        }];
    if (!submitted || dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,90*NSEC_PER_SEC))!=0) return -1;
    return midpoint;
}
// Keep the originals at file resolution even when the device must infer at a
// smaller size. The colored patch changes locally, so simply restoring still
// regions cannot hide a broken range or matrix conversion in the midpoint.
static CVPixelBufferRef largeFrame(int w,int h,OSType format,int index) {
    CVPixelBufferRef frame=make(500+32*index,format,false,w,h);
    if (!frame || !detailBand(frame,true) || CVPixelBufferLockBaseAddress(frame,0)!=kCVReturnSuccess) {
        if (frame) CVPixelBufferRelease(frame);
        return NULL;
    }
    auto *y=(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(frame,0);
    auto *uv=(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(frame,1);
    size_t ys=CVPixelBufferGetBytesPerRowOfPlane(frame,0), us=CVPixelBufferGetBytesPerRowOfPlane(frame,1);
    for (int r=304;r<416;r++) memset(y+r*ys+800,119+2*index,160);
    for (int r=152;r<208;r++) for (int c=800;c<960;c+=2) {
        uv[r*us+c]=85;
        uv[r*us+c+1]=200;
    }
    CVPixelBufferUnlockBaseAddress(frame,0);
    CVBufferSetAttachment(frame,CFSTR("pair-index"),(__bridge CFNumberRef)@(index),kCVAttachmentMode_ShouldPropagate);
    return frame;
}

static bool largeIdentity(CVPixelBufferRef frame,int w,int h,OSType format,int index) {
    if (!frame || CVPixelBufferGetWidth(frame)!=(size_t)w || CVPixelBufferGetHeight(frame)!=(size_t)h ||
        CVPixelBufferGetPixelFormatType(frame)!=format || CVPixelBufferGetPlaneCount(frame)!=2) return false;
    CGRect clean=CVImageBufferGetCleanRect(frame);
    if (clean.origin.x || clean.origin.y || clean.size.width!=w || clean.size.height!=h) return false;
    auto matches=[&](CFStringRef key,CFTypeRef expected) {
        CFTypeRef actual=CVBufferCopyAttachment(frame,key,NULL);
        bool valid=actual && CFEqual(actual,expected);
        if (actual) CFRelease(actual);
        return valid;
    };
    return matches(kCVImageBufferYCbCrMatrixKey,kCVImageBufferYCbCrMatrix_ITU_R_709_2) &&
        matches(kCVImageBufferColorPrimariesKey,kCVImageBufferColorPrimaries_ITU_R_709_2) &&
        matches(kCVImageBufferTransferFunctionKey,kCVImageBufferTransferFunction_ITU_R_709_2) &&
        matches(CFSTR("pair-index"),(__bridge CFNumberRef)@(index));
}

// Re-create one reference at a time. Compare every visible byte, excluding row
// padding. This detects accidental in-place repairs to the previous/current pair.
static bool unchanged(CVPixelBufferRef source,int w,int h,OSType format,int index) {
    if (!largeIdentity(source,w,h,format,index)) return false;
    CVPixelBufferRef reference=largeFrame(w,h,format,index);
    if (!reference) return false;
    const auto flags=kCVPixelBufferLock_ReadOnly;
    bool a=CVPixelBufferLockBaseAddress(source,flags)==kCVReturnSuccess;
    bool b=CVPixelBufferLockBaseAddress(reference,flags)==kCVReturnSuccess;
    bool same=a && b;
    for (int p=0;p<2 && same;p++) {
        auto *src=(const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(source,p);
        auto *ref=(const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(reference,p);
        for (int r=0;r<(h>>p) && same;r++)
            same=!memcmp(src+r*CVPixelBufferGetBytesPerRowOfPlane(source,p),
                         ref+r*CVPixelBufferGetBytesPerRowOfPlane(reference,p),w);
    }
    if (a) CVPixelBufferUnlockBaseAddress(source,flags);
    if (b) CVPixelBufferUnlockBaseAddress(reference,flags);
    CVPixelBufferRelease(reference);
    return same;
}

static bool largeFileSequence(Class type,int w,int h,OSType format) {
    id<SPFileFrameProvider> provider=[type new];
    CVPixelBufferRef frames[3]={};
    auto finish=[&](bool passed) {
        [provider invalidate];
        for (auto frame:frames) if (frame) CVPixelBufferRelease(frame);
        return passed;
    };
    for (int i=0;i<3;i++) if (!(frames[i]=largeFrame(w,h,format,i))) return finish(false);
    const char *range=format==kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ? "full" : "video";
    dispatch_semaphore_t done=dispatch_semaphore_create(0);
    __block BOOL prepared=NO;
    __block NSString *reason=nil;
    [provider prepareWithSample:frames[0] completion:^(BOOL ready,NSString *message) {
        prepared=ready; reason=message; dispatch_semaphore_signal(done);
    }];
    if (dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,90*NSEC_PER_SEC)) || !prepared) {
        fprintf(stderr,"%dx%d %s preflight failed: %s\n",w,h,range,reason.UTF8String?:"timeout");
        return finish(false);
    }
    CGSize inference=[provider respondsToSelector:@selector(fileInferenceSize)] ? provider.fileInferenceSize : CGSizeMake(0,0);
    bool sizeOK=inference.width>0 && inference.height>0 && inference.width<=w && inference.height<=h &&
        fmod(inference.width,2)==0 && fmod(inference.height,2)==0 && fabs(inference.height-inference.width*h/w)<=2;
    const int64_t pts[]={1000000,1041667,1083333};
    SPOwnedPixelBuffer *generated[2]={};
    for (int i=0;i<2;i++) {
        __block SPOwnedPixelBuffer *midpoint=nil;
        uint64_t token=500+i;
        BOOL accepted=[provider submitPrevious:frames[i] current:frames[i+1] previousPTSUs:pts[i] currentPTSUs:pts[i+1]
            phases:@[@0.5] token:token completion:^(uint64_t returned,NSArray<SPOwnedPixelBuffer *> *output,double,NSError *error) {
                if (!error && returned==token && output.count==1) midpoint=output.firstObject;
                dispatch_semaphore_signal(done);
            }];
        if (!accepted || dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,90*NSEC_PER_SEC)) || !midpoint) {
            fprintf(stderr,"%dx%d %s pair %d failed\n",w,h,range,i);
            return finish(false);
        }
        generated[i]=midpoint;
    }
    BOOL rejectsPTS=![provider submitPrevious:frames[1] current:frames[2] previousPTSUs:pts[1] currentPTSUs:pts[1]
        phases:@[@0.5] token:502 completion:^(uint64_t,NSArray *,double,NSError *){}];
    bool originals=true;
    for (int i=0;i<3;i++) originals &= unchanged(frames[i],w,h,format,i);
    bool validSequence=sizeOK && rejectsPTS && originals && generated[0].buffer!=generated[1].buffer;
    bool passed=true;
    for (int i=0;i<2;i++) {
        CVPixelBufferRef frame=generated[i].buffer;
        bool identity=largeIdentity(frame,w,h,format,i);
        for (auto source:frames) identity &= frame!=source;
        bool exact=identity && detailBand(frame,false);
        double x=identity ? center(frame) : -1;
        Color color;
        int motionLuma=0;
        if (identity && CVPixelBufferLockBaseAddress(frame,kCVPixelBufferLock_ReadOnly)==kCVReturnSuccess) {
            auto *y=(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(frame,0);
            auto *uv=(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(frame,1)+180*CVPixelBufferGetBytesPerRowOfPlane(frame,1);
            size_t ys=CVPixelBufferGetBytesPerRowOfPlane(frame,0);
            color={y[360*ys+880],uv[880],uv[881]};
            // A near-black output with only a few hot pixels can have the
            // correct centroid. Check the moving checkerboard's interior too.
            for (int row=336;row<384;row++) for (int col=492;col<540;col++)
                motionLuma+=y[row*ys+col+32*i];
            motionLuma/=48*48;
            CVPixelBufferUnlockBaseAddress(frame,kCVPixelBufferLock_ReadOnly);
        }
        bool correctColor=abs(color.y-(120+2*i))<=8 && abs(color.cb-85)<=8 && abs(color.cr-200)<=8;
        bool ok=validSequence && exact && correctColor && motionLuma>=80 && fabs(x-(516+32*i))<=10;
        printf("{\"ok\":%s,\"source\":\"%dx%d\",\"inference\":\"%.0fx%.0f\",\"range\":\"%s\",\"pair\":%d,"
               "\"originalsExact\":%s,\"outputSizeFormatAnd709\":%s,\"subtitleExact\":%s,\"center\":%.2f,"
               "\"motionLuma\":%d,\"rejectsInvalidPTS\":%s,\"YUV\":[%d,%d,%d]}\n",
               ok?"true":"false",w,h,inference.width,inference.height,range,i,originals?"true":"false",
               identity?"true":"false",exact?"true":"false",x,motionLuma,rejectsPTS?"true":"false",color.y,color.cb,color.cr);
        passed &= ok;
    }
    // Repaint the last decoded surface after its callback, reusing its PTS
    // and address. The adapted copy from the previous pair is now stale.
    if (passed && inference.width < w) {
        auto from = frames[0], repaint = frames[2];
        if (CVPixelBufferLockBaseAddress(from, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return finish(false);
        if (CVPixelBufferLockBaseAddress(repaint, 0) != kCVReturnSuccess) {
            CVPixelBufferUnlockBaseAddress(from, kCVPixelBufferLock_ReadOnly);
            return finish(false);
        }
        for (int plane = 0; plane < 2; ++plane) {
            const auto *src = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(from, plane);
            auto *dest = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(repaint, plane);
            for (int y = 0; y < (h >> plane); ++y)
                memcpy(dest + y*CVPixelBufferGetBytesPerRowOfPlane(repaint, plane),
                       src + y*CVPixelBufferGetBytesPerRowOfPlane(from, plane), w);
        }
        CVPixelBufferUnlockBaseAddress(repaint, 0);
        CVPixelBufferUnlockBaseAddress(from, kCVPixelBufferLock_ReadOnly);
        const double refreshed = pairCenter(provider, repaint, frames[1], pts[2], pts[2]+41667, 502);
        passed = std::abs(refreshed - 516) <= 10;
        printf("{\"ok\":%s,\"repaintedInputCenter\":%.2f}\n", passed ? "true" : "false", refreshed);
    }
    return finish(passed);
}

int main(int argc,const char **argv){@autoreleasepool{
    if(argc!=2)return 2;void *lib=dlopen(argv[1],RTLD_NOW|RTLD_LOCAL);if(!lib){fprintf(stderr,"dlopen %s\n",dlerror());return 2;}
    Class type=NSClassFromString(@"SPFileLowLatencyEngine");if(!type)return 2;BOOL ok=YES;
    const bool horizontal=motionPath(type,128,0), vertical=motionPath(type,0,128), diagonal=motionPath(type,128,128);
    ok &= horizontal && vertical && diagonal;
    printf("{\"ok\":%s,\"horizontal\":%s,\"vertical\":%s,\"diagonal\":%s}\n",
           ok?"true":"false",horizontal?"true":"false",vertical?"true":"false",diagonal?"true":"false");
    bool recovered=motionPath(type,128,0,true) && motionPath(type,128,128,true);
    printf("{\"ok\":%s,\"fastObjectRestored\":%s}\n",recovered?"true":"false",recovered?"true":"false");
    ok &= recovered;
    ok &= cameraOrFade(type,false);
    ok &= cameraOrFade(type,true);
    for(bool bt601:{false}) for(OSType format:{kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,kCVPixelFormatType_420YpCbCr8BiPlanarFullRange}){
        id<SPFileFrameProvider> provider=[type new];CVPixelBufferRef a=make(500,format,bt601),b=make(532,format,bt601);dispatch_semaphore_t ready=dispatch_semaphore_create(0);__block BOOL prepared=NO;__block NSString *reason=@"";
        if (!detailBand(a,true) || !detailBand(b,true)) return 5;
        CVBufferSetAttachment(a,CFSTR("detail-test"),CFSTR("frame-a"),kCVAttachmentMode_ShouldPropagate);
        [provider prepareWithSample:a completion:^(BOOL p,NSString *r){prepared=p;reason=r;dispatch_semaphore_signal(ready);}];
        BOOL preflight=dispatch_semaphore_wait(ready,dispatch_time(DISPATCH_TIME_NOW,90*NSEC_PER_SEC))==0 && prepared;
        if(!preflight){fprintf(stderr,"preflight failed: %s\n",reason.UTF8String);[provider invalidate];CVPixelBufferRelease(a);CVPixelBufferRelease(b);return 3;}
        dispatch_semaphore_t done=dispatch_semaphore_create(0);__block NSArray<SPOwnedPixelBuffer *> *out=nil;__block NSError *error=nil;
        BOOL submitted=[provider submitPrevious:a current:b previousPTSUs:1000000 currentPTSUs:1041667 phases:@[@0.5] token:42 completion:^(uint64_t t,NSArray<SPOwnedPixelBuffer *> *r,double sec,NSError *e){(void)t;(void)sec;out=r;error=e;dispatch_semaphore_signal(done);}];
        BOOL doneOK=submitted && dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,90*NSEC_PER_SEC))==0 && !error && out.count==1;
        double x=doneOK?center(out[0].buffer):-1;
        BOOL identity=doneOK && CVPixelBufferGetPixelFormatType(out[0].buffer)==format && CVPixelBufferGetWidth(out[0].buffer)==1280 && CVPixelBufferGetHeight(out[0].buffer)==720;
        for(CFStringRef key:{kCVImageBufferYCbCrMatrixKey,kCVImageBufferColorPrimariesKey,kCVImageBufferTransferFunctionKey}){
            CFTypeRef src=CVBufferCopyAttachment(a,key,NULL),dst=doneOK?CVBufferCopyAttachment(out[0].buffer,key,NULL):NULL;
            identity &=src&&dst&&CFEqual(src,dst);if(src)CFRelease(src);if(dst)CFRelease(dst);
        }
        CVPixelBufferRef next=make(564,format,bt601);
        const double adjacent=pairCenter(provider,b,next,1041667,1083333,43);
        // Seek to a different original at the same PTS as the preceding output pair.
        // A time-only cache would interpolate across the discontinuity.
        CVPixelBufferRef replacement=make(420,format,bt601),after=make(452,format,bt601);
        const double discontinuity=pairCenter(provider,replacement,after,1083333,1125000,44);
        CVPixelBufferRelease(next);
        CVPixelBufferRelease(replacement);
        CVPixelBufferRelease(after);
        const BOOL sequenceOK=fabs(adjacent-548.0)<=10.0 && fabs(discontinuity-436.0)<=10.0;
        ok &=sequenceOK;
        printf("{\"ok\":%s,\"adjacentCenter\":%.3f,\"samePTSReplacementCenter\":%.3f}\n",
               sequenceOK?"true":"false",adjacent,discontinuity);
        BOOL rejectsPhase=![provider submitPrevious:a current:b previousPTSUs:1 currentPTSUs:2 phases:@[@(1.0/3.0)] token:3 completion:^(uint64_t t,NSArray *r,double sec,NSError *e){(void)t;(void)r;(void)sec;(void)e;}];
        BOOL rejectsPTS=![provider submitPrevious:a current:b previousPTSUs:2 currentPTSUs:2 phases:@[@0.5] token:4 completion:^(uint64_t t,NSArray *r,double sec,NSError *e){(void)t;(void)r;(void)sec;(void)e;}];
        const Color still=midpointColor(provider,format,false), changing=midpointColor(provider,format,true);
        const Color local=midpointColor(provider,format,true,true);
        BOOL colorOK=still.valid() && changing.valid() && local.valid();
        printf("{\"ok\":%s,\"changingColorYUV\":[%d,%d,%d],\"localColorYUV\":[%d,%d,%d]}\n",
               colorOK?"true":"false",changing.y,changing.cb,changing.cr,local.y,local.cb,local.cr);
        // Earlier output must remain intact and its metadata must not leak into later frames.
        CFTypeRef first=doneOK ? CVBufferCopyAttachment(out[0].buffer,CFSTR("detail-test"),NULL) : NULL;
        BOOL exact=doneOK && detailBand(a,false) && detailBand(b,false) && detailBand(out[0].buffer,false)
            && out[0].buffer!=a && out[0].buffer!=b && first && CFEqual(first,CFSTR("frame-a"));
        if (first) CFRelease(first);
        ok &= exact;
        printf("{\"ok\":%s,\"stationaryNV12AndMetadata\":%s}\n",exact?"true":"false",exact?"true":"false");
        BOOL pass=preflight&&identity&&fabs(x-516.0)<=10.0&&rejectsPhase&&rejectsPTS&&colorOK;ok &=pass;
        printf("{\"ok\":%s,\"range\":\"%s\",\"matrix\":\"%s\",\"midpointCenter\":%.3f,\"constantColorYUV\":[%d,%d,%d],\"colorWithinTolerance\":%s,\"realPTSUs\":[1000000,1041667],\"formatAndMetadata\":%s,\"rejectUnsupportedPhase\":%s,\"rejectInvalidPTS\":%s,\"scope\":\"real low-latency file provider synthetic pair; no playback or GUI\"}\n",pass?"true":"false",format==kCVPixelFormatType_420YpCbCr8BiPlanarFullRange?"full":"video",bt601?"601":"709",x,still.y,still.cb,still.cr,colorOK?"true":"false",identity?"true":"false",rejectsPhase?"true":"false",rejectsPTS?"true":"false");
        __weak id weakProvider=provider;
        [provider invalidate];provider=nil;CVPixelBufferRelease(a);CVPixelBufferRelease(b);
        for(int wait=0;wait<200 && weakProvider;wait++)usleep(10000);
        BOOL released=weakProvider==nil;ok &=released;
        printf("{\"ok\":%s,\"completedProviderDeallocated\":%s}\n",released?"true":"false",released?"true":"false");
    }
    id<SPFileFrameProvider> unsupported=[type new];CVPixelBufferRef unsupportedFrame=make(500,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,true);
    dispatch_semaphore_t rejected=dispatch_semaphore_create(0);__block BOOL unsupportedReady=YES;
    [unsupported prepareWithSample:unsupportedFrame completion:^(BOOL ready,NSString *message){(void)message;unsupportedReady=ready;dispatch_semaphore_signal(rejected);}];
    BOOL rejected601=dispatch_semaphore_wait(rejected,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC))==0 && !unsupportedReady;
    printf("{\"ok\":%s,\"reject601Video\":%s}\n",rejected601?"true":"false",rejected601?"true":"false");ok &=rejected601;
    [unsupported invalidate];CVPixelBufferRelease(unsupportedFrame);
    // Never relabel HDR, wide-gamut or 10-bit samples as SDR 709.
    BOOL rejectsOtherColors=YES;
    for (int i=0;i<3;i++) {
        OSType typeCode=i==0 ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                             : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
        CVPixelBufferRef sample=make(500,typeCode,false);
        if (!sample) return 5;
        if (i==1) CVBufferSetAttachment(sample,kCVImageBufferTransferFunctionKey,kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ,kCVAttachmentMode_ShouldPropagate);
        if (i==2) CVBufferSetAttachment(sample,kCVImageBufferColorPrimariesKey,kCVImageBufferColorPrimaries_ITU_R_2020,kCVAttachmentMode_ShouldPropagate);
        id<SPFileFrameProvider> p=[type new];
        dispatch_semaphore_t done=dispatch_semaphore_create(0);
        __block BOOL accepted=YES;
        [p prepareWithSample:sample completion:^(BOOL ready,NSString *){accepted=ready;dispatch_semaphore_signal(done);}];
        rejectsOtherColors &= dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC))==0 && !accepted;
        [p invalidate];
        CVPixelBufferRelease(sample);
    }
    printf("{\"ok\":%s,\"reject10BitPQAndBT2020\":%s}\n",rejectsOtherColors?"true":"false",rejectsOtherColors?"true":"false");
    ok &= rejectsOtherColors;
    id<SPFileFrameProvider> canceled=[type new];__weak id weakCanceled=canceled;
    CVPixelBufferRef sample=make(500,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,false);
    dispatch_semaphore_t cancelDone=dispatch_semaphore_create(0);__block BOOL cancelReady=YES;
    [canceled prepareWithSample:sample completion:^(BOOL r,NSString *message){(void)message;cancelReady=r;dispatch_semaphore_signal(cancelDone);}];
    [canceled invalidate];canceled=nil;
    BOOL cancelFinished=dispatch_semaphore_wait(cancelDone,dispatch_time(DISPATCH_TIME_NOW,90*NSEC_PER_SEC))==0 && !cancelReady;
    CVPixelBufferRelease(sample);for(int wait=0;wait<200 && weakCanceled;wait++)usleep(10000);
    BOOL canceledReleased=cancelFinished && weakCanceled==nil;ok &=canceledReleased;
    printf("{\"ok\":%s,\"canceledPreflightDeallocated\":%s}\n",canceledReleased?"true":"false",canceledReleased?"true":"false");
    for (int width:{2560,3840}) for (OSType format:{kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,kCVPixelFormatType_420YpCbCr8BiPlanarFullRange}) {
        @autoreleasepool { ok &= largeFileSequence(type,width,width*9/16,format); }
    }
    return ok?0:4;
}}
