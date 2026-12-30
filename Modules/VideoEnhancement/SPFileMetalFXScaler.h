#import "SPFileLanczosScaler.h"

NS_ASSUME_NONNULL_BEGIN
@interface SPFileMetalFXScaler : SPFileLanczosScaler
/// Largest even enlargement up to 2x inside 3840x2160. Zero when already at the limit.
+ (NSSize)automaticOutputForWidth:(int)width height:(int)height;
- (nullable instancetype)initWithDevice:(id<MTLDevice>)device sourceWidth:(int)sourceWidth sourceHeight:(int)sourceHeight outputWidth:(int)outputWidth outputHeight:(int)outputHeight error:(NSError **)error;
/// A pair of zero output dimensions selects automatic sizing.
- (nullable instancetype)initWithDevice:(id<MTLDevice>)device
                           sourceWidth:(int)sourceWidth sourceHeight:(int)sourceHeight
                           outputWidth:(int)outputWidth outputHeight:(int)outputHeight
                          sourceFormat:(OSType)format error:(NSError **)error;
/// Encode into a draw on one serial renderer queue. The returned RGB
/// texture is private to that command buffer. A nil result requires the
/// normal pixel-buffer path with a fresh command buffer.
- (nullable id<MTLTexture>)encodeForPresentation:(CVPixelBufferRef)source
                                          ptsUs:(int64_t)ptsUs
                                        command:(id<MTLCommandBuffer>)command;
/// Optional. Configure before the first submission. Off by default.
- (BOOL)prepareDenoising:(NSString *)level error:(NSError **)error;
@end
NS_ASSUME_NONNULL_END
