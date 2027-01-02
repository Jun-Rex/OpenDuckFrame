#import "../Offline/SPOfflineDynamic.hpp"
#import "../Offline/SPOfflinePackets.hpp"
#import "../../MediaCore/Bridge/SPDoviRPU.hpp"
#include <cassert>

using namespace sp::offline;

static NSURL *file(NSString *name) { return [NSURL fileURLWithPath:name]; }

static SPOfflineMediaInfo *inspect(NSString *name) {
    NSError *error = nil;
    auto info = [[SPOfflineMediaInfo alloc] initWithURL:file(name) error:&error];
    if (error) NSLog(@"%@", error);
    assert(info && !info.dropsDynamicMetadata && [info dropsDynamicMetadataInCodec:SPOfflineCodecProRes422HQ]);
    return info;
}

static void rewrite(NSString *name, bool p5) {
    auto input = [NSData dataWithContentsOfFile:name];
    NSMutableData *plain = [NSMutableData data], *resized = [NSMutableData data];
    uint8_t prefix[] = {0, 0, 0, 1}, header[] = {124, 1};
    NSData *start = [NSData dataWithBytes:prefix length:4];
    NSUInteger i = 0;
    sp::DoviParser parser(5);
    while (i < input.length) {
        i += 4;
        NSRange range = [input rangeOfData:start options:0 range:NSMakeRange(i, input.length-i)];
        NSUInteger end = range.location == NSNotFound ? input.length : range.location;
        auto nal = [NSMutableData dataWithBytes:header length:2];
        [nal appendBytes:(const uint8_t *)input.bytes+i length:end-i];
        if (p5) {
            sp::DoviReshape reshape;
            assert(parser.parse({{(const uint8_t *)nal.bytes, nal.length}}, reshape) == sp::DoviParser::Result::Valid);
        }
        for (bool resize : {false, true}) {
            CGSize coded{1280, 720};
            CGRect aperture = resize ? CGRectMake(8, 12, 1264, 696) : CGRect{CGPointZero, coded};
            auto result = outputRPU(nal, p5, coded, aperture, resize ? CGSize{2528,1392} : coded);
            assert(result.length > 2);
            if (!p5 && !resize) assert([result isEqual:nal]);
            auto dest = resize ? resized : plain;
            [dest appendData:start];
            [dest appendBytes:(const uint8_t *)result.bytes+2 length:result.length-2];
        }
        i = end;
    }
    assert([plain writeToFile:[name stringByAppendingString:@".out"] atomically:NO]);
    assert([resized writeToFile:[name stringByAppendingString:@".crop"] atomically:NO]);
}

static void levels() {
    struct Case { int width, height; double fps; int level; };
    for (Case c : {Case{1280,720,24,1}, {1280,720,30,2}, {1920,1080,24,3}, {1920,1080,30,4},
                   {1920,1080,60,5}, {3840,2160,24,6}, {3840,2160,30,7}, {3840,2160,48,8},
                   {3840,2160,60000./1001,9}, {3840,2160,120,10}, {7680,4320,30,11},
                   {7680,4320,60,12}, {7680,4320,120,13}, {2560,720,24,4}}) {
        for (int base : {1, 4}) {
            NSData *config = doviConfiguration(base, CGSizeMake(c.width,c.height), c.fps);
            auto d = (const uint8_t *)config.bytes;
            assert(config.length == 24 && d[0] == 1 && d[1] == 0 && d[2] == 16 && d[3] == c.level*8+5 && d[4] == base*16);
        }
    }
}

static void injection() {
    for (int width : {1, 2, 4}) {
        uint8_t hvcc[23] = {1};
        hvcc[21] = 0xfc | (width-1);
        NSDictionary *extensions = @{(id)kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms:
            @{@"hvcC":[NSData dataWithBytes:hvcc length:sizeof(hvcc)]}};
        CMFormatDescriptionRef format = nullptr;
        assert(!CMVideoFormatDescriptionCreate(nullptr, kCMVideoCodecType_HEVC, 1280, 720,
                                              (__bridge CFDictionaryRef)extensions, &format));
        auto picture = [](int type) {
            uint8_t bytes[] = {uint8_t(type << 1), 1, 0x80};
            return [NSData dataWithBytes:bytes length:3];
        };
        auto sampleData = [&](std::initializer_list<int> types) {
            auto bytes = [NSMutableData data];
            for (int type : types) {
                uint8_t length[] = {0,0,0,3};
                [bytes appendBytes:length+4-width length:width];
                [bytes appendData:picture(type)];
            }
            return bytes;
        };
        auto input = sampleData({35,39,1,1,40});
        auto sample = makeSample(input.bytes, input.length, format, kCMTimeZero, CMTimeMake(1,24));
        assert(sample);
        CMSampleTimingInfo timing{CMTimeMake(1,24), CMTimeMake(2,24), CMTimeMake(1,24)};
        auto result = injectMetadata(sample, format, timing, {picture(62), picture(39)});
        assert(result && !CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(result), timing.presentationTimeStamp));
        assert(!CMTimeCompare(CMSampleBufferGetDecodeTimeStamp(result), timing.decodeTimeStamp));
        auto data = CMSampleBufferGetDataBuffer(result);
        auto output = [NSMutableData dataWithLength:CMBlockBufferGetDataLength(data)];
        assert(!CMBlockBufferCopyDataBytes(data, 0, output.length, output.mutableBytes));
        assert([output isEqual:sampleData({35,39,39,1,1,40,62})]);
        CFRelease(result);
        CFRelease(sample);
        CFRelease(format);
    }
}

static void checkpoints(const DynamicSegment &segment) {
    DynamicSegment repeated;
    auto first = segment.pictures.begin()->second;
    for (int i = 0; i < 120; ++i)
        repeated.pictures[i] = {[first.rpu mutableCopy], [first.sei mutableCopy]};
    assert(repeated.write(file(@"repeat.dynamic")));
    NSArray *stored = [NSArray arrayWithContentsOfURL:file(@"repeat.dynamic") error:nil];
    assert([stored[0] count] == 3 && [stored[1] count] == 120); // empty, one RPU, one SEI
    NSURL *source = file(@"both.mp4"), *target = file(@"test.mp4");
    auto key = [&](bool dynamic) {
        return recipe(source, target, SPOfflineRateOriginal, 1, 0, 1, SPOfflineUpscaleNone,
                      SPOfflineCodecHEVC10, SPOfflineCleanupNone, false, nil, dynamic);
    };
    auto fm = NSFileManager.defaultManager;
    @autoreleasepool {
        Checkpoints old;
        assert(old.openFor(target, key(false)));
        assert([fm copyItemAtURL:source toURL:old.segment(0) error:nil]);
        assert(old.commit(kCMTimeZero, CMTimeMake(1,1), kCMTimeZero, true));
    }
    for (bool missing : {true, false}) {
        @autoreleasepool {
            Checkpoints saved;
            assert(saved.openFor(target, key(true)) && saved.parts.count == unsigned(!missing));
            for (int i = int(saved.parts.count); i < 3; ++i) {
                assert([fm copyItemAtURL:source toURL:saved.segment(i) error:nil]);
                assert(segment.write(saved.metadata(i)));
                assert(saved.commit(CMTimeMake(i,1), CMTimeMake(i+1,1), kCMTimeZero, i==2, false, true));
            }
            auto side = saved.metadata(1);
            if (missing) assert([fm removeItemAtURL:side error:nil]);
            else assert(!truncate(side.fileSystemRepresentation, 20));
            DynamicSegment bad;
            assert(!bad.read(side));
        }
        @autoreleasepool {
            Checkpoints repaired;
            assert(repaired.openFor(target, key(true)) && repaired.parts.count == 1);
            assert(!identity(repaired.segment(1)) && !identity(repaired.metadata(2)));
            DynamicSegment good;
            assert(good.read(repaired.metadata(0)) && good.pictures.size() == segment.pictures.size());
            for (auto &[pts, meta] : segment.pictures) {
                assert([good.pictures.at(pts).rpu isEqual:meta.rpu]);
                assert([good.pictures.at(pts).sei isEqual:meta.sei]);
            }
            if (!missing) {
                Checkpoints::discard(repaired.directory);
                assert(!identity(repaired.directory));
            }
        }
    }
}

static void gaps() {
    auto info = inspect(@"sparse.mkv");
    auto all = [NSData dataWithContentsOfFile:@"sparse.bin"];
    std::atomic_bool cancelled{false};
    for (int first : {0, 24}) {
        auto reader = [SPOfflineMatroska new];
        auto range = CMTimeRangeFromTimeToTime(CMTimeMake(first, 24), info.movieEnd);
        NSError *error = [reader open:info range:range attributes:@{} cancelled:&cancelled];
        assert(!error);
        int expected = 1; // First RPU, including when starting in a gap.
        NSData *previous = nil;
        for (int i = first; i < 36; ++i) {
            auto f = [reader nextFrame:&error];
            assert(!error && f.dynamic && f.dynamic->rpu);
            bool gap = i == 0 || i == 5 || i == 24 || i == 25;
            if (!gap) expected = i;
            NSData *nal = f.dynamic->rpu;
            auto rpu = [nal subdataWithRange:NSMakeRange(2, nal.length-2)];
            auto offset = [all rangeOfData:rpu options:0 range:NSMakeRange(0, all.length)].location;
            assert(offset != NSNotFound);
            int index = -1;
            for (size_t j = 0; j < offset; ++j) if (!memcmp((const uint8_t *)all.bytes+j, "\0\0\0\1", 4)) ++index;
            if (index != expected) fprintf(stderr, "seek %d, frame %d: RPU %d, expected %d\n", first, i, index, expected);
            assert(index == expected);
            NSData *sei = f.dynamic->sei;
            if (gap || i == 8) assert(previous ? [sei isEqual:previous] : !sei);
            else assert(sei && ![sei isEqual:previous]);
            previous = sei;
        }
    }
}

static void resume() {
    auto info = inspect(@"both.mp4");
    assert([info.dolbyVision isEqual:@"8.1"] && info.hdr10Plus);
    auto reader = [SPOfflineMatroska new];
    std::atomic_bool cancelled{false};
    NSError *error = [reader open:info range:CMTimeRangeMake(kCMTimeZero, info.movieEnd) attributes:@{} cancelled:&cancelled];
    assert(!error);
    DynamicSegment segment;
    for (;;) {
        auto frame = [reader nextFrame:&error];
        assert(!error);
        if (!frame.pixels) break;
        assert(frame.dynamic && frame.dynamic->rpu && frame.dynamic->sei);
        auto pts = CMTimeConvertScale(frame.pts, info.timeScale*2, kCMTimeRoundingMethod_Default);
        segment.pictures[pts.value] = *frame.dynamic;
    }
    assert(segment.pictures.size() == 12);
    checkpoints(segment);
    auto request = [SPOfflineRequest new];
    request.sourceURL = file(@"both.mp4");
    request.destinationURL = file(@"recovered.mp4");
    request.keepsProgress = YES;
    request.duration = 0.5;
    @autoreleasepool {
        Checkpoints saved;
        NSMutableDictionary *key = [recipe(request.sourceURL, request.destinationURL, request.rate, 1, 0, request.duration,
            request.upscale, request.codec, request.cleanup, false, nil, true) mutableCopy];
        if (info.overridesColors) key[@"completedColors"] = @YES;
        assert(saved.openFor(request.destinationURL, key));
        for (int i = 0; i < 2; ++i) {
            CMTime start = CMTimeMake(i,4), end = CMTimeMake(i+1,4);
            auto tick = [&](CMTime t) { return CMTimeConvertScale(t, info.timeScale*2, kCMTimeRoundingMethod_Default).value; };
            DynamicSegment part;
            for (auto &[pts, meta] : segment.pictures)
                if (pts >= tick(start) && pts < tick(end)) part.pictures[pts-tick(start)] = meta;
            assert([NSFileManager.defaultManager copyItemAtURL:file(@"segment.mov") toURL:saved.segment(i) error:nil]);
            assert(part.pictures.size() == 6 && part.write(saved.metadata(i)));
            assert(saved.commit(start, end, start, i == 1, false, true));
        }
    }
    auto render = [[SPOfflineRender alloc] initWithRequest:request];
    [render startWithProgress:^(SPOfflineProgress *){} completion:^(NSError *failure) {
        if (failure) NSLog(@"%@", failure);
        assert(!failure && !render.droppedDynamicMetadata && [render.probeStatistics[@"input_frames"] intValue] == 0);
        exit(0);
    }];
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc == 3) {
            rewrite(@(argv[1]), !strcmp(argv[2], "5"));
            return 0;
        }
        auto p5 = inspect(@"5.mp4");
        assert([p5.dynamicRange isEqual:@"hdr10"] && [p5.dolbyVision isEqual:@"5"]);
        id display = (id)kCVImageBufferMasteringDisplayColorVolumeKey, light = (id)kCVImageBufferContentLightLevelInfoKey;
        NSData *master = p5.colors[display];
        assert(master.length == 24 && AV_RB16(master.bytes) == 8500); // L9 BT.2020 green
        auto bytes = (const uint8_t *)master.bytes;
        assert(AV_RB32(bytes+16) == 10000000 && AV_RB32(bytes+20) == 50);
        NSData *cll = p5.colors[light];
        assert(cll.length == 4 && AV_RB32(cll.bytes) == (987u << 16 | 321));
        NSData *p3 = inspect(@"no9.mp4").colors[display];
        assert(p3.length == 24 && AV_RB16(p3.bytes) == 13250); // no L9, P3-D65
        auto bare = inspect(@"no6.mp4");
        assert(!bare.colors[display] && !bare.colors[light]);
        auto last = inspect(@"5-48.mp4");
        assert(!last.colors[display] && [last.colors[light] isEqual:cll]);
        NSError *error = nil;
        assert(![[SPOfflineMediaInfo alloc] initWithURL:file(@"5-49.mp4") error:&error] && error.code == SPOfflineErrorDolbyVision);
        auto late = [[SPOfflineMediaInfo alloc] initWithURL:file(@"8.1-49.mp4") error:&error];
        assert(late.hdr && !late.dolbyVision.length && !late.firstRPU);
        std::atomic_bool cancelled{false};
        auto reader = [SPOfflineMatroska new];
        assert(![reader open:late range:CMTimeRangeMake(kCMTimeZero, late.movieEnd) attributes:@{} cancelled:&cancelled]);
        for (int i = 0; i < 49; ++i) {
            auto frame = [reader nextFrame:&error];
            assert(frame.pixels && !frame.dynamic);
        }
        gaps();
        levels();
        injection();
        resume();
    }
    dispatch_main();
}
