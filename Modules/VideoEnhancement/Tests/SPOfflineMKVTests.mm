#import "../Offline/SPOfflinePackets.hpp"
#include <cassert>

using namespace sp::offline;

static NSURL *url(NSString *name) { return [NSURL fileURLWithPath:name]; }

static void check(NSError *error) {
    if (error) NSLog(@"%@", error);
    assert(!error);
}

static SPOfflineMediaInfo *inspect(NSString *name) {
    NSError *error = nil;
    auto info = [[SPOfflineMediaInfo alloc] initWithURL:url(name) error:&error];
    check(error);
    assert(info);
    return info;
}

// Compares luma within one eight-bit step. AVAssetReader rounds luma and filters chroma when it widens an
// eight-bit picture on Apple silicon; the raw samples below already pin both planes exactly.
static void compare(CVPixelBufferRef a, CVPixelBufferRef b) {
    int worst = 0;
    assert(CVPixelBufferGetPixelFormatType(a) == CVPixelBufferGetPixelFormatType(b));
    assert(!CVPixelBufferLockBaseAddress(a, kCVPixelBufferLock_ReadOnly));
    assert(!CVPixelBufferLockBaseAddress(b, kCVPixelBufferLock_ReadOnly));
    assert(CVPixelBufferGetHeight(a) == CVPixelBufferGetHeight(b) && CVPixelBufferGetWidth(a) == CVPixelBufferGetWidth(b));
    auto x = (uint16_t *)CVPixelBufferGetBaseAddressOfPlane(a, 0);
    auto y = (uint16_t *)CVPixelBufferGetBaseAddressOfPlane(b, 0);
    for (size_t row = 0; row < CVPixelBufferGetHeight(a); ++row) {
        for (size_t i = 0; i < CVPixelBufferGetWidth(a); ++i) worst = std::max(worst, std::abs((x[i] >> 6) - (y[i] >> 6)));
        x += CVPixelBufferGetBytesPerRowOfPlane(a, 0) / 2;
        y += CVPixelBufferGetBytesPerRowOfPlane(b, 0) / 2;
    }
    CVPixelBufferUnlockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferUnlockBaseAddress(a, kCVPixelBufferLock_ReadOnly);
    if (worst > 3) NSLog(@"luma differs by up to %d of 1023", worst);
    assert(worst <= 3);
}

static bool native;

static void video(NSString *name, bool seek = false) {
    auto info = inspect(name);
    NSLog(@"%@ %.8f", name, info.nominalFrameRate);
    bool vfr = [name isEqual:@"vfr.mkv"];
    bool same = [name isEqual:@"same.mkv"];
    std::atomic_bool cancel(false);
    CMTimeRange range = seek ? CMTimeRangeMake(CMTimeMake(613,1000), CMTimeMake(499,1000)) :
                               CMTimeRangeMake(kCMTimeZero, info.movieEnd);
    SourceTracks tracks;
    check(openSubtitles(tracks, info, url(@"."), range, &cancel));
    assert(vfr == !CMTIME_IS_NUMERIC(info.firstPTS));
    auto source = [SPOfflineMatroska new];
    check([source open:info range:range attributes:@{} cancelled:&cancel]);
    NSError *error = nil;
    AVAssetReader *reader = nil;
    AVAssetReaderTrackOutput *reference = nil;
    NSData *raw = same ? [NSData dataWithContentsOfFile:@"mp4.p010"] : nil;
    if (same && native) {
        auto mp4 = inspect(@"source.mp4");
        reader = [[AVAssetReader alloc] initWithAsset:mp4.asset error:&error];
        check(error);
        reference = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:mp4.video outputSettings:
            @{(id)kCVPixelBufferPixelFormatTypeKey:@(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)}];
        [reader addOutput:reference];
        if (![reader startReading]) check(reader.error);
    }
    if (seek) {
        auto leading = [source nextFrame:&error];
        check(error);
        assert(leading.pixels && CMTimeCompare(leading.pts, range.start) == 0);
    }
    int count = 0;
    while (true) @autoreleasepool {
        auto frame = [source nextFrame:&error];
        check(error);
        if (!frame.pixels) break;
        assert(CVPixelBufferGetPixelFormatType(frame.buffer()) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange);
        if (same) {
            int n = count + (seek ? 15 : 0);
            assert(CMTimeCompare(frame.pts, CMTimeMake(n*1001,24000)) == 0);
            auto buffer = frame.buffer();
            assert(raw.length == 48 * 320 * 192 * 3);
            auto bytes = (const uint8_t *)raw.bytes + n * 320 * 192 * 3;
            assert(!CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly));
            for (int plane = 0; plane < 2; ++plane) {
                auto row = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(buffer, plane);
                for (int i = 0; i < (plane ? 96 : 192); ++i) {
                    assert(!memcmp(row, bytes, 640));
                    row += CVPixelBufferGetBytesPerRowOfPlane(buffer, plane);
                    bytes += 640;
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
        }
        if (reference) {
            CMSampleBufferRef sample;
            do {
                sample = [reference copyNextSampleBuffer];
                check(reader.error);
                assert(sample);
                if (CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(sample), range.start) >= 0) break;
                CFRelease(sample);
            } while (true);
            assert(CMTimeCompare(frame.pts, CMSampleBufferGetPresentationTimeStamp(sample)) == 0);
            compare(frame.buffer(), CMSampleBufferGetImageBuffer(sample));
            CFRelease(sample);
        }
        if (vfr) assert(CMTimeCompare(frame.pts, CMTimeMake(llround((count + (count >= 5))*1001./24),1000)) == 0);
        ++count;
    }
    assert(count == (seek ? 12 : vfr ? 47 : 48));
    if (reader.status == AVAssetReaderStatusReading) [reader cancelReading];
}

static void mux(NSString *name, NSString *destination, bool clip = false) {
    NSLog(@"mux %@", name);
    auto info = inspect(name);
    NSError *error = nil;
    std::atomic_bool cancel(false);
    auto range = clip ? CMTimeRangeMake(CMTimeMake(1,2), CMTimeMake(1,1)) : CMTimeRangeMake(kCMTimeZero, info.movieEnd);
    SourceTracks tracks;
    auto writer = [[AVAssetWriter alloc] initWithURL:url(destination) fileType:AVFileTypeMPEG4 error:&error];
    check(error);
    AVAssetReader *reader = nil;
    if (info.asset) {
        reader = [[AVAssetReader alloc] initWithAsset:info.asset error:&error];
        check(error);
        reader.timeRange = range;
    }
    check(tracks.open(info, reader, writer, url(@"."), range, &cancel));
    assert(tracks.inputs.size() == info.tracks.count-1);
    if (reader) assert([reader startReading]);
    if (![writer startWriting]) check(writer.error);
    [writer startSessionAtSourceTime:range.start];
    auto start = Clock::now();
    size_t pending = tracks.inputs.size();
    while (pending) @autoreleasepool {
        check(writer.error);
        assert(elapsed(start) < 15);
        for (auto &track : tracks.inputs) {
            if (track.done || !track.writer.readyForMoreMediaData) continue;
            auto sample = track.samples ? [track.samples copyNextSampleBuffer] : [track.reader copyNextSampleBuffer];
            check(track.samples.error);
            if (!sample) {
                track.done = true;
                --pending;
                [track.writer markAsFinished];
            } else {
                if (![track.writer appendSampleBuffer:sample]) check(writer.error);
                CFRelease(sample);
            }
        }
    }
    check(reader.error);
    [writer endSessionAtSourceTime:CMTimeRangeGetEnd(range)];
    auto done = dispatch_semaphore_create(0);
    [writer finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
    assert(!dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 15*NSEC_PER_SEC)));
    check(writer.error);
    assert(writer.status == AVAssetWriterStatusCompleted);
    auto result = [AVURLAsset URLAssetWithURL:url(destination) options:nil];
    for (AVAssetTrack *track in result.tracks) {
        auto meta = assetTrackInfo(track);
        if ([meta.language isEqual:@"eng"]) assert([meta.title isEqual:@"Original"]);
        if ([meta.language isEqual:@"zho"]) assert([meta.title isEqual:@"Styled"]);
    }
}

static void pcm(NSString *name, size_t index, unsigned channels, int bitrate) {
    auto info = inspect(name);
    auto range = CMTimeRangeMake(CMTimeMake(1,2), CMTimeMake(1,1));
    std::atomic_bool cancel(false);
    AuxiliaryTrack input;
    check(openAudio(input, info.tracks[index], info.matroskaURL, nil, range, &cancel));
    assert([input.writer.outputSettings[AVEncoderBitRateKey] intValue] == bitrate);
    int frames = 0;
    while (auto sample = [input.samples copyNextSampleBuffer]) {
        auto desc = CMAudioFormatDescriptionGetStreamBasicDescription(CMSampleBufferGetFormatDescription(sample));
        assert(desc->mChannelsPerFrame == channels && desc->mFormatID == kAudioFormatLinearPCM);
        assert(CMTimeRangeContainsTime(range, CMSampleBufferGetPresentationTimeStamp(sample)));
        frames += CMSampleBufferGetNumSamples(sample);
        CFRelease(sample);
    }
    check(input.samples.error);
    NSLog(@"%@ %u channels %d samples", name, channels, frames);
    assert(frames == 48000);
}

static void companions() {
    auto info = inspect(@"picture.mkv");
    auto range = CMTimeRangeMake(kCMTimeZero, info.movieEnd);
    std::atomic_bool cancel(false);
    SourceTracks picture;
    check(openSubtitles(picture, info, url(@"."), range, &cancel));
    assert(picture.sidecars.size() == 1 && picture.inputs.empty());
    auto styled = inspect(@"tracks.mkv");
    // The keyframe at 501 ms comes after the first subtitle starts.
    SourceTracks clipped;
    CMTimeRange middle = CMTimeRangeMake(CMTimeMake(613,1000), CMTimeMake(100,1000));
    check(openSubtitles(clipped, styled, url(@"."), middle, &cancel));
    assert(clipped.inputs.size() == 2);
    for (auto &input : clipped.inputs) {
        auto sample = [input.samples copyNextSampleBuffer];
        assert(sample && CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(sample), middle.start) == 0);
        assert(CMTimeCompare(CMSampleBufferGetDuration(sample), middle.duration) == 0);
        char text[5];
        assert(!CMBlockBufferCopyDataBytes(CMSampleBufferGetDataBuffer(sample), 2, sizeof(text), text));
        assert(!memcmp(text, "Hello", sizeof(text)));
        CFRelease(sample);
    }
    SourceTracks tracks;
    check(openSubtitles(tracks, styled, url(@"."), range, &cancel));
    assert(tracks.sidecars.size() == 1);
    assert([tracks.sidecars[0].language isEqual:@"zh"]);
    auto request = [SPOfflineRequest new];
    request.sourceURL = url(@"tracks.mkv");
    request.destinationURL = url(@"result.mp4");
    auto existing = url(@"result.zh.ass");
    NSData *original = [@"user" dataUsingEncoding:NSUTF8StringEncoding];
    assert([original writeToURL:existing atomically:NO]);
    OutputFiles files;
    files.source = *identity(request.sourceURL);
    files.movie = url(@"missing.mp4");
    NSArray<NSURL *> *urls = nil;
    assert(!tracks.publish(files, request, &urls) && !urls.count);
    assert(identity(tracks.sidecars[0].file));
    files.movie = url(@"temp.mp4");
    assert([original writeToURL:files.movie atomically:NO]);
    auto duplicate = url(@"duplicate.ass");
    assert([NSFileManager.defaultManager copyItemAtURL:tracks.sidecars[0].file toURL:duplicate error:nil]);
    tracks.sidecars.push_back({duplicate, @"zh"});
    assert([[tracks.publish(files, request, &urls) lastPathComponent] isEqual:@"result 2.mp4"]);
    assert(urls.count == 2 && [urls[0].lastPathComponent isEqual:@"result 2.zh.ass"]);
    assert([urls[1].lastPathComponent isEqual:@"result 2.zh 2.ass"]);
    assert([[NSData dataWithContentsOfURL:existing] isEqual:original]);

    // Even approved replacement of a movie without new subtitles must avoid stale companions.
    assert([original writeToURL:request.destinationURL atomically:NO]);
    files.initial = identity(request.destinationURL);
    files.destinationHandle = [NSFileHandle fileHandleForReadingFromURL:request.destinationURL error:nil];
    assert(files.stillApproved(request.sourceURL, request.destinationURL));
    assert([original writeToURL:url(@"result 3.ja 2.MKS") atomically:NO]);
    assert([original writeToURL:url(@"result 4.fr.srt") atomically:NO]);
    NSData *updated = [@"new movie" dataUsingEncoding:NSUTF8StringEncoding];
    assert([updated writeToURL:files.movie atomically:NO]);
    SourceTracks plain;
    auto saved = plain.publish(files, request, &urls);
    assert([saved.lastPathComponent isEqual:@"result 5.mp4"] && !urls.count);
    assert([[NSData dataWithContentsOfURL:saved] isEqual:updated]);
    assert([[NSData dataWithContentsOfURL:request.destinationURL] isEqual:original]);
    assert([[NSData dataWithContentsOfURL:url(@"result 3.ja 2.MKS")] isEqual:original]);
    assert([[NSData dataWithContentsOfURL:url(@"result 4.fr.srt")] isEqual:original]);
}

static void regressions() {
    std::atomic_bool cancel(false);
    auto fm = NSFileManager.defaultManager;
    assert([fm copyItemAtPath:@"same.mkv" toPath:@"swap.mkv" error:nil]);
    auto info = inspect(@"swap.mkv");
    auto range = CMTimeRangeMake(kCMTimeZero, info.movieEnd);
    assert([fm moveItemAtPath:@"swap.mkv" toPath:@"old.mkv" error:nil]);
    assert([fm copyItemAtPath:@"old.mkv" toPath:@"swap.mkv" error:nil]);
    SourceTracks tracks;
    auto changed = tracks.open(info, nil, nil, url(@"."), range, &cancel);
    bool ok = true;
    auto expect = [&](bool passed, NSString *label) {
        if (!passed) { NSLog(@"FAIL %@", label); ok = false; }
    };
    expect([changed.localizedDescription isEqual:@"Source movie changed"], @"2 changed source");

    info = inspect(@"same.mkv");
    auto source = [SPOfflineMatroska new];
    check([source open:info range:range attributes:@{} cancelled:&cancel]);
    NSError *error = nil;
    auto first = [source nextFrame:&error];
    auto second = [source nextFrame:&error];
    check(error);
    check(openSubtitles(tracks, info, url(@"."), range, &cancel));
    expect(CMTimeCompare(second.pts, CMTimeMake(1001,24000)) == 0, @"3 exact before mux");
    auto clip = CMTimeRangeMake(CMTimeMake(20,1000), CMTimeMake(10,1000));
    source = [SPOfflineMatroska new];
    check([source open:info range:clip attributes:@{} cancelled:&cancel]);
    auto shown = [source nextFrame:&error];
    check(error);
    expect(shown.pixels && CMTimeCompare(shown.pts, clip.start) == 0, @"5 sub-frame clip");
    if (shown.pixels) compare(first.buffer(), shown.buffer());
    assert(![source nextFrame:&error].pixels);
    check(error);

    expect(CMTIME_IS_NUMERIC(inspect(@"long-gop.mkv").firstPTS), @"long GOP reordered tail");
    info = inspect(@"change.mkv");
    assert(CMTIME_IS_NUMERIC(info.firstPTS));
    source = [SPOfflineMatroska new];
    check([source open:info range:CMTimeRangeMake(kCMTimeZero, info.movieEnd) attributes:@{} cancelled:&cancel]);
    int index = 0;
    const int variable[] = {12548, 12593, 12639, 12685, 12730, 12776, 12822};
    while (true) @autoreleasepool {
        auto frame = [source nextFrame:&error];
        check(error);
        if (!frame.pixels) break;
        assert(index < 308);
        CMTime expected = index <= 300 ? CMTimeMake(index, 24) : CMTimeMake(variable[index-301], 1000);
        expect(CMTimeCompare(frame.pts, expected) == 0, @"late VFR timestamp");
        ++index;
    }
    expect(index == 308, @"late VFR frame count");
    expect(!CMTIME_IS_NUMERIC(source.regularVideoEnd), @"do not snap a variable-rate ending");

    info = inspect(@"cadence.mkv");
    expect(CMTimeGetSeconds(info.movieEnd) > 16.01, @"audio extends beyond regular ending");
    for (int start : {0, 14}) {
        auto span = CMTimeRangeFromTimeToTime(CMTimeMake(start, 1), info.movieEnd);
        source = [SPOfflineMatroska new];
        check([source open:info range:span attributes:@{} cancelled:&cancel]);
        while ([source nextFrame:&error].pixels) {}
        check(error);
        expect(CMTimeCompare(source.regularVideoEnd, CMTimeMake(16, 1)) == 0,
               @"same video ending before and after a seek past a timing change");
    }

    for (NSString *name in @[@"short.mkv", @"early-eof.mkv", @"short-video.mkv", @"untagged.mkv",
                              @"stale.mkv", @"same-zero.mkv", @"extended-zero.mkv"]) {
        info = inspect(name);
        source = [SPOfflineMatroska new];
        error = [source open:info range:CMTimeRangeMake(kCMTimeZero, info.movieEnd) attributes:@{} cancelled:&cancel];
        int count = 0;
        while (!error && [source nextFrame:&error].pixels) ++count;
        if ([name isEqual:@"short-video.mkv"] || [name isEqual:@"untagged.mkv"] || [name isEqual:@"stale.mkv"])
            expect(!error && count == 48, name);
        else if ([name isEqual:@"same-zero.mkv"]) expect(!error && count > 0 && count < 48, name);
        else expect([error.localizedDescription isEqual:@"Incomplete source movie"], name);
    }
    // Resumed after the packet of the cue that lasts longest, and in a movie whose end is gone.
    for (NSString *name in @[@"outlast.mkv", @"cut-zero.mkv"]) {
        info = inspect(name);
        source = [SPOfflineMatroska new];
        error = [source open:info range:CMTimeRangeFromTimeToTime(CMTimeMake(2,1), info.movieEnd) attributes:@{} cancelled:&cancel];
        while (!error && [source nextFrame:&error].pixels) {}
        expect(error ? [name isEqual:@"cut-zero.mkv"] && error.code == SPOfflineErrorIncompleteSource : [name isEqual:@"outlast.mkv"], name);
    }
    info = inspect(@"late.mkv");
    SourceTracks late;
    check(openSubtitles(late, info, url(@"."), CMTimeRangeMake(kCMTimeZero, CMTimeMake(1,2)), &cancel));
    bool found = false;
    while (auto sample = [late.inputs.front().samples copyNextSampleBuffer]) {
        if (CMSampleBufferGetTotalSampleSize(sample) > 2) found = true;
        CFRelease(sample);
    }
    expect(found, @"6 out-of-order subtitle");

    SourceTracks window;
    check(openSubtitles(window, inspect(@"window.mkv"), url(@"."), CMTimeRangeMake(CMTimeMake(40,1), CMTimeMake(1,1)), &cancel));
    auto sample = [window.inputs.front().samples copyNextSampleBuffer];
    assert(sample);
    char word[8];
    expect(CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(sample), CMTimeMake(40,1)) == 0 &&
           CMTimeCompare(CMSampleBufferGetDuration(sample), CMTimeMake(1,1)) == 0 &&
           CMSampleBufferGetTotalSampleSize(sample) == 10 &&
           !CMBlockBufferCopyDataBytes(CMSampleBufferGetDataBuffer(sample), 2, sizeof(word), word) &&
           !memcmp(word, "Old\nKeep", sizeof(word)), @"long and overlapping subtitle scan bounds");
    CFRelease(sample);

    info = inspect(@"blocks.mkv");
    auto writer = [[AVAssetWriter alloc] initWithURL:url(@"blocks.mp4") fileType:AVFileTypeMPEG4 error:nil];
    AuxiliaryTrack audio;
    check(openAudio(audio, info.tracks[1], info.matroskaURL, writer, range, &cancel));
    for (int blocks : {1, 2, 3, 6}) {
        auto sample = [audio.samples copyNextSampleBuffer];
        assert(sample);
        expect(CMTimeCompare(CMSampleBufferGetDuration(sample), CMTimeMake(256*blocks,48000)) == 0,
               [NSString stringWithFormat:@"7 EAC3 %d blocks", blocks]);
        CFRelease(sample);
    }

    info = inspect(@"drop.mkv");
    assert(info.tracks[3].handling == SPOfflineTrackHandlingUnsupported);
    SourceTracks supported;
    writer = [[AVAssetWriter alloc] initWithURL:url(@"drop.mp4") fileType:AVFileTypeMPEG4 error:nil];
    error = supported.open(info, nil, writer, url(@"."), range, &cancel);
    expect(!error && supported.inputs.size() == 3 && supported.sidecars.size() == 1, @"13 drop only unsupported");
    assert(ok);
}

int main(int argc, char **argv) {
    native = argc == 2 && !strcmp(argv[1], "--native");
    @autoreleasepool {
        regressions();
        for (NSString *name in @[@"hdr.mkv", @"fields.mkv"]) {
            NSError *error = nil;
            auto info = [[SPOfflineMediaInfo alloc] initWithURL:url(name) error:&error];
            assert(!info && error.code == ([name isEqual:@"hdr.mkv"] ? SPOfflineErrorHDR : SPOfflineErrorInterlaced));
        }
        auto color = inspect(@"color.mkv");
        assert(std::abs(color.displaySize.width - 320 * 4./3) < 0.00001);
        assert([color.colors[(id)kCVImageBufferColorPrimariesKey] isEqual:AVVideoColorPrimaries_ITU_R_709_2]);
        auto movie = inspect(@"same.mkv");
        assert(std::abs(movie.nominalFrameRate - 24000./1001) < 0.00001);
        auto mkv = inspect(@"tracks.mkv"), mp4 = inspect(@"tracks.mp4");
        auto header = inspect(@"header.mkv");
        assert(header.tracks.count == mkv.tracks.count && header.duration == mkv.duration);
        assert(mkv.hasAudio && mkv.tracks.count == 5 && mp4.tracks.count == 5);
        for (int i = 1; i < 5; ++i) {
            assert([mkv.tracks[i].type isEqual:mp4.tracks[i].type]);
            assert([mkv.tracks[i].language isEqual:mp4.tracks[i].language]);
        }
        assert([mkv.tracks[1].title isEqual:@"Original"] && mkv.tracks[2].defaultTrack);
        assert(mkv.tracks[2].handling == SPOfflineTrackHandlingTranscode);
        assert([mkv.tracks[4].sidecarExtension isEqual:@"ass"]);
        for (NSString *codec in @[@"alac", @"ac3", @"opus", @"eac3", @"flac", @"mp3"]) {
            NSString *name = [codec stringByAppendingString:@".mkv"];
            auto meta = inspect(name).tracks.lastObject;
            assert([meta.codec isEqual:codec]);
            if (meta.handling == SPOfflineTrackHandlingKeep || native)
                mux(name, [codec stringByAppendingString:@".mp4"]);
            else pcm(name, 1, 1, 128000);
        }
        video(@"same.mkv");
        video(@"same.mkv", true);
        video(@"vfr.mkv");
        video(@"hevc.mkv");
        video(@"vp9.webm");
        video(@"av1.webm");
        companions();
        mux(@"tracks.mp4", @"native.mp4");
        mux(@"copy.mkv", @"aac.mp4");
        pcm(@"tracks.mkv", 2, 6, 384000);
        pcm(@"truehd.mkv", 1, 2, 256000);
        pcm(@"vp9.webm", 1, 2, 256000);
        if (native) {
            mux(@"tracks.mkv", @"aux.mp4");
            mux(@"vp9.webm", @"web.mp4");
        }
        mux(@"copy.mkv", @"clip.mp4", true);
    }
}
