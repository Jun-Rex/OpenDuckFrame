#import "SPOfflineInternal.hpp"
#import <CoreML/CoreML.h>
#import <VideoToolbox/VideoToolbox.h>
#include <array>

using namespace sp::offline;

@interface SPOfflineCleaner ()
- (instancetype)initWithSize:(CGSize)size hdr:(BOOL)hdr error:(NSError **)error;
@property (nonatomic) int behind, ahead;
@property (nonatomic) float strength;
@end

@interface SPOfflineNoiseCleaner : SPOfflineCleaner
@end
@interface SPOfflineCompressionCleaner : SPOfflineCleaner
@property (class, nonatomic, readonly) NSURL *model;
@end

@implementation SPOfflineCleaner
+ (BOOL)supports:(SPOfflineCleanup)cleanup {
    if (cleanup == SPOfflineCleanupCompression) return SPOfflineCompressionCleaner.model != nil;
    if (cleanup != SPOfflineCleanupNoise && cleanup != SPOfflineCleanupLightNoise) return NO;
    if (@available(macOS 26.0, *)) return VTTemporalNoiseFilterConfiguration.isSupported;
    return NO;
}

+ (instancetype)cleanerFor:(SPOfflineCleanup)cleanup size:(CGSize)size hdr:(BOOL)hdr error:(NSError **)error {
    Class kind = cleanup == SPOfflineCleanupCompression ? SPOfflineCompressionCleaner.class : SPOfflineNoiseCleaner.class;
    SPOfflineCleaner *cleaner = [[kind alloc] initWithSize:size hdr:hdr error:error];
    // Measured on film with added grain: the middle strength removes most of it and keeps skin and cloth.
    // A tenth leaves about half of it. The filter does nothing at 0.02 and almost everything from 0.3 on.
    cleaner.strength = cleanup == SPOfflineCleanupLightNoise ? 0.1 : 0.6;
    return cleaner;
}

- (instancetype)initWithSize:(CGSize)size hdr:(BOOL)hdr error:(NSError **)error { return [super init]; }
- (Frame)clean:(Frame)picture after:(const std::vector<Frame> &)before before:(const std::vector<Frame> &)after
       restart:(BOOL)restart error:(NSError **)error { return picture; }
@end

static CVPixelBufferPoolRef pool(CGSize size, OSType format, NSDictionary *requirements) CF_RETURNS_RETAINED {
    NSDictionary *wanted = @{(id)kCVPixelBufferPixelFormatTypeKey:@(format), (id)kCVPixelBufferWidthKey:@(int(size.width)),
        (id)kCVPixelBufferHeightKey:@(int(size.height)), (id)kCVPixelBufferIOSurfacePropertiesKey:@{},
        (id)kCVPixelBufferMetalCompatibilityKey:@YES};
    CFDictionaryRef resolved = nullptr;
    CVPixelBufferPoolRef result = nullptr;
    if (!CVPixelBufferCreateResolvedAttributesDictionary(nullptr, (__bridge CFArrayRef)@[requirements, wanted], &resolved))
        CVPixelBufferPoolCreate(nullptr, nullptr, resolved, &result);
    if (resolved) CFRelease(resolved);
    return result;
}

@implementation SPOfflineNoiseCleaner {
    VTFrameProcessor *_processor API_AVAILABLE(macos(15.4));
    VTPixelTransferSessionRef _transfer;
    CVPixelBufferPoolRef _references, _results, _plain;
    // Neighbouring pictures share references, so each one is converted once.
    std::vector<std::pair<id, id>> _converted;
}

- (void)dealloc {
    if (@available(macOS 15.4, *)) [_processor endSession];
    if (_transfer) CFRelease(_transfer);
    CVPixelBufferPoolRelease(_references);
    CVPixelBufferPoolRelease(_results);
    CVPixelBufferPoolRelease(_plain);
}

- (instancetype)initWithSize:(CGSize)size hdr:(BOOL)hdr error:(NSError **)error {
    if (!(self = [super initWithSize:size hdr:hdr error:error])) return nil;
    NSError *cause = nil;
    if (@available(macOS 26.0, *)) {
        VTTemporalNoiseFilterConfiguration *config = nil;
        OSType format = 0;
        for (NSNumber *value in VTTemporalNoiseFilterConfiguration.supportedSourcePixelFormats) {
            // The compressed forms of ten-bit video range; eight bits would band.
            const OSType type = value.unsignedIntValue;
            if ((type & 0xffffff) != 0x787630) continue; // "xv0"
            config = [[VTTemporalNoiseFilterConfiguration alloc] initWithFrameWidth:size.width frameHeight:size.height sourcePixelFormat:type];
            format = type;
            if (config) break;
        }
        if (config) {
            self.behind = (int)config.previousFrameCount;
            self.ahead = (int)config.nextFrameCount;
            _references = pool(size, format, config.sourcePixelBufferAttributes);
            _results = pool(size, format, config.destinationPixelBufferAttributes);
            _plain = pool(size, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, @{});
            _processor = [VTFrameProcessor new];
            if (_references && _results && _plain && !VTPixelTransferSessionCreate(nullptr, &_transfer) &&
                [_processor startSessionWithConfiguration:config error:&cause]) return self;
        }
    }
    *error = failure(SPOfflineErrorUnsupportedSystem, @"Noise filter unavailable", cause);
    return nil;
}

- (VTFrameProcessorFrame *)reference:(Frame)picture API_AVAILABLE(macos(15.4)) {
    for (auto &item : _converted) if (item.first == picture.pixels) return item.second;
    CVPixelBufferRef buffer = nullptr;
    if (CVPixelBufferPoolCreatePixelBuffer(nullptr, _references, &buffer)) return nil;
    VTFrameProcessorFrame *result = nil;
    if (!VTPixelTransferSessionTransferImage(_transfer, picture.buffer(), buffer))
        result = [[VTFrameProcessorFrame alloc] initWithBuffer:buffer presentationTimeStamp:picture.pts];
    CFRelease(buffer);
    if (!result) return nil;
    if (_converted.size() > size_t(self.behind + self.ahead)) _converted.erase(_converted.begin());
    _converted.push_back({picture.pixels, result});
    return result;
}

- (Frame)clean:(Frame)picture after:(const std::vector<Frame> &)before before:(const std::vector<Frame> &)after
       restart:(BOOL)restart error:(NSError **)error {
    // A picture alone in its scene has nothing to compare with.
    if (before.empty() && after.empty()) return picture;
    if (@available(macOS 26.0, *)) {
        NSMutableArray *previous = [NSMutableArray array], *next = [NSMutableArray array];
        CVPixelBufferRef output = nullptr, plain = nullptr;
        NSError *cause = nil;
        for (auto &frame : before) if (id item = [self reference:frame]) [previous addObject:item];
        VTFrameProcessorFrame *source = [self reference:picture];
        for (auto &frame : after) if (id item = [self reference:frame]) [next addObject:item];
        if (source && previous.count + next.count && !CVPixelBufferPoolCreatePixelBuffer(nullptr, _results, &output) &&
            !CVPixelBufferPoolCreatePixelBuffer(nullptr, _plain, &plain)) {
            VTTemporalNoiseFilterParameters *parameters = [[VTTemporalNoiseFilterParameters alloc] initWithSourceFrame:source
                nextFrames:next previousFrames:previous
                destinationFrame:[[VTFrameProcessorFrame alloc] initWithBuffer:output presentationTimeStamp:picture.pts]
                filterStrength:self.strength hasDiscontinuity:restart];
            if (parameters && [_processor processWithParameters:parameters error:&cause] &&
                !VTPixelTransferSessionTransferImage(_transfer, output, plain)) {
                CVBufferRemoveAllAttachments(plain);
                CVBufferPropagateAttachments(picture.buffer(), plain);
                CVPixelBufferRelease(output);
                return {CFBridgingRelease(plain), picture.pts};
            }
        }
        CVPixelBufferRelease(output);
        CVPixelBufferRelease(plain);
        *error = failure(SPOfflineErrorProcessing, @"Noise filter", cause);
    }
    return {};
}
@end

// Blocks and ringing move from picture to picture while the scene does not, so the bundled model looks at
// three pictures. It corrects luma only and leaves a clean picture nearly as it is.
@implementation SPOfflineCompressionCleaner {
    MLModel *_model;
    MLMultiArray *_input;
    MLDictionaryFeatureProvider *_features;
    CVPixelBufferPoolRef _plain;
    int _width, _height;
    // The model knows luma from black to white. HDR keeps what lies outside, as it was.
    BOOL _hdr;
    // A picture above this size is cleaned in overlapping parts, so memory stays the same for any of them.
    // An output pixel depends on fewer than 40 around it. The model halves its input, so parts start at even places.
    int _partWidth, _partHeight;
    std::vector<int> _columns, _rows;
}
static constexpr int kPartWidth = 2176, kPartHeight = 1216, kOverlap = 40;

+ (NSURL *)model { return [NSBundle.mainBundle URLForResource:@"ODFCompression" withExtension:@"mlmodelc"]; }

- (void)dealloc { CVPixelBufferPoolRelease(_plain); }

- (instancetype)initWithSize:(CGSize)size hdr:(BOOL)hdr error:(NSError **)error {
    if (!(self = [super initWithSize:size hdr:hdr error:error])) return nil;
    self.behind = self.ahead = 1;
    _width = size.width;
    _height = size.height;
    _hdr = hdr;
    auto split = [](int length, int most, std::vector<int> &starts) {
        const int even = std::max(16, (length + 1) & ~1), part = std::min(even, most);  // The model takes 16 or more.
        for (int at = 0; ; at += part - 2 * kOverlap) {
            starts.push_back(std::min(at, even - part));
            if (at + part >= even) return part;
        }
    };
    _partWidth = split(_width, kPartWidth, _columns);
    _partHeight = split(_height, kPartHeight, _rows);
    _plain = pool(size, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, @{});
    NSError *cause = nil;
    NSURL *url = SPOfflineCompressionCleaner.model;
    MLModelConfiguration *config = [MLModelConfiguration new];
    if (@available(macOS 14.4, *)) {
        MLOptimizationHints *hints = [MLOptimizationHints new];
        hints.reshapeFrequency = MLReshapeFrequencyHintInfrequent;
        config.optimizationHints = hints;
    }
    if (url) _model = [MLModel modelWithContentsOfURL:url configuration:config error:&cause];
    if (_model) _input = [[MLMultiArray alloc] initWithShape:@[@1, @3, @(_partHeight), @(_partWidth)] dataType:MLMultiArrayDataTypeFloat16 error:&cause];
    if (_input) _features = [[MLDictionaryFeatureProvider alloc] initWithDictionary:@{@"input":_input} error:&cause];
    if (_features && _plain) return self;
    *error = failure(SPOfflineErrorUnsupportedSystem, @"Compression model unavailable", cause);
    return nil;
}

- (NSError *)cleanPartAt:(int)left row:(int)top from:(const std::array<const Frame *, 3> &)pictures into:(CVPixelBufferRef)plain {
    [_input getMutableBytesWithHandler:^(void *bytes, NSInteger, NSArray<NSNumber *> *strides) {
        for (int i = 0; i < 3; ++i) {
            CVPixelBufferRef source = pictures[i]->buffer();
            CVPixelBufferLockBaseAddress(source, kCVPixelBufferLock_ReadOnly);
            const auto base = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(source, 0);
            const size_t stride = CVPixelBufferGetBytesPerRowOfPlane(source, 0);
            const int columns = std::min(self->_partWidth, self->_width - left);
            for (int y = 0; y < self->_partHeight; ++y) {
                const auto from = (const uint16_t *)(base + std::min(top + y, self->_height - 1) * stride) + left;
                auto to = (_Float16 *)bytes + i * strides[1].integerValue + y * strides[2].integerValue;
                for (int x = 0; x < columns; ++x) {
                    const float luma = (float(from[x] >> 6) - 64) / 876;
                    to[x] = _Float16(self->_hdr ? std::clamp(luma, 0.f, 1.f) : luma);
                }
                for (int x = columns; x < self->_partWidth; ++x) to[x] = to[columns - 1];
            }
            CVPixelBufferUnlockBaseAddress(source, kCVPixelBufferLock_ReadOnly);
        }
    }];
    NSError *cause = nil;
    MLMultiArray *output = [[_model predictionFromFeatures:_features error:&cause] featureValueForName:@"output"].multiArrayValue;
    if (!output) return failure(SPOfflineErrorProcessing, @"Compression model", cause);
    // Leave the overlap to the part that sees what is around it.
    const int firstX = left ? kOverlap : 0, firstY = top ? kOverlap : 0;
    const int lastX = std::min(_partWidth, _width - left), lastY = std::min(_partHeight, _height - top);
    const float low = _hdr ? 4 : 64, high = _hdr ? 1019 : 940;
    CVPixelBufferRef source = pictures[1]->buffer();
    CVPixelBufferLockBaseAddress(source, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(plain, 0);
    [output getBytesWithHandler:^(const void *bytes, NSInteger) {
        const size_t stride = CVPixelBufferGetBytesPerRowOfPlane(plain, 0), sourceStride = CVPixelBufferGetBytesPerRowOfPlane(source, 0);
        for (int y = firstY; y < lastY; ++y) {
            const auto from = (const _Float16 *)bytes + y * output.strides[2].integerValue;
            auto to = (uint16_t *)((uint8_t *)CVPixelBufferGetBaseAddressOfPlane(plain, 0) + (top + y) * stride) + left;
            const auto was = (const uint16_t *)((const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(source, 0) + (top + y) * sourceStride) + left;
            for (int x = firstX; x < lastX; ++x) {
                const int code = was[x] >> 6;
                to[x] = self->_hdr && (code < 64 || code > 940) ? was[x] : uint16_t(std::clamp(float(from[x]) * 876 + 64.5f, low, high)) << 6;
            }
        }
    }];
    CVPixelBufferUnlockBaseAddress(plain, 0);
    CVPixelBufferUnlockBaseAddress(source, kCVPixelBufferLock_ReadOnly);
    return nil;
}

- (Frame)clean:(Frame)picture after:(const std::vector<Frame> &)before before:(const std::vector<Frame> &)after
       restart:(BOOL)restart error:(NSError **)error {
    const std::array<const Frame *, 3> pictures = {before.empty() ? &picture : &before.back(), &picture, after.empty() ? &picture : &after.front()};
    CVPixelBufferRef buffer = nullptr;
    if (CVPixelBufferPoolCreatePixelBuffer(nullptr, _plain, &buffer)) {
        *error = failure(SPOfflineErrorProcessing, @"Compression model");
        return {};
    }
    const Frame plain = {CFBridgingRelease(buffer), picture.pts};
    // Later parts write over the edge of earlier ones, whose last pixels lacked their surroundings.
    NSError *problem = nil;
    for (int top : _rows) for (int left : _columns) {
        @autoreleasepool { if (!problem) problem = [self cleanPartAt:left row:top from:pictures into:buffer]; }
    }
    if (problem) { *error = problem; return {}; }
    CVPixelBufferLockBaseAddress(buffer, 0);
    CVPixelBufferLockBaseAddress(picture.buffer(), kCVPixelBufferLock_ReadOnly);
    const size_t from = CVPixelBufferGetBytesPerRowOfPlane(picture.buffer(), 1), to = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1);
    for (size_t y = 0; y < CVPixelBufferGetHeightOfPlane(buffer, 1); ++y)
        memcpy((uint8_t *)CVPixelBufferGetBaseAddressOfPlane(buffer, 1) + y * to,
               (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(picture.buffer(), 1) + y * from, CVPixelBufferGetWidthOfPlane(buffer, 1) * 4);
    CVPixelBufferUnlockBaseAddress(picture.buffer(), kCVPixelBufferLock_ReadOnly);
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    CVBufferPropagateAttachments(picture.buffer(), buffer);
    return plain;
}
@end
