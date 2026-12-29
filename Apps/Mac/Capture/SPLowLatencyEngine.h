#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>
#import "SPFRCEngine.h"

NS_ASSUME_NONNULL_BEGIN

typedef void (^SPLiveFirstQuarter)(SPOwnedPixelBuffer *frame);

/// Temporal Apple low-latency interpolation. Spatial 2x stays on the existing scaler.
/// Session levels 1, 2 and 3 accept halves, quarters and eighths respectively.
@interface SPLowLatencyEngine : NSObject

@property (class, nonatomic, readonly, getter=isSupported) BOOL supported;
@property (nonatomic, readonly) NSInteger frames;
@property (nonatomic, readonly) int width;
@property (nonatomic, readonly) int height;
@property (nonatomic, readonly, copy) NSString *modelID;
@property (nonatomic, readonly, copy) NSString *preparationFallbackReason;
/// Elapsed time of the inference that admitted this live size.
@property (nonatomic, readonly) double liveVerificationSeconds;

+ (BOOL)supportsPhaseNumerator:(int64_t)numerator
                   denominator:(int64_t)denominator
                        frames:(NSInteger)frames
                      outFloat:(float *_Nullable)outFloat;

- (BOOL)prepareWidth:(int)width height:(int)height frames:(NSInteger)frames error:(NSError *_Nullable *_Nullable)error;

/// Probe native file geometry first. When the system rejects the dimensions,
/// prepare a smaller verified session. The file adapter restores only its
/// generated midpoint to the original NV12 geometry.
- (BOOL)prepareFileWidth:(int)width height:(int)height error:(NSError *_Nullable *_Nullable)error;

/// For a serial, fitted file session only. Adjacent pairs share one adapted
/// input when the decoded frame, content seed and timestamp match.
- (void)enableAdjacentFileInputReuse;

/// Fits live inference to VideoToolbox's size limits. Inputs and returned
/// frames retain the caller's dimensions; only intermediate inference is smaller.
- (BOOL)prepareLiveWidth:(int)width height:(int)height frames:(NSInteger)frames error:(NSError *_Nullable *_Nullable)error;
/// Optional live inference budget: 720 caps pixels at 1280*720 and edges at 1280;
/// 900 caps at 1600*900, and 0 uses API limits. Preserve aspect ratio, including portrait sources.
- (BOOL)prepareLiveWidth:(int)width height:(int)height frames:(NSInteger)frames processingPreset:(int)preset error:(NSError *_Nullable *_Nullable)error;

/// On the preparation queue only, after preparing automatic live X2.
/// Keep the verified session unless its warm timing exceeds the bounded video queue.
- (nullable SPLowLatencyEngine *)fitVideoQueueForWidth:(int)width height:(int)height
                                           byteBudget:(uint64_t)bytes refreshHz:(double)hz
                                                error:(NSError *_Nullable *_Nullable)error;

/// Previous frame is A and source frame is B. Outputs follow `phases` and each owns a +1 buffer.
/// The completion runs once. Source buffers must stay alive until then.
- (BOOL)submitPrevious:(CVPixelBufferRef)previous
               current:(CVPixelBufferRef)current
                phases:(NSArray<NSNumber *> *)phases
                 token:(uint64_t)token
            completion:(SPFRCPhasesCompletion)completion;

/// Actual media timestamps for both original frames. The output timestamp is
/// interpolated between them; callers must still schedule using their exact PTS.
- (BOOL)submitPrevious:(CVPixelBufferRef)previous
               current:(CVPixelBufferRef)current
           previousPTS:(CMTime)previousPTS
            currentPTS:(CMTime)currentPTS
                phases:(NSArray<NSNumber *> *)phases
                 token:(uint64_t)token
            completion:(SPFRCPhasesCompletion)completion;

/// For fitted live input only. Nonzero IDs identify held captures, never
/// reused within this session. A zero ID disables reuse for that frame.
@property (nonatomic, readonly) uint64_t liveInputReuseCount;
- (BOOL)submitPrevious:(CVPixelBufferRef)previous
               current:(CVPixelBufferRef)current
           previousPTS:(CMTime)previousPTS
            currentPTS:(CMTime)currentPTS
      previousIdentity:(uint64_t)previousID
       currentIdentity:(uint64_t)currentID
                phases:(NSArray<NSNumber *> *)phases
                 token:(uint64_t)token
            completion:(SPFRCPhasesCompletion)completion;

/// Optional early delivery on a deadline-limited game. The first-quarter
/// block runs at most once before completion. A successful completion still
/// returns the full ordered group. Do not schedule its first frame twice.
- (BOOL)submitPrevious:(CVPixelBufferRef)previous
               current:(CVPixelBufferRef)current
           previousPTS:(CMTime)previousPTS
            currentPTS:(CMTime)currentPTS
      previousIdentity:(uint64_t)previousID
       currentIdentity:(uint64_t)currentID
                phases:(NSArray<NSNumber *> *)phases
                 token:(uint64_t)token
          firstQuarter:(nullable SPLiveFirstQuarter)firstQuarter
            completion:(SPFRCPhasesCompletion)completion;

- (void)invalidate;

/// Real session plus a white-bar center check. Does not change the supported-phase set.
+ (NSDictionary<NSString *, id> *)probePhases;

@end

NS_ASSUME_NONNULL_END
