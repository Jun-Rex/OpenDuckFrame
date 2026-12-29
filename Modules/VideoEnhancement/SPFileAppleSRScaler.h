#import "SPFileLanczosScaler.h"

// File renderer adapter for the existing single-in-flight Apple SR engine.
@interface SPFileAppleSRScaler : SPFileLanczosScaler
/// Background only. Load the system models without supplying or retaining video.
+ (void)warmAutomaticWidth:(int)width height:(int)height picturesPerSecond:(double)rate
     besideFrameGeneration:(BOOL)generating current:(BOOL (^ _Nonnull)(void))current;
/// Prepare interpolation without creating an Apple super-resolution session.
+ (void)warmInterpolationWidth:(int)width height:(int)height current:(BOOL (^ _Nonnull)(void))current;
/// Automatic SR cannot enlarge this source. The output is the original
/// retained frame, with its native dimensions and attachments. No SR runs.
@property (nonatomic, readonly) BOOL usesNativePassthrough;
/// This Mac could enlarge the source, but not as many pictures a second as given below.
@property (nonatomic, readonly) BOOL tooSlow;
- (nullable instancetype)initWithSourceWidth:(int)sourceWidth sourceHeight:(int)sourceHeight
                                outputWidth:(int)outputWidth outputHeight:(int)outputHeight
                                      error:(NSError * _Nullable * _Nullable)error;
/// Only automatic output (0, 0) allows the efficient variant to trade detail
/// for less processing. Explicit dimensions always use the original input.
- (nullable instancetype)initWithSourceWidth:(int)sourceWidth sourceHeight:(int)sourceHeight
                                outputWidth:(int)outputWidth outputHeight:(int)outputHeight
                                    variant:(NSString * _Nonnull)variant error:(NSError * _Nullable * _Nullable)error;
/// The requested file cadence is measured with an Apple file provider on
/// a pair of synthetic SDR buffers. When onTiming is nil, the file's own
/// provider is already running and supplies the competing workload.
- (nullable instancetype)initWithSourceWidth:(int)sourceWidth sourceHeight:(int)sourceHeight
                                outputWidth:(int)outputWidth outputHeight:(int)outputHeight
                                    variant:(NSString * _Nonnull)variant picturesPerSecond:(double)rate
                                  sourceFPS:(double)sourceFPS
                                   onTiming:(void (^ _Nullable)(BOOL active))onTiming error:(NSError * _Nullable * _Nullable)error;
/// The source's pixel format selects timing work only; no decoded images
/// are retained or used for the synthetic concurrent probe.
- (nullable instancetype)initWithSourceWidth:(int)sourceWidth sourceHeight:(int)sourceHeight
                                outputWidth:(int)outputWidth outputHeight:(int)outputHeight
                                    variant:(NSString * _Nonnull)variant picturesPerSecond:(double)rate
                                   sourceFPS:(double)sourceFPS sourceFormat:(OSType)sourceFormat
                                   onTiming:(void (^ _Nullable)(BOOL active))onTiming error:(NSError * _Nullable * _Nullable)error;
/// Cumulative work accepted by active scaling, excluding original passthrough.
/// The time covers color conversion, queueing and the asynchronous session.
@property (nonatomic, readonly) uint64_t submittedPictures;
@property (nonatomic, readonly) uint64_t processingMicros;
@property (nonatomic, readonly) uint64_t failedPictures;
/// Numeric preflight observations only. No frames or file information.
@property (nonatomic, readonly, copy, nonnull) NSDictionary<NSString *, NSNumber *> *submissionDiagnostics;
/// Automatic output enlarges a source of up to 1920×1080 without reducing it first when it keeps
/// up with this many pictures per second. With no rate or insufficient time, an
/// automatic plan that would shrink the input retains the original. Frame generation
/// that runs already has to pause between the two calls of `onTiming`.
- (nullable instancetype)initWithSourceWidth:(int)sourceWidth sourceHeight:(int)sourceHeight
                                outputWidth:(int)outputWidth outputHeight:(int)outputHeight
                                    variant:(NSString * _Nonnull)variant picturesPerSecond:(double)rate
                      besideFrameGeneration:(BOOL)generating
                                   onTiming:(void (^ _Nullable)(BOOL active))onTiming error:(NSError * _Nullable * _Nullable)error;
@end
