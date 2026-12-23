#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>
#include <algorithm>
#include <chrono>
#include <cmath>
#include <vector>

static void fail(NSString *reason) {
    fprintf(stderr, "%s\n", reason.UTF8String);
    exit(1);
}

static VTFrameProcessorFrame *picture(int w, int h, NSDictionary *attributes, int tick, int shift) {
    NSMutableDictionary *attrs = [attributes mutableCopy];
    attrs[(id)kCVPixelBufferIOSurfacePropertiesKey] = @{};
    CVPixelBufferRef b = nullptr;
    if (CVPixelBufferCreate(nullptr, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            (__bridge CFDictionaryRef)attrs, &b)) fail(@"NV12 allocation failed");
    if (shift >= 0) {
        CVPixelBufferLockBaseAddress(b, 0);
        for (int plane : {0, 1}) {
            auto base = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(b, plane);
            for (int y = 0; y < (h >> plane); ++y) {
                auto row = base + y * CVPixelBufferGetBytesPerRowOfPlane(b, plane);
                for (int x = 0; x < w; ++x) {
                    const int u = x - shift;
                    row[x] = plane ? 96 + ((u / 8 + y) & 63) :
                        120 + 60 * sin(u * .05 + y * .013) + 40 * sin(u * .31);
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(b, 0);
    }
    auto frame = [[VTFrameProcessorFrame alloc] initWithBuffer:b presentationTimeStamp:CMTimeMake(tick, 96)];
    CVPixelBufferRelease(b);
    if (!frame) fail(@"VT frame creation failed");
    return frame;
}

struct Difference {
    uint64_t bytes = 0, changed = 0, sum = 0;
    int peak = 0;

    void compare(CVPixelBufferRef a, CVPixelBufferRef b) {
        CVPixelBufferLockBaseAddress(a, kCVPixelBufferLock_ReadOnly);
        CVPixelBufferLockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
        for (int plane : {0, 1}) {
            auto x = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(a, plane);
            auto y = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(b, plane);
            for (size_t row = 0; row < CVPixelBufferGetHeightOfPlane(a, plane); ++row) {
                for (size_t col = 0; col < CVPixelBufferGetWidth(a); ++col) {
                    int diff = abs(x[col] - y[col]);
                    ++bytes;
                    changed += diff != 0;
                    sum += diff;
                    peak = std::max(peak, diff);
                }
                x += CVPixelBufferGetBytesPerRowOfPlane(a, plane);
                y += CVPixelBufferGetBytesPerRowOfPlane(b, plane);
            }
        }
        CVPixelBufferUnlockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
        CVPixelBufferUnlockBaseAddress(a, kCVPixelBufferLock_ReadOnly);
    }
};

static void compare(int w, int h, int level) {
    NSArray *phases = level == 1 ? @[@0.5] : @[@0.25, @0.5, @0.75];
    VTFrameProcessor *processors[2];
    VTLowLatencyFrameInterpolationConfiguration *configs[2];
    std::vector<double> times[2];
    for (int i : {0, 1}) {
        configs[i] = [[VTLowLatencyFrameInterpolationConfiguration alloc] initWithFrameWidth:w
            frameHeight:h numberOfInterpolatedFrames:i ? 3 : level];
        processors[i] = [VTFrameProcessor new];
        NSError *error = nil;
        if (!configs[i] || ![processors[i] startSessionWithConfiguration:configs[i] error:&error])
            fail(error.localizedDescription ?: @"VT session unavailable");
    }
    Difference diff;
    for (int k = 0; k < 68; ++k) @autoreleasepool {
        auto a = picture(w, h, configs[0].sourcePixelBufferAttributes, k * 4, k * 6);
        auto b = picture(w, h, configs[0].sourcePixelBufferAttributes, k * 4 + 4, k * 6 + 6);
        NSMutableArray<VTFrameProcessorFrame *> *outputs[2];
        // Alternate order so the same session does not always get the warm device.
        for (int i : {k % 2, 1 - k % 2}) {
            outputs[i] = [NSMutableArray array];
            for (NSNumber *phase in phases)
                [outputs[i] addObject:picture(w, h, configs[i].destinationPixelBufferAttributes,
                                             4 * k + int(phase.doubleValue * 4), -1)];
            auto params = [[VTLowLatencyFrameInterpolationParameters alloc] initWithSourceFrame:b
                previousFrame:a interpolationPhase:phases destinationFrames:outputs[i]];
            NSError *error = nil;
            auto start = std::chrono::steady_clock::now();
            if (!params || ![processors[i] processWithParameters:params error:&error])
                fail(error.localizedDescription ?: @"VT processing failed");
            if (k >= 8) times[i].push_back(std::chrono::duration<double, std::milli>(
                std::chrono::steady_clock::now() - start).count());
        }
        if (k >= 8) for (NSUInteger j = 0; j < phases.count; ++j)
            diff.compare(outputs[0][j].buffer, outputs[1][j].buffer);
    }
    printf("%dx%d X%d n=%zu", w, h, level * 2, times[0].size());
    for (int i : {0, 1}) {
        [processors[i] endSession];
        auto &t = times[i];
        std::sort(t.begin(), t.end());
        printf(" level%d median=%.3fms p95=%.3fms", i ? 3 : level,
               (t[29] + t[30]) / 2, t[56]);
    }
    printf(" NV12 changed=%llu/%llu MAE=%.6f max=%d\n", diff.changed, diff.bytes,
           double(diff.sum) / diff.bytes, diff.peak);
}

int main() { @autoreleasepool {
    if (!VTLowLatencyFrameInterpolationConfiguration.isSupported) fail(@"Apple low latency unavailable");
    for (int h : {720, 1080}) for (int level : {1, 2}) compare(h * 16 / 9, h, level);
}}
