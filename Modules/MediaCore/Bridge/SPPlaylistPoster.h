#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN
@class SPProbeCancellationToken;

/// Blocking, bounded poster probe for containers not handled by AVFoundation.
/// Call only on the playlist's utility worker.
NS_SWIFT_SENDABLE @interface SPPlaylistPoster : NSObject
@property (nonatomic, readonly, nullable) CGImageRef image;
@property (nonatomic, readonly) double duration;
- (instancetype)initWithURL:(NSURL *)url token:(SPProbeCancellationToken *)token;
@end
NS_ASSUME_NONNULL_END
