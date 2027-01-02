#import "../Offline/SPOfflineSource.hpp"
#include <sys/resource.h>
#include <cstdio>

using namespace sp::offline;

static NSString *hex(NSData *data) {
    NSMutableString *text = [NSMutableString string];
    for (NSUInteger i = 0; i < data.length; ++i) [text appendFormat:@"%02x", ((const uint8_t *)data.bytes)[i]];
    return text;
}

static void finish(NSDictionary *result, NSError *error) {
    NSMutableDictionary *json = [result mutableCopy];
    if (error) {
        json[@"error"] = @(error.code);
        json[@"message"] = error.localizedDescription;
        NSError *cause = error.userInfo[NSUnderlyingErrorKey];
        if (cause) json[@"cause"] = cause.description;
    }
    NSData *data = [NSJSONSerialization dataWithJSONObject:json options:NSJSONWritingSortedKeys error:nil];
    fwrite(data.bytes, 1, data.length, stdout);
    puts("");
    fflush(stdout);
    exit(error ? 1 : 0);
}

static void decodeHDR(SPOfflineMediaInfo *info, double start) {
    std::atomic_bool cancelled{false};
    auto source = [SPOfflineMatroska new];
    CMTime from = CMTimeMake(llround(start * 30000), 30000);
    NSError *error = [source open:info range:CMTimeRangeFromTimeToTime(from, info.movieEnd)
                       attributes:@{} cancelled:&cancelled];
    NSMutableArray *pictures = [NSMutableArray array];
    while (!error) @autoreleasepool {
        Frame frame = [source nextFrame:&error];
        if (!frame.pixels) break;
        auto buffer = frame.buffer();
        assert(CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange);
        for (id key in info.colors) {
            id value = CFBridgingRelease(CVBufferCopyAttachment(buffer, (__bridge CFStringRef)key, nullptr));
            assert([value isEqual:info.colors[key]]);
        }
        assert(!CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly));
        auto row = [&](size_t plane) {
            auto bytes = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(buffer, plane);
            return (uint16_t *)(bytes + CVPixelBufferGetHeightOfPlane(buffer, plane)/4 *
                                CVPixelBufferGetBytesPerRowOfPlane(buffer, plane));
        };
        size_t w = CVPixelBufferGetWidth(buffer);
        NSMutableArray *codes = [NSMutableArray array];
        for (int i = 0; i < 6; ++i) [codes addObject:@(row(0)[(2*i+1)*w/12] >> 6)];
        for (int i = 0; i < 2; ++i) [codes addObject:@(row(1)[2*(5*w/24)+i] >> 6)];
        NSMutableArray *patches = [NSMutableArray array];
        if ([info.dolbyVision isEqual:@"5"]) for (int i = 0; i < 6; ++i) {
            size_t x = (2*i+1)*w/12;
            [patches addObject:@[codes[i], @(row(1)[x & ~size_t(1)] >> 6), @(row(1)[x | 1] >> 6)]];
        }
        CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
        [pictures addObject:@{@"codes":codes, @"pts":@(CMTimeGetSeconds(frame.pts)), @"patches":patches}];
    }
    finish(@{@"pictures":pictures}, error);
}

static int usage() {
    fprintf(stderr, "usage: SPOfflineRenderProbe --info FILE | --decode-hdr FILE [START] | --in FILE --out FILE "
            "[--height 1440|2160] [--fps2x|--fps 60|120] [--slow 2|4] [--denoise|--decompress] [--animation] [--keep-progress] [--codec hevc|prores] [--start S --seconds S] "
            "[--cancel-after S] [--suspend-at FRACTION]\n");
    return 2;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSArray<NSString *> *args = NSProcessInfo.processInfo.arguments;
        if ((argc == 3 && [args[1] isEqual:@"--info"]) || ((argc == 3 || argc == 4) && [args[1] isEqual:@"--decode-hdr"])) {
            [SPOfflineMediaInfo inspectURL:[NSURL fileURLWithPath:args[2]] completion:^(SPOfflineMediaInfo *info, NSError *error) {
                if (error) finish(@{}, error);
                if ([args[1] isEqual:@"--decode-hdr"]) decodeHDR(info, argc == 4 ? args[3].doubleValue : 0);
                CGSize qhd = [info outputSizeForUpscale:SPOfflineUpscale1440];
                CGSize uhd = [info outputSizeForUpscale:SPOfflineUpscale2160];
                NSMutableArray *tracks = [NSMutableArray array];
                NSUInteger audio = 0;
                for (SPOfflineTrack *track in info.tracks) {
                    if ([track.type isEqual:@"audio"]) ++audio;
                    [tracks addObject:@{@"type":track.type, @"language":track.language, @"title":track.title,
                        @"codec":track.codec, @"default":@(track.defaultTrack), @"handling":@(track.handling),
                        @"sidecar":track.sidecarExtension ?: NSNull.null}];
                }
                finish(@{@"input_size":@[@(info.displaySize.width), @(info.displaySize.height)],
                         @"dolby_vision":info.dolbyVision, @"hdr10_plus":@(info.hdr10Plus),
                         @"drops_prores":@([info dropsDynamicMetadataInCodec:SPOfflineCodecProRes422HQ]),
                         @"dynamic_range":info.dynamicRange, @"drops_dynamic_metadata":@(info.dropsDynamicMetadata),
                         @"hev1_video":@(info.hasHEV1Video), @"assumes_pq":@(info.assumesPQ),
                         @"colors":@[info.colors[(id)kCVImageBufferColorPrimariesKey], info.colors[(id)kCVImageBufferTransferFunctionKey],
                                     info.colors[(id)kCVImageBufferYCbCrMatrixKey]],
                         @"supports_denoise":@([SPOfflineRender supportsCleanup:SPOfflineCleanupNoise]),
                         @"supports_decompress":@([SPOfflineRender supportsCleanup:SPOfflineCleanupCompression]),
                         @"mastering_display":hex(info.colors[(id)kCVImageBufferMasteringDisplayColorVolumeKey]),
                         @"content_light":hex(info.colors[(id)kCVImageBufferContentLightLevelInfoKey]),
                         @"fps":@(info.nominalFrameRate), @"duration":@(info.duration), @"has_audio":@(info.hasAudio),
                         @"audio_tracks":@(audio), @"tracks":tracks, @"1440":@[@(qhd.width), @(qhd.height)],
                         @"2160":@[@(uhd.width), @(uhd.height)], @"supports_frame_doubling":@(SPOfflineRender.supportsFrameDoubling)}, nil);
            }];
            dispatch_main();
        }
        SPOfflineRequest *request = [SPOfflineRequest new];
        double cancelAfter = 0, suspendAt = 0;
        for (int i = 1; i < argc; ++i) {
            NSString *key = args[i];
            if ([key isEqual:@"--fps2x"]) { request.rate = SPOfflineRateTwice; continue; }
            if ([key isEqual:@"--denoise"]) { request.cleanup = SPOfflineCleanupNoise; continue; }
            if ([key isEqual:@"--denoise-light"]) { request.cleanup = SPOfflineCleanupLightNoise; continue; }
            if ([key isEqual:@"--animation"]) { request.animation = YES; continue; }
            if ([key isEqual:@"--decompress"]) { request.cleanup = SPOfflineCleanupCompression; continue; }
            if ([key isEqual:@"--keep-progress"]) { request.keepsProgress = YES; continue; }
            if (++i >= argc) return usage();
            NSString *value = args[i];
            if ([key isEqual:@"--in"]) request.sourceURL = [NSURL fileURLWithPath:value];
            else if ([key isEqual:@"--out"]) request.destinationURL = [NSURL fileURLWithPath:value];
            else if ([key isEqual:@"--fps"] && [@[@"60",@"120"] containsObject:value])
                request.rate = (SPOfflineRate)value.integerValue;
            else if ([key isEqual:@"--slow"] && [@[@"2",@"4"] containsObject:value])
                request.slowdown = value.integerValue;
            else if ([key isEqual:@"--height"] && [@[@"1440",@"2160"] containsObject:value])
                request.upscale = (SPOfflineUpscale)value.integerValue;
            else if ([key isEqual:@"--codec"] && [@[@"hevc",@"prores"] containsObject:value])
                request.codec = [value isEqual:@"prores"] ? SPOfflineCodecProRes422HQ : SPOfflineCodecHEVC10;
            else if ([key isEqual:@"--bitrate"] && [@[@"0",@"1",@"2"] containsObject:value])
                request.bitrate = (SPOfflineBitrate)value.integerValue;
            else if ([key isEqual:@"--sharpen"]) request.sharpness = value.doubleValue;
            else if ([key isEqual:@"--suspend-at"]) suspendAt = value.doubleValue;
            else if ([key isEqual:@"--start"] || [key isEqual:@"--seconds"] || [key isEqual:@"--cancel-after"]) {
                char *end = nullptr;
                double number = strtod(argv[i], &end);
                if (end == argv[i] || *end || !std::isfinite(number) || number < 0) return usage();
                if ([key isEqual:@"--start"]) request.startTime = number;
                else if (number <= 0) return usage();
                else if ([key isEqual:@"--seconds"]) request.duration = number;
                else cancelAfter = number;
            } else return usage();
        }
        if (!request.sourceURL || !request.destinationURL) return usage();
        auto start = Clock::now();
        SPOfflineRender *render = [[SPOfflineRender alloc] initWithRequest:request];
        signal(SIGINT, SIG_IGN);
        dispatch_source_t interrupt = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGINT, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(interrupt, ^{ [render cancel]; });
        dispatch_resume(interrupt);
        [render startWithProgress:^(SPOfflineProgress *p) {
            if (suspendAt && p.phase == SPOfflinePhaseRendering && p.fraction >= suspendAt) [render suspend];
        } completion:^(NSError *error) {
            dispatch_source_cancel(interrupt);
            NSMutableDictionary *stats = [render.probeStatistics mutableCopy];
            stats[@"dropped_dynamic_metadata"] = @(render.droppedDynamicMetadata);
            stats[@"processing_rate"] = @(render.processingRate);
            stats[@"estimated_bytes"] = @(render.estimatedBytesForWholeMovie);
            if (render.outputURL) stats[@"output_path"] = render.outputURL.path;
            stats[@"sidecar_paths"] = [render.sidecarURLs valueForKey:@"path"];
            stats[@"total_seconds"] = @(elapsed(start));
            struct rusage usage;
            if (!getrusage(RUSAGE_SELF, &usage)) stats[@"peak_rss_bytes"] = @(usage.ru_maxrss);
            // The app outlives a stopped export. Stay long enough for the abandoned frame to come back.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, error.code == SPOfflineErrorCancelled ? 3 * NSEC_PER_SEC : 0),
                           dispatch_get_main_queue(), ^{ finish(stats, error); });
        }];
        if (cancelAfter > 0)
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(cancelAfter * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ [render cancel]; });
        dispatch_main();
    }
}
