#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>
#include <simd/simd.h>
#include <algorithm>
#include <cassert>
#include <cmath>
#include <cstdio>

// The system must return the code values it was given, in landscape and in portrait, before sharpening or encoding.
// As in the app, only the source pictures carry color tags: a tagged output changes the tones of portrait pictures.
static int width, height;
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
        bool sdr = CFEqual(transfer, kCVImageBufferTransferFunction_ITU_R_709_2);
        NSDictionary *colors = @{(id)kCVImageBufferColorPrimariesKey:sdr ? (id)kCVImageBufferColorPrimaries_ITU_R_709_2
                                                                        : (id)kCVImageBufferColorPrimaries_ITU_R_2020,
            (id)kCVImageBufferTransferFunctionKey:(__bridge id)transfer,
            (id)kCVImageBufferYCbCrMatrixKey:sdr ? (id)kCVImageBufferYCbCrMatrix_ITU_R_709_2 : (id)kCVImageBufferYCbCrMatrix_ITU_R_2020};
        CVBufferSetAttachments(p, (__bridge CFDictionaryRef)colors, kCVAttachmentMode_ShouldPropagate);
    }
    if (tick != 1) {
        assert(!CVPixelBufferLockBaseAddress(p, 0));
        for (int y = 0; y < height; ++y) {
            auto row = (simd_half4 *)((uint8_t *)CVPixelBufferGetBaseAddress(p) + y * CVPixelBufferGetBytesPerRow(p));
            for (int x = 0; x < width; ++x) {
                int along = width > height ? x : y, across = width > height ? y : x;
                row[x] = across > 500 && std::abs(along-400-tick*20) < 80 ? patches[4] : patches[along/160];
            }
        }
        CVPixelBufferUnlockBaseAddress(p, 0);
    }
    auto frame = [[VTFrameProcessorFrame alloc] initWithBuffer:p presentationTimeStamp:CMTimeMake(tick, 60)];
    CFRelease(p);
    return frame;
}

static bool passes(CFStringRef transfer) {
    auto config = [[VTFrameRateConversionConfiguration alloc] initWithFrameWidth:width frameHeight:height
        usePrecomputedFlow:NO qualityPrioritization:VTFrameRateConversionConfigurationQualityPrioritizationNormal
        revision:VTFrameRateConversionConfigurationRevision1];
    assert(config);
    auto processor = [VTFrameProcessor new];
    NSError *error = nil;
    auto a = picture(config.sourcePixelBufferAttributes, 0, transfer);
    auto b = picture(config.sourcePixelBufferAttributes, 2, transfer);
    auto dst = picture(config.destinationPixelBufferAttributes, 1, nullptr);
    auto params = [[VTFrameRateConversionParameters alloc] initWithSourceFrame:a nextFrame:b opticalFlow:nil
        interpolationPhase:@[@0.5] submissionMode:VTFrameRateConversionParametersSubmissionModeRandom
        destinationFrames:@[dst]];
    if (![processor startSessionWithConfiguration:config error:&error] ||
        ![processor processWithParameters:params error:&error]) {
        NSLog(@"FRC %dx%d %@ failed: %@", width, height, transfer, error);
        return false;
    }
    [processor endSession];
    auto p = dst.buffer;
    assert(!CVPixelBufferLockBaseAddress(p, kCVPixelBufferLock_ReadOnly));
    NSLog(@"FRC %dx%d %@, R'G'B' samples before sharpening", width, height, transfer);
    bool ok = true;
    for (int i = 0; i < 8; ++i) {
        int along = 160*i+80, x = width > height ? along : 180, y = width > height ? 180 : along;
        auto value = ((simd_half4 *)((uint8_t *)CVPixelBufferGetBaseAddress(p) + y * CVPixelBufferGetBytesPerRow(p)))[x];
        fprintf(stderr, "%d  %.5f %.5f %.5f\n", i, float(value.x), float(value.y), float(value.z));
        for (int c = 0; c < 3; ++c) ok &= std::abs(float(value[c])-float(patches[i][c])) <= 2.f/1023;
    }
    CVPixelBufferUnlockBaseAddress(p, kCVPixelBufferLock_ReadOnly);
    return ok;
}

int main() {
    @autoreleasepool {
        bool ok = true;
        for (bool portrait : {false, true}) {
            width = portrait ? 720 : 1280;
            height = portrait ? 1280 : 720;
            for (CFStringRef transfer : {kCVImageBufferTransferFunction_ITU_R_709_2, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ,
                                         kCVImageBufferTransferFunction_ITU_R_2100_HLG}) ok &= passes(transfer);
        }
        return ok ? 0 : 1;
    }
}
