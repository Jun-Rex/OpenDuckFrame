#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Synthetic 1080p processing check. Run on a worker queue, read after
/// completion. No capture source, mouse observation or presentation required.
@interface SPGameBenchmark : NSOperation
- (instancetype)initWithDisplayHz:(NSInteger)displayHz;
- (instancetype)init NS_UNAVAILABLE;
@property(nonatomic, readonly) NSInteger targetFPS;
/// Each entry is [median, nearest-rank p95] in milliseconds per source
/// frame. A missing entry means the full sample set was unavailable.
@property(nonatomic, readonly, copy) NSDictionary<NSString *, NSArray<NSNumber *> *> *timings;
@property(nonatomic, readonly, copy) NSString *scalerID;
@property(nonatomic, readonly) BOOL usePrediction;
@property(nonatomic, readonly) BOOL useInterpolation;
@property(nonatomic, readonly) BOOL useScaling;
@end

NS_ASSUME_NONNULL_END
