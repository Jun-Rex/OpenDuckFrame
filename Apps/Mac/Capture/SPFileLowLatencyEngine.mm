#import "SPFileLowLatencyEngine.h"
#import "SPLowLatencyEngine.h"
#include "SPPictureSession.hpp"
#import "SPFileColorTransfer.h"
#include "SPInterpolationDetail.hpp"
#include "SPFileMotionGuide.hpp"
#import <IOSurface/IOSurface.h>
#import <VideoToolbox/VideoToolbox.h>
#include <atomic>
#include <cmath>
#include <algorithm>
#include <cstring>
#include <vector>
#include "SPFileMotionRegion.hpp"
#include "SPPanInterpolation.hpp"
#include "SPFileOutputPool.hpp"

static NSError *SPFileLLError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"OpenDuckFrame.FileLowLatency" code:code userInfo:@{NSLocalizedDescriptionKey:message}];
}

// Only the explicit smoothness preference trades inference detail for throughput.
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

// A timed VT submission. During playback we prepare at most one
// midpoint ahead and validate both actual originals before consuming it.
@interface SPFileVTGroup : NSObject {
@public
    uint64_t token;
    int64_t startUs, endUs;
    uint32_t seedA, seedB;
    SPOwnedPixelBuffer *a, *b;
    dispatch_group_t ready;
    NSArray<SPOwnedPixelBuffer *> *images;
}
- (BOOL)matches:(CVPixelBufferRef)first second:(CVPixelBufferRef)second
          start:(int64_t)start end:(int64_t)end request:(uint64_t)request;
@end

@implementation SPFileVTGroup
- (BOOL)matches:(CVPixelBufferRef)first second:(CVPixelBufferRef)second
          start:(int64_t)start end:(int64_t)end request:(uint64_t)request {
    return images.count==1 && request==token && start==startUs && end==endUs &&
        first==a.buffer && second==b.buffer &&
        IOSurfaceGetSeed(CVPixelBufferGetIOSurface(first))==seedA &&
        IOSurfaceGetSeed(CVPixelBufferGetIOSurface(second))==seedB;
}
@end

static SPFileVTGroup *SPFileSubmitVT(SPLowLatencyEngine *engine, CVPixelBufferRef a,
                                     CVPixelBufferRef b, int64_t start, int64_t end,
                                     NSArray<NSNumber *> *phases, uint64_t token) {
    SPFileVTGroup *job=[SPFileVTGroup new];
    job->a=[[SPOwnedPixelBuffer alloc] initRetainingBuffer:a];
    job->b=[[SPOwnedPixelBuffer alloc] initRetainingBuffer:b];
    if (auto surface=CVPixelBufferGetIOSurface(a)) job->seedA=IOSurfaceGetSeed(surface);
    if (auto surface=CVPixelBufferGetIOSurface(b)) job->seedB=IOSurfaceGetSeed(surface);
    job->token=token; job->startUs=start; job->endUs=end;
    job->ready=dispatch_group_create();
    dispatch_group_enter(job->ready);
    BOOL accepted=[engine submitPrevious:a current:b
        previousPTS:CMTimeMake(start,1000000) currentPTS:CMTimeMake(end,1000000) phases:phases token:token
        completion:^(uint64_t returned, NSArray<SPOwnedPixelBuffer *> *frames, double, NSError *error) {
            if (!error && returned==token) job->images=frames;
            dispatch_group_leave(job->ready);
        }];
    if (!accepted) dispatch_group_leave(job->ready);
    return accepted ? job : nil;
}

// All sizing, motion analysis, prefetch and detail work in this session
// use picture-local coordinates, including the two preflight originals.
@interface SPFileLLSession : NSObject <SPFileFrameProvider>
@property (nonatomic) BOOL preserveDetail, rejectedSize;
- (instancetype)initWithSourceFPS:(double)fps pictures:(double)pictures;
@end

@implementation SPFileLLSession {
    SPFileVTGroup *_upcoming;
    dispatch_queue_t _queue, _details;
    SPLowLatencyEngine *_engine, *_regionEngine;
    SPFileOutputPool _regionInputs, _regionOutputs;
    std::atomic<bool> _regionAllowed, _regionReady;
    std::atomic<uint64_t> _regionSize;
    unsigned _smallPairs, _regionHits;
    bool _regionLoading, _regionUnavailable;
    VTPixelTransferSessionRef _toNV12;
    SPFileOutputPool _restored;
    std::unique_ptr<SPFileMotionGuide> _motionGuide;
    std::atomic<uint64_t> _guidedPairs, _guideBytes;
    std::atomic<bool> _guideActive;
    BOOL _motionPhases;
    std::vector<uint8_t> _scratch;
    std::atomic<bool> _busy;
    uint64_t _epoch;
    int _width,_height;
    double _expectedPhaseRate, _sourceFPS, _groupSeconds;
    NSArray<NSNumber *> *_plannedPhases;
    int _initialWidth, _initialHeight;
    NSTimeInterval _retryNativeAfter;
    OSType _format;
    BOOL _ready;
}

// Both inputs and the owned output are 8-bit NV12 at the same even dimensions.
// Preserve unchanged detail (e.g. hardcoded subtitles). Protect a one-tile halo around every changed pixel.
+ (void)restoreStillFrom:(CVPixelBufferRef)previous current:(CVPixelBufferRef)current
                midpoint:(CVPixelBufferRef)output {
    SPFileMotion::PairAnalysis pair;
    [self restoreStillFrom:previous current:current output:output eighth:4 analysis:&pair];
}

+ (void)restoreStillFrom:(CVPixelBufferRef)previous current:(CVPixelBufferRef)current
                  output:(CVPixelBufferRef)output eighth:(int)eighth analysis:(SPFileMotion::PairAnalysis *)pair {
    const int width=(int)CVPixelBufferGetWidth(output), height=(int)CVPixelBufferGetHeight(output);
    using SPFileRegion::Lock;
    Lock a(previous,kCVPixelBufferLock_ReadOnly), b(current,kCVPixelBufferLock_ReadOnly);
    if (!a.valid() || !b.valid()) return;
    if (!pair->boundsReady) {
        pair->box = SPFileRegion::bounds(a,b,width,height);
        pair->boundsReady = true;
    }
    const auto [left,top,right,bottom] = pair->box;
    Lock dst(output,0);
    if (!dst.valid()) return;
    if (left<right && top<bottom) {
        if (eighth) {
            SPFileMotion::refine(a.frame(),b.frame(),dst.frame(),width,height,pair->box,eighth,*pair);
        } else {
            // A continuous Metal phase has no integer eighth for the
            // translation repair. Preserve fixed strokes at their true
            // positions, without snapping moving edges to another time.
            SPFileMotion::refineBands(a.frame(),b.frame(),dst.frame(),width,height,pair->box,0,{});
        }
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
    // VT returns on its own queue. File frame repair still has the same
    // playback deadline as submission, including after that hand-off.
    auto qos = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
    _queue = dispatch_queue_create("app.openduckframe.file-lowlatency", qos);
    _details = dispatch_queue_create("app.openduckframe.file-lowlatency.details", qos);
    _guidedPairs.store(0);
    _guideBytes.store(0);
    _guideActive.store(false);
    _regionSize.store(0);
    _regionAllowed.store(false);
    _regionReady.store(false);
    _preserveDetail = YES;
    _busy.store(false); return self;
}
- (instancetype)initWithSourceFPS:(double)fps pictures:(double)pictures {
    if (!(self = [self init])) return nil;
    if (fps > 0 && std::isfinite(fps) && pictures > 2 && std::isfinite(pictures)) {
        // The first group starts on the source. Phases at 15/16 or beyond round
        // to the next original. A submission can contain up to four eighths.
        const double phases = std::min(4., std::ceil(pictures * 15 / 16) - 1);
        if (phases > 1) {
            _expectedPhaseRate = phases * fps;
            _sourceFPS = fps;
            NSMutableArray *positions = [NSMutableArray array];
            for (int i = 1; i <= phases; ++i) [positions addObject:@(round(8 * i / pictures) / 8)];
            _plannedPhases = positions;
        }
    }
    return self;
}
- (BOOL)usesFileEighthPhases { return YES; }
- (BOOL)retainsFileMotionPhases { @synchronized(self) { return _ready && _motionPhases; } }
- (uint64_t)guidedPairs { return _guidedPairs.load(); }
- (BOOL)fileMotionGuideActive { return _guideActive.load(); }
- (uint64_t)fileMotionGuideBytes { return _guideBytes.load(); }
- (void)discardMotionGuide {
    _upcoming=nil;
    _motionGuide.reset();
    _guideActive.store(false);
    _guideBytes.store(0);
}
- (double)fileGroupSeconds {
    @synchronized(self) { return _ready && _preserveDetail ? _groupSeconds : 0; }
}
- (CGSize)fileInferenceSize {
    @synchronized(self) {
        return _ready ? CGSizeMake(_engine.width, _engine.height) : CGSizeZero;
    }
}
- (void)dealloc { if (_toNV12) CFRelease(_toNV12); }
- (void)invalidate {
    @synchronized(self) { _epoch++; _ready=NO; }
    dispatch_async(_queue, ^{
        [self->_engine invalidate]; self->_engine=nil;
        [self discardMotionGuide];
        [self discardRegion];
    });
}
- (NSArray<SPOwnedPixelBuffer *> *)restore:(NSArray<SPOwnedPixelBuffer *> *)outputs phases:(NSArray<NSNumber *> *)phases
                                  previous:(CVPixelBufferRef)previous current:(CVPixelBufferRef)current
                                    engine:(SPLowLatencyEngine *)engine bounds:(SPFileMotion::Rect)bounds {
    NSMutableArray *boxes = [NSMutableArray arrayWithCapacity:outputs.count];
    // For fitted groups, restore detail on one output while VT resizes the
    // next. A single serial worker owns the scratch buffer. The boxes and
    // source pair stay alive until all repairs finish, including on error.
    SPFileMotion::PairAnalysis pair;
    if (bounds.width() != 0) { pair.box = bounds; pair.boundsReady = true; }
    auto *analysis = &pair;
    const int inferenceWidth = engine.width;
    const bool overlap = outputs.count > 1 && (inferenceWidth != (int)CVPixelBufferGetWidth(previous) ||
        engine.height != (int)CVPixelBufferGetHeight(previous));
    for (NSUInteger i = 0; i < outputs.count; ++i) {
        CVPixelBufferRef result = SPFileLLConvert(_toNV12, _restored, outputs[i].buffer,
            previous, engine.width, engine.height);
        if (!result) break;
        [boxes addObject:[[SPOwnedPixelBuffer alloc] initWithBufferNoCopy:result]];
        void (^restore)(void) = ^{
            sp::restoreLumaDetail(result, inferenceWidth, _scratch);
            const int eighth = (int)lround(phases[i].doubleValue * 8);
            [SPFileLLSession restoreStillFrom:previous current:current output:result
                                               eighth:eighth analysis:analysis];
        };
        if (overlap) dispatch_async(_details, restore);
        else restore();
    }
    if (overlap) dispatch_sync(_details, ^{});
    return boxes;
}

// Use only a midpoint produced from this same pair. Restore fine texture
// once on that midpoint, then protect static regions in each final picture.
- (NSArray<SPOwnedPixelBuffer *> *)guidedFrames:(SPFileMotionGuide *)guide
                                       midpoint:(NSArray<SPOwnedPixelBuffer *> *)outputs
                                         phases:(NSArray<NSNumber *> *)phases
                                       previous:(CVPixelBufferRef)a current:(CVPixelBufferRef)b
                                         engine:(SPLowLatencyEngine *)engine bounds:(SPFileMotion::Rect)bounds {
    if (!guide || outputs.count!=1) return nil;
    // A half-size VT midpoint can supply the field directly. Keep
    // both endpoints and every displayed picture at the original size.
    auto raw=outputs.firstObject.buffer;
    const bool fitted=2*engine.width==(int)CVPixelBufferGetWidth(a) &&
        2*engine.height==(int)CVPixelBufferGetHeight(a) && ![phases containsObject:@0.5] &&
        CVPixelBufferGetIOSurface(raw) && CVPixelBufferGetPixelFormatType(raw)==CVPixelBufferGetPixelFormatType(a);
    auto middle=fitted ? outputs.firstObject :
        [self restore:outputs phases:@[@0.5] previous:a current:b engine:engine bounds:bounds].firstObject;
    if (!middle) return nil;
    auto result=guide->render(a,middle,b,phases,_restored,
        fitted ? SPFileMotionGuide::Midpoint::halfGuide : SPFileMotionGuide::Midpoint::native);
    SPFileMotion::PairAnalysis pair;
    if (bounds.width()!=0) { pair.box=bounds; pair.boundsReady=true; }
    for (NSUInteger i=0; i<result.count; ++i) {
        if (result[i]==middle) continue;
        const double position=phases[i].doubleValue*8;
        [SPFileLLSession restoreStillFrom:a current:b output:result[i].buffer
                                         eighth:(position==round(position) ? int(position) : 0) analysis:&pair];
    }
    return result;
}

// Time the requested phase group including adaptation, restoration and detail work.
// A cold single midpoint is a compatibility check, not a throughput measurement.
- (double)measure:(SPLowLatencyEngine *)engine sample:(CVPixelBufferRef)sample other:(CVPixelBufferRef)other
            epoch:(uint64_t)epoch deadline:(dispatch_time_t)deadline guide:(SPFileMotionGuide *)guide {
    double elapsed[3];
    // Use two distinct surfaces and the same one-pair overlap as playback.
    // Keep the initial latency out of the steady-state throughput estimate.
    auto submit = ^(int i) {
        return SPFileSubmitVT(engine,i%2 ? other : sample,i%2 ? sample : other,
            llround(i * 1e6 / self->_sourceFPS),llround((i+1) * 1e6 / self->_sourceFPS),
            guide ? @[@0.5] : self->_plannedPhases,0);
    };
    auto wait = ^bool(SPFileVTGroup *job) {
        if (!dispatch_group_wait(job->ready,deadline)) return true;
        // Never invalidate a processor while its last call is returning.
        dispatch_group_notify(job->ready,self->_queue,^{ [engine invalidate]; });
        return false;
    };
    SPFileVTGroup *job=nil;
    for (int i=0; i<4; ++i) @autoreleasepool {
        const auto start=NSProcessInfo.processInfo.systemUptime;
        if (!job) job=submit(i);
        if (!job) return -1;
        if (!wait(job)) return 0;
        @synchronized(self) { if (epoch!=_epoch) return -1; }
        if (job->images.count!=(guide ? 1 : _plannedPhases.count)) return -1;
        SPFileVTGroup *next=nil;
        if (guide && i<3) {
            next=submit(i+1);
            if (!next) return -1;
        }
        auto result=guide
            ? [self guidedFrames:guide midpoint:job->images phases:_plannedPhases
                         previous:job->a.buffer current:job->b.buffer engine:engine bounds:SPFileMotion::Rect{}]
            : [self restore:job->images phases:_plannedPhases previous:job->a.buffer
                    current:job->b.buffer engine:engine bounds:SPFileMotion::Rect{}];
        if (result.count!=_plannedPhases.count) {
            if (next && !wait(next)) return 0;
            return -1;
        }
        if (i>0) elapsed[i-1]=NSProcessInfo.processInfo.systemUptime-start;
        job=next;
    }
    std::sort(elapsed, elapsed + 3);
    return elapsed[1];
}

- (SPLowLatencyEngine *)prepareGroup:(CVPixelBufferRef)sample other:(CVPixelBufferRef)other
                              width:(int)width height:(int)height epoch:(uint64_t)epoch {
    if (!_preserveDetail) SPFileLLFit(width, height, _expectedPhaseRate);
    SPLowLatencyEngine *best = nil;
    // Reserve a fifth of the source period for decoding and presentation. Below
    // 720p, detail drops without reliably meeting a denser grid. Leave further
    // relief to the file cadence controller. Share one second of inference time.
    const double budget = 0.8 / _sourceFPS;
    double remaining = 1, fastest = INFINITY;
    for (int pixels : {0, 1280 * 720}) {
        if (pixels && (_preserveDetail || int64_t(width) * height <= pixels)) continue;
        const double ratio = pixels ? std::sqrt(double(pixels) / (double(width) * height)) : 1;
        int w = int(width * ratio) & ~1, h = int(height * ratio) & ~1;
        @synchronized(self) { if (epoch != _epoch) break; }
        SPLowLatencyEngine *candidate = [SPLowLatencyEngine new];
        if (![candidate prepareWidth:w height:h frames:3 error:nullptr]) break;
        if (w != (int)CVPixelBufferGetWidth(sample) || h != (int)CVPixelBufferGetHeight(sample)) {
            if (!_toNV12 && VTPixelTransferSessionCreate(NULL, &_toNV12) != noErr) {
                [candidate invalidate]; break;
            }
            [candidate enableAdjacentFileInputReuse];
        }
        const auto start = NSProcessInfo.processInfo.systemUptime;
        const auto deadline = dispatch_time(DISPATCH_TIME_NOW, int64_t(remaining * NSEC_PER_SEC));
        double elapsed = [self measure:candidate sample:sample other:other epoch:epoch deadline:deadline guide:nullptr];
        if (elapsed == 0) break; // Timed out. Invalidation is already queued.
        if (elapsed < 0) { [candidate invalidate]; break; }
        // Preserve both decoded originals at full pitch. At up to 2x
        // hardware fitting, only the VT midpoint needs restoration.
        // Time the full alternative within the same preflight deadline.
        const int sourceW=(int)CVPixelBufferGetWidth(sample), sourceH=(int)CVPixelBufferGetHeight(sample);
        if (!pixels && _plannedPhases.count>=2 && elapsed > budget &&
            sourceW<=2*w && sourceH<=2*h &&
            CVPixelBufferGetIOSurface(sample) && NSProcessInfo.processInfo.systemUptime-start < remaining) {
            auto device = MTLCreateSystemDefaultDevice();
            auto library = [device newDefaultLibraryWithBundle:[NSBundle bundleForClass:SPFileLowLatencyEngine.class] error:nil];
            auto guide = SPFileMotionGuide::make(device,library,sourceW,sourceH);
            if (guide) {
                const double guided = [self measure:candidate sample:sample other:other
                                              epoch:epoch deadline:deadline guide:guide.get()];
                if (guided==0) break; // Outstanding submission owns the session.
                if (guided>0 && guided<=budget && guided<elapsed) {
                    // Reserve the restored midpoint, next input and
                    // in-flight result in addition to the field textures.
                    _guideBytes.store(guide->allocatedBytes()+3*CVPixelBufferGetDataSize(sample));
                    _motionGuide=std::move(guide);
                    elapsed=guided;
                }
            }
        }
        if (elapsed < fastest) {
            [best invalidate];
            best = candidate;
            fastest = elapsed;
        } else [candidate invalidate];
        remaining -= NSProcessInfo.processInfo.systemUptime - start;
        if (fastest <= budget || remaining <= 0) break;
    }
    @synchronized(self) {
        if (epoch == _epoch) _groupSeconds = best ? fastest : 0;
    }
    return best;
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
        [self discardMotionGuide];
        self->_guidedPairs.store(0);
        NSError *error=nil; SPLowLatencyEngine *probe=[SPLowLatencyEngine new];
        if (![probe prepareFileWidth:w height:h error:&error]) {
            self.rejectedSize=sp::picture::rejectedSize(error);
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
                [probe invalidate]; NSError *nextError=nil; SPLowLatencyEngine *next=nil;
                BOOL stale; @synchronized(self) { stale=seen!=self->_epoch; }
                if (valid && !stale) {
                    if (self->_expectedPhaseRate > 0)
                        next = [self prepareGroup:sample other:checked width:iw height:ih epoch:seen];
                    const BOOL planned = next != nil;
                    if (!next) next = [SPLowLatencyEngine new];
                    valid = planned || [next prepareWidth:iw height:ih frames:1 error:&nextError];
                    self->_initialWidth = planned ? iw : 0;
                    self->_initialHeight = planned ? ih : 0;
                    self->_retryNativeAfter = 0;
                    if (valid && (next.width != w || next.height != h)) [next enableAdjacentFileInputReuse];
                }
                @synchronized(self) {
                    stale=seen!=self->_epoch;
                    if(valid && !stale) {
                        self->_engine=next; self->_width=w; self->_height=h; self->_format=format;
                        // Retain the submission contract if memory pressure
                        // releases the guide or a batch needs a VT retry.
                        self->_motionPhases=bool(self->_motionGuide);
                        self->_ready=YES;
                    }
                }
                self.rejectedSize=sp::picture::rejectedSize(failure ?: nextError);
                if (checked) CVPixelBufferRelease(checked);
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
- (void)discardRegion {
    [_regionEngine invalidate];
    _regionEngine = nil;
    _regionSize.store(0);
    _regionInputs.clear();
    _regionOutputs.clear();
    _smallPairs = _regionHits = 0;
    _regionReady.store(false);
}

- (void)setFileRegionAllowed:(BOOL)allowed {
    if (_regionAllowed.exchange(allowed) && !allowed) {
        dispatch_async(_queue, ^{ [self discardRegion]; });
    }
}

- (void)releaseFileMotionGuide {
    dispatch_async(_queue, ^{ [self discardMotionGuide]; });
}

- (BOOL)fileRegionReady { return _regionReady.load(); }

// Preflight of the whole image remains authoritative. A second session
// never replaces it. Load at most one shape, outside the playback queue,
// after several consecutive pairs have a small enough active region.
- (void)warmRegion:(SPFileMotion::Rect)box epoch:(uint64_t)epoch {
    if (_regionLoading || _regionUnavailable || _regionEngine) return;
    _regionLoading = true;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0), ^{
        SPLowLatencyEngine *candidate = [SPLowLatencyEngine new];
        BOOL ok = [candidate prepareWidth:box.width() height:box.height() frames:3 error:nil];
        dispatch_async(self->_queue, ^{
            self->_regionLoading = false;
            BOOL current;
            @synchronized(self) { current = epoch == self->_epoch && self->_ready; }
            if (ok && current && self->_regionAllowed.load()) {
                self->_regionEngine = candidate;
                self->_regionSize.store((uint64_t(box.width()) << 32) | box.height());
            } else {
                [candidate invalidate];
                if (!ok) self->_regionUnavailable = true;
            }
        });
    });
}

// A rigid move on an unchanged background can be reconstructed directly
// when both real frames agree on every luma and chroma sample. Use the same
// check at startup and submission. Never base a new image on an earlier one.
- (BOOL)canProbeFileRegion:(CVPixelBufferRef)a current:(CVPixelBufferRef)b {
    return [self inspectFrame:a current:b allowRegion:YES];
}
- (BOOL)canTranslateFileFrame:(CVPixelBufferRef)a current:(CVPixelBufferRef)b {
    return [self inspectFrame:a current:b allowRegion:NO];
}
- (BOOL)inspectFrame:(CVPixelBufferRef)a current:(CVPixelBufferRef)b allowRegion:(BOOL)allowRegion {
    if (!_regionAllowed.load() || !_preserveDetail || !_plannedPhases.count ||
        !SPFileLLCompatible(a,_width,_height,_format) || !SPFileLLCompatible(b,_width,_height,_format)) return NO;
    // A scroll on a textured background has no flat border. Verify the
    // original pair at the same resolution, without warming a new model.
    if (sp::pan::Pair(a,b).inspect(@[@0.125,@0.375,@0.625,@0.875])) return YES;
    SPFileRegion::Lock x(a,kCVPixelBufferLock_ReadOnly), y(b,kCVPixelBufferLock_ReadOnly);
    if (!x.valid() || !y.valid()) return NO;
    const auto active = SPFileRegion::bounds(x,y,_width,_height);
    const auto size = _regionSize.load();
    if (allowRegion && size && SPFileRegion::fit(active,_width,_height,int(size>>32),int(uint32_t(size))).width()) return YES;
    SPFileMotion::Translation plan{};
    return active.width() > 0 && active.height() > 0 &&
        SPFileMotion::planTranslation(x.frame(),y.frame(),active,0xfe,plan);
}

- (NSArray<SPOwnedPixelBuffer *> *)translate:(CVPixelBufferRef)a current:(CVPixelBufferRef)b
                                   phases:(NSArray<NSNumber *> *)phases spanUs:(int64_t)spanUs
                                   bounds:(SPFileMotion::Rect *)active {
    using SPFileRegion::Lock;
    if (_engine.frames!=3 || !_plannedPhases.count) return nil;
    // Fitted sessions already budget full-size restoration surfaces. A
    // verified shift can fill those from the originals without inference,
    // resizing or opening a second session, even in smoothness mode.
    const bool fitted = _engine.width!=_width || _engine.height!=_height;
    if (!fitted && !_regionAllowed.load()) return nil;
    auto &pool = fitted ? _restored : _regionOutputs;
    {
        sp::pan::Pair pair(a,b);
        // A frame PTS in whole microseconds can be one microsecond
        // either side of an exact display fraction, e.g. at 24 -> 60.
        if (pair.inspect(phases,nullptr,1./std::max<int64_t>(spanUs,10000))) return pair.render(pool);
    }
    Lock x(a,kCVPixelBufferLock_ReadOnly), y(b,kCVPixelBufferLock_ReadOnly);
    if (!x.valid() || !y.valid()) return nil;
    *active=SPFileRegion::bounds(x,y,_width,_height);
    if (active->width()<=0 || active->height()<=0) return nil;
    unsigned mask = 0;
    for (NSNumber *phase in phases) {
        double eighth=phase.doubleValue*8;
        if (eighth!=int(eighth)) return nil;
        mask |= 1u << unsigned(eighth);
    }
    SPFileMotion::Translation plan{};
    if (!SPFileMotion::planTranslation(x.frame(),y.frame(),*active,mask,plan)) return nil;
    NSMutableArray *result=[NSMutableArray arrayWithCapacity:phases.count];
    for (NSNumber *phase in phases) {
        auto out = pool.create(b,_width,_height);
        if (!out) return nil;
        [result addObject:[[SPOwnedPixelBuffer alloc] initWithBufferNoCopy:out]];
        Lock dst(out,0);
        if (!dst.valid()) return nil;
        for (int p=0; p<2; ++p) for (int row=0; row<(_height>>p); ++row)
            memcpy(dst.data[p] + row*dst.stride[p],y.data[p] + row*y.stride[p],_width);
        SPFileMotion::renderTranslation(x.frame(),dst.frame(),*active,int(phase.doubleValue*8),plan);
    }
    return result;
}

- (SPFileMotion::Rect)regionFor:(SPFileMotion::Rect)active epoch:(uint64_t)epoch {
    if (!_regionAllowed.load() || _regionUnavailable ||
        _format != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) return {};
    auto box = SPFileRegion::fit(active,_width,_height,_regionEngine.width,_regionEngine.height);
    if (!box.width()) {
        _regionReady.store(false);
        _smallPairs = _regionHits = 0;
        return {};
    }
    if (_regionEngine) return box;
    if (++_smallPairs >= 3) [self warmRegion:box epoch:epoch];
    return {};
}

- (BOOL)submitPrevious:(CVPixelBufferRef)previous current:(CVPixelBufferRef)current
        previousPTSUs:(int64_t)previousPTSUs currentPTSUs:(int64_t)currentPTSUs
               phases:(NSArray<NSNumber *> *)positions token:(uint64_t)token completion:(SPFRCPhasesCompletion)completion {
    return [self submitPrevious:previous current:current previousPTSUs:previousPTSUs currentPTSUs:currentPTSUs
        phases:positions token:token following:nil nextToken:0 completion:completion];
}

- (BOOL)submitPrevious:(CVPixelBufferRef)previous current:(CVPixelBufferRef)current
        previousPTSUs:(int64_t)previousPTSUs currentPTSUs:(int64_t)currentPTSUs
               phases:(NSArray<NSNumber *> *)positions token:(uint64_t)token
            following:(SPFileFollowingFrame)following
            nextToken:(uint64_t)nextToken completion:(SPFRCPhasesCompletion)completion {
    if (!previous || !current || !completion || currentPTSUs<=previousPTSUs) return NO;
    uint64_t seen; int w,h; OSType format; BOOL motionPhases;
    @synchronized(self) {
        if(!_ready)return NO;
        seen=_epoch; w=_width; h=_height; format=_format; motionPhases=_motionPhases;
    }
    positions=[positions copy];
    NSArray<NSNumber *> *phases=SPFileMotionGuide::nativePhases(positions,motionPhases);
    if (!phases) return NO;
    if (!SPFileLLCompatible(previous,w,h,format) || !SPFileLLCompatible(current,w,h,format) || _busy.exchange(true)) return NO;
    CVPixelBufferRetain(previous); CVPixelBufferRetain(current);
    auto process = ^(SPFileVTGroup *prepared) {
        BOOL stale; @synchronized(self) { stale=seen!=self->_epoch || !self->_ready; }
        if (stale || !self->_engine) {
            CVPixelBufferRelease(previous); CVPixelBufferRelease(current); self->_busy.store(false);
            completion(token,nil,0,SPFileLLError(1,@"低延迟结果属于旧会话。")); return;
        }
        const bool checkPlan = self->_initialWidth > 0;
        int width = checkPlan ? self->_initialWidth : self->_engine.width;
        int height = checkPlan ? self->_initialHeight : self->_engine.height;
        if (!self->_preserveDetail && phases.count > 1) {
            SPFileLLFit(width, height, phases.count * 1e6 / (currentPTSUs - previousPTSUs));
            if (checkPlan && phases.count == self->_plannedPhases.count && self->_engine.width < width) {
                width = self->_engine.width;
                height = self->_engine.height;
            }
        }
        const bool midpoint = phases.count == 1 && phases.firstObject.doubleValue == 0.5 &&
            (!self->_motionGuide || std::abs(positions.firstObject.doubleValue-.5)*(currentPTSUs-previousPTSUs)<=1.);
        // A slow native group starts on midpoints. Its existing session
        // accepts those too, avoiding a model reload on the first retry.
        const bool slowGroup = self->_preserveDetail && self->_groupSeconds * self->_sourceFPS > 1;
        const NSInteger frames = midpoint && ((checkPlan && !slowGroup) || self->_engine.frames == 1) ? 1 : 3;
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
                [self discardMotionGuide];
                @synchronized(self) { self->_engine = next; }
            }
        }
        // Retry the original geometry after a short cooldown, not on every pair.
        if (!keepFitted) self->_initialWidth = self->_initialHeight = 0;
        const auto ta = CMTimeMake(previousPTSUs,1000000), tb = CMTimeMake(currentPTSUs,1000000);
        __block BOOL guided=NO;
        void (^finish)(NSArray *, double, NSError *) = ^(NSArray *boxes, double seconds, NSError *failure) {
            BOOL stale;
            @synchronized(self) { stale=seen!=self->_epoch || !self->_ready; }
            if (stale) failure=SPFileLLError(1,@"低延迟结果属于旧会话。");
            else if (!failure && boxes.count != phases.count) failure=SPFileLLError(2,@"低延迟输出格式转换失败。");
            if (!stale) {
                self->_guideActive.store(!failure && guided);
                if (!failure && guided) ++self->_guidedPairs;
            }
            CVPixelBufferRelease(previous); CVPixelBufferRelease(current); self->_busy.store(false);
            completion(token,failure ? nil : boxes,seconds,failure);
        };
        SPFileMotion::Rect active{};
        NSArray *translated = [self translate:previous current:current phases:positions
                                         spanUs:currentPTSUs-previousPTSUs bounds:&active];
        if (translated) {
            if (self->_regionAllowed.load() && ++self->_regionHits >= 4) self->_regionReady.store(true);
            finish(translated,0,nil);
            return;
        }
        void (^native)(void) = ^{
            BOOL accepted=[self->_engine submitPrevious:previous current:current previousPTS:ta currentPTS:tb
                phases:phases token:token completion:^(uint64_t, NSArray<SPOwnedPixelBuffer *> *outputs, double seconds, NSError *error) {
                dispatch_async(self->_queue, ^{
                    BOOL currentPlan;
                    @synchronized(self) { currentPlan=seen==self->_epoch && self->_ready; }
                    NSArray *boxes = nil;
                    if (currentPlan && !error && outputs.count == phases.count)
                        boxes = [self restore:outputs phases:phases previous:previous current:current engine:self->_engine bounds:active];
                    finish(boxes,seconds,error);
                });
            }];
            if (!accepted) finish(nil,0,SPFileLLError(3,@"低延迟引擎无法接收文件帧。"));
        };
        void (^full)(void) = ^{
            if ((!self->_motionGuide && !midpoint) || (midpoint && !following && !prepared) ||
                !CVPixelBufferGetIOSurface(previous) || !CVPixelBufferGetIOSurface(current)) {
                native();
                return;
            }
            const double started=NSProcessInfo.processInfo.systemUptime;
            auto render = ^(NSArray<SPOwnedPixelBuffer *> *outputs, double seconds, NSError *error) {
                BOOL valid;
                @synchronized(self) { valid=seen==self->_epoch && self->_ready; }
                if (!valid) { finish(nil,seconds,nil); return; }
                // The previous VT call has finished. Prepare at most one
                // successor on the idle details queue while Metal consumes
                // this midpoint. Only the provider queue publishes the job.
                const bool prepare=!error && outputs.count==1 && following &&
                    (midpoint || self->_motionGuide) && !self->_regionEngine;
                __block SPFileVTGroup *next=nil;
                if (prepare) dispatch_async(self->_details,^{
                    int64_t end=0;
                    auto source=following(&end);
                    if (source && end>currentPTSUs && CVPixelBufferGetIOSurface(source.buffer) &&
                        SPFileLLCompatible(source.buffer,w,h,format))
                        next=SPFileSubmitVT(self->_engine,current,source.buffer,currentPTSUs,end,@[@0.5],nextToken);
                });
                // On a reduced grid keep the same overlap but return the
                // native midpoint itself, with no phase reconstruction.
                auto frames=error ? nil : midpoint
                    ? [self restore:outputs phases:phases previous:previous current:current engine:self->_engine bounds:active]
                    : [self guidedFrames:self->_motionGuide.get() midpoint:outputs
                                  phases:positions previous:previous current:current engine:self->_engine bounds:active];
                if (prepare) {
                    // Join input conversion only. VT can still run while
                    // these pictures go to the generator and renderer.
                    dispatch_sync(self->_details, ^{});
                    self->_upcoming=next;
                }
                if (frames.count!=phases.count) {
                    // A failed group cannot seed a retry or a later request.
                    [self discardMotionGuide];
                    native();
                    return;
                }
                guided=!midpoint;
                finish(frames,NSProcessInfo.processInfo.systemUptime-started,nil);
            };
            if ([prepared matches:previous second:current start:previousPTSUs end:currentPTSUs request:token]) {
                render(prepared->images,0,nil);
                return;
            }
            BOOL accepted=[self->_engine submitPrevious:previous current:current previousPTS:ta currentPTS:tb
                phases:@[@0.5] token:token completion:^(uint64_t, NSArray<SPOwnedPixelBuffer *> *outputs, double seconds, NSError *error) {
                    dispatch_async(self->_queue, ^{ render(outputs,seconds,error); });
                }];
            if (!accepted) native();
        };
        const auto box = [self regionFor:active epoch:seen];
        if (!box.width()) { full(); return; }
        SPLowLatencyEngine *local = self->_regionEngine;
        auto a = SPFileRegion::extract(previous,box,self->_regionInputs);
        auto b = SPFileRegion::extract(current,box,self->_regionInputs);
        // On a rejected region, retry this pair using the already prepared
        // full session. Never present an incomplete or resized crop.
        void (^retryFull)(void) = ^{
            if (a) CVPixelBufferRelease(a);
            if (b) CVPixelBufferRelease(b);
            BOOL currentPlan;
            @synchronized(self) { currentPlan=seen==self->_epoch && self->_ready; }
            if (currentPlan && local==self->_regionEngine && self->_regionAllowed.load()) {
                self->_regionUnavailable = true;
                [self discardRegion];
            }
            if (currentPlan) full(); else finish(nil,0,nil);
        };
        if (!a || !b) { retryFull(); return; }
        BOOL accepted = [local submitPrevious:a current:b previousPTS:ta currentPTS:tb phases:phases
            token:token completion:^(uint64_t, NSArray<SPOwnedPixelBuffer *> *images, double seconds, NSError *error) {
            dispatch_async(self->_queue, ^{
                BOOL currentPlan;
                @synchronized(self) { currentPlan = seen==self->_epoch && self->_ready; }
                if (!currentPlan || error || images.count!=phases.count || local!=self->_regionEngine) {
                    retryFull();
                    return;
                }
                NSArray<SPOwnedPixelBuffer *> *tiles = [self restore:images phases:phases previous:a current:b engine:local bounds:SPFileMotion::Rect{}];
                if (tiles.count!=phases.count) { retryFull(); return; }
                NSMutableArray *out = [NSMutableArray arrayWithCapacity:tiles.count];
                for (SPOwnedPixelBuffer *image in tiles) {
                    auto frame = SPFileRegion::expand(current,image.buffer,box,self->_regionOutputs);
                    if (!frame) { retryFull(); return; }
                    [out addObject:[[SPOwnedPixelBuffer alloc] initWithBufferNoCopy:frame]];
                }
                CVPixelBufferRelease(a); CVPixelBufferRelease(b);
                if (++self->_regionHits >= 4) self->_regionReady.store(true);
                finish(out,seconds,nil);
            });
        }];
        if (!accepted) retryFull();
    };
    dispatch_async(_queue, ^{
        auto prepared=self->_upcoming;
        self->_upcoming=nil;
        if (prepared) dispatch_group_notify(prepared->ready,self->_queue, ^{ process(prepared); });
        else process(nil);
    });
    return YES;
}
@end

using namespace sp::picture;

@implementation SPFileLowLatencyEngine {
    SPFileLLSession *_session, *_preparing;
    double _fps, _pictures;
    BOOL _regionAllowed, _continuous;
    BarRect _full, _active, _requested, _rejected;
    OSType _format;
    PlaybackBars _bars;
    Inputs _inputs;
    Outputs _outputs;
    uint64_t _epoch, _priorGuided;
    BOOL _busy, _resetInputs, _guideReleased;
}

+ (void)restoreStillFrom:(Buffer)previous current:(Buffer)current midpoint:(Buffer)output {
    [SPFileLLSession restoreStillFrom:previous current:current midpoint:output];
}

- (instancetype)init { return [self initWithSourceFPS:0 pictures:0]; }
- (instancetype)initWithSourceFPS:(double)fps pictures:(double)pictures {
    if (!(self=[super init])) return nil;
    _fps=fps; _pictures=pictures; _preserveDetail=YES;
    return self;
}
- (BOOL)usesFileEighthPhases { return YES; }
- (BOOL)retainsFileMotionPhases { @synchronized(self) { return _continuous; } }
- (uint64_t)guidedPairs { @synchronized(self) { return _priorGuided+_session.guidedPairs; } }
- (CGSize)fileInferenceSize {
    @synchronized(self) {
        return _session ? fullInferenceSize(_full,_active,_session.fileInferenceSize) : CGSizeZero;
    }
}
- (double)fileGroupSeconds { @synchronized(self) { return _session.fileGroupSeconds; } }
- (BOOL)fileMotionGuideActive { @synchronized(self) { return _session.fileMotionGuideActive; } }
- (uint64_t)fileMotionGuideBytes { @synchronized(self) { return _session.fileMotionGuideBytes; } }
- (void)releaseFileMotionGuide {
    @synchronized(self) { _guideReleased=YES; [_session releaseFileMotionGuide]; }
}
- (void)setFileRegionAllowed:(BOOL)allowed {
    @synchronized(self) { _regionAllowed=allowed; [_session setFileRegionAllowed:allowed]; }
}
- (BOOL)fileRegionReady { @synchronized(self) { return _session.fileRegionReady; } }

- (BOOL)inspect:(Buffer)a current:(Buffer)b region:(BOOL)region {
    SPFileLLSession *session;
    BarRect area;
    @synchronized(self) { session=_session; area=_active; }
    if (!session || !SPFileLLCompatible(a,_full.right,_full.bottom,_format) ||
        !SPFileLLCompatible(b,_full.right,_full.bottom,_format)) return NO;
    Inputs inputs;
    auto x=inputs.crop(a,area,kCMTimeZero), y=inputs.crop(b,area,CMTimeMake(1,1));
    return region ? [session canProbeFileRegion:x.buffer current:y.buffer]
                  : [session canTranslateFileFrame:x.buffer current:y.buffer];
}
- (BOOL)canProbeFileRegion:(Buffer)a current:(Buffer)b { return [self inspect:a current:b region:YES]; }
- (BOOL)canTranslateFileFrame:(Buffer)a current:(Buffer)b { return [self inspect:a current:b region:NO]; }

- (void)resetPictureTracking {
    @synchronized(self) {
        _bars.resetPictureTracking();
        _resetInputs=YES;
        [_preparing invalidate]; _preparing=nil;
    }
}
- (void)invalidate {
    @synchronized(self) {
        ++_epoch;
        [self resetPictureTracking];
        [_session invalidate]; _session=nil;
    }
}

- (void)prepareArea:(BarRect)area sample:(Buffer)sample completion:(void (^)(BOOL,NSString *))done {
    auto next=[[SPFileLLSession alloc] initWithSourceFPS:_fps pictures:_pictures];
    next.preserveDetail=_preserveDetail;
    _preparing=next;
    auto source=[[SPOwnedPixelBuffer alloc] initRetainingBuffer:sample];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
        Inputs inputs;
        @synchronized(self) {
            if (self->_preparing!=next) {
                if (done) done(NO,@"准备已取消，原设置保持不变。");
                return;
            }
        }
        auto image=inputs.crop(source.buffer,area,kCMTimeZero);
        [next prepareWithSample:image.buffer completion:^(BOOL ok,NSString *message) {
            @synchronized(self) {
                if (next==self->_preparing && area==self->_requested && area!=self->_full && next.rejectedSize) {
                    [next invalidate];
                    self->_rejected=area;
                    self->_requested=self->_full;
                    self->_preparing=nil;
                    if (!self->_session || self->_active!=self->_full)
                        [self prepareArea:self->_full sample:source.buffer completion:done];
                    return;
                }
                ok=ok && next==self->_preparing && area==self->_requested;
                if (next==self->_preparing) self->_preparing=nil;
                if (ok) {
                    // Successful preparation calls back on next's own serial queue.
                    if (self->_guideReleased) [next discardMotionGuide];
                    [next setFileRegionAllowed:self->_regionAllowed];
                    if (!self->_session) self->_continuous=next.retainsFileMotionPhases;
                    self->_priorGuided+=self->_session.guidedPairs;
                    // An outstanding group owns its original session through finish.
                    if (!self->_busy) [self->_session invalidate];
                    self->_session=next;
                    self->_active=area;
                    if (area==self->_full) {
                        if (self->_busy) self->_resetInputs=YES;
                        else self->_inputs.reset();
                    }
                } else [next invalidate];
            }
            if (done) done(ok,message);
        }];
    });
}

- (void)prepareWithSample:(Buffer)sample completion:(void (^)(BOOL,NSString *))completion {
    if (!sample || !completion) { if (completion) completion(NO,@"文件视频帧尚未就绪。"); return; }
    @synchronized(self) {
        _full=extent(sample); _format=CVPixelBufferGetPixelFormatType(sample);
        if (!SPFileLLCompatible(sample,_full.right,_full.bottom,_format)) {
            completion(NO,@"文件低延迟插帧当前需要完整的 SDR 8 位 NV12 和 BT.709 色彩。");
            return;
        }
        _guideReleased=NO;
        _requested=lowLatencyArea(_bars.sample(sample),_full);
        [self prepareArea:_requested sample:sample completion:completion];
    }
}

- (BOOL)submitPrevious:(Buffer)a current:(Buffer)b previousPTSUs:(int64_t)start currentPTSUs:(int64_t)end
                phases:(NSArray<NSNumber *> *)phases token:(uint64_t)token completion:(SPFRCPhasesCompletion)done {
    return [self submitPrevious:a current:b previousPTSUs:start currentPTSUs:end phases:phases
                         token:token following:nil nextToken:0 completion:done];
}

- (BOOL)submitPrevious:(Buffer)a current:(Buffer)b previousPTSUs:(int64_t)start currentPTSUs:(int64_t)end
                phases:(NSArray<NSNumber *> *)positions token:(uint64_t)token following:(SPFileFollowingFrame)following
             nextToken:(uint64_t)nextToken completion:(SPFRCPhasesCompletion)done {
    if (!done || end<=start) return NO;
    auto ta=CMTimeMake(start,1000000), tb=CMTimeMake(end,1000000);
    SPFileLLSession *session;
    BarRect area;
    PicturePair picture;
    uint64_t epoch;
    @synchronized(self) {
        if (!_session || _busy || !SPFileLLCompatible(a,_full.right,_full.bottom,_format) ||
            !SPFileLLCompatible(b,_full.right,_full.bottom,_format)) return NO;
        if (_resetInputs) { _inputs.reset(); _resetInputs=NO; }
        picture=_bars.pair(a,b,ta,tb);
        _requested=lowLatencyArea(picture.session,_full);
        if (_requested==_rejected) _requested=_full;
        if (_requested!=_active && !_preparing) [self prepareArea:_requested sample:b completion:nil];
        area=_active; session=_session; epoch=_epoch;
        _busy=YES;
    }
    auto x=_inputs.crop(a,area,ta), y=_inputs.crop(b,area,tb);
    SPFileFollowingFrame next=following;
    if (following && area!=_full) next=^SPOwnedPixelBuffer *(int64_t *pts) {
        auto frame=following(pts);
        if (!frame || !SPFileLLCompatible(frame.buffer,self->_full.right,self->_full.bottom,self->_format)) return nil;
        return self->_inputs.crop(frame.buffer,area,CMTimeMake(*pts,1000000));
    };
    auto left=[[SPOwnedPixelBuffer alloc] initRetainingBuffer:a];
    auto right=[[SPOwnedPixelBuffer alloc] initRetainingBuffer:b];
    auto phases=session.retainsFileMotionPhases ? positions : SPFileMotionGuide::nativePhases(positions,_continuous);
    BOOL accepted=[session submitPrevious:x.buffer current:y.buffer previousPTSUs:start currentPTSUs:end
        phases:phases token:token following:next nextToken:nextToken
        completion:^(uint64_t t, NSArray<SPOwnedPixelBuffer *> *frames,double seconds,NSError *error) {
            if (!error) {
                frames=self->_outputs.restore(frames,positions,left.buffer,right.buffer,picture,area,self->_format);
                if (!frames) error=SPFileLLError(2,@"低延迟输出格式转换失败。");
                if (area!=self->_full)
                    for (SPOwnedPixelBuffer *box in frames) CVBufferPropagateAttachments(left.buffer,box.buffer);
            }
            @synchronized(self) {
                if (session!=self->_session) [session invalidate];
                if (epoch!=self->_epoch) error=SPFileLLError(1,@"低延迟结果属于旧会话。");
                if (self->_resetInputs) { self->_inputs.reset(); self->_resetInputs=NO; }
                self->_busy=NO;
            }
            done(t,error ? nil : frames,seconds,error);
        }];
    if (!accepted) @synchronized(self) { _busy=NO; }
    return accepted;
}
@end
