#import "SPOfflineSource.hpp"
#import "../../MediaCore/Bridge/SPVideoColorMetadata.hpp"
#include <vector>

using namespace sp::offline;

NSErrorDomain const SPOfflineErrorDomain = @"app.openduckframe.offline";

NSError *sp::offline::failure(NSInteger code, NSString *detail, NSError *cause) {
    NSMutableDictionary *info = [@{NSLocalizedDescriptionKey:detail} mutableCopy];
    if (cause) info[NSUnderlyingErrorKey] = cause;
    return [NSError errorWithDomain:SPOfflineErrorDomain code:code userInfo:info];
}

// CoreMedia names a color code CoreVideo has no constant for by its number: "YCbCrMatrix#5" is BT.601 as PAL movies
// give it. Encoders and conversions refuse such a name. Look the number up as for Matroska. Primaries and transfer
// functions without an equivalent are left out. A matrix is kept, to be refused: any other one gives false colors.
NSDictionary *sp::offline::knownColors(NSDictionary *tags) {
    NSMutableDictionary *known = [NSMutableDictionary dictionary];
    auto add = [&](CFStringRef key, auto number, auto name) {
        if (id tag = tags[(__bridge id)key]) known[(__bridge id)key] = (__bridge id)name(number((__bridge CFStringRef)tag));
    };
    add(kCVImageBufferColorPrimariesKey, CVColorPrimariesGetIntegerCodePointForString, sp::spCVColorPrimaries);
    add(kCVImageBufferTransferFunctionKey, CVTransferFunctionGetIntegerCodePointForString, sp::spCVTransferFunction);
    add(kCVImageBufferYCbCrMatrixKey, CVYCbCrMatrixGetIntegerCodePointForString, [](int matrix) {
        // BT.2020 with constant luminance has no constant of its own either.
        return matrix == AVCOL_SPC_BT2020_CL ? nullptr : sp::spCVYCbCrMatrix(matrix);
    });
    id matrix = (id)kCVImageBufferYCbCrMatrixKey;
    known[matrix] = known[matrix] ?: tags[matrix];
    return known;
}

@implementation SPOfflineRequest
- (instancetype)init {
    if ((self = [super init])) _slowdown = 1;
    return self;
}

- (id)copyWithZone:(NSZone *)zone {
    SPOfflineRequest *copy = [[SPOfflineRequest allocWithZone:zone] init];
    copy.sourceURL = _sourceURL;
    copy.destinationURL = _destinationURL;
    copy.upscale = _upscale;
    copy.rate = _rate;
    copy.slowdown = _slowdown;
    copy.startTime = _startTime;
    copy.duration = _duration;
    copy.keepsProgress = _keepsProgress;
    copy.sourceFingerprint = _sourceFingerprint;
    copy.additionalBytes = _additionalBytes;
    copy.cleanup = _cleanup;
    copy.animation = _animation;
    copy.codec = _codec;
    copy.bitrate = _bitrate;
    copy.sharpness = _sharpness;
    copy.replaceableFile = _replaceableFile;
    copy.reservedSibling = _reservedSibling;
    copy.loadPercent = _loadPercent;
    copy.threads = _threads;
    copy.pauseOnBattery = _pauseOnBattery;
    copy.pauseWhenHot = _pauseWhenHot;
    copy.pauseChanged = _pauseChanged;
    return copy;
}
@end

// Some AVC tracks omit the container field count even for MBAFF video.
// Read frame_mbs_only_flag from the sequence parameter set (H.264 7.3.2.1.1).
static bool fieldCodedAVC(CMFormatDescriptionRef format) {
    const uint8_t *sps = nullptr;
    size_t length = 0;
    if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, 0, &sps, &length, nullptr, nullptr) ||
        length < 5 || (sps[0] & 31) != 7) return false;
    std::vector<uint8_t> rbsp;
    for (size_t i = 1; i < length; ++i) {
        if (i >= 3 && sps[i] == 3 && !sps[i-1] && !sps[i-2]) continue;
        rbsp.push_back(sps[i]);
    }
    size_t pos = 24; // profile, constraints, level
    bool valid = true;
    auto bit = [&]() -> unsigned {
        if (pos >= rbsp.size() * 8) { valid = false; return 0; }
        size_t index = pos++;
        return (rbsp[index/8] >> (7-index%8)) & 1;
    };
    auto ue = [&]() {
        unsigned zeros = 0, value = 1;
        while (valid && !bit()) {
            if (++zeros > 30) { valid = false; return 0u; }
        }
        for (unsigned i = 0; i < zeros; ++i) value = value * 2 + bit();
        return value - 1;
    };
    ue(); // seq_parameter_set_id
    switch (rbsp.front()) {
        case 44: case 83: case 86: case 100: case 110: case 118: case 122:
        case 128: case 134: case 135: case 138: case 139: case 244: {
            unsigned chroma = ue();
            if (chroma == 3) bit();
            ue(); ue(); bit();
            if (bit()) {
                for (int i = 0; i < (chroma == 3 ? 12 : 8); ++i) {
                    if (!bit()) continue;
                    int scale = 8;
                    for (int j = 0; j < (i < 6 ? 16 : 64) && scale; ++j) {
                        int code = int(ue());
                        scale = (scale + (code % 2 ? code/2 + 1 : -code/2)) & 255;
                    }
                }
            }
            break;
        }
    }
    ue(); // log2_max_frame_num_minus4
    unsigned order = ue();
    if (order == 0) ue();
    if (order == 1) {
        bit(); ue(); ue();
        unsigned cycle = ue();
        if (cycle > 255) return false;
        for (unsigned i = 0; i < cycle; ++i) ue();
    }
    ue(); bit(); ue(); ue(); // references, gaps, picture width and height
    return !bit() && valid;
}

@implementation SPOfflineTrack
- (BOOL)isKeptInCodec:(SPOfflineCodec)codec {
    if (_handling != SPOfflineTrackHandlingUnsupported) return YES;
    auto format = (__bridge CMFormatDescriptionRef)_assetTrack.formatDescriptions.firstObject;
    return codec == SPOfflineCodecProRes422HQ && format && sp::offline::containerAccepts(AVFileTypeQuickTimeMovie, format, _assetTrack.mediaType);
}
@end

@implementation SPOfflineMediaInfo
+ (void)inspectURL:(NSURL *)url completion:(void (^)(SPOfflineMediaInfo *, NSError *))completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error = nil;
        SPOfflineMediaInfo *info = [[self alloc] initWithURL:url error:&error];
        dispatch_async(dispatch_get_main_queue(), ^{ completion(info, error); });
    });
}

- (BOOL)supportsRate:(SPOfflineRate)rate slowdown:(NSInteger)slowdown {
    return supportsRate(_nominalFrameRate, rate, slowdown);
}

- (double)outputFrameRateForRate:(SPOfflineRate)rate slowdown:(NSInteger)slowdown {
    return outputFPS(_nominalFrameRate, rate);
}

- (BOOL)reachesUpscale:(SPOfflineUpscale)upscale {
    return CGSizeEqualToSize(target(_displaySize, upscale), CGSizeZero);
}

- (CGSize)outputSizeForUpscale:(SPOfflineUpscale)upscale {
    if (planError(_aperture.size, _displaySize, upscale, true)) return CGSizeZero;
    return target(_displaySize, upscale);
}

- (BOOL)hdr { return ![_dynamicRange isEqual:@"sdr"]; }

- (BOOL)dropsDynamicMetadataInCodec:(SPOfflineCodec)codec {
    return (_dolbyVision.length || _hdr10Plus) && (codec != SPOfflineCodecHEVC10 || self.joined);
}

- (BOOL)dropsDynamicMetadata { return [self dropsDynamicMetadataInCodec:SPOfflineCodecHEVC10]; }

- (BOOL)hasHEV1Video { return [_tracks.firstObject.codec isEqualToString:@"hev1"]; }

- (BOOL)joined {
    NSUInteger parts = 0;
    for (AVAssetTrackSegment *segment in _video.segments) parts += !segment.empty;
    return parts > 1;
}

- (NSError *)checkSource {
    auto url = _matroskaURL ?: _asset.URL;
    return [_sourceIdentity isEqual:sourceRecord(url)] ? nil : failure(SPOfflineErrorSourceChanged, @"Source movie changed");
}

- (instancetype)initWithURL:(NSURL *)url error:(NSError **)error {
    if (!(self = [super init])) return nil;
    if (!url.isFileURL) {
        *error = failure(SPOfflineErrorUnreadable, @"Expected a local movie");
        return nil;
    }
    _dynamicRange = @"sdr";
    _dolbyVision = @"";
    _sourceIdentity = sourceRecord(url);
    if ([@[@"mkv", @"webm"] containsObject:url.pathExtension.lowercaseString]) {
        *error = inspectMatroska(self, url);
        return *error ? nil : self;
    }
    _asset = [AVURLAsset URLAssetWithURL:url options:@{AVURLAssetPreferPreciseDurationAndTimingKey:@YES}];
    if (_asset.hasProtectedContent) {
        *error = failure(SPOfflineErrorProtected, @"Protected movie");
        return nil;
    }
    NSMutableArray *audio = [NSMutableArray array], *subtitles = [NSMutableArray array];
    for (AVAssetTrack *track in _asset.tracks) {
        if ([track.mediaType isEqual:AVMediaTypeVideo] && (!_video || (!_video.enabled && track.enabled))) _video = track;
        if ([track.mediaType isEqual:AVMediaTypeSubtitle] || [track.mediaType isEqual:AVMediaTypeClosedCaption] ||
            [track.mediaType isEqual:AVMediaTypeText]) [subtitles addObject:track];
        if ([track.mediaType isEqual:AVMediaTypeAudio]) [audio addObject:track];
    }
    _audio = audio;
    _subtitles = subtitles;
    _hasAudio = audio.count > 0;
    _duration = CMTimeGetSeconds(_asset.duration);
    _nominalFrameRate = _video.nominalFrameRate;
    NSArray *formats = _video.formatDescriptions;
    if (!formats.count || !std::isfinite(_duration) || _duration <= 0 || !_asset.readable) {
        *error = failure(SPOfflineErrorUnreadable, @"Cannot read video track");
        return nil;
    }
    bool hdr = false, dolby = false, probe = false, named = false;
    NSDictionary *previous = nil;
    for (id item in formats) {
        CMFormatDescriptionRef desc = (__bridge CMFormatDescriptionRef)item;
        NSDictionary *ext = (__bridge NSDictionary *)CMFormatDescriptionGetExtensions(desc);
        NSDictionary *atoms = ext[(id)kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms];
        OSType codec = CMFormatDescriptionGetMediaSubType(desc);
        NSString *tf = ext[(id)kCVImageBufferTransferFunctionKey];
        dolby |= codec == kCMVideoCodecType_DolbyVisionHEVC || codec == 'dvhe' || codec == 'dva1' || codec == 'dvav' ||
            atoms[@"dvcC"] || atoms[@"dvvC"] || atoms[@"dvwC"];
        id primaries = ext[(id)kCVImageBufferColorPrimariesKey], matrix = ext[(id)kCVImageBufferYCbCrMatrixKey];
        named |= tf || (primaries && ![primaries isEqual:(id)kCVImageBufferColorPrimaries_ITU_R_2020]) ||
            (matrix && ![matrix isEqual:(id)kCVImageBufferYCbCrMatrix_ITU_R_2020]);
        hdr |= [tf isEqual:(id)kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ] ||
            [tf isEqual:(id)kCVImageBufferTransferFunction_ITU_R_2100_HLG] ||
            [_video hasMediaCharacteristic:AVMediaCharacteristicContainsHDRVideo];
        if ([tf isEqual:(id)kCVImageBufferTransferFunction_Linear]) {
            *error = failure(SPOfflineErrorLinearHDR, @"Linear HDR cannot be exported");
            return nil;
        }
        probe |= codec == kCMVideoCodecType_HEVC || codec == 'hev1' || codec == 'av01' || codec == 'vp09' ||
            codec == 'apch' || codec == 'apcn' || codec == 'apcs' || codec == 'apco' || codec == 'ap4h' || codec == 'ap4x';
        BOOL interlaced = [ext[(id)kCVImageBufferFieldCountKey] intValue] > 1 || ext[(id)kCVImageBufferFieldDetailKey] ||
            (codec == kCMVideoCodecType_H264 && fieldCodedAVC(desc));
        NSInteger code = mediaError(false, false, interlaced);
        if (code) {
            *error = failure(code, @"Interlaced video");
            return nil;
        }
        CMVideoDimensions dimensions = CMVideoFormatDescriptionGetDimensions(desc);
        CGSize coded = CGSizeMake(dimensions.width, dimensions.height);
        if (coded.width <= 0 || coded.height <= 0 || coded.width > 8192 || coded.height > 4320 ||
            (_coded.width && !CGSizeEqualToSize(_coded, coded))) {
            *error = failure(SPOfflineErrorUnsupportedSize, @"Unsupported or changing frame size");
            return nil;
        }
        CGRect aperture = CMVideoFormatDescriptionGetCleanAperture(desc, true);
        if (!validAperture(coded, aperture) || (_coded.width && !CGRectEqualToRect(aperture, _aperture))) {
            *error = failure(SPOfflineErrorUnsupportedSize, @"Unsupported or changing clean aperture");
            return nil;
        }
        _coded = coded;
        _aperture = aperture;
        if (!CGSizeEqualToSize(aperture.size, coded)) {
            _crop = ext[(id)kCVImageBufferCleanApertureKey];
            if (!_crop) {
                *error = failure(SPOfflineErrorUnsupportedSize, @"Missing clean aperture metadata");
                return nil;
            }
        }
        CGSize square = CMVideoFormatDescriptionGetPresentationDimensions(desc, true, true);
        CGAffineTransform t = _video.preferredTransform;
        _rotated = std::abs(t.b) > std::abs(t.a);
        _displaySize = _rotated ? CGSizeMake(square.height, square.width) : square;
        // Untagged SD uses 601, HD uses 709. Explicit source tags take precedence.
        BOOL sd = aperture.size.height <= 576;
        NSDictionary *known = knownColors(ext);
        _colors = @{
            (id)kCVImageBufferColorPrimariesKey:known[(id)kCVImageBufferColorPrimariesKey] ?:
                (sd ? AVVideoColorPrimaries_SMPTE_C : AVVideoColorPrimaries_ITU_R_709_2),
            (id)kCVImageBufferTransferFunctionKey:known[(id)kCVImageBufferTransferFunctionKey] ?: AVVideoTransferFunction_ITU_R_709_2,
            (id)kCVImageBufferYCbCrMatrixKey:known[(id)kCVImageBufferYCbCrMatrixKey] ?:
                (sd ? AVVideoYCbCrMatrix_ITU_R_601_4 : AVVideoYCbCrMatrix_ITU_R_709_2)
        };
        // The system takes an undescribed movie for HD above 640x480.
        bool described = sd, completed = false;
        for (id key in _colors) {
            described |= ext[key] != nil;
            completed |= ![ext[key] isEqual:_colors[key]];
        }
        _overridesColors |= described && completed;
        if ((hdr || dolby) && previous && ![previous isEqual:_colors]) {
            *error = failure(SPOfflineErrorHDRMetadata, @"Changing HDR color description");
            return nil;
        }
        _mixesColors |= previous && ![previous isEqual:_colors];
        previous = _colors;
    }
    _transform = _video.preferredTransform;
    _movieEnd = _asset.duration;
    _videoEnd = CMTimeRangeGetEnd(_video.timeRange);
    _timeScale = _video.naturalTimeScale;
    NSMutableArray *tracks = [NSMutableArray arrayWithObject:assetTrackInfo(_video)];
    for (AVAssetTrack *track in [audio arrayByAddingObjectsFromArray:subtitles])
        [tracks addObject:assetTrackInfo(track)];
    _tracks = tracks;
    if (probe || hdr || dolby) {
        *error = inspectHDR(self, hdr, dolby);
        // Only the first picture was looked at. Another part that names other colors may not be PQ.
        if (!*error && _assumesPQ && formats.count > 1 && named)
            *error = failure(SPOfflineErrorHDRMetadata, @"Changing HDR color description");
        if (*error) return nil;
    }
    return self;
}
@end
