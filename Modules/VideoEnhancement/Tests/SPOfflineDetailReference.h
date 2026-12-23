#pragma once
#import <CoreGraphics/CoreGraphics.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

/// Upscales RGBA half-float frames with the bundled ArtCNN model, then puts back the
/// texture and tone the result lost against the original.
@interface SPOfflineDetailReference : NSObject
- (instancetype)initWithSource:(CGSize)source target:(CGSize)target colors:(NSDictionary *)colors error:(NSError **)error;
- (BOOL)upscale:(CVPixelBufferRef)original into:(CVPixelBufferRef)result error:(NSError **)error;
@end
