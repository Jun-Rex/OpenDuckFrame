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

/// Mouse motion is an estimate of the upcoming half-step image displacement
/// in capture pixels (right/down). A zero vector disables this optional hint.
/// It cannot trigger prediction without matching visual evidence.
- (nullable CVPixelBufferRef)copyPredictionFrom:(CVPixelBufferRef)previous
                                        current:(CVPixelBufferRef)current
                                    mouseDeltaX:(double)dx mouseDeltaY:(double)dy
                                          error:(NSError *_Nullable *_Nullable)error CF_RETURNS_RETAINED;

/// Fraction of the preceding capture interval to project, in (0, 0.5].
/// Mouse deltas remain half-step hints. Older callers request exactly 0.5.
- (nullable CVPixelBufferRef)copyPredictionFrom:(CVPixelBufferRef)previous
                                        current:(CVPixelBufferRef)current
                                          phase:(double)phase
                                    mouseDeltaX:(double)dx mouseDeltaY:(double)dy
                                          error:(NSError *_Nullable *_Nullable)error CF_RETURNS_RETAINED;
@property(nonatomic, readonly) BOOL lastMouseCompensated;

/// Full-step, visually confirmed camera movement in source pixels (right/down).
/// Zero for an uncertain scene, a cut, or an unsuccessful prediction.
@property(nonatomic, readonly) CGPoint lastSceneMotion;

/// Opt into Core ML coarse search. Metal performs the refinement and warp.
/// Loading, unsupported sizes and overload automatically use the full Metal path.
@property(nonatomic) BOOL usesNeuralMotion;
/// Complete frame budget, including Metal refinement and the final warp.
@property(nonatomic) double motionBudgetMilliseconds;
/// Actual coarse search used on the last submitted pair: "metal" or "coreml".
/// A Core ML dispatch does not establish hardware residency.
@property(nonatomic, copy, readonly) NSString *motionBackend;

/// Wall time including GPU completion, and mean motion gain over changed
/// tiles for the last accepted prediction (0 on rejection).
@property(nonatomic, readonly) double lastMilliseconds;
@property(nonatomic, readonly) double lastConfidence;
@end

NS_ASSUME_NONNULL_END
