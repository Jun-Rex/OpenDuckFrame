#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

NS_ASSUME_NONNULL_BEGIN

/// Causal game prediction. Use one instance per serial inference queue, never
/// from a capture callback. Inputs are borrowed until GPU completion.
@interface SPGamePredictor : NSObject
- (nullable instancetype)initWithDevice:(id<MTLDevice>)device error:(NSError *_Nullable *_Nullable)error;
- (instancetype)init NS_UNAVAILABLE;

/// Two consecutive, same-size BGRA or 8-bit NV12 frames in capture order.
/// The +1 BGRA output represents current + (current - previous) / 2 in time.
/// NULL without an error means hold the current frame (cut, still or uncertain).
- (nullable CVPixelBufferRef)copyPredictionFrom:(CVPixelBufferRef)previous
                                        current:(CVPixelBufferRef)current
                                          error:(NSError *_Nullable *_Nullable)error CF_RETURNS_RETAINED;

/// Wall time including GPU completion, and mean motion gain over changed
/// tiles for the last accepted prediction (0 on rejection).
@property(nonatomic, readonly) double lastMilliseconds;
@property(nonatomic, readonly) double lastConfidence;
@end

NS_ASSUME_NONNULL_END
