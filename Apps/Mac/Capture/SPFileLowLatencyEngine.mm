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
#include "SPFileMotionRegion.hpp"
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
    SPLowLatencyEngine *_engine, *_regionEngine;
    SPFileOutputPool _regionInputs, _regionOutputs;
    std::atomic<bool> _regionAllowed, _regionReady;
    std::atomic<uint64_t> _regionSize;
    unsigned _smallPairs, _regionHits;
    bool _regionLoading, _regionUnavailable;
    VTPixelTransferSessionRef _toNV12;
    SPFileOutputPool _restored;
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
        SPFileMotion::refine(a.frame(),b.frame(),dst.frame(),width,height,pair->box,eighth,*pair);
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
            SPFileLLRestoreDetail(result, inferenceWidth, _scratch);
            const int eighth = (int)lround(phases[i].doubleValue * 8);
            [SPFileLowLatencyEngine restoreStillFrom:previous current:current output:result
                                               eighth:eighth analysis:analysis];
        };
        if (overlap) dispatch_async(_details, restore);
        else restore();
    }
    if (overlap) dispatch_sync(_details, ^{});
    return boxes;
}

// Time the requested phase group including adaptation, restoration and detail work.
// A cold single midpoint is a compatibility check, not a throughput measurement.
- (double)measure:(SPLowLatencyEngine *)engine sample:(CVPixelBufferRef)sample other:(CVPixelBufferRef)other
            epoch:(uint64_t)epoch deadline:(dispatch_time_t)deadline {
    double elapsed[3];
    for (int i = 0; i < 4; ++i) @autoreleasepool {
        @synchronized(self) { if (epoch != _epoch) return -1; }
        dispatch_group_t done = dispatch_group_create();
        dispatch_group_enter(done);
        __block NSArray<SPOwnedPixelBuffer *> *result = nil;
        // Use two distinct surfaces and the real sequence of adjacent movie pairs.
        CVPixelBufferRef a = i % 2 ? other : sample, b = i % 2 ? sample : other;
        const auto start = NSProcessInfo.processInfo.systemUptime;
        BOOL accepted = [engine submitPrevious:a current:b previousPTS:CMTimeMakeWithSeconds(i / _sourceFPS, 1000000)
            currentPTS:CMTimeMakeWithSeconds((i + 1) / _sourceFPS, 1000000)
            phases:_plannedPhases token:0 completion:^(uint64_t, NSArray *outputs, double, NSError *error) {
                if (!error) result = outputs;
                dispatch_group_leave(done);
            }];
        if (!accepted) { dispatch_group_leave(done); return -1; }
        if (dispatch_group_wait(done, deadline)) {
            // Do not end a session while its outstanding frame is returning.
            dispatch_group_notify(done, _queue, ^{ [engine invalidate]; });
            return 0;
        }
        if (result.count != _plannedPhases.count ||
            [self restore:result phases:_plannedPhases previous:a current:b engine:engine bounds:SPFileMotion::Rect{}].count != result.count)
            return -1;
        if (i > 0) elapsed[i-1] = NSProcessInfo.processInfo.systemUptime - start;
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
        const double elapsed = [self measure:candidate sample:sample other:other epoch:epoch deadline:deadline];
        if (elapsed == 0) break; // Timed out. Invalidation is already queued.
        if (elapsed < 0) { [candidate invalidate]; break; }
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
                    if(valid && !stale) { self->_engine=next; self->_width=w; self->_height=h; self->_format=format; self->_ready=YES; }
                }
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
                                   phases:(NSArray<NSNumber *> *)phases bounds:(SPFileMotion::Rect *)active {
    using SPFileRegion::Lock;
    if (!_regionAllowed.load() || !_preserveDetail || _engine.width!=_width ||
        _engine.height!=_height || _engine.frames!=3 || !_plannedPhases.count) return nil;
    Lock x(a,kCVPixelBufferLock_ReadOnly), y(b,kCVPixelBufferLock_ReadOnly);
    if (!x.valid() || !y.valid()) return nil;
    *active=SPFileRegion::bounds(x,y,_width,_height);
    if (active->width()<=0 || active->height()<=0) return nil;
    unsigned mask = 0;
    for (NSNumber *phase in phases) mask |= 1u << unsigned(phase.doubleValue*8);
    SPFileMotion::Translation plan{};
    if (!SPFileMotion::planTranslation(x.frame(),y.frame(),*active,mask,plan)) return nil;
    NSMutableArray *result=[NSMutableArray arrayWithCapacity:phases.count];
    for (NSNumber *phase in phases) {
        auto out = _regionOutputs.create(b,_width,_height);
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
        if (!self->_preserveDetail && phases.count > 1) {
            SPFileLLFit(width, height, phases.count * 1e6 / (currentPTSUs - previousPTSUs));
            if (checkPlan && phases.count == self->_plannedPhases.count && self->_engine.width < width) {
                width = self->_engine.width;
                height = self->_engine.height;
            }
        }
        const bool midpoint = phases.count == 1 && phases.firstObject.doubleValue == 0.5;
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
                @synchronized(self) { self->_engine = next; }
            }
        }
        // Retry the original geometry after a short cooldown, not on every pair.
        if (!keepFitted) self->_initialWidth = self->_initialHeight = 0;
        const auto ta = CMTimeMake(previousPTSUs,1000000), tb = CMTimeMake(currentPTSUs,1000000);
        void (^finish)(NSArray *, double, NSError *) = ^(NSArray *boxes, double seconds, NSError *failure) {
            BOOL stale;
            @synchronized(self) { stale=seen!=self->_epoch || !self->_ready; }
            if (stale) failure=SPFileLLError(1,@"低延迟结果属于旧会话。");
            else if (!failure && boxes.count != phases.count) failure=SPFileLLError(2,@"低延迟输出格式转换失败。");
            CVPixelBufferRelease(previous); CVPixelBufferRelease(current); self->_busy.store(false);
            completion(token,failure ? nil : boxes,seconds,failure);
        };
        SPFileMotion::Rect active{};
        NSArray *translated = [self translate:previous current:current phases:phases bounds:&active];
        if (translated) {
            if (++self->_regionHits >= 4) self->_regionReady.store(true);
            finish(translated,0,nil);
            return;
        }
        void (^full)(void) = ^{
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
    }); return YES;
}
@end
