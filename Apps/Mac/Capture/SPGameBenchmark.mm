#import "SPGameBenchmark.h"
#import "SPGameBenchmarkPolicy.hpp"
#import "SPGamePredictor.h"
#import "SPLiveProcessor.h"
#import "SPLowLatencyEngine.h"
#import <QuartzCore/QuartzCore.h>

namespace {
using namespace sp::gameCheck;
constexpr int width = 1920, height = 1080;

SPOwnedPixelBuffer *panFrame(unsigned shift) {
    CVPixelBufferRef frame = nullptr;
    NSDictionary *options = @{(id)kCVPixelBufferIOSurfacePropertiesKey:@{},
                              (id)kCVPixelBufferMetalCompatibilityKey:@YES};
    if (CVPixelBufferCreate(nullptr, width, height, kCVPixelFormatType_32BGRA,
                            (__bridge CFDictionaryRef)options, &frame) != kCVReturnSuccess) return nil;
    SPOwnedPixelBuffer *owned = [[SPOwnedPixelBuffer alloc] initWithBufferNoCopy:frame];
    if (CVPixelBufferLockBaseAddress(frame, 0) != kCVReturnSuccess) return nil;
    auto *base = static_cast<uint8_t *>(CVPixelBufferGetBaseAddress(frame));
    for (unsigned y = 0; y < height; ++y) {
        auto *row = reinterpret_cast<uint32_t *>(base + y * CVPixelBufferGetBytesPerRow(frame));
        for (unsigned x = 0; x < width; ++x) {
            unsigned t = ((x + width - shift) % width / 4) * 0x85ebca6bu + (y / 4) * 0x9e3779b9u;
            t = (t ^ (t >> 16)) * 0xc2b2ae35u;
            row[x] = 0xff000000u | ((32 + ((t ^ (t >> 13)) % 192)) * 0x010101u);
        }
    }
    CVPixelBufferUnlockBaseAddress(frame, 0);
    return owned;
}

bool upscale(SPSpatialScaler *scaler, CVPixelBufferRef source) {
    CVPixelBufferRef image = [scaler scaleBuffer:source error:nullptr];
    if (!image) return false;
    const bool valid = CVPixelBufferGetWidth(image) == width*2 && CVPixelBufferGetHeight(image) == height*2;
    CVPixelBufferRelease(image);
    return valid;
}

bool interpolate(SPLowLatencyEngine *engine, CVPixelBufferRef a, CVPixelBufferRef b, int pair, int sourceFPS) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block bool valid = false;
    BOOL accepted = [engine submitPrevious:a current:b previousPTS:CMTimeMake(pair, sourceFPS)
        currentPTS:CMTimeMake(pair+1, sourceFPS) phases:@[@0.5] token:pair
        completion:^(uint64_t, NSArray<SPOwnedPixelBuffer *> *outputs, double, NSError *error) {
            valid = !error && outputs.count == 1 && outputs.firstObject.buffer;
            dispatch_semaphore_signal(done);
        }];
    return accepted && dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0 && valid;
}
}

@implementation SPGameBenchmark

- (instancetype)initWithDisplayHz:(NSInteger)displayHz {
    if ((self = [super init])) {
        _targetFPS = displayHz >= 119 ? 120 : 60;
        _timings = @{};
        _scalerID = @"";
        self.qualityOfService = NSQualityOfServiceUserInitiated;
    }
    return self;
}

- (void)main {
    @autoreleasepool {
        if (self.cancelled) return;
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        if (!device) return;
        SPOwnedPixelBuffer *first = panFrame(0), *second = panFrame(4);
        if (!first || !second || self.cancelled) return;

        NSMutableDictionary *samples = [NSMutableDictionary dictionary];
        auto measure = [&](NSString *key, auto step) -> Timing {
            std::array<double, sampleCount> ms;
            constexpr int warmup = 2;
            for (int i = 0; i < warmup + sampleCount; ++i) {
                @autoreleasepool {
                    if (self.cancelled) return {};
                    const double start = CACurrentMediaTime();
                    if (!step(i)) return {};
                    if (i >= warmup) ms[i - warmup] = (CACurrentMediaTime() - start) * 1000;
                }
            }
            auto result = summarize(ms);
            samples[key] = @[@(result.median), @(result.p95)];
            return result;
        };

        Timing interpolation, prediction, scale, duo;
        SPLowLatencyEngine *engine = [SPLowLatencyEngine new];
        if (SPLowLatencyEngine.supported &&
            [engine prepareLiveWidth:width height:height frames:1 error:nullptr]) {
            interpolation = measure(@"interpolate", [&](int i) {
                return interpolate(engine, first.buffer, second.buffer, i, int(_targetFPS/2));
            });
        }
        [engine invalidate];
        if (self.cancelled) return;

        // The application currently needs a low-latency fallback even in
        // full prediction mode. Do not offer that plan if the fallback failed.
        SPGamePredictor *predictor = interpolation.p95 > 0 ?
            [[SPGamePredictor alloc] initWithDevice:device error:nullptr] : nil;
        auto forecast = [&](SPSpatialScaler *scaleBoth) {
            CVPixelBufferRef output = [predictor copyPredictionFrom:first.buffer current:second.buffer error:nullptr];
            if (!output) return false;
            const bool valid = !scaleBoth || (upscale(scaleBoth, second.buffer) && upscale(scaleBoth, output));
            CVPixelBufferRelease(output);
            return valid;
        };
        if (predictor) prediction = measure(@"predict", [&](int) { return forecast(nil); });
        if (self.cancelled) return;
        for (auto kind : {SPLiveScaleMetalFX, SPLiveScaleLanczos}) {
            SPSpatialScaler *scaler = [[SPSpatialScaler alloc] initWithDevice:device inputW:width inputH:height
                outputW:width*2 outputH:height*2 engine:kind error:nullptr];
            if (!scaler) continue;
            scale = measure(@"scale", [&](int) { return upscale(scaler, second.buffer); });
            if (self.cancelled) return;
            if (scale.p95 <= 0) continue;
            _scalerID = kind == SPLiveScaleMetalFX ? @"metalfx.spatial" : @"lanczos";
            if (prediction.p95 > 0) duo = measure(@"duo", [&](int) { return forecast(scaler); });
            break;
        }
        if (self.cancelled) return;
        _timings = [samples copy];
        auto plan = recommend(int(_targetFPS), prediction, interpolation, duo, scale);
        _usePrediction = plan.predict;
        _useInterpolation = plan.interpolate;
        _useScaling = plan.scale;
    }
}
@end
