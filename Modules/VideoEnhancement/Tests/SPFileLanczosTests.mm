#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#import <Metal/Metal.h>
#import "SPFileLanczosScaler.h"
#include <cmath>
#include <algorithm>

// Two blue/red bars meet between chroma columns (or rows) 3 and 4.
// Evaluate the continuous step in luma coordinates, then sample at 2x.
static int expectedChroma(int coordinate, double firstCenter, bool cr) {
    const double center = (2 * coordinate + firstCenter) / 2;
    double sum = 0, weight = 0;
    for (int i = -2; i < 10; ++i) {
        double distance = (center - (2 * i + firstCenter)) / 2;
        if (std::abs(distance) >= 2) continue;
        double x = M_PI * distance;
        double w = x == 0 ? 1 : std::sin(x) / x * std::sin(x/2) / (x/2);
        sum += w * ((i < 4) != cr ? 768 : 256);
        weight += w;
    }
    return std::lround(sum / weight);
}

static bool lanczos10(SPFileLanczosScaler *scale, OSType fmt) {
    NSDictionary *attrs=@{(id)kCVPixelBufferIOSurfacePropertiesKey:@{},(id)kCVPixelBufferMetalCompatibilityKey:@YES};
    CVPixelBufferRef src=nullptr;
    if (CVPixelBufferCreate(nullptr,16,16,fmt,(__bridge CFDictionaryRef)attrs,&src)) return false;
    CVBufferSetAttachment(src,kCVImageBufferColorPrimariesKey,kCVImageBufferColorPrimaries_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(src,kCVImageBufferTransferFunctionKey,kCVImageBufferTransferFunction_ITU_R_709_2,kCVAttachmentMode_ShouldNotPropagate);
    CVBufferSetAttachment(src,kCVImageBufferYCbCrMatrixKey,kCVImageBufferYCbCrMatrix_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    auto scaleFrame = [&]() {
        dispatch_semaphore_t done=dispatch_semaphore_create(0);
        __block CVPixelBufferRef result=nullptr;
        if (![scale submit:src completion:^(CVPixelBufferRef out,NSError *failure){
            if (!failure) result=out;
            else if (out) CVPixelBufferRelease(out);
            dispatch_semaphore_signal(done);
        }]) return (CVPixelBufferRef)nullptr;
        if (dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,15*NSEC_PER_SEC))) return (CVPixelBufferRef)nullptr;
        return result;
    };
    bool ok=true;
    unsigned maxError=0, samples=0;
    for (unsigned low=0; low<4; ++low) {
        // All four frames are identical at eight bits. The output must distinguish them.
        auto value=[low](size_t plane,size_t x){return (plane ? (x&1 ? 608u : 388u) : 512u) + low;};
        if (CVPixelBufferLockBaseAddress(src,0)) {ok=false;break;}
        for(size_t plane=0;plane<2;++plane) {
            auto *p=(uint16_t *)CVPixelBufferGetBaseAddressOfPlane(src,plane);
            size_t pitch=CVPixelBufferGetBytesPerRowOfPlane(src,plane)/2;
            for(size_t y=0;y<(16u>>plane);++y)for(size_t x=0;x<16;++x)p[y*pitch+x]=(uint16_t)(value(plane,x)<<6);
        }
        CVPixelBufferUnlockBaseAddress(src,0);
        CVPixelBufferRef out=scaleFrame();
        if (!out) {ok=false;break;}
        ok=ok && CVPixelBufferGetPixelFormatType(out)==fmt && CVPixelBufferGetWidth(out)==32 &&
            CVPixelBufferGetHeight(out)==32 && CVBufferHasAttachment(out,kCVImageBufferTransferFunctionKey);
        if (ok && CVPixelBufferLockBaseAddress(out,kCVPixelBufferLock_ReadOnly)==kCVReturnSuccess) {
            for(size_t plane=0;plane<2;++plane) {
                auto *p=(const uint16_t *)CVPixelBufferGetBaseAddressOfPlane(out,plane);
                size_t pitch=CVPixelBufferGetBytesPerRowOfPlane(out,plane)/2;
                for(size_t y=0;y<(32u>>plane);++y)for(size_t x=0;x<32;++x){
                    unsigned word=p[y*pitch+x];
                    if(word&63)ok=false;
                    unsigned diff=std::abs(int(word>>6)-int(value(plane,x)));
                    if(diff>maxError)maxError=diff;
                    ++samples;
                }
            }
            CVPixelBufferUnlockBaseAddress(out,kCVPixelBufferLock_ReadOnly);
        } else ok=false;
        CVPixelBufferRelease(out);
    }
    struct Location { CFStringRef tag; double x, y; };
    const Location locations[] = {
        {kCVImageBufferChromaLocation_Left, 0.5, 1.0},
        {kCVImageBufferChromaLocation_Center, 1.0, 1.0},
        {kCVImageBufferChromaLocation_TopLeft, 0.5, 0.5},
        {kCVImageBufferChromaLocation_Top, 1.0, 0.5},
        {kCVImageBufferChromaLocation_BottomLeft, 0.5, 1.5},
        {kCVImageBufferChromaLocation_Bottom, 1.0, 1.5},
        {nullptr, 1.0, 1.0}
    };
    auto key = kCVImageBufferChromaLocationTopFieldKey;
    for (auto location : locations) {
        if (location.tag) CVBufferSetAttachment(src,key,location.tag,kCVAttachmentMode_ShouldNotPropagate);
        else CVBufferRemoveAttachment(src,key);
        int worst = 0;
        for (int axis=0; axis<2; ++axis) {
            if (CVPixelBufferLockBaseAddress(src,0)) {ok=false;break;}
            auto *uv=(uint16_t *)CVPixelBufferGetBaseAddressOfPlane(src,1);
            size_t pitch=CVPixelBufferGetBytesPerRowOfPlane(src,1)/2;
            for (int y=0;y<8;++y) for (int x=0;x<8;++x) {
                bool blue = (axis ? y : x) < 4;
                uv[y*pitch+2*x] = (blue ? 768 : 256) << 6;
                uv[y*pitch+2*x+1] = (blue ? 256 : 768) << 6;
            }
            CVPixelBufferUnlockBaseAddress(src,0);
            CVPixelBufferRef out=scaleFrame();
            if (!out) {ok=false;break;}
            CFTypeRef tag=CVBufferCopyAttachment(out,key,nullptr);
            ok &= (tag == location.tag || (tag && location.tag && CFEqual(tag,location.tag)));
            if (tag) CFRelease(tag);
            if (CVPixelBufferLockBaseAddress(out,kCVPixelBufferLock_ReadOnly)==kCVReturnSuccess) {
                auto *row=(const uint16_t *)CVPixelBufferGetBaseAddressOfPlane(out,1);
                pitch=CVPixelBufferGetBytesPerRowOfPlane(out,1)/2;
                for (int t=0;t<16;++t) for (int cr=0;cr<2;++cr) {
                    int observed=row[(axis ? t : 8)*pitch+2*(axis ? 8 : t)+cr] >> 6;
                    int reference=expectedChroma(t,axis ? location.y : location.x,cr);
                    worst=std::max(worst,std::abs(observed-reference));
                }
                CVPixelBufferUnlockBaseAddress(out,kCVPixelBufferLock_ReadOnly);
            } else ok=false;
            CVPixelBufferRelease(out);
        }
        printf("P010 %u, chroma location %s, bar maximum error %d\n",fmt,
               location.tag ? [(__bridge NSString *)location.tag UTF8String] : "untagged",worst);
        ok &= worst <= 1;
    }
    // Field-dependent siting cannot be represented by a progressive UV plane.
    CVBufferSetAttachment(src,key,kCVImageBufferChromaLocation_Left,kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(src,kCVImageBufferChromaLocationBottomFieldKey,kCVImageBufferChromaLocation_TopLeft,kCVAttachmentMode_ShouldPropagate);
    CVPixelBufferRef mixed=scaleFrame();
    if(mixed){CVPixelBufferRelease(mixed);ok=false;}
    CVBufferRemoveAttachment(src,kCVImageBufferChromaLocationBottomFieldKey);
    CVBufferRemoveAttachment(src,kCVImageBufferColorPrimariesKey);
    CVPixelBufferRef invalid=scaleFrame();
    if(invalid){CVPixelBufferRelease(invalid);ok=false;}
    CVPixelBufferRelease(src);
    printf("P010 %u, %u samples, max error %u, range and tags %s\n",fmt,samples,maxError,ok?"ok":"failed");
    return ok && samples==6144 && maxError==0;
}

int main() { @autoreleasepool {
    NSError *error = nil;
    SPFileLanczosScaler *scale = [[SPFileLanczosScaler alloc] initWithDevice:MTLCreateSystemDefaultDevice() width:32 height:32 error:&error];
    if (!scale) { fprintf(stderr,"prepare: %s\n",error.localizedDescription.UTF8String); return 1; }
    NSDictionary *attrs=@{(id)kCVPixelBufferIOSurfacePropertiesKey:@{},(id)kCVPixelBufferMetalCompatibilityKey:@YES};
    CVPixelBufferRef source=NULL;
    if (CVPixelBufferCreate(NULL,16,16,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,(__bridge CFDictionaryRef)attrs,&source)!=kCVReturnSuccess) return 2;
    CVBufferSetAttachment(source,kCVImageBufferColorPrimariesKey,kCVImageBufferColorPrimaries_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(source,kCVImageBufferTransferFunctionKey,kCVImageBufferTransferFunction_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    CVPixelBufferLockBaseAddress(source,0);
    uint8_t *y=(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(source,0), *uv=(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(source,1);
    size_t ys=CVPixelBufferGetBytesPerRowOfPlane(source,0), uvs=CVPixelBufferGetBytesPerRowOfPlane(source,1);
    for (int row=0;row<16;row++) for (int x=0;x<16;x++) y[row*ys+x]=(uint8_t)(32+x*10);
    for (int row=0;row<8;row++) for (int x=0;x<8;x++) { uv[row*uvs+2*x]=95; uv[row*uvs+2*x+1]=165; }
    CVPixelBufferUnlockBaseAddress(source,0);
    dispatch_semaphore_t done=dispatch_semaphore_create(0);
    __block CVPixelBufferRef result=NULL; __block NSError *failure=nil;
    if (![scale submit:source completion:^(CVPixelBufferRef out,NSError *e){result=out;failure=e;dispatch_semaphore_signal(done);}]) return 3;
    if (dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,15*NSEC_PER_SEC)) != 0) { fprintf(stderr,"GPU timeout\n"); return 4; }
    if (!result) { fprintf(stderr,"scale: %s\n",failure.localizedDescription.UTF8String); return 5; }
    bool size=CVPixelBufferGetWidth(result)==32 && CVPixelBufferGetHeight(result)==32;
    bool format=CVPixelBufferGetPixelFormatType(result)==kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    CFTypeRef primary=CVBufferCopyAttachment(result,kCVImageBufferColorPrimariesKey,NULL);
    bool color=primary && CFEqual(primary,kCVImageBufferColorPrimaries_ITU_R_709_2);
    if(primary)CFRelease(primary);
    bool clean=CGRectEqualToRect(CVImageBufferGetCleanRect(result),CGRectMake(0,0,32,32));
    CVPixelBufferLockBaseAddress(result,kCVPixelBufferLock_ReadOnly);
    uint8_t *outY=(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(result,0), *outUV=(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(result,1);
    size_t outYS=CVPixelBufferGetBytesPerRowOfPlane(result,0), outUVS=CVPixelBufferGetBytesPerRowOfPlane(result,1);
    int l=outY[16*outYS+4], r=outY[16*outYS+27], u=outUV[8*outUVS+8*2], v=outUV[8*outUVS+8*2+1];
    bool pixels=r>l+70 && abs(u-95)<5 && abs(v-165)<5;
    CVPixelBufferUnlockBaseAddress(result,kCVPixelBufferLock_ReadOnly);
    // A displayed frame may outlive several more submissions. Recycle only
    // released outputs and avoid leaking optional metadata between frames.
    bool isolated=true, edges=true;
    for (int i=0; i<4; ++i) {
        if (i==0) CVBufferSetAttachment(source,CFSTR("test.frame"),CFSTR("first"),kCVAttachmentMode_ShouldPropagate);
        else CVBufferRemoveAttachment(source,CFSTR("test.frame"));
        CVPixelBufferLockBaseAddress(source,0);
        memset(CVPixelBufferGetBaseAddressOfPlane(source,0),100+i,ys*16);
        CVPixelBufferUnlockBaseAddress(source,0);
        __block CVPixelBufferRef next=NULL;
        BOOL accepted=[scale submit:source completion:^(CVPixelBufferRef out,NSError *){next=out;dispatch_semaphore_signal(done);}];
        if (!accepted || dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,15*NSEC_PER_SEC)) || !next) return 7;
        isolated &= next!=result && CVBufferHasAttachment(next,CFSTR("test.frame"))==(i==0);
        CVPixelBufferLockBaseAddress(next,kCVPixelBufferLock_ReadOnly);
        auto *nextY=(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(next,0);
        auto *nextUV=(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(next,1);
        size_t stride=CVPixelBufferGetBytesPerRowOfPlane(next,0);
        isolated &= abs(nextY[16*stride+16]-(100+i))<=1;
        edges &= abs(nextY[0]-(100+i))<=1 && abs(nextY[31*stride+31]-(100+i))<=1 &&
                 abs(nextUV[0]-95)<=1 && abs(nextUV[1]-165)<=1;
        CVPixelBufferUnlockBaseAddress(next,kCVPixelBufferLock_ReadOnly);
        CVPixelBufferRelease(next);
    }
    CVPixelBufferLockBaseAddress(result,kCVPixelBufferLock_ReadOnly);
    isolated &= ((uint8_t *)CVPixelBufferGetBaseAddressOfPlane(result,0))[16*outYS+4]==l;
    CVPixelBufferUnlockBaseAddress(result,kCVPixelBufferLock_ReadOnly);
    CVPixelBufferRelease(result);
    if (!edges) { fprintf(stderr,"Uniform frame changed at the boundary\n"); return 9; }
    if (!isolated) { fprintf(stderr,"Output pixels or attachments leaked across frames\n"); return 8; }
    CVBufferSetAttachment(source,kCVImageBufferTransferFunctionKey,kCVImageBufferTransferFunction_ITU_R_2100_HLG,kCVAttachmentMode_ShouldPropagate);
    __block BOOL rejected=NO; dispatch_semaphore_t hdrDone=dispatch_semaphore_create(0);
    [scale submit:source completion:^(CVPixelBufferRef out,NSError *e){rejected=(out==NULL && e!=nil);if(out)CVPixelBufferRelease(out);dispatch_semaphore_signal(hdrDone);}];
    dispatch_semaphore_wait(hdrDone,dispatch_time(DISPATCH_TIME_NOW,15*NSEC_PER_SEC));
    CVBufferSetAttachment(source,kCVImageBufferTransferFunctionKey,kCVImageBufferTransferFunction_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    NSDictionary *crop=@{(id)kCVImageBufferCleanApertureWidthKey:@8,(id)kCVImageBufferCleanApertureHeightKey:@8,
        (id)kCVImageBufferCleanApertureHorizontalOffsetKey:@0,(id)kCVImageBufferCleanApertureVerticalOffsetKey:@0};
    CVBufferSetAttachment(source,kCVImageBufferCleanApertureKey,(__bridge CFDictionaryRef)crop,kCVAttachmentMode_ShouldPropagate);
    __block BOOL cropRejected=NO;dispatch_semaphore_t cropDone=dispatch_semaphore_create(0);
    [scale submit:source completion:^(CVPixelBufferRef out,NSError *e){cropRejected=(out==NULL && e!=nil);if(out)CVPixelBufferRelease(out);dispatch_semaphore_signal(cropDone);}];
    dispatch_semaphore_wait(cropDone,dispatch_time(DISPATCH_TIME_NOW,15*NSEC_PER_SEC));
    CVPixelBufferRelease(source);
    CVPixelBufferRef full=NULL;
    bool fullCreated=CVPixelBufferCreate(NULL,16,16,kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,(__bridge CFDictionaryRef)attrs,&full)==kCVReturnSuccess;
    __block BOOL fullRange=NO;dispatch_semaphore_t fullDone=dispatch_semaphore_create(0);
    if(fullCreated) {
        [scale submit:full completion:^(CVPixelBufferRef out,NSError *e){fullRange=out && !e && CVPixelBufferGetPixelFormatType(out)==kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;if(out)CVPixelBufferRelease(out);dispatch_semaphore_signal(fullDone);}];
        dispatch_semaphore_wait(fullDone,dispatch_time(DISPATCH_TIME_NOW,15*NSEC_PER_SEC));
        CVPixelBufferRelease(full);
    }
    bool high=lanczos10(scale,kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange) &&
        lanczos10(scale,kCVPixelFormatType_420YpCbCr10BiPlanarFullRange);
    bool ok=high&&size&&format&&color&&clean&&pixels&&rejected&&cropRejected&&fullRange;
    printf("{\"ok\":%s,\"size\":%s,\"nv12\":%s,\"fullRange\":%s,\"colorAttachments\":%s,\"cleanAperture\":%s,\"gradientAndChroma\":%s,\"hdrRejected\":%s,\"cropRejected\":%s,\"sample\":[%d,%d,%d,%d],\"scope\":\"synthetic GPU component; no file playback or GUI\"}\n",ok?"true":"false",size?"true":"false",format?"true":"false",fullRange?"true":"false",color?"true":"false",clean?"true":"false",pixels?"true":"false",rejected?"true":"false",cropRejected?"true":"false",l,r,u,v);
    return ok?0:6;
}}
