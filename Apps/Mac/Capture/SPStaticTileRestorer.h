#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

NS_ASSUME_NONNULL_BEGIN

/// Keeps captured detail where a generated live frame has nothing to add.
/// The picture is split into 16x16 tiles; a tile whose previous and current
/// source pixels are bit-identical is copied from the current source.
/// Moving tiles keep generated motion except for stable outlined strokes, and
/// get back the fine detail that interpolation softened when `detail` is set.
/// All three buffers must have the same dimensions and pixel format.
@interface SPStaticTileRestorer : NSObject

@property (class, nonatomic, readonly) int tileSize;

/// Strength for generated pixels. Zero, the default, leaves them as they are.
@property (nonatomic) float detail;

- (nullable instancetype)initWithDevice:(id<MTLDevice>)device error:(NSError *_Nullable *_Nullable)error;

/// Prepare the fixed tiles once per pair. A nil mask requires the regular stroke
/// classifier. Only apply it to private BGRA results from the same pair.
- (nullable NSIndexSet *)staticMaskForPrevious:(CVPixelBufferRef)previous
                                       current:(CVPixelBufferRef)current;
- (BOOL)restoreMask:(NSIndexSet *)mask current:(CVPixelBufferRef)current
          toPrivate:(CVPixelBufferRef)generated totalTiles:(uint32_t *)total;

/// Restore detail in a private BGRA copy after a slow Metal pass.
/// The mask must have been checked for this pair. NULL requests the
/// regular Metal classifier, including for potential outlined text.
- (nullable CVPixelBufferRef)copyGameDetail:(CVPixelBufferRef)generated
                                    current:(CVPixelBufferRef)current
                                       mask:(NSIndexSet *)mask
                                 totalTiles:(uint32_t *)totalTiles CF_RETURNS_RETAINED;

/// Returns a new +1 buffer, or NULL when the inputs do not qualify, nothing
/// would change, or GPU work fails. The caller then
/// keeps `generated`. Tile counts include only fully static tiles.
- (nullable CVPixelBufferRef)copyRestoringGenerated:(CVPixelBufferRef)generated
                                           previous:(CVPixelBufferRef)previous
                                            current:(CVPixelBufferRef)current
                                        staticTiles:(uint32_t *_Nullable)staticTiles
                                         totalTiles:(uint32_t *_Nullable)totalTiles CF_RETURNS_RETAINED;

/// Same contract for 8-bit bi-planar NV12. Y and UV changes are checked
/// together. A zero total means this path was unavailable; use BGRA.
- (nullable CVPixelBufferRef)copyRestoringNV12Generated:(CVPixelBufferRef)generated
                                               previous:(CVPixelBufferRef)previous
                                                current:(CVPixelBufferRef)current
                                            staticTiles:(uint32_t *_Nullable)staticTiles
                                             totalTiles:(uint32_t *_Nullable)totalTiles CF_RETURNS_RETAINED;

@end

NS_ASSUME_NONNULL_END
