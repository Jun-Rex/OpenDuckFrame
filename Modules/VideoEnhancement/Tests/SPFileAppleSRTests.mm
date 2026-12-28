#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import "SPAppleLowLatencySR.h"
#import "SPFileAppleSRScaler.h"
#import "SPAppleVideoSR.h"
#import "SPFileAppleVideoSRScaler.h"

// Exercise factor ordering even if the current machine only offers one scale.
@interface TestScaleChoices : SPAppleLowLatencySR
@end
@implementation TestScaleChoices
+ (NSArray<NSNumber *> *)supportedFactorsForWidth:(int)width height:(int)height {
    return @[@2, @1, @1.25, @1.5, @8]; // 852 × 1.25 is odd. 8× exceeds the budget.
}
@end

static unsigned char detailSample(int plane, int x, int y) {
    if (plane) return (x%2 ? 170 : 100) + (y + x/2)%11;
    return ((x^y)&1 ? 180 : 60) + (x + 2*y)%31;
}

static CVPixelBufferRef detailFrame(int width, int height) {
    NSDictionary *attrs=@{(id)kCVPixelBufferIOSurfacePropertiesKey:@{},(id)kCVPixelBufferMetalCompatibilityKey:@YES};
    CVPixelBufferRef buffer=NULL;
    if (CVPixelBufferCreate(NULL,width,height,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,(__bridge CFDictionaryRef)attrs,&buffer)!=kCVReturnSuccess) return NULL;
    CVBufferSetAttachment(buffer,kCVImageBufferYCbCrMatrixKey,kCVImageBufferYCbCrMatrix_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(buffer,kCVImageBufferColorPrimariesKey,kCVImageBufferColorPrimaries_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(buffer,kCVImageBufferTransferFunctionKey,kCVImageBufferTransferFunction_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    CVPixelBufferLockBaseAddress(buffer,0);
    for (int plane=0; plane<2; ++plane) {
        auto *bytes=(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(buffer,plane);
        size_t stride=CVPixelBufferGetBytesPerRowOfPlane(buffer,plane);
        for (int y=0; y<(height>>plane); ++y)
            for (int x=0; x<width; ++x) bytes[y*stride+x]=detailSample(plane,x,y);
    }
    CVPixelBufferUnlockBaseAddress(buffer,0);
    return buffer;
}

static BOOL runAutomatic(SPFileLanczosScaler *scaler, CVPixelBufferRef input, int width, int height) {
    if (!scaler || !input || scaler.outputWidth != width || scaler.outputHeight != height) return NO;
    dispatch_semaphore_t done=dispatch_semaphore_create(0); __block BOOL valid=NO;
    BOOL accepted=[scaler submit:input ptsUs:1000000 completion:^(CVPixelBufferRef output,NSError *error){
        valid=output && !error && CVPixelBufferGetWidth(output)==(size_t)width && CVPixelBufferGetHeight(output)==(size_t)height &&
          CVPixelBufferGetPixelFormatType(output)==CVPixelBufferGetPixelFormatType(input);
        if(output) CVPixelBufferRelease(output); dispatch_semaphore_signal(done);
    }];
    return accepted && dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,45*NSEC_PER_SEC))==0 && valid;
}

static BOOL checkAutomaticDetail(int width, int height) {
    NSSize input=[SPAppleLowLatencySR inputSizeForWidth:width height:height preset:720];
    NSSize output=[SPAppleLowLatencySR automaticOutputForWidth:(int)input.width height:(int)input.height];
    BOOL native=input.width<width || input.height<height || (output.width<=width && output.height<=height);
    SPFileAppleSRScaler *scale=[[SPFileAppleSRScaler alloc] initWithSourceWidth:width sourceHeight:height outputWidth:0 outputHeight:0 error:NULL];
    if (!scale || scale.usesNativePassthrough!=native || scale.outputWidth!=(native?width:output.width) ||
        scale.outputHeight!=(native?height:output.height)) return NO;
    CVPixelBufferRef source=detailFrame(width,height);
    if (!source) return NO;
    dispatch_semaphore_t done=dispatch_semaphore_create(0);
    __block CVPixelBufferRef result=NULL;
    BOOL accepted=[scale submit:source ptsUs:123456 completion:^(CVPixelBufferRef frame,NSError *error){
        result=frame;
        dispatch_semaphore_signal(done);
    }];
    BOOL ok=accepted && !dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,10*NSEC_PER_SEC)) && result &&
        (result==source)==native && CVPixelBufferGetWidth(result)==(size_t)scale.outputWidth &&
        CVPixelBufferGetHeight(result)==(size_t)scale.outputHeight && CVPixelBufferGetPixelFormatType(result)==CVPixelBufferGetPixelFormatType(source);
    CVPixelBufferRelease(source);
    if (ok && native) {
        // Compare with the independent pattern, not the aliased source pointer.
        int maxError[2]={};
        CVPixelBufferLockBaseAddress(result,kCVPixelBufferLock_ReadOnly);
        for (int plane=0; plane<2; ++plane) {
            auto *bytes=(const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(result,plane);
            size_t stride=CVPixelBufferGetBytesPerRowOfPlane(result,plane);
            for (int y=0; y<(height>>plane); ++y)
                for (int x=0; x<width; ++x) {
                    int delta=abs(bytes[y*stride+x]-detailSample(plane,x,y));
                    if (delta>maxError[plane]) maxError[plane]=delta;
                }
        }
        CVPixelBufferUnlockBaseAddress(result,kCVPixelBufferLock_ReadOnly);
        printf("{\"nativeWidth\":%d,\"maxLumaError\":%d,\"maxChromaError\":%d}\n",width,maxError[0],maxError[1]);
        ok=maxError[0]==0 && maxError[1]==0;
    }
    if (result) CVPixelBufferRelease(result);
    return ok;
}

// A 1080p movie is enlarged whole when the halves fit the time, and says so when they don't.
static BOOL checkFull(void) {
    if ([SPAppleLowLatencySR automaticOutputForWidth:1920 height:1080].width < 1) return YES;
    auto make=^(int width,int height,int outWidth,int outHeight,NSString *variant,double rate) {
        return [[SPFileAppleSRScaler alloc] initWithSourceWidth:width sourceHeight:height outputWidth:outWidth outputHeight:outHeight
                                                       variant:variant picturesPerSecond:rate besideFrameGeneration:NO onTiming:nil error:NULL];
    };
    CVPixelBufferRef source=detailFrame(1920,1080);
    SPFileAppleSRScaler *fast=make(1920,1080,0,0,@"none",1), *slow=make(1920,1080,0,0,@"none",1e6);
    // 720p would reduce this one first.
    SPFileAppleSRScaler *between=make(1600,900,0,0,@"none",1), *reduced=make(1600,900,0,0,@"none",1e6);
    // Larger movies would lose detail, one session is enough for 720p, and Efficient keeps its cap.
    NSDictionary *checks=@{
        @"fast":@(!fast.usesNativePassthrough && !fast.tooSlow && runAutomatic(fast,source,2880,1620)),
        @"slow":@(slow.usesNativePassthrough && slow.tooSlow && slow.outputWidth==1920),
        @"never":@(make(1920,1080,0,0,@"none",INFINITY).tooSlow && make(1280,720,0,0,@"none",INFINITY).outputWidth==1920),
        @"between":@(between.outputWidth==3200 && !between.tooSlow),
        @"preserved":@(reduced.outputWidth==1600 && reduced.outputHeight==900 && reduced.usesNativePassthrough && reduced.tooSlow),
        @"larger":@(make(2560,1440,0,0,@"none",1).usesNativePassthrough),
        @"720p":@(make(1280,720,0,0,@"none",1e6).outputWidth==1920),
        @"efficient":@(make(1920,1080,0,0,@"efficient",1).outputWidth<1920),
        @"manual":@(make(1920,1080,2880,1620,@"none",1) && !make(1920,1080,2880,1620,@"none",1e6)),
    };
    CVPixelBufferRelease(source);
    BOOL ok=YES;
    for (NSString *name in checks) if (![checks[name] boolValue]) { ok=NO; printf("1080p in halves failed: %s\n",name.UTF8String); }
    return ok;
}

int main(int argc,const char **argv) { @autoreleasepool {
    if (argc!=2) return 2;
    AVURLAsset *asset=[AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[1]]] options:nil];
    AVAssetTrack *track=[[asset tracksWithMediaType:AVMediaTypeVideo] firstObject]; NSError *error=nil;
    AVAssetReader *reader=track?[[AVAssetReader alloc] initWithAsset:asset error:&error]:nil;
    AVAssetReaderTrackOutput *out=track?[[AVAssetReaderTrackOutput alloc] initWithTrack:track outputSettings:@{(id)kCVPixelBufferPixelFormatTypeKey:@(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),(id)kCVPixelBufferIOSurfacePropertiesKey:@{},(id)kCVPixelBufferMetalCompatibilityKey:@YES}]:nil;
    if (!reader || !out || ![reader canAddOutput:out]) return 3;
    [reader addOutput:out]; if (![reader startReading]) return 3;
    CMSampleBufferRef sample=[out copyNextSampleBuffer]; if (!sample) return 3;
    CVPixelBufferRef source=CMSampleBufferGetImageBuffer(sample); CMTime pts=CMSampleBufferGetPresentationTimeStamp(sample);
    NSArray<NSNumber *> *factors=[SPAppleLowLatencySR supportedFactorsForWidth:1280 height:720];
    BOOL supported=NO; for (NSNumber *f in factors) if (fabs(f.doubleValue-1.5)<0.0001) supported=YES;
    if (!supported) { printf("{\"ok\":false,\"supported\":false,\"reason\":\"720p x1.5 not supported by this device\"}\n"); CFRelease(sample); return 4; }
    SPFileAppleSRScaler *scaler=[[SPFileAppleSRScaler alloc] initWithSourceWidth:1280 sourceHeight:720 outputWidth:1920 outputHeight:1080 error:&error];
    if (!scaler) { fprintf(stderr,"prepare: %s\n",error.localizedDescription.UTF8String); CFRelease(sample);return 5; }
    __block BOOL invalidRejected=NO; [scaler submit:source ptsUs:INT64_MIN completion:^(CVPixelBufferRef output,NSError *failure){invalidRejected=!output && failure!=nil;if(output) CVPixelBufferRelease(output);}];
    dispatch_semaphore_t done=dispatch_semaphore_create(0); __block BOOL valid=NO; __block NSString *reason=@"";
    OSType expected=CVPixelBufferGetPixelFormatType(source);
    BOOL accepted=[scaler submit:source ptsUs:CMTimeConvertScale(pts,1000000,kCMTimeRoundingMethod_RoundHalfAwayFromZero).value completion:^(CVPixelBufferRef result,NSError *failure){
        valid=result && !failure && CVPixelBufferGetWidth(result)==1920 && CVPixelBufferGetHeight(result)==1080 && CVPixelBufferGetPixelFormatType(result)==expected;
        reason=failure.localizedDescription ?: @""; if(result)CVPixelBufferRelease(result); dispatch_semaphore_signal(done);
    }];
    BOOL completed=accepted && dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,30*NSEC_PER_SEC))==0;
    if(!completed||!valid) fprintf(stderr,"SR: %s\n",reason.UTF8String);
    NSSize input=[SPAppleLowLatencySR inputSizeForWidth:1280 height:720 preset:480];
    NSSize reduced=[SPAppleLowLatencySR efficientOutputForWidth:(int)input.width height:(int)input.height];
    BOOL ordering=NSEqualSizes(input,NSMakeSize(852,480)) &&
        NSEqualSizes([TestScaleChoices efficientOutputForWidth:852 height:480],NSMakeSize(1278,720)) &&
        NSEqualSizes([TestScaleChoices automaticOutputForWidth:852 height:480],NSMakeSize(1704,960));
    SPFileAppleSRScaler *light=[[SPFileAppleSRScaler alloc] initWithSourceWidth:1280 sourceHeight:720 outputWidth:0 outputHeight:0 variant:@"efficient" error:&error];
    BOOL efficient=!light.usesNativePassthrough && runAutomatic(light,source,(int)reduced.width,(int)reduced.height);
    SPFileAppleSRScaler *explicitSize=[[SPFileAppleSRScaler alloc] initWithSourceWidth:1280 sourceHeight:720 outputWidth:1920 outputHeight:1080 variant:@"efficient" error:&error];
    BOOL manual=!explicitSize.usesNativePassthrough && runAutomatic(explicitSize,source,1920,1080);
    printf("{\"factorOrder\":%s,\"efficient\":%s,\"efficientOutput\":\"%dx%d\",\"manualUnchanged\":%s}\n",
           ordering?"true":"false",efficient?"true":"false",light.outputWidth,light.outputHeight,manual?"true":"false");
    BOOL lowAuto=checkAutomaticDetail(1920,1080) && checkAutomaticDetail(1600,900);
    BOOL detail4K=checkAutomaticDetail(3840,2160);
    BOOL upscaled720=checkAutomaticDetail(1280,720);
    BOOL full=checkFull();
    printf("{\"fullHDInHalves\":%s}\n",full?"true":"false");
    CVPixelBufferRef fullHD=detailFrame(1920,1080);
    NSSize videoInput=[SPAppleVideoSR automaticInputForWidth:1920 height:1080];
    NSSize videoOutput=[SPAppleVideoSR automaticOutputForWidth:(int)videoInput.width height:(int)videoInput.height];
    BOOL videoReady=videoInput.width>0 && videoOutput.width>0 && [SPAppleVideoSR isReadyForWidth:(int)videoInput.width height:(int)videoInput.height scale:(int)(videoOutput.width/videoInput.width)];
    SPFileAppleVideoSRScaler *autoVideo=videoReady ? [[SPFileAppleVideoSRScaler alloc] initWithSourceWidth:1920 sourceHeight:1080 outputWidth:0 outputHeight:0 error:&error] : nil;
    BOOL videoAuto=videoReady && runAutomatic(autoVideo,fullHD,(int)videoOutput.width,(int)videoOutput.height);
    if(fullHD) CVPixelBufferRelease(fullHD);
    CFRelease(sample); BOOL ok=completed&&valid&&invalidRejected&&lowAuto&&detail4K&&upscaled720&&videoAuto&&ordering&&efficient&&manual&&full;
    printf("{\"ok\":%s,\"supported\":%s,\"decodedNV12\":true,\"output\":\"1920x1080 NV12\",\"invalidPTSRejected\":%s,\"automaticLowFrom1080\":%s,\"automaticVideoFrom1080\":%s,\"videoModelReady\":%s,\"scope\":\"actual Apple SR frames and NV12 conversion; no UI, drawable, sustained playback or A/V sync\"}\n",ok?"true":"false",supported?"true":"false",invalidRejected?"true":"false",lowAuto?"true":"false",videoAuto?"true":"false",videoReady?"true":"false"); return ok?0:6;
} }
