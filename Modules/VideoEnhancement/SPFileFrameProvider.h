#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#import "SPFRCEngine.h"

NS_ASSUME_NONNULL_BEGIN
/// A nonblocking lookup made once before completing a file job. The next
/// original may have arrived while VT was preparing the current midpoint.
typedef SPOwnedPixelBuffer * _Nullable (^SPFileFollowingFrame)(int64_t *ptsUs);

/// A preflighted, single-in-flight provider. Frames are original file sources;
/// generated outputs must be owned NV12 and phases refer to the original pair.
@protocol SPFileFrameProvider <NSObject>
- (void)prepareWithSample:(CVPixelBufferRef)sample completion:(void (^)(BOOL ready, NSString *message))completion;
- (BOOL)submitPrevious:(CVPixelBufferRef)previous current:(CVPixelBufferRef)current
        previousPTSUs:(int64_t)previousPTSUs currentPTSUs:(int64_t)currentPTSUs
               phases:(NSArray<NSNumber *> *)phases token:(uint64_t)token completion:(SPFRCPhasesCompletion)completion;
- (void)invalidate;
@optional
/// Low latency accepts up to four interior eighths per submission.
- (BOOL)usesFileEighthPhases;
/// Keep interior phase times for Metal. The provider quantizes the VT fallback.
- (BOOL)retainsFileMotionPhases;
/// Optional adjacent-pair hint. The following frame is a decoded original
/// already present in this generation. Complete only the requested group.
/// The next request must still independently match both inputs and token.
- (BOOL)submitPrevious:(CVPixelBufferRef)previous current:(CVPixelBufferRef)current
        previousPTSUs:(int64_t)previousPTSUs currentPTSUs:(int64_t)currentPTSUs
               phases:(NSArray<NSNumber *> *)phases token:(uint64_t)token
            following:(nullable SPFileFollowingFrame)following
            nextToken:(uint64_t)nextToken completion:(SPFRCPhasesCompletion)completion;
/// Inference dimensions of a prepared provider. Original frames remain at source size.
- (CGSize)fileInferenceSize;
/// Median seconds for a preflighted group, or zero without a timing hint.
- (double)fileGroupSeconds;
/// Storage of the optional full-size motion guide. The active flag refers
/// to the last completed group, not capability or a preflight estimate.
- (uint64_t)fileMotionGuideBytes;
- (BOOL)fileMotionGuideActive;
/// Drop optional processing resources on pressure, also for fitted sessions.
- (void)releaseFileMotionGuide;
/// The file budget may allow a second, smaller session for motion
/// confined to part of the frame. It always runs at the original pitch.
- (void)setFileRegionAllowed:(BOOL)allowed;
- (BOOL)fileRegionReady;
- (BOOL)canProbeFileRegion:(CVPixelBufferRef)a current:(CVPixelBufferRef)b;
/// True only for a verified rigid translation with every phase on whole pixels.
- (BOOL)canTranslateFileFrame:(CVPixelBufferRef)a current:(CVPixelBufferRef)b;
/// A temporal model may require the genuine original immediately before A.
- (BOOL)requiresPrecedingSource;
- (BOOL)submitPreceding:(CVPixelBufferRef)preceding previous:(CVPixelBufferRef)previous current:(CVPixelBufferRef)current
       precedingPTSUs:(int64_t)precedingPTSUs previousPTSUs:(int64_t)previousPTSUs currentPTSUs:(int64_t)currentPTSUs
               phases:(NSArray<NSNumber *> *)phases token:(uint64_t)token completion:(SPFRCPhasesCompletion)completion;
@end
NS_ASSUME_NONNULL_END
