#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import "SPFRCEngine.h"

NS_ASSUME_NONNULL_BEGIN

/// The caller owns bounded scheduling and generation/config checks.
@interface SPAppleLowLatencySR : NSObject
+ (BOOL)isSupported;
+ (NSArray<NSNumber *> *)supportedFactorsForWidth:(int)width height:(int)height;
/// Width of one session's picture. It equals width when one session takes the whole picture,
/// is smaller when two overlapping halves are needed, and is 0 when neither fits.
+ (int)sessionWidthForWidth:(int)width height:(int)height scale:(float)scale NS_SWIFT_NAME(sessionWidth(width:height:scale:));
/// An optional maximum input box, aligned for supported fractional factors.
+ (NSSize)inputSizeForWidth:(int)width height:(int)height preset:(int)preset NS_SWIFT_NAME(inputSize(width:height:preset:));
/// Largest supported factor with an even output, or NSZeroSize when unavailable.
+ (NSSize)automaticOutputForWidth:(int)width height:(int)height NS_SWIFT_NAME(automaticOutput(width:height:));
/// Smallest valid enlargement for the opt-in reduced-detail file preset.
+ (NSSize)efficientOutputForWidth:(int)width height:(int)height NS_SWIFT_NAME(efficientOutput(width:height:));
/// File playback can reduce a decoded frame during the existing pixel transfer.
@property (nonatomic) BOOL allowsInputResize;
/// Set before preparing when frame generation will run at the same time. A picture is then timed
/// with both at work.
@property (nonatomic) BOOL besideFrameGeneration;
/// Optional live workload, set before preparation. Pass the verified inference size,
/// not the capture size. Without a cadence pair the timing pass uses 24 → 60.
@property (nonatomic) NSSize liveGenerationSize;
@property (nonatomic) double liveInputRate;
@property (nonatomic) double liveOutputRate;
/// File-only workload. Set both to test the real cadence and phase groups.
/// Leave unset for live capture and legacy standalone sizing checks.
@property (nonatomic) double fileInputRate;
@property (nonatomic) double fileOutputRate;
@property (nonatomic, readonly, copy, nullable) NSDictionary<NSString *, NSNumber *> *fileTimingDiagnostics;
/// Only automatic file P010 plans use the adapter's complete conversion and
/// restoration path in the existing timed window. Cleared after preparation.
@property (nonatomic, copy, nullable) BOOL (^fileP010Trial)(int64_t ptsUs,
    void (^completion)(CVPixelBufferRef _Nullable, NSError * _Nullable));
/// Called before and after that. Other frame generation has to pause, or two of them run at once.
@property (nonatomic, copy, nullable) void (^onTiming)(BOOL active);
/// Measured during split preparation and P010 timing, otherwise 0.
@property (nonatomic, readonly) double secondsPerFrame;
/// Whether it can deliver this many pictures a second, live or, for a player, ahead of time.
/// Ordinary one-session 8-bit plans have no timing cost assigned.
- (BOOL)keepsUpWith:(double)picturesPerSecond ahead:(BOOL)ahead;
/// Called off the UI and live scheduling queues. A failed prepare leaves no session.
- (BOOL)prepareWidth:(int)width height:(int)height scale:(float)scale error:(NSError *_Nullable *_Nullable)error;
/// At most one job is in flight. The source is retained until the callback and
/// successful output transfers one owned reference to completion.
- (BOOL)submitSource:(CVPixelBufferRef)source pts:(CMTime)pts token:(uint64_t)token completion:(SPFRCEngineCompletion)completion;
/// Results arriving after invalidation are released and reported as stale.
- (void)invalidate;
@end

NS_ASSUME_NONNULL_END
