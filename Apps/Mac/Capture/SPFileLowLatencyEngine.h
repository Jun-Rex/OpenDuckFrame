#import <Foundation/Foundation.h>
#import "SPFileFrameProvider.h"

NS_ASSUME_NONNULL_BEGIN
/// File provider for Apple's temporal low-latency interpolator (8-bit SDR 709).
@interface SPFileLowLatencyEngine : NSObject <SPFileFrameProvider>
/// A preflight hint only. Actual source timestamps and requested phases take precedence.
- (instancetype)initWithSourceFPS:(double)fps pictures:(double)pictures NS_SWIFT_NAME(init(sourceFPS:pictures:));
@end
NS_ASSUME_NONNULL_END
