#import <Foundation/Foundation.h>
#import "SPFileFrameProvider.h"

NS_ASSUME_NONNULL_BEGIN
@interface SPFileRifeEngine : NSObject <SPFileFrameProvider>
- (instancetype)initWithModelID:(NSString *)modelID quality:(NSString *)quality;
- (instancetype)initWithModelID:(NSString *)modelID quality:(NSString *)quality resourceBundle:(NSBundle *)bundle;
@end

// Shared with the Swift bridge through the app bridging header.
@interface SPRifePicture : NSObject
- (void)track:(CVPixelBufferRef)a current:(CVPixelBufferRef)b start:(CMTime)start end:(CMTime)end
    generation:(uint64_t)generation clock:(uint64_t)clock NS_SWIFT_NAME(track(_:current:start:end:generation:clock:));
- (BOOL)restore:(CVPixelBufferRef)output from:(CVPixelBufferRef)source phase:(double)phase
    NS_SWIFT_NAME(restore(_:from:phase:));
@property (nonatomic, readonly) BOOL hasBars;
@end
NS_ASSUME_NONNULL_END
