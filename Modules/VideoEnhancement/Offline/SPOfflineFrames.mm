#import "SPOfflineInternal.hpp"
#import "../SPFileColorTransfer.h"
#include "../SPFRCLevels.hpp"
#include <vector>

using namespace sp::offline;

std::optional<BarDetection> sp::offline::pictureArea(CVPixelBufferRef buffer, CGRect aperture) {
    int w = aperture.size.width, h = aperture.size.height;
    if (CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly)) return BarDetection{{0,0,w,h}, false};
    auto plane = [&](int i) { return static_cast<const uint16_t *>(CVPixelBufferGetBaseAddressOfPlane(buffer, i)); };
    auto area = detectBars(plane(0), CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)/2,
                           plane(1), CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)/2,
                           aperture.origin.x, aperture.origin.y, w, h);
    CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
    return area;
}

namespace {
API_AVAILABLE(macos(15.4))
VTFrameRateConversionConfiguration *configuration(BarRect r) {
    return [[VTFrameRateConversionConfiguration alloc]
        initWithFrameWidth:r.right-r.left frameHeight:r.bottom-r.top usePrecomputedFlow:NO
        qualityPrioritization:VTFrameRateConversionConfigurationQualityPrioritizationNormal
        revision:VTFrameRateConversionConfigurationRevision1];
}

struct Pool {
    CVPixelBufferPoolRef pool = nullptr;
    ~Pool() { reset(); }
    void reset() { CVPixelBufferPoolRelease(pool); pool = nullptr; }

    bool create(CGSize size, OSType format, NSArray *requirements, bool metal = false) {
        NSMutableDictionary *attrs = [@{(id)kCVPixelBufferWidthKey:@(int(size.width)),
            (id)kCVPixelBufferHeightKey:@(int(size.height)), (id)kCVPixelBufferPixelFormatTypeKey:@(format)} mutableCopy];
        if (metal || requirements.count) {
            attrs[(id)kCVPixelBufferIOSurfacePropertiesKey] = @{};
            attrs[(id)kCVPixelBufferMetalCompatibilityKey] = @YES;
        }
        CFDictionaryRef resolved = nullptr;
        NSArray *all = [requirements arrayByAddingObject:attrs];
        if (CVPixelBufferCreateResolvedAttributesDictionary(nullptr, (__bridge CFArrayRef)all, &resolved)) return false;
        CVReturn status = CVPixelBufferPoolCreate(nullptr, nullptr, resolved, &pool);
        CFRelease(resolved);
        return status == kCVReturnSuccess;
    }

    Frame take(CMTime pts, NSDictionary *colors, int limit = 8) {
        CVPixelBufferRef buffer = nullptr;
        NSDictionary *aux = @{(id)kCVPixelBufferPoolAllocationThresholdKey:@(limit)};
        if (CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nullptr, pool, (__bridge CFDictionaryRef)aux, &buffer))
            return {};
        CVBufferRemoveAllAttachments(buffer);
        CVBufferSetAttachments(buffer, (__bridge CFDictionaryRef)colors, kCVAttachmentMode_ShouldPropagate);
        return {CFBridgingRelease(buffer), pts};
    }
};

API_AVAILABLE(macos(15.4))
VTFrameProcessorFrame *wrap(Frame f) {
    return f.pixels ? [[VTFrameProcessorFrame alloc] initWithBuffer:f.buffer() presentationTimeStamp:f.pts] : nil;
}

// Several interpolation sessions take turns, see interpolationLanes().
struct Lane {
    dispatch_queue_t queue;
    id session = nil;
    id lastNext = nil;      // the later picture of this lane's previous pair
    SPFRCPairLevels levels; // how bright that pair was
};
}

@implementation SPOfflineFrames {
    id _fullConfig, _frcConfig;
    BarRect _full, _requested, _active;
    id _lastOriginal;
    Frame _lastCrop;
    std::vector<std::unique_ptr<Lane>> _lanes;
    size_t _turn;
    SPOfflineDetail *_detail;
    Pool _source, _target, _cropped, _middle, _encoder;
    VTPixelTransferSessionRef _toRGB, _toYUV;
    BOOL _upscale;
    float _sharpness;
    NSDictionary *_colors;
    OSType _writerFormat;
    Stats *_stats;
    std::atomic_bool *_cancelled, _stopped;
}

- (void)dealloc {
    if (@available(macOS 15.4, *)) for (auto &lane : _lanes) [(VTFrameProcessor *)lane->session endSession];
    if (_toRGB) CFRelease(_toRGB);
    if (_toYUV) CFRelease(_toYUV);
}

- (NSError *)prepare:(SPOfflineRequest *)request
              source:(CGSize)source crop:(BOOL)crop target:(CGSize)target colors:(NSDictionary *)colors
               lanes:(int)lanes on:(dispatch_queue_t)queue
               stats:(Stats *)stats cancelled:(std::atomic_bool *)cancelled {
    _stats = stats;
    _cancelled = cancelled;
    _colors = colors;
    _upscale = request.upscale != SPOfflineUpscaleNone;
    _sharpness = request.sharpness;
    const bool resize = _upscale || !CGSizeEqualToSize(source, target);
    NSMutableArray *sourceAttrs = [NSMutableArray array];
    OSType half = kCVPixelFormatType_64RGBAHalf;
    NSError *cause = nil;
    if (resize) {
        _detail = _upscale ? [[SPOfflineDetail alloc] initWithSource:source target:target colors:colors error:&cause]
                           : [[SPOfflineDetail alloc] initForResize:source target:target error:&cause];
        if (!_detail) return failure(SPOfflineErrorProcessing, @"Frame scaling", cause);
        _detail.sharpness = _sharpness;
    }
    if (request.rate != SPOfflineRateOriginal || request.slowdown > 1) {
        if (@available(macOS 15.4, *)) {
            _full = {0, 0, int(source.width), int(source.height)};
            auto config = configuration(_full);
            if (!config) return failure(SPOfflineErrorUnsupportedSize, @"Unsupported FRC dimensions");
            [sourceAttrs addObject:config.sourcePixelBufferAttributes];
            _fullConfig = config;
            for (int i = 0; i < lanes; ++i) {
                _lanes.push_back(std::make_unique<Lane>());
                _lanes[i]->queue = dispatch_queue_create_with_target("app.openduckframe.offline-interpolation",
                                                                     DISPATCH_QUEUE_SERIAL, queue);
            }
        } else return failure(SPOfflineErrorUnsupportedSystem, @"FRC requires macOS 15.4");
    }
    const bool hevc = request.codec == SPOfflineCodecHEVC10;
    _writerFormat = hevc ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_422YpCbCr10;
    if (!_source.create(source, half, sourceAttrs, resize || _sharpness > 0) || (resize && !hevc && !_target.create(target, half, @[], true)) ||
        !_encoder.create(target, _writerFormat, @[], hevc) || (crop && VTPixelTransferSessionCreate(nullptr, &_toRGB)) ||
        (!hevc && VTPixelTransferSessionCreate(nullptr, &_toYUV)))
        return failure(SPOfflineErrorProcessing, @"Pixel conversion setup");
    if (crop && VTSessionSetProperty(_toRGB, kVTPixelTransferPropertyKey_ScalingMode,
                                     kVTScalingMode_CropSourceToCleanAperture) != noErr)
        return failure(SPOfflineErrorProcessing, @"Clean aperture conversion setup");
    return nil;
}

// The system video service sometimes stops and fails every session open at that
// moment with this code. A new session works again shortly after.
API_AVAILABLE(macos(15.4))
static BOOL serviceStopped(NSError *error) {
    return [error.domain isEqual:VTFrameProcessorErrorDomain] && error.code == VTFrameProcessorUnknownError;
}

- (VTFrameProcessor *)start:(id<VTFrameProcessorConfiguration>)config error:(NSError **)error API_AVAILABLE(macos(15.4)) {
    NSError *cause = nil;
    for (int attempt = 0; attempt < 4 && !self.stopped; ++attempt) {
        if (attempt) [NSThread sleepForTimeInterval:1];
        VTFrameProcessor *processor = [VTFrameProcessor new];
        if ([processor startSessionWithConfiguration:config error:&cause]) return processor;
        if (!serviceStopped(cause)) break;
    }
    if (error) *error = cause;
    return nil;
}

- (BOOL)process:(id __strong *)session config:(id)config
     parameters:(id<VTFrameProcessorParameters> (^)(BOOL restarted))parameters error:(NSError **)error API_AVAILABLE(macos(15.4)) {
    NSError *cause = nil;
    if ([self process:session parameters:parameters(NO) error:&cause]) return YES;
    if (!self.stopped && serviceStopped(cause)) {
        [(VTFrameProcessor *)*session endSession];
        *session = [self start:config error:&cause];
        if (*session && [self process:session parameters:parameters(YES) error:&cause]) return YES;
    }
    if (!self.stopped) *error = failure(SPOfflineErrorProcessing, @"VT frame processing", cause);
    return NO;
}

- (BOOL)process:(id __strong *)session parameters:(id<VTFrameProcessorParameters>)parameters error:(NSError **)error
    API_AVAILABLE(macos(15.4)) {
    if (!parameters || self.stopped) return NO;
    VTFrameProcessor *processor = *session;
    dispatch_group_t frame = dispatch_group_create();
    __block NSError *cause = nil;
    dispatch_group_enter(frame);
    [processor processWithParameters:parameters completionHandler:^(id<VTFrameProcessorParameters>, NSError *failed) {
        cause = failed;
        dispatch_group_leave(frame);
    }];
    while (dispatch_group_wait(frame, dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC))) {
        if (self.stopped) {
            // endSession frees the lock an in-flight frame still takes on its way out, which
            // crashes the app. Return now and end the session once that frame has come back.
            *session = nil;
            dispatch_group_notify(frame, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ [processor endSession]; });
            return NO;
        }
    }
    if (error) *error = cause;
    return !cause;
}

- (Frame)original:(Frame)source {
    Frame input = _source.take(source.pts, _colors, 24);
    if (!input.pixels) return {};
    if (_toRGB) {
        if (!SPConfigureFileColorTransfer(_toRGB, source.buffer(), NO) ||
            VTPixelTransferSessionTransferImage(_toRGB, source.buffer(), input.buffer())) return {};
    } else if (!SPOfflineConvertColor(source.buffer(), input.buffer())) return {};
    return input;
}

- (Frame)resized:(Frame)input pending:(SPOfflineDetailTask **)pending error:(NSError **)error {
    if (!_detail) return input;
    Frame result = _toYUV ? _target.take(input.pts, _colors) : _encoder.take(input.pts, _colors, 24);
    if (!result.pixels) return {};
    if (_upscale) {
        *pending = [_detail submit:input.buffer() into:result.buffer()];
    } else {
        // No inference to overlap. Release this potentially 4K source before taking the next one.
        auto start = Clock::now();
        NSError *cause = nil;
        if (![_detail upscale:input.buffer() into:result.buffer() error:&cause]) {
            *error = failure(SPOfflineErrorProcessing, @"Frame scaling", cause);
            return {};
        }
        _stats->resize.record(start);
    }
    return result;
}

- (BOOL)stopped {
    return _cancelled->load() || _stopped.load();
}

- (void)stop {
    _stopped = true;
}

- (void)cancelAndWait {
    for (auto &lane : _lanes) dispatch_sync(lane->queue, ^{});
    [_detail cancelAndWait];
}

// Only the reader changes geometry. Drain both serial queues before retiring
// their sessions, references and shared pools. The full-frame pools live on.
- (NSError *)configure:(BarRect)area API_AVAILABLE(macos(15.4)) {
    if (_frcConfig) {
        for (auto &lane : _lanes) dispatch_sync(lane->queue, ^{});
        for (auto &lane : _lanes) {
            [(VTFrameProcessor *)lane->session endSession];
            lane->session = lane->lastNext = nil;
            lane->levels = {};
        }
        _lastOriginal = nil;
        _lastCrop = {};
        _cropped.reset();
        _middle.reset();
        _turn = 0;
    }
    // An even strip narrower than the 3x3 sharpening footprint is not a usable picture.
    bool crop = area != _full && area.right-area.left >= 4 && area.bottom-area.top >= 4;
    VTFrameRateConversionConfiguration *config = crop ? configuration(area) : nil;
    NSError *cause = nil;
    if (config) {
        _lanes[0]->session = [self start:config error:&cause];
        if (!_lanes[0]->session && [cause.domain isEqual:VTFrameProcessorErrorDomain] &&
            cause.code == VTFrameProcessorUnsupportedResolution) config = nil;
    }
    _active = config ? area : _full;
    if (!config) {
        config = _fullConfig;
        _lanes[0]->session = [self start:config error:&cause];
    }
    if (!_lanes[0]->session) return failure(SPOfflineErrorProcessing, @"FRC session", cause);
    CGSize size = CGSizeMake(config.frameWidth, config.frameHeight);
    OSType half = kCVPixelFormatType_64RGBAHalf;
    if (_active != _full && !_cropped.create(size, half, @[config.sourcePixelBufferAttributes]))
        return failure(SPOfflineErrorProcessing, @"FRC input pool");
    if (!_middle.create(size, half, @[config.destinationPixelBufferAttributes]))
        return failure(SPOfflineErrorProcessing, @"FRC output pool");
    _requested = area;
    _frcConfig = config;
    ++_stats->interpolationAreas;
    return nil;
}

- (Frame)crop:(Frame)frame {
    if (frame.pixels == _lastOriginal) return _lastCrop;
    Frame input = _cropped.take(frame.pts, _colors);
    if (!input.pixels || !SPOfflineCrop(frame.buffer(), input.buffer(), CGPointMake(_active.left, _active.top))) return {};
    return input;
}

- (std::shared_ptr<Middle>)interpolate:(Frame)originalA next:(Frame)originalB steps:(std::vector<Step>)steps
                                 area:(std::optional<BarRect>)area {
    auto middle = std::make_shared<Middle>();
    if (self.stopped) return middle;
    BarRect requested = area.value_or(_full);
    if (@available(macOS 15.4, *)) {
        if (!_frcConfig || _requested != requested) {
            middle->error = [self configure:requested];
            if (middle->error) {
                [self stop];
                return middle;
            }
        }
    }
    Frame a = originalA, b = originalB;
    if (_active != _full) {
        a = [self crop:originalA];
        b = [self crop:originalB];
        if (!a.pixels || !b.pixels) {
            middle->error = failure(SPOfflineErrorProcessing, @"FRC input crop");
            return middle;
        }
        _lastOriginal = originalB.pixels;
        _lastCrop = b;
    }
    Lane *lane = _lanes[_turn++ % _lanes.size()].get();
    dispatch_group_async(middle->done, lane->queue, ^{
        @autoreleasepool {
            auto start = Clock::now();
            NSError *error = nil;
            middle->frames = [self interpolate:a next:b steps:steps originals:originalA and:originalB
                                          lane:*lane remade:&middle->remade error:&error];
            middle->error = error;
            middle->seconds = elapsed(start);
        }
    });
    return middle;
}

- (std::vector<Frame>)interpolate:(Frame)a next:(Frame)b steps:(const std::vector<Step> &)steps
                       originals:(Frame)originalA and:(Frame)originalB
                            lane:(Lane &)lane remade:(bool *)remade error:(NSError **)error {
    if (@available(macOS 15.4, *)) {
        if (!lane.session) {
            NSError *cause = nil;
            if (!(lane.session = [self start:_frcConfig error:&cause])) {
                *error = failure(SPOfflineErrorProcessing, @"FRC session", cause);
                return {};
            }
        }
        NSMutableArray *phases = [NSMutableArray array], *destinations = [NSMutableArray array];
        std::vector<Frame> outputs;
        for (auto step : steps) {
            // No color tags: with them, the system changes the tones of every portrait picture it makes (macOS 27.2).
            Frame output = _middle.take(step.pts, @{});
            VTFrameProcessorFrame *dst = wrap(output);
            if (!dst) return {};
            outputs.push_back(output);
            [destinations addObject:dst];
            [phases addObject:@(step.phase)];
        }
        auto make = [&](bool again) {
            auto mode = VTFrameRateConversionParametersSubmissionModeRandom;
            if (!again && a.pixels == lane.lastNext) mode = VTFrameRateConversionParametersSubmissionModeSequential;
            if (!again && b.pixels == lane.lastNext) mode = VTFrameRateConversionParametersSubmissionModeSequentialReferencesUnchanged;
            lane.lastNext = b.pixels;
            return [self process:&lane.session config:_frcConfig parameters:^id<VTFrameProcessorParameters>(BOOL restarted) {
                return [[VTFrameRateConversionParameters alloc]
                    initWithSourceFrame:wrap(a) nextFrame:wrap(b) opticalFlow:nil interpolationPhase:phases
                    submissionMode:restarted ? VTFrameRateConversionParametersSubmissionModeRandom : mode
                    destinationFrames:destinations];
            } error:error];
        };
        const id session = lane.session;
        if (!make(false)) return {};
        const SPFRCPairLevels pair = {spFRCLevels(a.buffer()), spFRCLevels(b.buffer())};
        const SPFRCPairLevels previous = lane.session == session ? lane.levels : SPFRCPairLevels{};
        lane.levels = pair;
        auto check = [&] {
            for (size_t i = 0; i < outputs.size(); ++i) {
                auto action = spFRCCheck(spFRCLevels(outputs[i].buffer()), steps[i].phase, pair, previous, *remade);
                if (action != SPFRCAction::accept) return action;
            }
            return SPFRCAction::accept;
        };
        if (check() == SPFRCAction::retry) {
            *remade = true;
            if (!make(true)) return {};
            if (check() != SPFRCAction::accept) {
                *error = failure(SPOfflineErrorProcessing, @"Invalid FRC output after retry");
                return {};
            }
        }
        for (size_t i = 0; i < outputs.size(); ++i) {
            Frame &output = outputs[i];
            Frame sharp = _source.take(output.pts, _colors, 24);
            Frame encoded;
            if (!_detail && !_toYUV) {
                encoded = _encoder.take(output.pts, _colors, 24);
                if (!encoded.pixels) return {};
            }
            NSError *cause = nil;
            auto bars = _active == _full ? nullptr : (steps[i].phase <= .5f ? originalA : originalB).buffer();
            CGPoint origin = CGPointMake(_active.left, _active.top);
            if (!sharp.pixels || !SPOfflineSharpenGenerated(output.buffer(), sharp.buffer(), encoded.buffer(),
                                                            bars, origin, _colors, &cause, _sharpness)) {
                *error = failure(SPOfflineErrorProcessing, @"Generated frame detail", cause);
                return {};
            }
            output = encoded.pixels ? encoded : sharp;
        }
        return outputs;
    }
    return {};
}

- (Frame)encodedInput:(Frame)frame {
    if (CVPixelBufferGetPixelFormatType(frame.buffer()) == _writerFormat) return frame;
    Frame output = _encoder.take(frame.pts, _colors, 24);
    if (!output.pixels) return {};
    if (!_toYUV) return SPOfflineConvertColor(frame.buffer(), output.buffer(), _sharpness) ? output : Frame{};
    if (_sharpness > 0) {
        Frame sharp = (_detail ? _target : _source).take(frame.pts, _colors, 24);
        if (!sharp.pixels || !SPOfflineSharpenPicture(frame.buffer(), sharp.buffer(), _sharpness, _colors, nullptr)) return {};
        frame = sharp;
    }
    if (!SPConfigureFileColorTransfer(_toYUV, output.buffer(), YES) ||
        VTPixelTransferSessionTransferImage(_toYUV, frame.buffer(), output.buffer())) return {};
    CVBufferSetAttachments(output.buffer(), (__bridge CFDictionaryRef)_colors, kCVAttachmentMode_ShouldPropagate);
    CVBufferRemoveAttachment(output.buffer(), kCVImageBufferPixelAspectRatioKey);
    CVBufferRemoveAttachment(output.buffer(), kCVImageBufferCleanApertureKey);
    return output;
}
@end
