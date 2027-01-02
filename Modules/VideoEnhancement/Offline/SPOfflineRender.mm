#import "SPOfflineInternal.hpp"
#import "SPOfflineDynamic.hpp"
#import "SPOfflineDrawing.hpp"
#import "SPOfflineProgress.hpp"
#import "SPOfflineSource.hpp"
#import "../SPFileSceneCut.hpp"
#import <VideoToolbox/VideoToolbox.h>
#include <deque>
#include <sys/mount.h>
#include <sys/sysctl.h>
#include <vector>
#import "SPOfflineThrottle.h"

using namespace sp::offline;

NSError *OutputFiles::snapshot(SPOfflineRequest *request) {
    NSURL *src = request.sourceURL, *dst = request.destinationURL;
    auto original = src.isFileURL ? identity(src, true) : std::nullopt;
    if (!original) return failure(SPOfflineErrorUnreadable, @"Cannot identify source movie");
    source = *original;
    reservedSibling = request.reservedSibling;
    if (!dst.isFileURL) return failure(SPOfflineErrorWriting, @"Choose a local destination");
    initial = identity(dst);
    if (!initial && errno != ENOENT) return failure(SPOfflineErrorWriting, @"Cannot inspect destination");
    if (!initial) return nil;
    if (identity(dst, true) == source)
        return failure(SPOfflineErrorWriting, @"Choose a different destination");
    if (request.replaceableFile && request.replaceableFile.unsignedLongLongValue != initial->inode) {
        initial.reset();
        return nil;
    }
    // Pin the approved inode against reuse if the file is unlinked during a long export.
    int fd = open(dst.fileSystemRepresentation, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW);
    if (fd >= 0) {
        destinationHandle = [[NSFileHandle alloc] initWithFileDescriptor:fd closeOnDealloc:YES];
        struct stat st;
        if (fstat(fd, &st) || !S_ISREG(st.st_mode) || initial != FileID{st.st_dev, st.st_ino})
            destinationHandle = nil;
    }
    return nil;
}

NSError *OutputFiles::prepare(SPOfflineRequest *request) {
    NSError *cause = nil;
    // Foundation can create an empty file at a missing appropriateForURL.
    // Use its existing parent on the same volume without reserving the name.
    NSURL *dst = request.destinationURL;
    NSURL *volume = destinationHandle && identity(dst) == initial ? dst : dst.URLByDeletingLastPathComponent;
    if (!directory) directory = [NSFileManager.defaultManager URLForDirectory:NSItemReplacementDirectory
        inDomain:NSUserDomainMask appropriateForURL:volume create:YES error:&cause];
    if (!directory) return failure(SPOfflineErrorWriting, @"Cannot create replacement directory", cause);
    movie = [directory URLByAppendingPathComponent:request.codec == SPOfflineCodecHEVC10 ? @"export.mp4" : @"export.mov"];
    return nil;
}

@implementation SPOfflinePlacement {
    OutputFiles _files;
    NSURL *_source, *_destination;
}

- (instancetype)initWithRequest:(SPOfflineRequest *)request error:(NSError **)error {
    if ((self = [super init])) {
        NSError *failure = _files.snapshot(request);
        if (failure) {
            if (error) *error = failure;
            return nil;
        }
        _source = request.sourceURL;
        _destination = request.destinationURL;
        _files.protectSubtitles = request.keepsProgress;
    }
    return self;
}

- (NSURL *)publishTemporaryFile:(NSURL *)file {
    return [self publishTemporaryFile:file subtitleSuffixes:@[]];
}

- (NSURL *)publishTemporaryFile:(NSURL *)file subtitleSuffixes:(NSArray<NSString *> *)suffixes {
    _files.subtitleSuffixes = suffixes;
    _files.movie = file;
    return _files.publish(_source, _destination);
}
@end

static double dataRate(AVAssetTrack *track, double duration) {
    return std::max(double(track.estimatedDataRate), 8.0 * track.totalSampleDataLength / duration);
}

static double outputRate(SPOfflineMediaInfo *info, SPOfflineRequest *request) {
    double fps = outputFPS(info.nominalFrameRate, request.rate);
    return videoRate([info outputSizeForUpscale:request.upscale], fps, request.codec, info.displaySize,
                     info.matroskaURL ? info.videoRate : dataRate(info.video, info.duration), request.bitrate);
}

static int64_t requiredBytes(SPOfflineMediaInfo *info, SPOfflineRequest *request, double seconds) {
    double audioRate = 0;
    if (request.slowdown == 1) {
        audioRate = info.audioRate;
        for (AVAssetTrack *track in info.audio) audioRate += dataRate(track, info.duration);
    }
    return estimateBytes(outputRate(info, request), audioRate, seconds * request.slowdown);
}

@implementation SPOfflineMediaInfo (Space)
- (int64_t)estimatedBytesForRequest:(SPOfflineRequest *)request {
    CMTimeRange range = clipRange(self.movieEnd, request.startTime, request.duration);
    return CMTIMERANGE_IS_VALID(range) ? requiredBytes(self, request, CMTimeGetSeconds(range.duration)) : 0;
}
@end

namespace {
dispatch_group_t pendingCleanup() {
    static dispatch_group_t group = dispatch_group_create();
    return group;
}

struct SourcePicture {
    Frame frame;
    bool cut = false;
    std::optional<BarDetection> area;
};

struct Decoded {
    Frame original;
    std::shared_ptr<Middle> middle;
    std::array<std::shared_ptr<const DynamicMetadata>, 3> metadata;
    CMTime rewind;
    int64_t copies = 1;
};

struct Prepared {
    Frame frame;
    SPOfflineDetailTask *pending = nil;
    CMTime rewind;
};

// P010 stores each 10-bit value in the high bits. Sample only the scene detector's
// grid, taking the high byte instead of quantizing the entire source to NV12.
sp::SPFileSceneSignature signature(CVPixelBufferRef buffer, CGRect aperture) {
    // Analyze the same active picture as playback when the decoded image
    // fills the aperture. An authored crop keeps its own sample coordinates.
    const CGRect full=CGRectMake(0,0,CVPixelBufferGetWidth(buffer),CVPixelBufferGetHeight(buffer));
    if (CGRectEqualToRect(aperture,full)) return sp::spFileSceneSignature(buffer);
    sp::SPFileSceneSignature s;
    if (CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly)) return s;
    size_t w = aperture.size.width/2, h = aperture.size.height/2;
    size_t left = aperture.origin.x/2, top = aperture.origin.y/2;
    auto row = [buffer](int plane, size_t y) {
        auto base = static_cast<const uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(buffer, plane));
        return base + y * CVPixelBufferGetBytesPerRowOfPlane(buffer, plane);
    };
    for (int j = 0; j < s.rows; ++j) {
        for (int i = 0; i < s.columns; ++i) {
            uint32_t phase = (j*s.columns + i + 1) * 0x9e3779b9u;
            size_t y = top + (j*256 + ((phase >> 16) & 255)) * h / (256*s.rows);
            size_t x = 4 * (left + (i*256 + (phase >> 24)) * w / (256*s.columns)) + 1;
            auto a = row(0,2*y), b = row(0,2*y+1), uv = row(1,y);
            s.cells[j*s.columns+i] = {uint8_t((a[x]+a[x+2]+b[x]+b[x+2]+2)/4), uv[x], uv[x+2]};
        }
    }
    CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
    s.valid = true;
    return s;
}

NSDictionary *videoSettings(SPOfflineCodec codec, CGSize size, NSDictionary *colors, double fps, double rate) {
    BOOL hevc = codec == SPOfflineCodecHEVC10;
    NSMutableDictionary *settings = [@{
        AVVideoCodecKey:hevc ? AVVideoCodecTypeHEVC : AVVideoCodecTypeAppleProRes422HQ,
        AVVideoWidthKey:@(int(size.width)), AVVideoHeightKey:@(int(size.height)),
        AVVideoPixelAspectRatioKey:@{AVVideoPixelAspectRatioHorizontalSpacingKey:@1,
                                     AVVideoPixelAspectRatioVerticalSpacingKey:@1}
    } mutableCopy];
    // For high-bit-depth ProRes, AVAssetWriter requires color tags on the
    // submitted buffers and no color matching in the output settings.
    if (hevc) settings[AVVideoColorPropertiesKey] = @{
        AVVideoColorPrimariesKey:colors[(id)kCVImageBufferColorPrimariesKey],
        AVVideoTransferFunctionKey:colors[(id)kCVImageBufferTransferFunctionKey],
        AVVideoYCbCrMatrixKey:colors[(id)kCVImageBufferYCbCrMatrixKey]};
    if (hevc) settings[AVVideoCompressionPropertiesKey] = @{
        AVVideoProfileLevelKey:(id)kVTProfileLevel_HEVC_Main10_AutoLevel,
        AVVideoAverageBitRateKey:@(std::llround(rate)),
        AVVideoExpectedSourceFrameRateKey:@(fps),
        // The encoder is the slowest stage. This raises it from 99 to 171 pictures
        // a second at 4K. The average VMAF stays within 0.14 points.
        (id)kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality:@YES
    };
    if (isHDR(colors)) {
        NSMutableDictionary *properties = [settings[AVVideoCompressionPropertiesKey] mutableCopy] ?: [NSMutableDictionary dictionary];
        properties[(id)kVTCompressionPropertyKey_MasteringDisplayColorVolume] = colors[(id)kCVImageBufferMasteringDisplayColorVolumeKey];
        properties[(id)kVTCompressionPropertyKey_ContentLightLevelInfo] = colors[(id)kCVImageBufferContentLightLevelInfoKey];
        // Do not synthesize Dolby Vision metadata, which the encoder otherwise adds to any HLG movie.
        // The values above are still written.
        if (hevc && ([colors[(id)kCVImageBufferTransferFunctionKey] isEqual:(id)kCVImageBufferTransferFunction_ITU_R_2100_HLG] ||
                     (!properties[(id)kVTCompressionPropertyKey_MasteringDisplayColorVolume] &&
                      !properties[(id)kVTCompressionPropertyKey_ContentLightLevelInfo])))
            properties[(id)kVTCompressionPropertyKey_HDRMetadataInsertionMode] = (id)kVTHDRMetadataInsertionMode_None;
        if (properties.count) settings[AVVideoCompressionPropertiesKey] = properties;
    }
    return settings;
}

NSError *writingError(AVAssetWriter *writer) {
    NSError *cause = writer.error;
    return failure(writingCode(cause), @"Cannot write movie", cause);
}
}

@interface SPOfflineProgress ()
@property(nonatomic) SPOfflinePhase phase;
@property(nonatomic) double fraction;
@property(nonatomic) double secondsRemaining;
@end
@implementation SPOfflineProgress
@end

@interface SPOfflineRender ()
@property (atomic, copy, readwrite, nullable) NSURL *outputURL;
@property (atomic, readwrite) double processingRate;
@property (atomic) int64_t estimatedBytesForWholeMovie;
@property (atomic, copy, readwrite) NSArray<NSURL *> *sidecarURLs;
@property (atomic, readwrite) BOOL droppedDynamicMetadata;
@end

@implementation SPOfflineRender {
    SPOfflineRequest *_request;
    Grid _grid;
    CMTime _resume, _rewind, _videoEnd;
    Checkpoints _saved;
    DynamicSegment _metadata;
    BOOL _preserve, _dropped;
    int _compatibility;
    AVAssetReader *_videoReader;
    AVAssetWriter *_segmentWriter;
    AVAssetWriterInput *_segmentInput;
    NSDictionary *_settings;
    CMTimeScale _timeScale;
    CMTime _segmentStart, _writtenEnd, _writtenRewind;
    Clock::time_point _segmentOpened;
    dispatch_queue_t _join;
    NSError *_joinError;
    NSUInteger _badSegment;
    BOOL _suspended;
    Stats _stats;
    std::atomic_bool _cancelled;
    BOOL _started, _finishing, _opening;
    void (^_progress)(SPOfflineProgress *);
    AVAssetReader *_reader;
    AVAssetWriter *_writer;
    AVAssetReaderTrackOutput *_video;
    AVAssetWriterInput *_out;
    SourceTracks _tracks;
    SPOfflineCleaner *_cleaner;
    SPOfflineMatroska *_matroska;
    SPOfflineFrames *_frames;
    CMTimeRange _range;
    OutputFiles _files;
    std::unique_ptr<Throttle> _throttle;
}

+ (BOOL)supportsFrameDoubling {
    if (@available(macOS 15.4, *)) return VTFrameRateConversionConfiguration.isSupported;
    return NO;
}

- (instancetype)initWithRequest:(SPOfflineRequest *)request {
    if ((self = [super init])) {
        _request = [request copy];
        _sidecarURLs = @[];
        _badSegment = NSNotFound;
        bool battery = _request.pauseOnBattery, hot = _request.pauseWhenHot;
        _throttle = std::make_unique<Throttle>(_request.loadPercent, _request.threads,
            nullptr, [=] { return Throttle::pauseReason(battery, hot); }, _request.pauseChanged);
    }
    return self;
}

- (NSDictionary *)probeStatistics {
    return @{@"input_size":@[@(_stats.input.width), @(_stats.input.height)],
             @"output_size":@[@(_stats.output.width), @(_stats.output.height)],
             @"input_frames":@(_stats.read), @"output_frames":@(_stats.written),
             @"generated_frames":@(_stats.generated), @"remade_pairs":@(_stats.remade), @"scene_cuts":@(_stats.cuts),
             @"interpolation_areas":@(_stats.interpolationAreas),
             @"stages":@{@"decode":_stats.decode.summary(), @"clean":_stats.clean.summary(),
                @"resize":_stats.resize.summary(), @"frc":_stats.frc.summary(),
                @"write":_stats.write.summary(), @"audio":_stats.audio.summary(),
                @"subtitles":_stats.subtitles.summary()}};
}

- (void)report:(SPOfflinePhase)phase fraction:(double)fraction remaining:(double)remaining {
    SPOfflineProgress *p = [SPOfflineProgress new];
    p.phase = phase;
    p.fraction = std::clamp(fraction, 0.0, 1.0);
    p.secondsRemaining = remaining;
    auto block = _progress;
    dispatch_async(dispatch_get_main_queue(), ^{ block(p); });
}

+ (BOOL)supportsCleanup:(SPOfflineCleanup)cleanup {
    return cleanup == SPOfflineCleanupNone || [SPOfflineCleaner supports:cleanup];
}

+ (void)afterCleanup:(void (^)(void))block {
    dispatch_group_notify(pendingCleanup(), dispatch_get_main_queue(), block);
}

- (void)cancel { [self stop:NO]; }
- (void)suspend { [self stop:YES]; }

- (void)stop:(BOOL)suspend {
    @synchronized(self) {
        if (!_finishing && !_cancelled.load()) {
            _suspended = suspend;
            _cancelled.store(true);
            _throttle->cancel();
        }
    }
}

- (void)startWithProgress:(void (^)(SPOfflineProgress *))progress completion:(void (^)(NSError *))completion {
    @synchronized(self) {
        if (_started) return;
        _started = YES;
        _progress = [progress copy];
    }
    dispatch_async(_throttle->queue(), ^{
        @autoreleasepool {
            NSError *error = nil;
            @autoreleasepool {
                if (!self->_cancelled.load()) error = self->_files.snapshot(self->_request);
                if (!error && !self->_cancelled.load()) error = [self run];
                if (!self->_opening) [self closeIO];
                self->_frames = nil;
            }
            @synchronized(self) {
                self->_finishing = YES;
            }
            if (self->_joinError) error = self->_joinError;
            else if (self->_cancelled.load()) error = failure(SPOfflineErrorCancelled, @"Cancelled");
            if (!error) {
                NSArray<NSURL *> *sidecars = @[];
                self.outputURL = self->_tracks.publish(self->_files, self->_request, &sidecars);
                self.sidecarURLs = sidecars;
                if (!self.outputURL) error = failure(SPOfflineErrorWriting, @"Cannot publish output movie");
            }
            self->_files.destinationHandle = nil;
            if (!self->_opening) [self removeTemporaryDirectory];
            if (!error) [self report:SPOfflinePhaseFinishing fraction:1 remaining:0];
            self->_progress = nil;
            dispatch_async(dispatch_get_main_queue(), ^{ completion(error); });
        }
    });
}

- (NSError *)run {
    [self report:SPOfflinePhasePreparing fraction:0 remaining:-1];
    NSError *error = nil;
    SPOfflineMediaInfo *info = [[SPOfflineMediaInfo alloc] initWithURL:_request.sourceURL error:&error];
    if (!info) return error;
    NSURL *dest = _request.destinationURL;
    bool interpolate = _request.rate != SPOfflineRateOriginal || _request.slowdown > 1;
    NSInteger code = planError(info.aperture.size, info.displaySize, _request.upscale,
                               interpolate || _request.cleanup || _request.sharpness > 0 || _request.startTime || _request.duration);
    if (code) return failure(code, @"Inapplicable output size or operation");
    if (![info supportsRate:_request.rate slowdown:_request.slowdown])
        return failure(SPOfflineErrorUnsupportedRate, @"Unsupported rate or slowdown");
    if (interpolate && !self.class.supportsFrameDoubling)
        return failure(SPOfflineErrorUnsupportedSystem, @"Requested VT processor unavailable");

    if (![self.class supportsCleanup:_request.cleanup])
        return failure(SPOfflineErrorUnsupportedSystem, @"Requested cleanup unavailable");

    // ProRes goes through VideoToolbox, which converts nothing to 240M.
    id matrix = info.colors[(id)kCVImageBufferYCbCrMatrixKey];
    if (!weights(matrix) || (_request.codec == SPOfflineCodecProRes422HQ && [matrix isEqual:(id)kCVImageBufferYCbCrMatrix_SMPTE_240M_1995]))
        return failure(SPOfflineErrorUnsupportedOutput, @"Unsupported color matrix");

    _stats.input = info.displaySize;
    _stats.output = [info outputSizeForUpscale:_request.upscale];
    CGSize size = info.rotated ? CGSizeMake(_stats.output.height, _stats.output.width) : _stats.output;
    _range = clipRange(info.movieEnd, _request.startTime, _request.duration);
    if (!CMTIMERANGE_IS_VALID(_range)) return failure(SPOfflineErrorUnreadable, @"Empty time range");
    _grid = {info.nominalFrameRate, _request.rate, int(_request.slowdown), _range.start};
    _videoEnd = CMTimeMinimum(CMTimeRangeGetEnd(_range), info.videoEnd);
    CMTime end = _grid.output(CMTimeRangeGetEnd(_range));
    double fps = outputFPS(info.nominalFrameRate, _request.rate);
    CMTimeScale scale = info.timeScale;
    _timeScale = _request.rate >= 60 ? 600000 : scale <= INT32_MAX/2 ? scale * 2 : scale;
    _preserve = _request.keepsProgress && _request.codec == SPOfflineCodecHEVC10 && info.hdr && !info.joined;
    if (_preserve && info.dolbyVision.length) _compatibility = [info.dolbyVision isEqual:@"8.4"] ? 4 : 1;
    _dropped = [info dropsDynamicMetadataInCodec:_request.codec] ||
        (!_request.keepsProgress && (info.dolbyVision.length || info.hdr10Plus));
    if (_request.keepsProgress) {
        NSDictionary *key = recipe(_request.sourceURL, dest, _request.rate, _request.slowdown, _request.startTime,
                                   _request.duration, _request.upscale, _request.codec, _request.cleanup, _request.animation && interpolate,
                                   _request.sourceFingerprint, info.dolbyVision.length || info.hdr10Plus);
        if (NSError *changed = [info checkSource]) return changed;
        if (_request.bitrate || _request.sharpness > 0) {
            NSMutableDictionary *settings = [key mutableCopy];
            settings[@"bitrate"] = @(_request.bitrate);
            settings[@"sharpness"] = @(_request.sharpness);
            key = settings;
        }
        if (_request.upscale && _stats.output.height > _stats.output.width) {
            NSMutableDictionary *settings = [key mutableCopy];
            settings[@"portrait"] = @YES; // Parts saved through 0.32 are smaller, and sizes can't mix in one movie.
            key = settings;
        }
        if (info.matroskaURL) {
            NSMutableDictionary *settings = [key mutableCopy];
            settings[@"firstPTS"] = timeRecord(info.firstPTS);
            settings[@"frameDuration"] = timeRecord(info.frameDuration);
            key = settings;
        }
        if (info.assumesPQ) {
            NSMutableDictionary *settings = [key mutableCopy];
            settings[@"transfer"] = @"pq"; // Parts saved before 0.31 are SDR.
            key = settings;
        } else if (info.overridesColors) {
            NSMutableDictionary *settings = [key mutableCopy];
            settings[@"completedColors"] = @YES; // Parts saved before could have been read with another matrix.
            key = settings;
        }
        if (!_saved.openFor(dest, key)) return failure(SPOfflineErrorWriting, @"Cannot open export progress");
        _files.directory = _saved.directory;
        _join = dispatch_queue_create("app.openduckframe.offline-join", DISPATCH_QUEUE_SERIAL);
    }
    _resume = _saved.next(_range.start);
    _rewind = _saved.rewind(_range.start);
    error = _files.prepare(_request);
    if (error) return error;
    if (_join) [NSFileManager.defaultManager removeItemAtURL:_files.movie error:nil];
    int64_t bytes = [info estimatedBytesForRequest:_request];
    if (_join) bytes += std::max<int64_t>(0, bytes - _saved.bytes);
    NSURL *directory = dest.URLByDeletingLastPathComponent;
    struct statfs fs, swap;
    if (statfs(directory.fileSystemRepresentation, &fs)) return failure(SPOfflineErrorWriting, @"Cannot access destination");
    bytes += _request.additionalBytes;
    int64_t available = fs.f_bavail * fs.f_bsize;
    bool enough = !spaceError(bytes, available);
    if (enough && !statfs(swapVolume, &swap) && wholeDisk(fs.f_mntfromname) == wholeDisk(swap.f_mntfromname)) {
        // Unlike the number above, this one includes what macOS can clear by itself.
        NSNumber *clearable = nil;
        [directory getResourceValue:&clearable forKey:NSURLVolumeAvailableCapacityForImportantUsageKey error:nil];
        available = std::max<int64_t>(available, clearable.longLongValue);
        enough = !spaceError(bytes + roomForSwap(bytes, _saved.parts.count > 0), available);
    }
    if (!enough) return failure(SPOfflineErrorDiskSpace, @"Insufficient free space");

    if (!_saved.complete()) {
        int cores = 0;
        size_t length = sizeof(cores);
        sysctlbyname("hw.perflevel0.physicalcpu", &cores, &length, nullptr, 0);
        const int lanes = _throttle->limited() ? 1
            : interpolationLanes(_request.upscale != SPOfflineUpscaleNone, cores, NSProcessInfo.processInfo.physicalMemory);
        _frames = [SPOfflineFrames new];
        error = [_frames prepare:_request source:info.aperture.size crop:info.crop != nil
                          target:size colors:info.colors lanes:lanes on:_throttle->queue()
                           stats:&_stats cancelled:&_cancelled];
        if (!error && _request.cleanup) _cleaner = [SPOfflineCleaner cleanerFor:_request.cleanup size:info.coded hdr:info.hdr error:&error];
        if (error || _cancelled.load()) return error;
    }
    _settings = videoSettings(_request.codec, size, info.colors, fps, outputRate(info, _request));
    // A cancelled startup owns its reader, writer and directory until the pending call returns.
    dispatch_group_t startup = dispatch_group_create();
    dispatch_queue_t queue = _throttle->queue();
    __block NSError *openError = nil;
    dispatch_group_async(startup, queue, ^{
        @autoreleasepool {
            if (!self->_saved.complete()) openError = [self open:info size:size];
        }
    });
    while (dispatch_group_wait(startup, dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC))) {
        if (_cancelled.load()) {
            _opening = YES;
            dispatch_group_enter(pendingCleanup());
            dispatch_group_notify(startup, queue, ^{
                @autoreleasepool { [self closeIO]; }
                [self removeTemporaryDirectory];
                dispatch_group_leave(pendingCleanup());
            });
            return nil;
        }
    }
    if (openError || _cancelled.load()) return openError;
    for (NSUInteger i = 0; i < _saved.parts.count; ++i) [self enqueueSegment:i info:info size:size];
    if (!_saved.complete()) {
        double done = CMTimeGetSeconds(CMTimeSubtract(_resume, _range.start)) / CMTimeGetSeconds(_range.duration) / _grid.slow;
        [self report:SPOfflinePhaseRendering fraction:0.1 + 0.88 * done remaining:-1];
        error = [self render:info];
        if (_join && _cancelled.load() && _suspended && CMTIME_IS_NUMERIC(_writtenEnd) &&
            CMTimeCompare(_writtenEnd, _segmentStart) > 0 && _segmentWriter.status == AVAssetWriterStatusWriting) {
            [self seal:_writtenEnd rewind:_writtenRewind complete:CMTimeCompare(_writtenEnd, _grid.output(_videoEnd)) == 0
                  info:info size:size];
        }
        if (!error && !_cancelled.load() && _join) {
            if (_videoReader && _videoReader.status != AVAssetReaderStatusCompleted)
                error = failure(SPOfflineErrorUnreadable, @"Incomplete video read", _videoReader.error);
            else error = [self seal:_grid.output(_videoEnd) rewind:_rewind complete:YES info:info size:size];
        }
    }
    if (!error && !_cancelled.load()) [self report:SPOfflinePhaseFinishing fraction:0.99 remaining:-1];
    if (_join) dispatch_sync(_join, ^{});
    if (error || _joinError || _cancelled.load()) return error ?: _joinError;
    [_out markAsFinished];
    error = [self pumpTracks:YES];
    if (error || _cancelled.load()) return error;
    if (_reader && _reader.status != AVAssetReaderStatusCompleted)
        return failure(SPOfflineErrorUnreadable, @"Incomplete read", _reader.error);
    [_writer endSessionAtSourceTime:end];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [_writer finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    if (_writer.status != AVAssetWriterStatusCompleted) return writingError(_writer);
    // Check the finished container after any segment remux, before publication.
    if (info.hdr) {
        NSError *cause = nil;
        self.droppedDynamicMetadata = _dropped || _saved.dynamicMetadata();
        auto output = [[SPOfflineMediaInfo alloc] initWithURL:_files.movie error:&cause];
        NSString *expected = !_compatibility ? @"" : _compatibility == 4 ? @"8.4" : @"8.1";
        if (!output || output.assumesPQ || ![output.colors isEqual:info.colors] || ![output.dolbyVision isEqual:expected])
            return failure(SPOfflineErrorHDRMetadata, @"Encoder did not preserve HDR color and metadata", cause);
    }
    int64_t length = [NSFileManager.defaultManager attributesOfItemAtPath:_files.movie.path error:nil].fileSize;
    self.estimatedBytesForWholeMovie = std::llround(length * info.duration / CMTimeGetSeconds(_range.duration));
    return nil;
}

- (NSError *)open:(SPOfflineMediaInfo *)info size:(CGSize)size {
    NSError *cause = nil;
    const CMTimeRange range = CMTimeRangeFromTimeToTime(_rewind, CMTimeRangeGetEnd(_range));
    // AVAssetReader can accept an SDR hev1 track, then fail to start
    // with AVErrorDecoderNotFound. Read its selected stream as for the
    // HDR base layer. AVFoundation still owns edits, audio and subtitles.
    if (info.matroskaURL || (!info.joined && (info.hdr || info.hasHEV1Video))) {
        _matroska = [SPOfflineMatroska new];
        cause = [_matroska open:info range:range attributes:@{(id)kCVPixelBufferIOSurfacePropertiesKey:@{},
            (id)kCVPixelBufferMetalCompatibilityKey:@YES} cancelled:&_cancelled];
    } else cause = [self openAsset:info range:range];
    if (cause || _cancelled.load()) return cause;
    if (!_join) {
        _reader = _videoReader;
        return [self openOutput:info size:size hint:nullptr];
    }
    if (_videoReader && ![_videoReader startReading]) return failure(SPOfflineErrorUnreadable, @"Cannot start video", _videoReader.error);
    return [self beginSegment:_resume];
}

- (NSError *)openAsset:(SPOfflineMediaInfo *)info range:(CMTimeRange)range {
    NSError *cause = nil;
    _videoReader = [[AVAssetReader alloc] initWithAsset:info.asset error:&cause];
    if (!_videoReader) return failure(SPOfflineErrorUnreadable, @"Cannot open reader", cause);
    _videoReader.timeRange = range;
    NSMutableDictionary *decoded = [@{(id)kCVPixelBufferPixelFormatTypeKey:
        @(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)} mutableCopy];
    if (!info.crop) {
        decoded[(id)kCVPixelBufferIOSurfacePropertiesKey] = @{};
        decoded[(id)kCVPixelBufferMetalCompatibilityKey] = @YES;
    }
    _video = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:info.video outputSettings:decoded];
    // Attaching the track's exact clean aperture or complete colors needs a private buffer.
    _video.alwaysCopiesSampleData = info.crop || info.assumesPQ || info.overridesColors;
    if (![_videoReader canAddOutput:_video]) return failure(SPOfflineErrorUnreadable, @"Cannot decode video");
    [_videoReader addOutput:_video];
    return nil;
}

- (NSError *)openOutput:(SPOfflineMediaInfo *)info size:(CGSize)size hint:(CMFormatDescriptionRef)hint {
    NSError *cause = nil;
    if (NSError *changed = [info checkSource]) return changed;
    if ((hint || _matroska) && !info.matroskaURL && _grid.slow == 1 && (info.audio.count || info.subtitles.count)) {
        _reader = [[AVAssetReader alloc] initWithAsset:info.asset error:&cause];
        if (!_reader) return failure(SPOfflineErrorUnreadable, @"Cannot open tracks", cause);
        _reader.timeRange = _range;
    }
    BOOL hevc = _request.codec == SPOfflineCodecHEVC10;
    _writer = [[AVAssetWriter alloc] initWithURL:_files.movie fileType:hevc ? AVFileTypeMPEG4 : AVFileTypeQuickTimeMovie error:&cause];
    if (!_writer) return failure(SPOfflineErrorWriting, @"Cannot create temporary movie", cause);
    if (!hint && ![_writer canApplyOutputSettings:_settings forMediaType:AVMediaTypeVideo])
        return failure(SPOfflineErrorUnsupportedOutput, @"Unsupported encoder settings");
    _out = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                              outputSettings:hint ? nil : _settings sourceFormatHint:hint];
    _out.mediaTimeScale = _timeScale;
    _writer.movieTimeScale = _out.mediaTimeScale;
    CGAffineTransform transform = info.transform;
    transform.tx = transform.ty = 0;
    CGRect rect = CGRectApplyAffineTransform({CGPointZero, size}, transform);
    transform.tx = -rect.origin.x;
    transform.ty = -rect.origin.y;
    _out.transform = transform;
    _out.extendedLanguageTag = info.video.extendedLanguageTag;
    if (![_writer canAddInput:_out]) return failure(SPOfflineErrorUnsupportedOutput, @"Unsupported video track");
    [_writer addInput:_out];
    if (_grid.slow == 1) {
        NSError *error = _tracks.open(info, _reader, _writer, _files.directory, _range, &_cancelled);
        if (error) return error;
    }
    if ((hint || _matroska) && _tracks.inputs.empty()) _reader = nil;
    if (_cancelled.load()) return nil;
    if (_reader && ![_reader startReading]) return failure(SPOfflineErrorUnreadable, @"Cannot start reader", _reader.error);
    if (_cancelled.load()) return nil;
    if (![_writer startWriting]) return writingError(_writer);
    [_writer startSessionAtSourceTime:_range.start];
    return nil;
}

- (NSError *)beginSegment:(CMTime)start {
    NSError *cause = nil;
    _segmentWriter = [[AVAssetWriter alloc] initWithURL:_saved.segment(_saved.parts.count)
                                              fileType:AVFileTypeQuickTimeMovie error:&cause];
    if (!_segmentWriter) return failure(SPOfflineErrorWriting, @"Cannot create video segment", cause);
    if (![_segmentWriter canApplyOutputSettings:_settings forMediaType:AVMediaTypeVideo])
        return failure(SPOfflineErrorUnsupportedOutput, @"Unsupported encoder settings");
    _segmentWriter.movieTimeScale = _timeScale;
    _segmentInput = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:_settings];
    _segmentInput.mediaTimeScale = _timeScale;
    if (![_segmentWriter canAddInput:_segmentInput]) return failure(SPOfflineErrorUnsupportedOutput, @"Unsupported video track");
    [_segmentWriter addInput:_segmentInput];
    if (![_segmentWriter startWriting]) return writingError(_segmentWriter);
    [_segmentWriter startSessionAtSourceTime:start];
    _segmentStart = start;
    _segmentOpened = Clock::now();
    return nil;
}

- (NSError *)seal:(CMTime)end rewind:(CMTime)rewind complete:(BOOL)complete info:(SPOfflineMediaInfo *)info size:(CGSize)size {
    [_segmentInput markAsFinished];
    [_segmentWriter endSessionAtSourceTime:end];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [_segmentWriter finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    if (_segmentWriter.status != AVAssetWriterStatusCompleted) return writingError(_segmentWriter);
    bool hasMetadata = !_metadata.pictures.empty();
    if ((hasMetadata && !_metadata.write(_saved.metadata(_saved.parts.count))) ||
        !_saved.commit(_segmentStart, end, rewind, complete, _dropped, hasMetadata))
        return failure(SPOfflineErrorWriting, @"Cannot save video progress");
    _metadata.pictures.clear();
    if (_cancelled.load()) return nil;
    [self enqueueSegment:_saved.parts.count-1 info:info size:size];
    return complete ? nil : [self beginSegment:end];
}

// Mux completed video while the next segment renders. Audio and subtitles never cross a splice.
- (void)enqueueSegment:(NSUInteger)index info:(SPOfflineMediaInfo *)info size:(CGSize)size {
    NSURL *url = _saved.segment(index);
    CMTime offset = recordedTime(_saved.parts[index][@"start"]);
    NSURL *metadata = [_saved.parts[index][@"metadataBytes"] longLongValue] ? _saved.metadata(index) : nil;
    dispatch_async(_join, ^{
        @autoreleasepool {
            if (self->_cancelled.load()) return;
            NSError *error = [self join:url metadata:metadata offset:offset info:info size:size index:index];
            if (error && !self->_cancelled.load()) {
                self->_joinError = error;
                self->_cancelled.store(true);
                self->_throttle->cancel();
                [self->_frames stop];
            }
        }
    });
}

- (NSError *)join:(NSURL *)url metadata:(NSURL *)side offset:(CMTime)offset info:(SPOfflineMediaInfo *)info size:(CGSize)size
            index:(NSUInteger)index {
    auto unreadable = [&](NSString *message, NSError *cause) {
        _badSegment = index;
        return failure(SPOfflineErrorUnreadable, message, cause);
    };
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:@{AVURLAssetPreferPreciseDurationAndTimingKey:@YES}];
    AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    NSError *cause = nil;
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&cause];
    if (!track || !reader) return unreadable(@"Cannot open segment", cause);
    AVAssetReaderTrackOutput *video = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:track outputSettings:nil];
    video.alwaysCopiesSampleData = NO;
    [reader addOutput:video];
    if (![reader startReading]) return unreadable(@"Cannot read segment", reader.error);
    DynamicSegment metadata;
    if (side && !metadata.read(side)) return unreadable(@"Cannot read segment metadata", nil);
    __attribute__((objc_precise_lifetime)) id description = track.formatDescriptions.firstObject;
    CMFormatDescriptionRef format = (__bridge CMFormatDescriptionRef)description;
    if (_compatibility) {
        NSData *config = doviConfiguration(_compatibility, size, outputFPS(info.nominalFrameRate, _request.rate));
        description = CFBridgingRelease(doviFormat(format, config));
        format = (__bridge CMFormatDescriptionRef)description;
        if (!format) return failure(SPOfflineErrorHDRMetadata, @"Cannot describe Dolby Vision output");
    }
    if (!_writer) {
        NSError *error = [self openOutput:info size:size hint:format];
        if (error) return error;
    }
    while (!_cancelled.load()) @autoreleasepool {
        CMSampleBufferRef sample = [video copyNextSampleBuffer];
        if (!sample) break;
        // Reader edit-boundary markers carry no coded picture or sample timing.
        if (!CMSampleBufferGetNumSamples(sample)) { CFRelease(sample); continue; }
        // Apply the segment edit list before shifting both clocks (B frames have negative DTS).
        CMSampleTimingInfo timing = {CMSampleBufferGetOutputDuration(sample),
            CMTimeAdd(CMSampleBufferGetOutputPresentationTimeStamp(sample), offset),
            CMSampleBufferGetOutputDecodeTimeStamp(sample)};
        if (CMTIME_IS_NUMERIC(timing.decodeTimeStamp)) timing.decodeTimeStamp = CMTimeAdd(timing.decodeTimeStamp, offset);
        CMSampleBufferRef shifted = nullptr;
        CMTime local = CMSampleBufferGetOutputPresentationTimeStamp(sample);
        auto row = metadata.pictures.find(CMTimeConvertScale(local, _timeScale, kCMTimeRoundingMethod_Default).value);
        if (row != metadata.pictures.end()) {
            auto picture = row->second;
            if (picture.rpu)
                picture.rpu = outputRPU(picture.rpu, [info.dolbyVision isEqual:@"5"], info.coded, info.aperture, size);
            if (!_compatibility || picture.rpu) shifted = injectMetadata(sample, format, timing, picture);
            metadata.pictures.erase(row);
        } else if (!_compatibility) {
            CMSampleBufferCreateCopyWithNewTiming(nullptr, sample, 1, &timing, &shifted);
        }
        CFRelease(sample);
        if (!shifted) return failure(side || _compatibility ? SPOfflineErrorHDRMetadata : SPOfflineErrorProcessing,
                                     @"Cannot restore video sample timing or metadata");
        NSError *error = [self pumpTracks:NO];
        if (!error && !_cancelled.load() && ![_out appendSampleBuffer:shifted]) error = writingError(_writer);
        CFRelease(shifted);
        if (error) return error;
    }
    if (!_cancelled.load() && !metadata.pictures.empty()) return unreadable(@"Unmatched segment metadata", nil);
    return _cancelled.load() || reader.status == AVAssetReaderStatusCompleted ? nil : unreadable(@"Incomplete segment", reader.error);
}

- (void)closeIO {
    if (_videoReader.status == AVAssetReaderStatusReading) [_videoReader cancelReading];
    if (_segmentWriter.status == AVAssetWriterStatusWriting) [_segmentWriter cancelWriting];
    _videoReader = nil;
    _segmentWriter = nil;
    _segmentInput = nil;
    if (_reader.status == AVAssetReaderStatusReading) [_reader cancelReading];
    if (_writer.status == AVAssetWriterStatusWriting) [_writer cancelWriting];
    _tracks.inputs.clear();
    _matroska = nil;
    _video = nil;
    _out = nil;
    _reader = nil;
    _writer = nil;
}

- (void)removeTemporaryDirectory {
    if (_badSegment != NSNotFound) {
        _saved.removeSegment(_saved.parts.count);
        _saved.discardFrom(_badSegment);
    }
    if (_join && _saved.parts.count && !_outputURL && (!_cancelled.load() || _suspended || _joinError)) {
        [NSFileManager.defaultManager removeItemAtURL:_files.movie error:nil];
        _saved.removeSegment(_saved.parts.count);
    } else if (_files.directory) [NSFileManager.defaultManager removeItemAtURL:_files.directory error:nil];
    [_saved.lease closeFile];
}

// Service every ready track while waiting for video capacity. Waiting on video
// alone can deadlock a muxer that is waiting for the next audio packet.
- (NSError *)pumpTracks:(BOOL)drain {
    while (!_cancelled.load()) {
        if (_writer.status != AVAssetWriterStatusWriting) return writingError(_writer);
        if (_reader.status == AVAssetReaderStatusFailed) return failure(SPOfflineErrorUnreadable, @"Read failed", _reader.error);
        bool pending = false, advanced = false;
        for (auto &track : _tracks.inputs) {
            if (track.done) continue;
            pending = true;
            if (!track.writer.readyForMoreMediaData) continue;
            auto start = Clock::now();
            CMSampleBufferRef sample = track.samples ? [track.samples copyNextSampleBuffer] : [track.reader copyNextSampleBuffer];
            if (track.samples.error) return track.samples.error;
            if (!sample) {
                track.done = true;
                [track.writer markAsFinished];
            } else {
                BOOL ok = [track.writer appendSampleBuffer:sample];
                CFRelease(sample);
                if (!ok) return writingError(_writer);
                if ([track.writer.mediaType isEqual:AVMediaTypeSubtitle]) _stats.subtitles.record(start);
                else _stats.audio.record(start);
            }
            advanced = true;
        }
        if (drain ? !pending : _out.readyForMoreMediaData) return nil;
        if (!advanced) [NSThread sleepForTimeInterval:0.002];
    }
    return nil;
}

- (NSError *)append:(Frame)frame until:(CMTime)end rewind:(CMTime)rewind {
    auto start = Clock::now();
    if (_join) {
        while (!_segmentInput.readyForMoreMediaData && !_cancelled.load()) {
            if (_segmentWriter.status != AVAssetWriterStatusWriting) return writingError(_segmentWriter);
            [NSThread sleepForTimeInterval:0.002];
        }
    } else if (NSError *error = [self pumpTracks:NO]) return error;
    if (_cancelled.load()) return nil;
    Frame yuv = [_frames encodedInput:frame];
    if (!yuv.pixels) return failure(SPOfflineErrorProcessing, @"Encoder color conversion");
    CMVideoFormatDescriptionRef format = nullptr;
    CMSampleBufferRef sample = nullptr;
    CMSampleTimingInfo timing = {CMTimeSubtract(end, frame.pts), frame.pts, kCMTimeInvalid};
    if (CMVideoFormatDescriptionCreateForImageBuffer(nullptr, yuv.buffer(), &format))
        return failure(SPOfflineErrorProcessing, @"Video format description");
    OSStatus status = CMSampleBufferCreateReadyWithImageBuffer(nullptr, yuv.buffer(), format, &timing, &sample);
    CFRelease(format);
    if (status) return failure(SPOfflineErrorProcessing, @"Video sample timing");
    BOOL ok = [(_segmentInput ?: _out) appendSampleBuffer:sample];
    CFRelease(sample);
    if (!ok) return writingError(_segmentWriter ?: _writer);
    if (_preserve && frame.dynamic) {
        CMTime local = CMTimeSubtract(frame.pts, _segmentStart);
        _metadata.pictures[CMTimeConvertScale(local, _timeScale, kCMTimeRoundingMethod_Default).value] = *frame.dynamic;
    } else if (frame.dynamic) _dropped = YES;
    _writtenEnd = end;
    _writtenRewind = rewind;
    ++_stats.written;
    _stats.write.record(start);
    return nil;
}

- (NSError *)render:(SPOfflineMediaInfo *)info {
    // Reading, interpolating and upscaling run ahead while this thread writes.
    // One waiting picture is enough to keep two interpolation lanes busy.
    Handoff<Decoded> decoded(1), *source = &decoded;
    Handoff<Prepared> pictures, *output = &pictures;
    dispatch_group_t ahead = dispatch_group_create();
    dispatch_queue_t errors = dispatch_queue_create("app.openduckframe.offline-error", DISPATCH_QUEUE_SERIAL);
    __block NSError *first = nil;
    // Stopping makes the other stages fail too. Only the first error says why.
    auto stop = ^(NSError *error) {
        if (!error) return;
        dispatch_sync(errors, ^{ first = first ?: error; });
        self->_throttle->cancel();
        [self->_frames stop];
    };
    dispatch_group_async(ahead, _throttle->queue(), ^{
        stop([self read:info into:*source]);
        source->close();
    });
    dispatch_group_async(ahead, _throttle->queue(), ^{
        stop([self scale:*source into:*output]);
        source->close();
        output->close();
    });
    stop([self write:info from:pictures]);
    _throttle->cancel();
    decoded.close();
    pictures.close();
    dispatch_group_wait(ahead, DISPATCH_TIME_FOREVER);
    if (first || _cancelled.load()) [_frames cancelAndWait];
    return first;
}

- (NSError *)read:(SPOfflineMediaInfo *)info into:(Handoff<Decoded> &)pictures {
    CMTime last = kCMTimeInvalid, rewind = _rewind;
    Frame previous, original;
    // A resumed export reads these again, so scene detection and cleaning see what they saw before.
    std::deque<CMTime> recent;
    sp::SPFileSceneTracker scenes;
    const bool direct = !info.crop && !_request.upscale && !(_request.sharpness > 0) && CGSizeEqualToSize(info.coded, info.rotated ?
        CGSizeMake(_stats.output.height, _stats.output.width) : _stats.output);
    const bool interpolate = _request.rate != SPOfflineRateOriginal || _grid.slow > 1;
    // Animation only: the later pictures showing the same drawing as `previous`, and the last of them.
    const bool animation = _request.animation && interpolate;
    std::vector<CMTime> repeats;
    Frame drawing, repeat;
    BarTracker bars({0, 0, int(info.aperture.size.width), int(info.aperture.size.height)});
    std::optional<BarDetection> previousArea, repeatArea;
    std::optional<BarRect> pairArea;
    bool resting = false;
    auto sendPair = [&](Frame next, Frame raw, bool cut, bool tail) {
        // Compare converted inputs from this movie's RGBA-half pool. Leave held drawings
        // on their own grid so motion still spans every repeat.
        const bool still = interpolate && !cut && !tail && repeats.empty() &&
            identicalInputs(previous.buffer(), next.buffer());
        auto steps = repeats.empty() ? _grid.interval(previous.pts, next.pts, cut, tail, _resume, still)
                                     : _grid.held(previous.pts, repeats, next.pts);
        repeats.clear();
        for (size_t i = 0; i < steps.size();) {
            Step step = steps[i++];
            if (CMTimeCompare(step.pts, _resume) < 0) continue;
            Decoded picture;
            picture.rewind = rewind;
            if (step.mode == Mode::generate) {
                // Three destinations per lane fit the existing eight-surface FRC pool.
                std::vector<Step> batch{step};
                while (i < steps.size() && batch.size() < 3 && steps[i].mode == Mode::generate)
                    batch.push_back(steps[i++]);
                Frame a = previous, b = next;
                a.pts = _grid.output(a.pts);
                b.pts = _grid.output(b.pts);
                if (!_throttle->begin()) return false;
                for (size_t j = 0; j < batch.size(); ++j)
                    picture.metadata[j] = batch[j].phase > 0.5f ? b.dynamic : a.dynamic;
                picture.middle = [_frames interpolate:a next:b steps:batch area:pairArea];
                if (_throttle->limited()) dispatch_group_wait(picture.middle->done, DISPATCH_TIME_FOREVER);
                _throttle->end();
            } else {
                picture.original = step.mode == Mode::repeat && step.next ? raw : original;
                picture.original.pts = step.pts;
                picture.copies = step.copies;
            }
            if (!pictures.send(std::move(picture))) return false;
        }
        return true;
    };
    // The next decoded picture, and whether a new scene starts with it. Empty at the end.
    auto decodeNext = [&](NSError **error) -> SourcePicture {
        auto decode = Clock::now();
        Frame raw;
        if (_matroska) {
            raw = [_matroska nextFrame:error];
        } else if (CMSampleBufferRef sample = [_video copyNextSampleBuffer]) {
            raw = {(__bridge id)CMSampleBufferGetImageBuffer(sample), CMSampleBufferGetOutputPresentationTimeStamp(sample)};
            CFRelease(sample);
            if (!raw.pixels) *error = failure(SPOfflineErrorUnreadable, @"Decoded picture");
            // The system decoder can't tag what the movie doesn't name, or completes it by rules of its own.
            else if (info.assumesPQ || info.overridesColors) {
                NSMutableDictionary *colors = [info.colors mutableCopy];
                if (!info.assumesPQ && info.mixesColors)
                    [colors addEntriesFromDictionary:knownColors(CFBridgingRelease(
                        CVBufferCopyAttachments(raw.buffer(), kCVAttachmentMode_ShouldPropagate)))];
                CVBufferSetAttachments(raw.buffer(), (__bridge CFDictionaryRef)colors, kCVAttachmentMode_ShouldPropagate);
            }
        }
        if (!raw.pixels) return {};
        if (!CMTIME_IS_NUMERIC(raw.pts) ||
            CVPixelBufferGetWidth(raw.buffer()) != info.coded.width || CVPixelBufferGetHeight(raw.buffer()) != info.coded.height ||
            CVPixelBufferGetPixelFormatType(raw.buffer()) != kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
            (CMTIME_IS_VALID(last) && CMTimeCompare(raw.pts, last) <= 0)) {
            *error = failure(SPOfflineErrorUnreadable, @"Invalid decoded frame or timestamp");
            return {};
        }
        last = raw.pts;
        _stats.decode.record(decode);
        ++_stats.read;
        if (info.crop) {
            CVBufferSetAttachment(raw.buffer(), kCVImageBufferCleanApertureKey, (__bridge CFDictionaryRef)info.crop,
                                  kCVAttachmentMode_ShouldPropagate);
        }
        auto current = signature(raw.buffer(), info.aperture);
        if (!current.valid) {
            *error = failure(SPOfflineErrorProcessing, @"Cannot sample scene signature");
            return {};
        }
        const bool cut = scenes.push(current);
        _stats.cuts += cut;
        return {raw, cut, interpolate ? pictureArea(raw.buffer(), info.aperture) : std::nullopt};
    };
    // Cleaning looks at pictures on both sides, never across a cut.
    auto sample = [&](const Frame &picture) {
        return info.crop ? signature(picture.buffer(), info.aperture) : fixedSignature(picture.buffer());
    };
    std::vector<Frame> before;
    std::deque<SourcePicture> coming;
    bool ended = false, restart = true;
    auto nextPicture = [&](NSError **error) -> SourcePicture {
        if (!_cleaner) return decodeNext(error);
        while (!ended && coming.size() <= size_t(_cleaner.ahead)) {
            SourcePicture picture = decodeNext(error);
            if (*error) return {};
            if (picture.frame.pixels) coming.push_back(picture);
            else ended = true;
        }
        if (coming.empty()) return {};
        SourcePicture current = coming.front();
        coming.pop_front();
        if (current.cut) { before.clear(); restart = true; }
        std::vector<Frame> after;
        for (auto &picture : coming) {
            if (picture.cut) break;
            after.push_back(picture.frame);
        }
        auto start = Clock::now();
        Frame cleaned = [_cleaner clean:current.frame after:before before:after restart:restart error:error];
        cleaned.dynamic = current.frame.dynamic;
        _stats.clean.record(start);
        if (cleaned.pixels && changedBrightness(sample(current.frame), sample(cleaned))) {
            *error = failure(SPOfflineErrorCleanup, @"Cleanup changed the brightness of a picture");
            return {};
        }
        restart = false;
        before.push_back(current.frame);
        if (before.size() > size_t(_cleaner.behind)) before.erase(before.begin());
        return {cleaned, current.cut, current.area};
    };
    auto advance = [&](Frame raw, Frame frame, bool cut, std::optional<BarDetection> area) {
        // Rewind pictures supply the left endpoint, but do not delay the first crop after resume.
        if (interpolate && previous.pixels && CMTimeCompare(_grid.output(frame.pts), _resume) > 0)
            pairArea = bars.pair(previousArea, area, CMTimeGetSeconds(frame.pts));
        previousArea = area;
        Frame shown = direct ? raw : frame;
        if (previous.pixels && !sendPair(frame, shown, cut, false)) return false;
        // A resumed export starts over from the drawing a rest began with, so it finds the same movements.
        if (previous.pixels && !resting) {
            recent.push_back(CMTimeMaximum(previous.pts, _range.start));
            if (recent.size() > size_t(_cleaner.behind + 2)) recent.pop_front();
            rewind = recent.front();
        }
        previous = frame;
        original = shown;
        return true;
    };
    while (!_cancelled.load()) @autoreleasepool {
        if (!_throttle->begin()) break;
        NSError *error = nil;
        auto [raw, cut, area] = nextPicture(&error);
        const bool repeated = animation && raw.pixels && !cut && drawing.pixels &&
            sameDrawing(drawing.buffer(), raw.buffer(), info.aperture);
        if (repeated && !resting && withinHold(previous.pts, raw.pts)) {
            _throttle->end();
            repeats.push_back(raw.pts);
            repeat = raw;
            repeatArea = area;
            continue;
        }
        // A drawing held up to a cut, a gap or the end of the movie doesn't move on to the next one.
        const bool ends = !repeats.empty() && (cut || !raw.pixels || !withinHold(repeat.pts, raw.pts));
        Frame last = ends ? [_frames original:repeat] : Frame{};
        Frame frame = !raw.pixels ? Frame{} : direct && !interpolate ? raw : [_frames original:raw];
        frame.dynamic = raw.dynamic;
        if (ends) last.dynamic = repeat.dynamic;
        _throttle->end();
        if (error) return error;
        if ((raw.pixels && !frame.pixels) || (ends && !last.pixels))
            return failure(SPOfflineErrorProcessing, @"Original frame processing");
        if (ends) {
            repeats.pop_back();
            if (!advance(repeat, last, false, repeatArea)) break;
        }
        if (!raw.pixels) {
            // Do not spread audio padding over the final pair. The full
            // movie range still governs audio and subtitles.
            if (previous.pixels && info.matroskaURL && CMTIME_IS_NUMERIC(_matroska.regularVideoEnd) &&
                CMTimeCompare(_matroska.regularVideoEnd, previous.pts) > 0)
                _videoEnd = CMTimeMinimum(_videoEnd, _matroska.regularVideoEnd);
            if (previous.pixels) sendPair({nil, _videoEnd}, {}, false, true);
            break;
        }
        if (!advance(raw, frame, cut, area)) break;
        resting = repeated;
        if (animation && !repeated) drawing = raw;
    }
    return nil;
}

- (NSError *)scale:(Handoff<Decoded> &)sources into:(Handoff<Prepared> &)pictures {
    while (!_cancelled.load()) @autoreleasepool {
        Decoded source;
        if (!sources.receive(source)) break;
        std::vector<Frame> frames;
        if (source.middle) {
            dispatch_group_wait(source.middle->done, DISPATCH_TIME_FOREVER);
            if (source.middle->frames.empty())
                return source.middle->error ?: failure(SPOfflineErrorProcessing, @"Frame interpolation");
            _stats.frc.record(source.middle->seconds);
            frames = std::move(source.middle->frames);
            for (size_t j = 0; j < frames.size(); ++j) frames[j].dynamic = source.metadata[j];
            _stats.generated += frames.size();
            _stats.remade += source.middle->remade;
        } else frames.push_back(source.original);
        for (Frame frame : frames) {
            if (!_throttle->begin()) return nil;
            NSError *error = nil;
            SPOfflineDetailTask *task = nil;
            Frame result = [_frames resized:frame pending:&task error:&error];
            result.dynamic = frame.dynamic;
            if (!result.pixels) return error ?: failure(SPOfflineErrorProcessing, @"Frame scaling");
            if (_throttle->limited() && task) {
                dispatch_async(_throttle->queue(), ^{
                    [task wait:nullptr];
                    self->_throttle->end();
                });
            } else _throttle->end();
            if (!pictures.send({result, task, source.rewind})) return nil;
            // The writer waits for the first copy's resize before consuming the rest.
            for (int64_t i = 1; i < source.copies; ++i) {
                result.pts = _grid.fixedTick(frame.pts, i);
                if (!pictures.send({result, nil, source.rewind})) return nil;
            }
        }
    }
    return nil;
}

- (NSError *)write:(SPOfflineMediaInfo *)info from:(Handoff<Prepared> &)pictures {
    Frame previous;
    auto lastReport = Clock::now(), warmupEnd = lastReport;
    double warmupFraction = 0;
    int64_t count = 0;
    CGSize size = info.rotated ? CGSizeMake(_stats.output.height, _stats.output.width) : _stats.output;
    double seconds = CMTimeGetSeconds(_range.duration);
    while (!_cancelled.load()) @autoreleasepool {
        Prepared picture;
        if (!pictures.receive(picture)) break;
        if (!_throttle->begin()) break;
        if (picture.pending) {
            NSError *cause = nil;
            if (![picture.pending wait:&cause]) return failure(SPOfflineErrorProcessing, @"Frame scaling", cause);
            _stats.resize.record(picture.pending.seconds);
        }
        const CMTime pts = picture.frame.pts;
        if (previous.pixels) {
            NSError *error = [self append:previous until:pts rewind:picture.rewind];
            if (!error && _join && !_cancelled.load() && (elapsed(_segmentOpened) >= 50 ||
                CMTimeGetSeconds(CMTimeSubtract(pts, _segmentStart)) >= 60))
                error = [self seal:pts rewind:picture.rewind complete:NO info:info size:size];
            if (error || _cancelled.load()) return error;
        }
        _throttle->end();
        previous = picture.frame;
        double f = std::clamp(CMTimeGetSeconds(CMTimeSubtract(pts, _range.start)) / (seconds * _grid.slow), 0.0, 1.0);
        // Exclude model and encoder startup, even when progress reports are throttled.
        if (++count <= 3) {
            warmupEnd = Clock::now();
            warmupFraction = f;
        }
        if (elapsed(lastReport) >= 0.2) {
            if (f > warmupFraction && elapsed(warmupEnd) >= 3)
                self.processingRate = seconds * (f - warmupFraction) / elapsed(warmupEnd);
            NSURL *url = _join ? _saved.segment(_saved.parts.count) : _files.movie;
            int64_t bytes = _saved.bytes + [NSFileManager.defaultManager attributesOfItemAtPath:url.path error:nil].fileSize;
            if (f > 0 && bytes > 0) self.estimatedBytesForWholeMovie = std::llround(bytes * info.duration / (seconds * f));
            [self report:SPOfflinePhaseRendering fraction:0.1 + 0.88 * f
                remaining:remainingSeconds(elapsed(warmupEnd), warmupFraction, f)];
            lastReport = Clock::now();
        }
    }
    if (_cancelled.load()) return nil;
    if (!previous.pixels || _videoReader.status == AVAssetReaderStatusFailed)
        return failure(SPOfflineErrorUnreadable, @"Incomplete video", _videoReader.error);
    if (!_throttle->begin()) return nil;
    // Both handoffs have drained, so the decoder has resolved the video end.
    NSError *error = [self append:previous until:_grid.output(_videoEnd) rewind:_rewind];
    _throttle->end();
    return error;
}
@end
