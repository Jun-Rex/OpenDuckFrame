#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

NS_ASSUME_NONNULL_BEGIN
/// One serial MetalFX path owns the filter and its scratch texture.
/// Filtering does not retain history or alter the capture or decoder frame.
@interface SPMetalFXDenoiser : NSObject
@property(nonatomic, readonly, copy) NSString *level;
- (nullable instancetype)initWithDevice:(id<MTLDevice>)device
                                  width:(NSUInteger)width height:(NSUInteger)height
                                 format:(MTLPixelFormat)format usage:(MTLTextureUsage)usage
                                  level:(NSString *)level error:(NSError **)error;
- (nullable id<MTLTexture>)encode:(id<MTLTexture>)source command:(id<MTLCommandBuffer>)command;
@end
NS_ASSUME_NONNULL_END
