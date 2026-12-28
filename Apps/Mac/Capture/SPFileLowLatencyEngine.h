#import <Foundation/Foundation.h>
#import "SPFileFrameProvider.h"

NS_ASSUME_NONNULL_BEGIN
/// File provider for Apple's temporal low-latency interpolator (8-bit SDR 709).
@interface SPFileLowLatencyEngine : NSObject <SPFileFrameProvider>
/// Set before preparing. Default YES: prefer fewer added frames over
/// downsampling the input for speed. Hardware size limits still apply.
@property (nonatomic) BOOL preserveDetail;
/// A preflight hint only. Actual source timestamps and requested phases take precedence.
- (instancetype)initWithSourceFPS:(double)fps pictures:(double)pictures NS_SWIFT_NAME(init(sourceFPS:pictures:));
@end
NS_ASSUME_NONNULL_END
