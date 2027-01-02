#pragma once
#import "SPOfflinePolicy.hpp"
#import "SPOfflineColor.hpp"
#import "SPOfflineDetail.h"
#include "SPOfflineHandoff.hpp"
#include "../SPPictureBars.hpp"
#import <AVFoundation/AVFoundation.h>
#include <array>
#include <atomic>
#include <chrono>
#include <memory>

namespace sp::offline {
using picture::BarRect;
using picture::BarDetection;
using picture::BarTracker;
using picture::detectBars;

inline bool isHDR(NSDictionary *colors) {
    return isHDRTransfer(colors[(id)kCVImageBufferTransferFunctionKey]);
}

using Clock = std::chrono::steady_clock;
inline double elapsed(Clock::time_point start) {
    return std::chrono::duration<double>(Clock::now() - start).count();
}

// Bounded histogram with ~1% relative resolution, independent of movie length.
struct Timing {
    uint64_t count = 0;
    double total = 0;
    std::array<uint64_t, 2048> bins{};
    void record(Clock::time_point start) { record(elapsed(start)); }
    void record(double seconds) {
        double ms = seconds * 1000;
        total += ms;
        ++count;
        ++bins[std::clamp(int(std::ceil(std::log1p(ms * 1000) * 100)), 0, 2047)];
    }
    NSDictionary *summary() const {
        if (!count) return @{@"count":@0};
        uint64_t n = 0;
        size_t i = 0;
        while ((n += bins[i]) * 100 < count * 95) ++i;
        return @{@"count":@(count), @"mean_ms":@(total/count), @"p95_ms":@(std::expm1(i/100.0)/1000)};
    }
};

struct Stats {
    CGSize input{}, output{};
    int64_t read = 0, written = 0, generated = 0, remade = 0, cuts = 0, interpolationAreas = 0;
    Timing decode, clean, resize, frc, write, audio, subtitles;
};
struct DynamicMetadata;
struct Frame {
    id pixels = nil;
    CMTime pts = kCMTimeInvalid;
    std::shared_ptr<const DynamicMetadata> dynamic = nullptr;
    CVPixelBufferRef buffer() const { return (__bridge CVPixelBufferRef)pixels; }
};
/// One batch of generated pictures. Wait for `done` before using the rest.
struct Middle {
    dispatch_group_t done = dispatch_group_create();
    std::vector<Frame> frames;
    NSError *error = nil;
    double seconds = 0;
    bool remade = false; // invalid RGB or brightness left over from the previous pair
};
std::optional<BarDetection> pictureArea(CVPixelBufferRef buffer, CGRect aperture);
NSError *failure(NSInteger code, NSString *detail, NSError *cause = nil);
}

@interface SPOfflineRender (Probe)
- (NSDictionary *)probeStatistics;
@end

@interface SPOfflineFrames : NSObject
- (NSError *)prepare:(SPOfflineRequest *)request
              source:(CGSize)source crop:(BOOL)crop target:(CGSize)target colors:(NSDictionary *)colors
               lanes:(int)lanes on:(dispatch_queue_t)queue
               stats:(sp::offline::Stats *)stats cancelled:(std::atomic_bool *)cancelled;
/// The picture between two others is generated at the source size, and only then upscaled:
/// the interpolator finds motion more easily there and works on fewer pixels.
- (sp::offline::Frame)original:(sp::offline::Frame)source;
- (std::shared_ptr<sp::offline::Middle>)interpolate:(sp::offline::Frame)a next:(sp::offline::Frame)b
                                           steps:(std::vector<sp::offline::Step>)steps area:(std::optional<sp::offline::BarRect>)area;
/// The writer waits on pending before using the frame.
- (sp::offline::Frame)resized:(sp::offline::Frame)frame pending:(SPOfflineDetailTask **)pending error:(NSError **)error;
/// Interpolation gives up at its next chance. The rest of the queue fails at once.
- (void)stop;
- (void)cancelAndWait;
- (sp::offline::Frame)encodedInput:(sp::offline::Frame)frame;
@end

/// Removes noise from decoded pictures by comparing each with its neighbours.
/// Takes one kind of flaw out of each picture before anything else is done to it.
@interface SPOfflineCleaner : NSObject
+ (BOOL)supports:(SPOfflineCleanup)cleanup;
+ (instancetype)cleanerFor:(SPOfflineCleanup)cleanup size:(CGSize)size hdr:(BOOL)hdr error:(NSError **)error;
/// How many earlier and later pictures of the same scene help.
@property (nonatomic, readonly) int behind, ahead;
- (sp::offline::Frame)clean:(sp::offline::Frame)picture after:(const std::vector<sp::offline::Frame> &)before
                     before:(const std::vector<sp::offline::Frame> &)after restart:(BOOL)restart error:(NSError **)error;
@end

@interface SPOfflineMediaInfo ()
@property(nonatomic) AVURLAsset *asset;
@property(nonatomic) AVAssetTrack *video;
@property(nonatomic) NSArray<AVAssetTrack *> *audio;
@property(nonatomic) NSArray<AVAssetTrack *> *subtitles;
@property(nonatomic) CGSize coded;
@property(nonatomic) CGRect aperture;
@property(nonatomic) NSDictionary *crop;
@property(nonatomic) BOOL rotated;
@property(nonatomic) NSDictionary *colors;
- (instancetype)initWithURL:(NSURL *)url error:(NSError **)error;
@end
