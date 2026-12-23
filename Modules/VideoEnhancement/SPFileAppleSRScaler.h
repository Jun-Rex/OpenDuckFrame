#import "SPFileLanczosScaler.h"

// File renderer adapter for the existing single-in-flight Apple SR engine.
@interface SPFileAppleSRScaler : SPFileLanczosScaler
/// Automatic SR cannot enlarge this source. The output is the original
/// retained frame, with its native dimensions and attachments. No SR runs.
@property (nonatomic, readonly) BOOL usesNativePassthrough;
- (nullable instancetype)initWithSourceWidth:(int)sourceWidth sourceHeight:(int)sourceHeight
                                outputWidth:(int)outputWidth outputHeight:(int)outputHeight
                                      error:(NSError * _Nullable * _Nullable)error;
/// Only automatic output (0, 0) allows the efficient variant to trade detail
/// for less processing. Explicit dimensions always use the original input.
- (nullable instancetype)initWithSourceWidth:(int)sourceWidth sourceHeight:(int)sourceHeight
                                outputWidth:(int)outputWidth outputHeight:(int)outputHeight
                                    variant:(NSString * _Nonnull)variant error:(NSError * _Nullable * _Nullable)error;
@end
