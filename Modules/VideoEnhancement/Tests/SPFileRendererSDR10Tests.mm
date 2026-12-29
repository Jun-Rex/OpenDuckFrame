// No window or media file: sample only this test's own synthetic CAMetalDrawable.
#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import "SPMetalRenderer.h"
#import "SPFileLanczosScaler.h"
#if SP_TEST_METALFX
#import "SPFileMetalFXScaler.h"
#endif
#if SP_TEST_APPLE_SR
#import "SPFRCEngine.h"
#import "SPFileAppleSRScaler.h"
#endif
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <set>

@interface SPTestLayer : CAMetalLayer
@property (atomic, strong) id<MTLTexture> observed;
@property (atomic) BOOL refuse10;
@property (atomic) int misses;
@property (atomic) int attempts;
@end

@implementation SPTestLayer
- (void)setPixelFormat:(MTLPixelFormat)fmt {
    if (fmt == MTLPixelFormatBGR10A2Unorm) {
        self.attempts++;
        if (self.refuse10) return;
    }
    [super setPixelFormat:fmt];
}
- (id<CAMetalDrawable>)nextDrawable {
    if (self.pixelFormat == MTLPixelFormatBGR10A2Unorm && self.misses > 0) {
        self.misses--;
        return nil;
    }
    id<CAMetalDrawable> drawable = [super nextDrawable];
    self.observed = drawable.texture;
    return drawable;
}
@end

static void check(bool valid, const char *stage) {
    if (!valid) { fprintf(stderr, "SDR layer: %s\n", stage); exit(1); }
}

static void waitFor(BOOL (^ready)(void)) {
    NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:5];
    while (!ready() && limit.timeIntervalSinceNow > 0)
        [[NSRunLoop mainRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:.005]];
    check(ready(), "timed out");
}

#if SP_TEST_APPLE_SR
static constexpr int width = 1280, height = 720;
#else
static constexpr int width = 256, height = 64;
#endif
static constexpr int stripes = 32;
static constexpr OSType video10 = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange;
static constexpr OSType full10 = kCVPixelFormatType_420YpCbCr10BiPlanarFullRange;
static constexpr OSType video8 = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;

static CVPixelBufferRef fixture(OSType fmt) {
    CVPixelBufferRef b = nullptr;
    NSDictionary *attrs = @{(id)kCVPixelBufferIOSurfacePropertiesKey:@{}, (id)kCVPixelBufferMetalCompatibilityKey:@YES};
    check(!CVPixelBufferCreate(nullptr,width,height,fmt,(__bridge CFDictionaryRef)attrs,&b), "source");
    CVBufferSetAttachment(b,kCVImageBufferColorPrimariesKey,kCVImageBufferColorPrimaries_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(b,kCVImageBufferYCbCrMatrixKey,kCVImageBufferYCbCrMatrix_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(b,kCVImageBufferTransferFunctionKey,kCVImageBufferTransferFunction_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    check(!CVPixelBufferLockBaseAddress(b,0), "source lock");
    for (int p = 0; p < 2; ++p) {
        auto *row = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(b,p);
        const auto stride = CVPixelBufferGetBytesPerRowOfPlane(b,p);
        for (int y = 0; y < (height >> p); ++y, row += stride) {
            for (int x = 0; x < width; ++x) {
                const int code = p ? 512 : 480 + x / (width / stripes);
                if (fmt == video8) row[x] = code >> 2;
                else ((uint16_t *)row)[x] = code << 6;
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(b,0);
    return b;
}

static void configure(SPMetalRenderer *renderer, int transfer = 1, bool edr = false) {
    [renderer updateOutputModeWithMaxEDR:1 potentialEDR:edr ? 2 : 1];
    [renderer setColorimetryWithPrimaries:1 transfer:transfer colorspace:1 range:1 peakNits:1000];
    __block BOOL done = NO;
    [renderer synchronizeOutputModeWithCompletion:^(BOOL ready) { check(ready, "pipeline"); done = YES; }];
    waitFor(^BOOL{ return done; });
}

static id<MTLTexture> render(SPMetalRenderer *renderer, SPTestLayer *layer, CVPixelBufferRef b,
                            CVPixelBufferRef original = nullptr) {
    uint64_t initial = renderer.committedFrameCount;
    layer.observed = nil;
    dispatch_semaphore_t present = dispatch_semaphore_create(0);
    check([renderer renderPixelBuffer:b original:original ptsUs:initial * 41667 presented:^(double) {
        dispatch_semaphore_signal(present);
    }], "submit");
    waitFor(^BOOL{ return renderer.committedFrameCount > initial; });
    check(!dispatch_semaphore_wait(present, dispatch_time(DISPATCH_TIME_NOW, 3*NSEC_PER_SEC)), "drawable completion");
    check(layer.observed && layer.observed.pixelFormat == layer.pixelFormat && !renderer.hardRenderFailureCount,
          "unexpected drawable");
    return layer.observed;
}

#if SP_TEST_METALFX
@interface SPDisplayScaleProbe : SPFileMetalFXScaler
@property (atomic, strong) id<MTLTexture> rgb;
@property (atomic) BOOL refuse;
@property (atomic) NSUInteger buffered;
@end
@implementation SPDisplayScaleProbe
- (id<MTLTexture>)encodeForPresentation:(CVPixelBufferRef)b ptsUs:(int64_t)pts command:(id<MTLCommandBuffer>)cmd {
    self.rgb = self.refuse ? nil : [super encodeForPresentation:b ptsUs:pts command:cmd];
    return self.rgb;
}
- (BOOL)submit:(CVPixelBufferRef)b ptsUs:(int64_t)pts completion:(void (^)(CVPixelBufferRef,NSError *))done {
    self.buffered++;
    return [super submit:b ptsUs:pts completion:done];
}
@end

// The result of the scale pass and the actual SDR drawable must agree
// even across saturated color boundaries with the same brightness.
static void checkSpatialDraw(OSType format) {
    const bool ten=format!=video8;
    const int w=width*2,h=height*2;
    auto layer=[SPTestLayer layer];
    layer.drawableSize=CGSizeMake(w,h);
    auto renderer=[[SPMetalRenderer alloc] initWithLayer:layer logId:742];
    layer.framebufferOnly=NO;
    [renderer setViewportPixelSize:CGSizeMake(w,h)];
    configure(renderer);
    auto b=fixture(format);
    check(!CVPixelBufferLockBaseAddress(b,0),"color band lock");
    for (int y=0;y<height/2;++y) {
        auto *row=static_cast<uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(b,1))+
            y*CVPixelBufferGetBytesPerRowOfPlane(b,1);
        for (int x=0;x<width;++x) {
            int v=512+((x&1) ? ((x/8)%2 ? 157 : -157) : ((x/4+y/4)%2 ? 122 : -122));
            if (ten) reinterpret_cast<uint16_t *>(row)[x]=v<<6;
            else row[x]=v>>2;
        }
    }
    CVPixelBufferUnlockBaseAddress(b,0);
    auto scale=[[SPDisplayScaleProbe alloc] initWithDevice:renderer.device sourceWidth:width sourceHeight:height
        outputWidth:w outputHeight:h sourceFormat:format error:nullptr];
    check(scale && [scale prepareDenoising:@"medium" error:nullptr],"file MetalFX");
    [renderer setFileLanczosScaler:scale];
    auto shown=render(renderer,layer,b);
    auto ref=scale.rgb;
    check(!renderer.fileScaleStatus.length && ref && !scale.buffered && ref.pixelFormat==MTLPixelFormatRGBA16Float &&
          ref.width==w && ref.height==h && shown.width==w && shown.height==h &&
          shown.pixelFormat==(ten ? MTLPixelFormatBGR10A2Unorm : MTLPixelFormatBGRA8Unorm),"RGB draw");
    auto data=[renderer.device newBufferWithLength:w*12 options:MTLResourceStorageModeShared];
    auto queue=[renderer.device newCommandQueue];
    auto command=[queue commandBuffer];
    auto blit=[command blitCommandEncoder];
    auto read=[&](id<MTLTexture> texture,int offset,int bytes) {
        [blit copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,h/2,0)
            sourceSize:MTLSizeMake(w,1,1) toBuffer:data destinationOffset:offset
            destinationBytesPerRow:w*bytes destinationBytesPerImage:w*bytes];
    };
    read(ref,0,8); read(shown,w*8,4);
    [blit endEncoding]; [command commit]; [command waitUntilCompleted];
    check(command.status==MTLCommandBufferStatusCompleted,"color band readback");
    const auto *colors=static_cast<const __fp16 *>(data.contents);
    const auto *pixels=static_cast<const uint32_t *>(data.contents)+2*w;
    const int bits=ten ? 10 : 8, mask=(1<<bits)-1;
    int worst=0, chroma=0;
    for (int x=0;x<w;++x) {
        chroma=std::max(chroma,int(255*std::abs(float(colors[4*x])-float(colors[4*x+2]))));
        for (int k=0;k<3;++k) {
            int expected=int(std::lround(std::clamp(float(colors[4*x+2-k]),0.f,1.f)*mask));
            int actual=(pixels[x]>>(bits*k))&mask;
            worst=std::max(worst,std::abs(expected-actual));
        }
    }
    check(chroma>32 && worst<=1,"additional chroma subsampling in display");
    check(![scale encodeForPresentation:b ptsUs:42 command:[queue commandBuffer]],
          "second GPU queue accessed the renderer's working textures");
    scale.refuse=YES;
    render(renderer,layer,b);
    check(!scale.rgb && scale.buffered==1 && !renderer.fileScaleStatus.length,"same-picture buffer fallback");
    scale.refuse=NO;
    [renderer setFileViewMode:2]; render(renderer,layer,b,b);
    check(!scale.rgb && scale.buffered==2,"comparison uses the paired buffers");
    [renderer setFileViewMode:1]; render(renderer,layer,b,b);
    check(!scale.rgb && scale.buffered==2,"original bypasses the scaler");
    [renderer setFileViewMode:0]; render(renderer,layer,b);
    check(scale.rgb && scale.buffered==2,"display scaling resumes");
    printf("MetalFX %u scale and display max error %d, fallback and view switching passed\n",format,worst);
    [renderer setFileLanczosScaler:nil];
    CVPixelBufferRelease(b);
}
#endif

static void ramp(id<MTLTexture> texture, OSType fmt, const char *name) {
    const bool ten = texture.pixelFormat == MTLPixelFormatBGR10A2Unorm;
    check(ten || texture.pixelFormat == MTLPixelFormatBGRA8Unorm, "non-SDR format");
    auto queue = [texture.device newCommandQueue];
    auto data = [texture.device newBufferWithLength:width*4 options:MTLResourceStorageModeShared];
    auto cmd = [queue commandBuffer];
    auto blit = [cmd blitCommandEncoder];
    [blit copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,height/2,0)
               sourceSize:MTLSizeMake(width,1,1) toBuffer:data destinationOffset:0
   destinationBytesPerRow:width*4 destinationBytesPerImage:width*4];
    [blit endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    check(cmd.status == MTLCommandBufferStatusCompleted, "row readback");
    std::set<unsigned> levels;
    int worst = 0;
    for (int i = 0; i < stripes; ++i) {
        const uint32_t sample = ((const uint32_t *)data.contents)[(2*i+1)*width/(2*stripes)];
        const int bits = ten ? 10 : 8;
        const int mask = (1 << bits) - 1;
        const int y = 480 + i;
        const double value = fmt == full10 ? y / 1023. :
                             fmt == video10 ? (y-64)/876. : ((y>>2)-16)/219.;
        const int expected = (int)std::lround(value*mask);
        for (int channel = 0; channel < 3; ++channel) {
            const int code = (sample >> (channel*bits)) & mask;
            if (!channel) levels.insert(code);
            worst = std::max(worst, std::abs(code-expected));
        }
    }
    printf("%s fmt=%lu levels=%zu/%d max_rgb_error=%d\n",name,texture.pixelFormat,levels.size(),stripes,worst);
    check(ten == (fmt != video8) && levels.size() == (ten ? stripes : stripes/4) && worst <= 1, "precision loss");
}

static void checkFallback(CVPixelBufferRef source, bool refuse, int misses) {
    auto *layer = [SPTestLayer layer];
    auto *r = [[SPMetalRenderer alloc] initWithLayer:layer logId:720];
    [r setViewportPixelSize:CGSizeMake(width,height)];
    layer.refuse10 = refuse;
    layer.misses = misses;
    configure(r);
    const auto expected = refuse || misses > 1 ? MTLPixelFormatBGRA8Unorm : MTLPixelFormatBGR10A2Unorm;
    for (int i = 0; i < 2; ++i) {
        check(render(r,layer,source).pixelFormat == expected, "drawable fallback");
        check(!layer.wantsExtendedDynamicRangeContent && layer.attempts == 1, "fallback reattempt/EDR");
    }
    // A timeout is transient. Publishing a new stream gets a fresh chance.
    if (!refuse && misses > 1) {
        layer.misses = 0;
        configure(r);
        check(render(r,layer,source).pixelFormat == MTLPixelFormatBGR10A2Unorm, "next stream recovery");
    }
    [r discardPendingSubmits];
}

#if SP_TEST_APPLE_SR
static void checkCombined(SPMetalRenderer *r, SPTestLayer *layer) {
    NSError *error = nil;
    auto *sr = [[SPFileAppleSRScaler alloc] initWithSourceWidth:width sourceHeight:height
        outputWidth:1920 outputHeight:1080 error:&error];
    check(sr && !sr.usesNativePassthrough && sr.acceptsNativeFile10Bit,"Apple SR setup");
    [r setFileLanczosScaler:sr];
    for (auto fmt : {video10, full10}) {
        auto a = fixture(fmt), b = fixture(fmt);
        auto *metal = [[SPFrameBudgetMetal alloc] initWithDevice:r.device library:nil
            width:width height:height pixelFormat:fmt error:&error];
        check(metal && metal.tenBit && metal.outputPixelFormat == fmt, "FRC conversion");
        [metal adoptColorMatrixFromFrame:a];
        auto *engine = [[SPFRCEngine alloc] initWithMetal:metal sessions:1 outputCapacity:3 error:&error];
        check(engine != nil, "FRC setup");
        __block CVPixelBufferRef midpoint = nullptr;
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        check([engine submitPairWithFrameA:a frameB:b token:7
            completion:^(uint64_t token, CVPixelBufferRef output, double, NSError *err) {
                if (!err && token == 7) midpoint = output;
                else if (output) CVPixelBufferRelease(output);
                dispatch_semaphore_signal(done);
        }], "FRC submit");
        check(!dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,10*NSEC_PER_SEC)) &&
              midpoint && CVPixelBufferGetPixelFormatType(midpoint) == fmt, "FRC completion");
        ramp(render(r,layer,midpoint,a),fmt,"Apple FRC + Apple SR + drawable");
        check(!r.fileScaleStatus.length && !layer.wantsExtendedDynamicRangeContent, "SR fallback or EDR");
        [engine invalidate];
        CVPixelBufferRelease(a);
        CVPixelBufferRelease(b);
        CVPixelBufferRelease(midpoint);
    }
    [r setFileLanczosScaler:nil];
}
#endif

int main() { @autoreleasepool {
    setbuf(stdout, nullptr);
#if SP_TEST_METALFX
    for (auto format : {video8,video10,full10}) @autoreleasepool { checkSpatialDraw(format); }
#endif
    auto *layer = [SPTestLayer layer];
    layer.drawableSize = CGSizeMake(width,height);
    auto *r = [[SPMetalRenderer alloc] initWithLayer:layer logId:719];
    check(r != nil, "Metal device");
    layer.framebufferOnly = NO;
    [r setViewportPixelSize:CGSizeMake(width,height)];
    configure(r);
    CGColorSpaceRef tag = CGColorSpaceRetain(layer.colorspace);
    check(tag != nullptr, "missing SDR tag");
    auto eight = fixture(video8), limited = fixture(video10), full = fixture(full10);
    ramp(render(r,layer,eight),video8,"NV12");
    ramp(render(r,layer,limited),video10,"P010 video");
    check(!layer.wantsExtendedDynamicRangeContent && CFEqual(tag,layer.colorspace), "video tag or EDR changed");
    ramp(render(r,layer,full),full10,"P010 full");
    check(!layer.wantsExtendedDynamicRangeContent && CFEqual(tag,layer.colorspace), "full tag or EDR changed");
    NSError *error = nil;
    auto *scale = [[SPFileLanczosScaler alloc] initWithDevice:r.device width:width*2 height:height*2 error:&error];
    check(scale != nil,"scaler");
    [r setFileLanczosScaler:scale];
    ramp(render(r,layer,limited,full),video10,"scaled P010");
    check(!r.fileScaleStatus.length, "scaler fallback");
    [r setFileLanczosScaler:nil];
#if SP_TEST_APPLE_SR
    checkCombined(r,layer);
#endif
    check(render(r,layer,eight,limited).pixelFormat == MTLPixelFormatBGR10A2Unorm, "mixed-depth generated frame flipped layer");
    ramp(render(r,layer,eight),video8,"back to NV12");
    CVBufferRemoveAttachment(full,kCVImageBufferColorPrimariesKey);
    check(render(r,layer,full).pixelFormat == MTLPixelFormatBGRA8Unorm, "untagged");
    configure(r,1,true);
    ramp(render(r,layer,limited),video10,"EDR-capable SDR");
    check(!layer.wantsExtendedDynamicRangeContent && CFEqual(tag,layer.colorspace), "SDR enabled EDR");
    [r setSDRBoostEnabled:YES];
    check(render(r,layer,limited).pixelFormat == MTLPixelFormatRGBA16Float &&
          layer.wantsExtendedDynamicRangeContent, "explicit SDR boost");
    [r setSDRBoostEnabled:NO];
    ramp(render(r,layer,limited),video10,"boost disabled");
    check(!layer.wantsExtendedDynamicRangeContent && CFEqual(tag,layer.colorspace), "boost disabled tag");
    configure(r,16,true);
    CVBufferSetAttachment(full,kCVImageBufferTransferFunctionKey,kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ,
                          kCVAttachmentMode_ShouldPropagate);
    check(render(r,layer,full).pixelFormat == MTLPixelFormatRGBA16Float &&
          layer.wantsExtendedDynamicRangeContent, "HDR passthrough");
    configure(r,16,false);
    check(render(r,layer,full).pixelFormat == MTLPixelFormatBGRA8Unorm &&
          !layer.wantsExtendedDynamicRangeContent, "HDR tone map");
    configure(r);
    ramp(render(r,layer,eight),video8,"new SDR stream");
    check(CFEqual(tag,layer.colorspace),"lost BT.709 tag");
    [r discardPendingSubmits];
    checkFallback(limited,true,0);
    checkFallback(limited,false,1);
    checkFallback(limited,false,16);
    CGColorSpaceRelease(tag);
    CVPixelBufferRelease(eight); CVPixelBufferRelease(limited); CVPixelBufferRelease(full);
    puts("PASS synthetic drawable precision and output-mode transitions; no panel or window");
}}
