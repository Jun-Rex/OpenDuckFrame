#import "SPFileLowLatencyEngine.h"
#import "SPLowLatencyEngine.h"
#import "SPFileColorTransfer.h"
#import <Accelerate/Accelerate.h>
#import <VideoToolbox/VideoToolbox.h>
#include <atomic>
#include <cmath>
#include <algorithm>
#include <cstring>
#include <vector>
#include "SPFileMotionRefinement.hpp"
#include "SPFileOutputPool.hpp"

static NSError *SPFileLLError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"OpenDuckFrame.FileLowLatency" code:code userInfo:@{NSLocalizedDescriptionKey:message}];
}

// Keep the established inference geometry. Recheck it with the real first pair
// even when preflight has already started a session for the expected cadence.
static void SPFileLLFit(int &width, int &height, double phasesPerSecond) {
    if (phasesPerSecond > 80 && int64_t(width) * height > 1600 * 1000) {
        width = width * 3 / 4 & ~1;
        height = height * 3 / 4 & ~1;
    }
}
static BOOL SPFileLLCompatible(CVPixelBufferRef b, int width, int height, OSType format) {
    if (!b || CVPixelBufferGetWidth(b)!=(size_t)width || CVPixelBufferGetHeight(b)!=(size_t)height ||
        CVPixelBufferGetPixelFormatType(b)!=format ||
        (format!=kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange && format!=kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) ||
        !CGRectEqualToRect(CVImageBufferGetCleanRect(b),CGRectMake(0,0,width,height))) return NO;
    CFTypeRef matrix=CVBufferCopyAttachment(b,kCVImageBufferYCbCrMatrixKey,NULL);
    CFTypeRef primaries=CVBufferCopyAttachment(b,kCVImageBufferColorPrimariesKey,NULL);
    CFTypeRef transfer=CVBufferCopyAttachment(b,kCVImageBufferTransferFunctionKey,NULL);
    BOOL matrixOK=matrix && CFEqual(matrix,kCVImageBufferYCbCrMatrix_ITU_R_709_2);
    BOOL primariesOK=primaries && CFEqual(primaries,kCVImageBufferColorPrimaries_ITU_R_709_2);
    BOOL valid=matrixOK && primariesOK && transfer && CFEqual(transfer,kCVImageBufferTransferFunction_ITU_R_709_2);
    if(matrix)CFRelease(matrix); if(primaries)CFRelease(primaries); if(transfer)CFRelease(transfer);
    return valid;
}
static CVPixelBufferRef SPFileLLConvert(VTPixelTransferSessionRef transfer, SPFileOutputPool &pool,
                                        CVPixelBufferRef generated, CVPixelBufferRef original,
                                        int inferenceWidth, int inferenceHeight) {
    if (!generated || CVPixelBufferGetWidth(generated) != (size_t)inferenceWidth ||
        CVPixelBufferGetHeight(generated) != (size_t)inferenceHeight) return NULL;
    const int width = (int)CVPixelBufferGetWidth(original), height = (int)CVPixelBufferGetHeight(original);
    if (inferenceWidth == width && inferenceHeight == height &&
        CVPixelBufferGetPixelFormatType(generated) == CVPixelBufferGetPixelFormatType(original)) {
        CVBufferPropagateAttachments(original,generated);
        return CVPixelBufferRetain(generated);
    }
    // Fit only the generated frame. Resize and restore the source range in
    // one VT pass, without a full-size BGRA intermediate or changing A and B.
    if (!transfer || !SPConfigureFileColorTransfer(transfer, original, YES)) return NULL;
    CVPixelBufferRef result = pool.create(original, width, height);
    if (!result) return NULL;
    if (VTPixelTransferSessionTransferImage(transfer, generated, result) != noErr) {
        CVPixelBufferRelease(result);
        return NULL;
    }
    CVBufferPropagateAttachments(original, result);
    return result;
}

// Interpolation softens moving detail, so generated pictures would alternate with sharper
// originals. Add back what a small blur removes, more when inference ran at a smaller size.
// This runs before the repairs below, which copy original pixels and need no help.
static void SPFileLLRestoreDetail(CVPixelBufferRef generated, int inferenceWidth, std::vector<uint8_t> &scratch) {
    if (inferenceWidth <= 0 || CVPixelBufferLockBaseAddress(generated, 0) != kCVReturnSuccess) return;
    const size_t width = CVPixelBufferGetWidthOfPlane(generated, 0), height = CVPixelBufferGetHeightOfPlane(generated, 0);
    vImage_Buffer luma = {CVPixelBufferGetBaseAddressOfPlane(generated, 0), height, width, CVPixelBufferGetBytesPerRowOfPlane(generated, 0)};
    scratch.resize(width * height);
    vImage_Buffer copy = {scratch.data(), height, width, width};
    const double reduction = double(width) / inferenceWidth;
    // Strength 16 / divisor: 0.4 at the original size.
    const int divisor = std::max(16, (int)lround(40 / (reduction * reduction)));
    const int16_t kernel[9] = {-1, -2, -1, -2, (int16_t)(divisor + 12), -2, -1, -2, -1};
    if (vImageCopyBuffer(&luma, &copy, 1, kvImageNoFlags) == kvImageNoError)
        vImageConvolve_Planar8(&copy, &luma, NULL, 0, 0, kernel, 3, 3, divisor, 0, kvImageEdgeExtend);
    CVPixelBufferUnlockBaseAddress(generated, 0);
}

@implementation SPFileLowLatencyEngine {
    dispatch_queue_t _queue, _details;
    SPLowLatencyEngine *_engine;
    VTPixelTransferSessionRef _toNV12;
    SPFileOutputPool _restored;
    std::vector<uint8_t> _scratch;
    std::atomic<bool> _busy;
    uint64_t _epoch;
    int _width,_height;
    double _expectedPhaseRate;
    int _initialWidth, _initialHeight;
    NSTimeInterval _retryNativeAfter;
    OSType _format;
    BOOL _ready;
}

// Both inputs and the owned output are 8-bit NV12 at the same even dimensions.
// Preserve unchanged detail (e.g. hardcoded subtitles). Protect a one-tile halo around every changed pixel.
+ (void)restoreStillFrom:(CVPixelBufferRef)previous current:(CVPixelBufferRef)current
                midpoint:(CVPixelBufferRef)output {
    const int width=(int)CVPixelBufferGetWidth(output), height=(int)CVPixelBufferGetHeight(output);
    struct Lock {
        CVPixelBufferRef buffer;
        CVPixelBufferLockFlags flags;
        uint8_t *data[2];
        size_t stride[2];
        Lock(CVPixelBufferRef b, CVPixelBufferLockFlags f) : buffer(b), flags(f) {
            if (CVPixelBufferLockBaseAddress(b,f)!=kCVReturnSuccess) { buffer=NULL; return; }
            for (int p=0;p<2;p++) {
                data[p]=(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(b,p);
                stride[p]=CVPixelBufferGetBytesPerRowOfPlane(b,p);
            }
        }
        ~Lock() { if (buffer) CVPixelBufferUnlockBaseAddress(buffer,flags); }
        bool valid() const { return buffer && data[0] && data[1]; }
    };
    // Ignore extended pixels and row padding. A UV row has half as many
    // samples as a Y row, each sample containing two interleaved bytes.
    Lock a(previous,kCVPixelBufferLock_ReadOnly), b(current,kCVPixelBufferLock_ReadOnly);
    if (!a.valid() || !b.valid()) return;
    constexpr int tile=32;
    int left=width, right=0, top=height, bottom=0;
    auto differs=[&](int x,int y){
        int bytes=std::min(tile,width-x), end=std::min(y+tile,height);
        for (int p=0;p<2;p++) {
            for (int r=y>>p;r<(end>>p);r++) {
                if (memcmp(a.data[p]+r*a.stride[p]+x,b.data[p]+r*b.stride[p]+x,bytes)) return true;
            }
        }
        return false;
    };
    // A fast object can cross identical background between its endpoints.
    // Only the outer strips qualify for unconditional restoration. Inside
    // the bounds, keep the model output unless both inputs support a repair.
    for (int y=0;y<height;y+=tile) for (int x=0;x<width;x+=tile) {
        if (!differs(x,y)) continue;
        left=std::min(left,std::max(0,x-tile));
        right=std::max(right,std::min(width,x+2*tile));
        top=std::min(top,std::max(0,y-tile));
        bottom=std::max(bottom,std::min(height,y+2*tile));
    }
    Lock dst(output,0);
    if (!dst.valid()) return;
    if (left<right && top<bottom) {
        auto frame=[](const Lock &l) -> SPFileMotion::Frame {
            return {{l.data[0],l.stride[0]}, {l.data[1],l.stride[1]}};
        };
        SPFileMotion::refine(frame(a),frame(b),frame(dst),width,height,{left,top,right,bottom});
        if (!left && !top && right==width && bottom==height) return;
    }
    for (int p=0;p<2;p++) {
        for (int r=0;r<(height>>p);r++) {
            auto *to=dst.data[p]+r*dst.stride[p];
            const auto *from=b.data[p]+r*b.stride[p];
            if (r<(top>>p) || r>=(bottom>>p)) {
                memcpy(to,from,width);
            } else {
                if (left) memcpy(to,from,left);
                if (right<width) memcpy(to+right,from+right,width-right);
            }
        }
    }
}

- (instancetype)init {
    if (!(self=[super init])) return nil;
    _queue=dispatch_queue_create("app.openduckframe.file-lowlatency",DISPATCH_QUEUE_SERIAL);
    _details = dispatch_queue_create("app.openduckframe.file-lowlatency.details", DISPATCH_QUEUE_SERIAL);
    _busy.store(false); return self;
}
- (instancetype)initWithSourceFPS:(double)fps pictures:(double)pictures {
    if (!(self = [self init])) return nil;
    if (fps > 0 && std::isfinite(fps) && pictures > 2 && std::isfinite(pictures)) {
        // The first group starts on the source. Phases at 15/16 or beyond round
        // to the next original. A submission can contain up to four eighths.
        const double phases = std::min(4., std::ceil(pictures * 15 / 16) - 1);
        if (phases > 1) _expectedPhaseRate = phases * fps;
    }
    return self;
}
- (BOOL)usesFileEighthPhases { return YES; }
- (CGSize)fileInferenceSize {
    @synchronized(self) {
        return _ready ? CGSizeMake(_engine.width, _engine.height) : CGSizeZero;
    }
}
- (void)dealloc { if (_toNV12) CFRelease(_toNV12); }
- (void)invalidate {
    @synchronized(self) { _epoch++; _ready=NO; }
    dispatch_async(_queue, ^{ [self->_engine invalidate]; self->_engine=nil; });
}
- (void)prepareWithSample:(CVPixelBufferRef)sample completion:(void (^)(BOOL,NSString *))completion {
    if (!sample || !completion) { if(completion)completion(NO,@"文件视频帧尚未就绪。"); return; }
    int w=(int)CVPixelBufferGetWidth(sample),h=(int)CVPixelBufferGetHeight(sample);
    OSType format=CVPixelBufferGetPixelFormatType(sample);
    if (w<2 || h<2 || (w&1) || (h&1) || !SPFileLLCompatible(sample,w,h,format)) {
        CFTypeRef m=CVBufferCopyAttachment(sample,kCVImageBufferYCbCrMatrixKey,NULL);
        CFTypeRef p=CVBufferCopyAttachment(sample,kCVImageBufferColorPrimariesKey,NULL);
        CFTypeRef t=CVBufferCopyAttachment(sample,kCVImageBufferTransferFunctionKey,NULL);
        NSLog(@"[FileLowLatency] rejected %dx%d format=%u clean=%@ matrix=%@ primaries=%@ transfer=%@",w,h,(unsigned)format,NSStringFromRect(CVImageBufferGetCleanRect(sample)),(__bridge id)m,(__bridge id)p,(__bridge id)t);
        if(m)CFRelease(m);if(p)CFRelease(p);if(t)CFRelease(t);
        completion(NO,@"文件低延迟插帧当前需要完整的 SDR 8 位 NV12 和 BT.709 色彩。"); return;
    }
    CVPixelBufferRetain(sample); uint64_t seen; @synchronized(self) { seen=_epoch; }
    dispatch_async(_queue, ^{
        NSError *error=nil; SPLowLatencyEngine *probe=[SPLowLatencyEngine new];
        if (![probe prepareFileWidth:w height:h error:&error]) {
            CVPixelBufferRelease(sample); completion(NO,error.localizedDescription?:@"低延迟模型准备失败。"); return;
        }
        // File inputs are already validated as SDR BT.709 NV12. Let the
        // engine check its actual session attributes and adapt only when
        // required (range, IOSurface, extended pixels). Preflight the same path.
        BOOL accepted=[probe submitPrevious:sample current:sample previousPTS:CMTimeMake(0,1000000)
            currentPTS:CMTimeMake(33333,1000000) phases:@[@0.5] token:0 completion:^(uint64_t token,NSArray<SPOwnedPixelBuffer *> *outputs,double seconds,NSError *failure){
            (void)token;(void)seconds; dispatch_async(self->_queue, ^{
                const int iw = probe.width, ih = probe.height;
                BOOL valid = !failure && outputs.count == 1 && iw > 0 && ih > 0 && iw <= w && ih <= h;
                if (valid && (iw != w || ih != h || CVPixelBufferGetPixelFormatType(outputs[0].buffer) != format) && !self->_toNV12)
                    valid = VTPixelTransferSessionCreate(NULL, &self->_toNV12) == noErr;
                CVPixelBufferRef checked = valid ? SPFileLLConvert(self->_toNV12, self->_restored, outputs[0].buffer, sample, iw, ih) : NULL;
                valid=valid && checked && SPFileLLCompatible(checked,w,h,format);
                if(checked)CVPixelBufferRelease(checked);
                [probe invalidate]; NSError *nextError=nil; SPLowLatencyEngine *next=nil;
                BOOL stale; @synchronized(self) { stale=seen!=self->_epoch; }
                if (valid && !stale) {
                    next = [SPLowLatencyEngine new];
                    // Multiple phases can trigger model preparation even at native
                    // size. Keep X2 on its cheaper midpoint session.
                    int width = iw, height = ih;
                    SPFileLLFit(width, height, self->_expectedPhaseRate);
                    BOOL planned = self->_expectedPhaseRate > 0 &&
                        [next prepareWidth:width height:height frames:3 error:nullptr];
                    if (planned && (width != w || height != h) && !self->_toNV12)
                        planned = VTPixelTransferSessionCreate(NULL, &self->_toNV12) == noErr;
                    valid = planned || [next prepareWidth:iw height:ih frames:1 error:&nextError];
                    self->_initialWidth = planned ? iw : 0;
                    self->_initialHeight = planned ? ih : 0;
                    self->_retryNativeAfter = 0;
                    if (valid && (next.width != w || next.height != h)) [next enableAdjacentFileInputReuse];
                }
                @synchronized(self) {
                    stale=seen!=self->_epoch;
                    if(valid && !stale) { self->_engine=next; self->_width=w; self->_height=h; self->_format=format; self->_ready=YES; }
                }
                if (stale || !valid) [next invalidate];
                CVPixelBufferRelease(sample);
                NSString *reason = stale ? @"准备已取消，原设置保持不变。" :
                    (failure.localizedDescription ?: nextError.localizedDescription ?: @"低延迟预检失败。");
                completion(valid && !stale, valid && !stale ? @"" : reason);
            });
        }];
        if (!accepted) { [probe invalidate]; CVPixelBufferRelease(sample); completion(NO,@"低延迟预检无法提交。"); }
    });
}
- (BOOL)submitPrevious:(CVPixelBufferRef)previous current:(CVPixelBufferRef)current
        previousPTSUs:(int64_t)previousPTSUs currentPTSUs:(int64_t)currentPTSUs
               phases:(NSArray<NSNumber *> *)phases token:(uint64_t)token completion:(SPFRCPhasesCompletion)completion {
    if (!previous || !current || !completion || currentPTSUs<=previousPTSUs || !phases.count || phases.count>4) return NO;
    double last = 0;
    for (NSNumber *phase in phases) {
        const double p = phase.doubleValue;
        if (!(p > last && p < 1 && p * 8 == round(p * 8))) return NO;
        last = p;
    }
    uint64_t seen; int w,h; OSType format;
    @synchronized(self) { if(!_ready)return NO; seen=_epoch; w=_width;h=_height;format=_format; }
    if (!SPFileLLCompatible(previous,w,h,format) || !SPFileLLCompatible(current,w,h,format) || _busy.exchange(true)) return NO;
    CVPixelBufferRetain(previous); CVPixelBufferRetain(current);
    dispatch_async(_queue, ^{
        BOOL stale; @synchronized(self) { stale=seen!=self->_epoch || !self->_ready; }
        if (stale || !self->_engine) {
            CVPixelBufferRelease(previous); CVPixelBufferRelease(current); self->_busy.store(false);
            completion(token,nil,0,SPFileLLError(1,@"低延迟结果属于旧会话。")); return;
        }
        const bool checkPlan = self->_initialWidth > 0;
        int width = checkPlan ? self->_initialWidth : self->_engine.width;
        int height = checkPlan ? self->_initialHeight : self->_engine.height;
        if (phases.count > 1) SPFileLLFit(width, height, phases.count * 1e6 / (currentPTSUs - previousPTSUs));
        const bool midpoint = phases.count == 1 && phases.firstObject.doubleValue == 0.5;
        const NSInteger frames = midpoint && (checkPlan || self->_engine.frames == 1) ? 1 : 3;
        const bool change = width != self->_engine.width || height != self->_engine.height || frames != self->_engine.frames;
        // The preflighted level-three session accepts every group of 1–4 eighths
        // validated above. A failed native resize need not retire the provider.
        const bool fallback = checkPlan && self->_engine.frames == 3 &&
            (self->_toNV12 || (self->_engine.width == w && self->_engine.height == h));
        bool keepFitted = change && fallback && NSProcessInfo.processInfo.systemUptime < self->_retryNativeAfter;
        if (change && !keepFitted) {
            SPLowLatencyEngine *next = [SPLowLatencyEngine new];
            NSError *error = nil;
            BOOL ok = [next prepareWidth:width height:height frames:frames error:&error];
            const BOOL scaled = next.width != w || next.height != h;
            if (ok && scaled && !self->_toNV12) ok = VTPixelTransferSessionCreate(NULL, &self->_toNV12) == noErr;
            if (!ok) {
                [next invalidate];
                if (!fallback) {
                    CVPixelBufferRelease(previous); CVPixelBufferRelease(current); self->_busy.store(false);
                    completion(token,nil,0,error ?: SPFileLLError(2,@"低延迟输出格式转换失败。")); return;
                }
                self->_retryNativeAfter = NSProcessInfo.processInfo.systemUptime + 1;
                keepFitted = true;
            } else {
                if (scaled) [next enableAdjacentFileInputReuse];
                [self->_engine invalidate];
                @synchronized(self) { self->_engine = next; }
            }
        }
        // Retry the original geometry after a short cooldown, not on every pair.
        if (!keepFitted) self->_initialWidth = self->_initialHeight = 0;
        BOOL accepted=[self->_engine submitPrevious:previous current:current previousPTS:CMTimeMake(previousPTSUs,1000000)
            currentPTS:CMTimeMake(currentPTSUs,1000000) phases:phases token:token completion:^(uint64_t returned,NSArray<SPOwnedPixelBuffer *> *outputs,double seconds,NSError *error){
            dispatch_async(self->_queue, ^{
                BOOL stale; @synchronized(self) { stale=seen!=self->_epoch || !self->_ready; }
                NSError *failure=error;
                NSMutableArray<SPOwnedPixelBuffer *> *boxes = [NSMutableArray arrayWithCapacity:phases.count];
                if (!stale && !failure && outputs.count == phases.count) {
                    // For fitted groups, restore detail on one output while VT resizes the
                    // next. A single serial worker owns the scratch buffer. The boxes and
                    // source pair stay alive until all repairs finish, including on error.
                    const int inferenceWidth = self->_engine.width;
                    const bool overlap = outputs.count > 1 && (inferenceWidth != w || self->_engine.height != h);
                    for (NSUInteger i = 0; i < outputs.count; ++i) {
                        CVPixelBufferRef result = SPFileLLConvert(self->_toNV12, self->_restored, outputs[i].buffer,
                            previous, self->_engine.width, self->_engine.height);
                        if (!result) break;
                        [boxes addObject:[[SPOwnedPixelBuffer alloc] initWithBufferNoCopy:result]];
                        void (^restore)(void) = ^{
                            SPFileLLRestoreDetail(result, inferenceWidth, self->_scratch);
                            // Motion repair projects both originals to half time only.
                            if (phases[i].doubleValue == 0.5)
                                [SPFileLowLatencyEngine restoreStillFrom:previous current:current midpoint:result];
                        };
                        if (overlap) dispatch_async(self->_details, restore);
                        else restore();
                    }
                    if (overlap) dispatch_sync(self->_details, ^{});
                    @synchronized(self) { stale=seen!=self->_epoch || !self->_ready; }
                }
                if (stale) failure=SPFileLLError(1,@"低延迟结果属于旧会话。");
                else if (!failure && boxes.count != phases.count) failure=SPFileLLError(2,@"低延迟输出格式转换失败。");
                CVPixelBufferRelease(previous); CVPixelBufferRelease(current); self->_busy.store(false);
                completion(returned,failure ? nil : boxes,seconds,failure);
            });
        }];
        if (!accepted) { CVPixelBufferRelease(previous); CVPixelBufferRelease(current); self->_busy.store(false); completion(token,nil,0,SPFileLLError(3,@"低延迟引擎无法接收文件帧。")); }
    }); return YES;
}
@end
