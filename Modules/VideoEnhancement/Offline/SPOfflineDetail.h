#pragma once
#import <CoreGraphics/CoreGraphics.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

@interface SPOfflineDetailTask : NSObject
- (BOOL)wait:(NSError **)error;
@property(nonatomic, readonly) double seconds;
@end

/// Copy the active picture into an interpolation surface without resampling.
BOOL SPOfflineCrop(CVPixelBufferRef source, CVPixelBufferRef result, CGPoint origin);

/// Interpolation softens moving detail. Writes `generated` to `result` with that detail back,
/// so doubled movies do not alternate between sharp and soft pictures.
/// Outside the generated rectangle, copy the nearer original.
/// With no scaling pass, the same commands can also write a P010 encoder frame, sharpened as requested.
BOOL SPOfflineSharpenGenerated(CVPixelBufferRef generated, CVPixelBufferRef result, CVPixelBufferRef encoded,
                               CVPixelBufferRef original, CGPoint origin, NSDictionary *colors, NSError **error,
                               float sharpness = 0);

/// The requested sharpness on a finished RGBA half picture, for encoders that take no P010.
BOOL SPOfflineSharpenPicture(CVPixelBufferRef source, CVPixelBufferRef result, float sharpness, NSDictionary *colors, NSError **error);

/// Convert between P010 video range and RGBA half with the matrix the P010 side is tagged with.
/// Writing P010 can sharpen the finished picture on the way.
BOOL SPOfflineConvertColor(CVPixelBufferRef source, CVPixelBufferRef result, float sharpness = 0);

/// Upscales RGBA half-float frames with the bundled ArtCNN model, then puts back the
/// texture and tone the result lost against the original.
@interface SPOfflineDetail : NSObject
/// Applied to P010 results, after scaling.
@property(nonatomic) float sharpness;
- (instancetype)initWithSource:(CGSize)source target:(CGSize)target colors:(NSDictionary *)colors error:(NSError **)error;
- (instancetype)initForResize:(CGSize)source target:(CGSize)target error:(NSError **)error;
/// Submit on one thread. A third submission waits for the oldest slot.
/// A P010 result is converted on the scaling queue after the last pass.
/// The task retains both frames until completion. Wait before consuming the output.
- (SPOfflineDetailTask *)submit:(CVPixelBufferRef)original into:(CVPixelBufferRef)result;
/// Stop further passes and drain submitted work after the last submission.
- (void)cancelAndWait;
- (BOOL)upscale:(CVPixelBufferRef)original into:(CVPixelBufferRef)result error:(NSError **)error;
@end
