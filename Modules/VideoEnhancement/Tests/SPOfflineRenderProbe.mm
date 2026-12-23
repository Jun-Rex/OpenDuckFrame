#import "../Offline/SPOfflineInternal.hpp"
#include <sys/resource.h>
#include <cstdio>

using namespace sp::offline;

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

static int usage() {
    fprintf(stderr, "usage: SPOfflineRenderProbe --info FILE | --in FILE --out FILE "
            "[--height 1440|2160] [--fps2x|--fps 60|120] [--slow 2|4] [--denoise|--decompress] [--keep-progress] [--codec hevc|prores] [--start S --seconds S] "
            "[--cancel-after S]\n");
    return 2;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSArray<NSString *> *args = NSProcessInfo.processInfo.arguments;
        if (argc == 3 && [args[1] isEqual:@"--info"]) {
            [SPOfflineMediaInfo inspectURL:[NSURL fileURLWithPath:args[2]] completion:^(SPOfflineMediaInfo *info, NSError *error) {
                if (error) finish(@{}, error);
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
                         @"fps":@(info.nominalFrameRate), @"duration":@(info.duration), @"has_audio":@(info.hasAudio),
                         @"audio_tracks":@(audio), @"tracks":tracks, @"1440":@[@(qhd.width), @(qhd.height)],
                         @"2160":@[@(uhd.width), @(uhd.height)], @"supports_frame_doubling":@(SPOfflineRender.supportsFrameDoubling)}, nil);
            }];
            dispatch_main();
        }
        SPOfflineRequest *request = [SPOfflineRequest new];
        double cancelAfter = 0;
        for (int i = 1; i < argc; ++i) {
            NSString *key = args[i];
            if ([key isEqual:@"--fps2x"]) { request.rate = SPOfflineRateTwice; continue; }
            if ([key isEqual:@"--denoise"]) { request.cleanup = SPOfflineCleanupNoise; continue; }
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
        [render startWithProgress:^(SPOfflineProgress *) {} completion:^(NSError *error) {
            dispatch_source_cancel(interrupt);
            NSMutableDictionary *stats = [render.probeStatistics mutableCopy];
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
