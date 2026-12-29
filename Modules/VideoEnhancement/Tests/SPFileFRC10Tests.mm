#import "SPFileLanczosScaler.h"
#import "SPFRCEngine.h"
#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <set>

static void require(bool ok, const char *what) {
    if (!ok) { std::fprintf(stderr,"P010 FRC: %s\n",what);std::exit(1); }
}

// Each of sixteen stripes differs from its neighbours by one 10-bit code.
// Converting to eight bits would reduce the count to four distinct levels.
static constexpr int width=1280, height=720;
static CVPixelBufferRef fixture(OSType fmt) {
    CVPixelBufferRef frame=nullptr;
    NSDictionary *attrs=@{(id)kCVPixelBufferIOSurfacePropertiesKey:@{},(id)kCVPixelBufferMetalCompatibilityKey:@YES};
    require(!CVPixelBufferCreate(nullptr,width,height,fmt,(__bridge CFDictionaryRef)attrs,&frame),"allocation");
    CVBufferSetAttachment(frame,kCVImageBufferColorPrimariesKey,kCVImageBufferColorPrimaries_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(frame,kCVImageBufferYCbCrMatrixKey,kCVImageBufferYCbCrMatrix_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(frame,kCVImageBufferTransferFunctionKey,kCVImageBufferTransferFunction_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    require(!CVPixelBufferLockBaseAddress(frame,0),"source lock");
    for (int plane=0;plane<2;++plane) {
        auto *row=(uint16_t *)CVPixelBufferGetBaseAddressOfPlane(frame,plane);
        const auto stride=CVPixelBufferGetBytesPerRowOfPlane(frame,plane)/2;
        for (int y=0;y<(height>>plane);++y,row+=stride)
            for (int x=0;x<width;++x) row[x]=(plane ? (x%2 ? 515 : 513) : (480+x/(width/16)))<<6;
    }
    CVPixelBufferUnlockBaseAddress(frame,0);
    return frame;
}

static void inspect(CVPixelBufferRef frame, OSType fmt, int factor, const char *label) {
    require(frame && CVPixelBufferGetPixelFormatType(frame)==fmt,"range or precision lost");
    require(CVPixelBufferGetWidth(frame)==width*factor && CVPixelBufferGetHeight(frame)==height*factor,"geometry");
    require(CVBufferHasAttachment(frame,kCVImageBufferTransferFunctionKey),"missing transfer");
    require(!CVPixelBufferLockBaseAddress(frame,kCVPixelBufferLock_ReadOnly),"inspect lock");
    unsigned worst=0;
    std::set<unsigned> codes;
    for (int plane=0;plane<2;++plane) {
        const auto *data=(const uint16_t *)CVPixelBufferGetBaseAddressOfPlane(frame,plane);
        const size_t stride=CVPixelBufferGetBytesPerRowOfPlane(frame,plane)/2;
        const auto *row=data+stride*((height*factor)>>(1+plane));
        for (int i=0;i<16;++i) {
            int x=(2*i+1)*factor*(width/32);
            for(int c=0;c<=plane;++c) {
                const unsigned value=row[x+c];
                require(!(value&63),"misaligned P010 sample");
                const int nominal=plane ? (c ? 515 : 513) : (480+i);
                worst=std::max(worst,(unsigned)std::abs(int(value>>6)-nominal));
                if (!plane) codes.insert(value>>6);
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(frame,kCVPixelBufferLock_ReadOnly);
    std::printf("%s format=%u lumaLevels=%zu/16 maxError=%u\n",label,fmt,codes.size(),worst);
    require(codes.size()==16 && worst<=1,"ten-bit ramp degraded");
}

int main() { @autoreleasepool {
    auto device=MTLCreateSystemDefaultDevice();
    require(device && SPFRCEngine.isAvailable,"Apple frame-rate conversion unavailable");
    for (OSType fmt : {kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,kCVPixelFormatType_420YpCbCr10BiPlanarFullRange}) {
        auto a=fixture(fmt), b=fixture(fmt);
        NSError *error=nil;
        SPFrameBudgetMetal *metal=[[SPFrameBudgetMetal alloc] initWithDevice:device library:nil width:width height:height pixelFormat:fmt error:&error];
        require(metal && metal.tenBit && metal.outputPixelFormat==fmt,"P010 conversion setup");
        [metal adoptColorMatrixFromFrame:a];
        auto *engine=[[SPFRCEngine alloc] initWithMetal:metal sessions:1 outputCapacity:3 error:&error];
        require(engine!=nil,"FRC setup");
        auto *scaler=[[SPFileLanczosScaler alloc] initWithDevice:device width:width*2 height:height*2 error:&error];
        require(scaler && scaler.acceptsNativeFile10Bit,"Lanczos setup");
        dispatch_semaphore_t done=dispatch_semaphore_create(0);
        __block CVPixelBufferRef midpoint=nullptr, scaled=nullptr;
        require([engine submitPairWithFrameA:a frameB:b token:1 completion:^(uint64_t token,CVPixelBufferRef output,double,NSError *err){
            if (!err && token==1) midpoint=output;
            else if (output) CVPixelBufferRelease(output);
            dispatch_semaphore_signal(done);
        }],"submit FRC");
        require(!dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,30*NSEC_PER_SEC)),"FRC timeout");
        inspect(midpoint,fmt,1,"FRC");
        require([scaler submit:midpoint completion:^(CVPixelBufferRef output,NSError *err){
            if (!err) scaled=output;
            else if (output) CVPixelBufferRelease(output);
            dispatch_semaphore_signal(done);
        }],"submit scale");
        require(!dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,15*NSEC_PER_SEC)),"scale timeout");
        inspect(scaled,fmt,2,"FRC + Lanczos");
        [engine invalidate];
        CVPixelBufferRelease(scaled); CVPixelBufferRelease(midpoint);
        CVPixelBufferRelease(a); CVPixelBufferRelease(b);
    }
}}
