#import "SPFileLanczosScaler.h"

// File renderer adapter for the existing single-in-flight Apple SR engine.
@interface SPFileAppleSRScaler : SPFileLanczosScaler
/// Background only. Load the system models without supplying or retaining video.
+ (void)warmAutomaticWidth:(int)width height:(int)height picturesPerSecond:(double)rate
     besideFrameGeneration:(BOOL)generating current:(BOOL (^ _Nonnull)(void))current;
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
/// Automatic output enlarges a source of up to 1920×1080 without reducing it first when it keeps
/// up with this many pictures a second, beside frame generation if both will run. With 0 it
/// always goes through the 720p input, and with INFINITY it is too slow without a try. Frame generation
/// that runs already has to pause between the two calls of `onTiming`.
- (nullable instancetype)initWithSourceWidth:(int)sourceWidth sourceHeight:(int)sourceHeight
                                outputWidth:(int)outputWidth outputHeight:(int)outputHeight
                                    variant:(NSString * _Nonnull)variant picturesPerSecond:(double)rate
                      besideFrameGeneration:(BOOL)generating
                                   onTiming:(void (^ _Nullable)(BOOL active))onTiming error:(NSError * _Nullable * _Nullable)error;
@end
