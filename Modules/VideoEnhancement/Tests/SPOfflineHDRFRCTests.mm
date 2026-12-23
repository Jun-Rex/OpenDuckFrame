#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>
#include <simd/simd.h>
#include <algorithm>
#include <cassert>
#include <cmath>
#include <cstdio>

// Compare identical code values with and without color tags, before sharpening or encoding.
static constexpr int width = 1280, height = 720;
static const simd_half4 patches[] = {
    {0,0,0,1}, {.1,.1,.1,1}, {.5,.5,.5,1}, {.75,.75,.75,1},
    {1,1,1,1}, {.7,.4,.2,1}, {-.04,.25,.75,1}, {1.05,.9,.8,1}
};

static VTFrameProcessorFrame *picture(NSDictionary *requirements, int tick, CFStringRef transfer) {
    NSDictionary *wanted = @{(id)kCVPixelBufferPixelFormatTypeKey:@(kCVPixelFormatType_64RGBAHalf),
        (id)kCVPixelBufferWidthKey:@(width), (id)kCVPixelBufferHeightKey:@(height),
        (id)kCVPixelBufferIOSurfacePropertiesKey:@{}, (id)kCVPixelBufferMetalCompatibilityKey:@YES};
    CFDictionaryRef attrs = nullptr;
    assert(!CVPixelBufferCreateResolvedAttributesDictionary(nullptr, (__bridge CFArrayRef)@[requirements, wanted], &attrs));
    CVPixelBufferRef p = nullptr;
    assert(!CVPixelBufferCreate(nullptr, width, height, kCVPixelFormatType_64RGBAHalf, attrs, &p));
    CFRelease(attrs);
    if (transfer) {
        NSDictionary *colors = @{(id)kCVImageBufferColorPrimariesKey:(id)kCVImageBufferColorPrimaries_ITU_R_2020,
            (id)kCVImageBufferTransferFunctionKey:(__bridge id)transfer,
            (id)kCVImageBufferYCbCrMatrixKey:(id)kCVImageBufferYCbCrMatrix_ITU_R_2020};
        CVBufferSetAttachments(p, (__bridge CFDictionaryRef)colors, kCVAttachmentMode_ShouldPropagate);
    }
    if (tick != 1) {
        assert(!CVPixelBufferLockBaseAddress(p, 0));
        for (int y = 0; y < height; ++y) {
            auto row = (simd_half4 *)((uint8_t *)CVPixelBufferGetBaseAddress(p) + y * CVPixelBufferGetBytesPerRow(p));
            for (int x = 0; x < width; ++x)
                row[x] = y > 500 && std::abs(x-400-tick*20) < 80 ? patches[4] : patches[x/160];
        }
        CVPixelBufferUnlockBaseAddress(p, 0);
    }
    auto frame = [[VTFrameProcessorFrame alloc] initWithBuffer:p presentationTimeStamp:CMTimeMake(tick, 60)];
    CFRelease(p);
    return frame;
}

int main() {
    @autoreleasepool {
        auto config = [[VTFrameRateConversionConfiguration alloc] initWithFrameWidth:width frameHeight:height
            usePrecomputedFlow:NO qualityPrioritization:VTFrameRateConversionConfigurationQualityPrioritizationNormal
            revision:VTFrameRateConversionConfigurationRevision1];
        assert(config);
        bool ok = true;
        for (CFStringRef tf : {CFSTR("untagged"), kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ,
                               kCVImageBufferTransferFunction_ITU_R_2100_HLG}) {
            auto processor = [VTFrameProcessor new];
            NSError *error = nil;
            auto tag = CFEqual(tf, CFSTR("untagged")) ? nullptr : tf;
            auto a = picture(config.sourcePixelBufferAttributes, 0, tag);
            auto b = picture(config.sourcePixelBufferAttributes, 2, tag);
            auto dst = picture(config.destinationPixelBufferAttributes, 1, tag);
            auto params = [[VTFrameRateConversionParameters alloc] initWithSourceFrame:a nextFrame:b opticalFlow:nil
                interpolationPhase:@[@0.5] submissionMode:VTFrameRateConversionParametersSubmissionModeRandom
                destinationFrames:@[dst]];
            if (![processor startSessionWithConfiguration:config error:&error] ||
                ![processor processWithParameters:params error:&error]) {
                NSLog(@"FRC %@ failed: %@", tf, error);
                return 1;
            }
            [processor endSession];
            auto p = dst.buffer;
            assert(!CVPixelBufferLockBaseAddress(p, kCVPixelBufferLock_ReadOnly));
            auto row = (simd_half4 *)((uint8_t *)CVPixelBufferGetBaseAddress(p) + 180 * CVPixelBufferGetBytesPerRow(p));
            NSLog(@"FRC %@, R'G'B' samples before sharpening", tf);
            for (int i = 0; i < 8; ++i) {
                auto value = row[160*i+80];
                fprintf(stderr, "%d  %.5f %.5f %.5f\n", i, float(value.x), float(value.y), float(value.z));
                for (int c = 0; c < 3; ++c)
                    if (tag && !(std::abs(float(value[c])-float(patches[i][c])) <= 2.f/1023)) ok = false;
            }
            CVPixelBufferUnlockBaseAddress(p, kCVPixelBufferLock_ReadOnly);
        }
        return ok ? 0 : 1;
    }
}
