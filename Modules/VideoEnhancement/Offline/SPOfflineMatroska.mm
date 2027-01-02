#import "SPOfflinePackets.hpp"
#import "SPOfflineDynamic.hpp"
extern "C" {
#include <libswscale/swscale.h>
}
#import "../../MediaCore/Bridge/SPVideoColorMetadata.hpp"
#import "../../MediaCore/Core/SPVideoOrientation.hpp"

using namespace sp::offline;

static NSString *tag(AVStream *stream, const char *key) {
    auto entry = av_dict_get(stream->metadata, key, nullptr, 0);
    return entry ? @(entry->value) : nil;
}

static const AVPacketSideData *side(AVCodecParameters *par, AVPacketSideDataType type) {
    return av_packet_side_data_get(par->coded_side_data, par->nb_coded_side_data, type);
}

// Walk top-level EBML elements only. An all-ones size denotes an unknown length.
static bool truncatedSegment(AVIOContext *io, int64_t length) {
    if (avio_seek(io, 0, SEEK_SET) < 0) return false;
    while (avio_tell(io) < length) {
        unsigned id = avio_r8(io);
        if (id < 16) return false;
        int extra = __builtin_clz(id) - 24;
        while (extra--) id = (id << 8) | avio_r8(io);
        unsigned first = avio_r8(io);
        if (!first) return false;
        int width = __builtin_clz(first) - 23;
        int64_t size = first & (255 >> width);
        for (int i = 1; i < width; ++i) size = (size << 8) | avio_r8(io);
        if (size == (1LL << (7 * width)) - 1) return false;
        if (id == 0x18538067) return size > length - avio_tell(io);
        if (avio_skip(io, size) < 0) return false;
    }
    return false;
}

static CMTime gridOrigin(Packets &header, AVStream *video, CMTime period) {
    auto base = video->time_base;
    if (base.num != 1 || base.den != 1000 || !CMTIME_IS_NUMERIC(period)) return kCMTimeInvalid;
    std::vector<int64_t> pts;
    NSError *error = nil;
    bool stoppedAtKey = false;
    // Bound the probe even when video packets are sparse. Stop at a closed GOP when possible.
    for (int i = 0; i < 2048 && pts.size() < 256; ++i) {
        auto packet = header.next(error);
        if (!packet) break;
        if (packet->stream_index != video->index) continue;
        if (pts.size() >= 128 && (packet->flags & AV_PKT_FLAG_KEY)) {
            stoppedAtKey = true;
            break;
        }
        pts.push_back(packet->pts);
    }
    if (error || pts.empty()) return kCMTimeInvalid;
    std::sort(pts.begin(), pts.end());
    // A packet limit can split a run of reordered B frames.
    if (!stoppedAtKey && pts.size() > 16) pts.resize(pts.size() - 16);
    for (size_t i = 0; i < pts.size(); ++i)
        if (pts[i] - pts[0] != av_rescale(i, 1000 * period.value, period.timescale)) return kCMTimeInvalid;
    return timestamp(pts[0], base);
}

static CMTime subtitleEnd(SPOfflineMediaInfo *info, std::atomic_bool *cancelled) {
    Packets packets;
    CMTime end = kCMTimeZero;
    if (!packets.open(info.matroskaURL, cancelled)) return end;
    for (SPOfflineTrack *track in info.tracks)
        if (![track.type isEqual:@"subtitle"]) packets.file->streams[track.index]->discard = AVDISCARD_ALL;
    NSError *error = nil;
    while (auto packet = packets.next(error))
        end = CMTimeMaximum(end, timestamp(packet->pts + packet->duration, packets.file->streams[packet->stream_index]->time_base));
    return end;
}

NSError *sp::offline::inspectMatroska(SPOfflineMediaInfo *info, NSURL *url) {
    Packets header;
    // Matroska declares tracks and DefaultDuration before the first cluster.
    if (!header.open(url) || header.file->duration <= 0)
        return failure(SPOfflineErrorUnreadable, @"Missing movie header or duration");
    auto file = header.file;
    AVStream *video = nullptr;
    NSMutableArray *tracks = [NSMutableArray array];
    for (unsigned i = 0; i < file->nb_streams; ++i) {
        auto stream = file->streams[i];
        auto par = stream->codecpar;
        if (tag(stream, "enc_key_id") || side(par, AV_PKT_DATA_ENCRYPTION_INIT_INFO))
            return failure(SPOfflineErrorProtected, @"Protected movie");
        SPOfflineTrack *track = [SPOfflineTrack new];
        track.index = i;
        track.language = tag(stream, "language") ?: @"und";
        track.title = tag(stream, "title") ?: @"";
        track.defaultTrack = stream->disposition & AV_DISPOSITION_DEFAULT;
        track.codec = @(avcodec_get_name(par->codec_id));
        if (par->codec_type == AVMEDIA_TYPE_VIDEO && !(stream->disposition & AV_DISPOSITION_ATTACHED_PIC)) {
            if (video && ((video->disposition & AV_DISPOSITION_DEFAULT) || !track.defaultTrack)) continue;
            if (video) [tracks removeObjectAtIndex:0];
            video = stream;
            track.type = @"video";
            track.handling = SPOfflineTrackHandlingTranscode;
            [tracks insertObject:track atIndex:0];
        } else if (par->codec_type == AVMEDIA_TYPE_AUDIO) {
            info.hasAudio = YES;
            track.type = @"audio";
            track.handling = audioHandling(par);
            info.audioRate += par->bit_rate > 0 ? par->bit_rate : 128000 * par->ch_layout.nb_channels;
            [tracks addObject:track];
        } else if (par->codec_type == AVMEDIA_TYPE_SUBTITLE) {
            track.type = @"subtitle";
            switch (par->codec_id) {
                case AV_CODEC_ID_ASS: case AV_CODEC_ID_SSA:
                    track.sidecarExtension = @"ass";
                    [[fallthrough]];
                case AV_CODEC_ID_SUBRIP: case AV_CODEC_ID_TEXT: case AV_CODEC_ID_WEBVTT:
                    track.handling = SPOfflineTrackHandlingTranscode;
                    break;
                case AV_CODEC_ID_HDMV_PGS_SUBTITLE: case AV_CODEC_ID_DVD_SUBTITLE:
                    track.handling = SPOfflineTrackHandlingSidecar;
                    track.sidecarExtension = @"mks";
                    break;
                default: track.handling = SPOfflineTrackHandlingUnsupported;
            }
            [tracks addObject:track];
        }
    }
    if (!video) return failure(SPOfflineErrorUnreadable, @"Missing video track");
    auto par = video->codecpar;
    switch (par->codec_id) {
        case AV_CODEC_ID_H264: case AV_CODEC_ID_HEVC: case AV_CODEC_ID_VP9: case AV_CODEC_ID_AV1: case AV_CODEC_ID_PRORES: break;
        default: return failure(SPOfflineErrorUnreadable, @"Unsupported video codec");
    }
    if (par->color_trc == AVCOL_TRC_LINEAR)
        return failure(SPOfflineErrorLinearHDR, @"Linear HDR cannot be exported");
    if (par->field_order != AV_FIELD_UNKNOWN && par->field_order != AV_FIELD_PROGRESSIVE)
        return failure(SPOfflineErrorInterlaced, @"Interlaced video");

    CGSize coded = CGSizeMake(par->width, par->height);
    CGRect rect = {CGPointZero, coded};
    if (auto crop = side(par, AV_PKT_DATA_FRAME_CROPPING); crop && crop->size >= 16) {
        double top = AV_RL32(crop->data), bottom = AV_RL32(crop->data + 4);
        double left = AV_RL32(crop->data + 8), right = AV_RL32(crop->data + 12);
        rect = CGRectMake(left, top, coded.width-left-right, coded.height-top-bottom);
        info.crop = @{(id)kCVImageBufferCleanApertureWidthKey:@(rect.size.width),
                      (id)kCVImageBufferCleanApertureHeightKey:@(rect.size.height),
                      (id)kCVImageBufferCleanApertureHorizontalOffsetKey:@((left-right)/2),
                      (id)kCVImageBufferCleanApertureVerticalOffsetKey:@((bottom-top)/2)};
    }
    if (coded.width > 8192 || coded.height > 4320 || !validAperture(coded, rect))
        return failure(SPOfflineErrorUnsupportedSize, @"Unsupported video size or aperture");
    info.coded = coded;
    info.aperture = rect;
    sp::VideoOrientation orientation;
    if (auto matrix = side(par, AV_PKT_DATA_DISPLAYMATRIX))
        orientation = sp::videoOrientationFromDisplayMatrixData(matrix->data, matrix->size);
    int m[4];
    sp::videoOrientationMatrix(orientation, m);
    info.transform = CGAffineTransformMake(m[0], -m[2], -m[1], m[3], 0, 0);
    info.rotated = orientation.swapsAxes();
    auto sar = av_guess_sample_aspect_ratio(file, video, nullptr);
    CGSize square = rect.size;
    if (sar.num > 0 && sar.den > 0) square.width *= av_q2d(sar);
    info.displaySize = info.rotated ? CGSizeMake(square.height, square.width) : square;
    BOOL sd = rect.size.height <= 576;
    info.colors = @{
        (id)kCVImageBufferColorPrimariesKey:(__bridge id)sp::spCVColorPrimaries(par->color_primaries) ?:
            (sd ? AVVideoColorPrimaries_SMPTE_C : AVVideoColorPrimaries_ITU_R_709_2),
        (id)kCVImageBufferTransferFunctionKey:(__bridge id)sp::spCVTransferFunction(par->color_trc) ?: AVVideoTransferFunction_ITU_R_709_2,
        (id)kCVImageBufferYCbCrMatrixKey:(__bridge id)sp::spCVYCbCrMatrix(par->color_space) ?:
            (sd ? AVVideoYCbCrMatrix_ITU_R_601_4 : AVVideoYCbCrMatrix_ITU_R_709_2)
    };
    auto fps = video->avg_frame_rate.num ? video->avg_frame_rate : video->r_frame_rate;
    if (fps.num > 0 && fps.den > 0) {
        info.nominalFrameRate = av_q2d(fps);
        info.frameDuration = CMTimeMake(fps.den, fps.num);
    }
    info.timeScale = 600000;
    info.movieEnd = info.videoEnd = CMTimeMake(file->duration, AV_TIME_BASE);
    info.duration = CMTimeGetSeconds(info.movieEnd);
    int64_t length = avio_size(file->pb);
    info.videoRate = par->bit_rate > 0 ? par->bit_rate : 8.0 * length / info.duration;
    info.firstPTS = gridOrigin(header, video, info.frameDuration);
    info.truncatedSegment = truncatedSegment(file->pb, length);
    info.matroskaURL = url;
    info.tracks = tracks;
    bool hdr = sp::spRendererTransferForAVTrc(par->color_trc).hdr;
    bool dolby = side(par, AV_PKT_DATA_DOVI_CONF);
    if (par->codec_id == AV_CODEC_ID_H264 && !dolby)
        return hdr ? failure(SPOfflineErrorHDR, @"Unsupported HDR codec") : nil;
    return inspectHDR(info, hdr, dolby);
}

static CFStringRef chromaLocation(AVChromaLocation location) {
    switch (location) {
        case AVCHROMA_LOC_LEFT: return kCVImageBufferChromaLocation_Left;
        case AVCHROMA_LOC_CENTER: return kCVImageBufferChromaLocation_Center;
        case AVCHROMA_LOC_TOPLEFT: return kCVImageBufferChromaLocation_TopLeft;
        case AVCHROMA_LOC_TOP: return kCVImageBufferChromaLocation_Top;
        case AVCHROMA_LOC_BOTTOMLEFT: return kCVImageBufferChromaLocation_BottomLeft;
        case AVCHROMA_LOC_BOTTOM: return kCVImageBufferChromaLocation_Bottom;
        default: return nullptr;
    }
}

@implementation SPOfflineMatroska {
    Packets _video;
    AVCodecContext *_decoder;
    AVFrame *_frame, *_preceding;
    Frame _pending;
    NSData *_lastRPU;
    std::shared_ptr<const DynamicMetadata> _precedingMetadata;
    SPOfflineP5 *_p5;
    CMTime _lastEnd, _nextGridPTS;
    BOOL _regularTail;
    SwsContext *_scale;
    CVPixelBufferPoolRef _pool;
    SPOfflineMediaInfo *_info;
    CMTimeRange _range;
    BOOL _draining;
}

- (NSError *)open:(SPOfflineMediaInfo *)info range:(CMTimeRange)range attributes:(NSDictionary *)attributes
        cancelled:(std::atomic_bool *)cancelled {
    _info = info;
    _range = range;
    _lastEnd = kCMTimeZero;
    _regularVideoEnd = _nextGridPTS = kCMTimeInvalid;
    _regularTail = NO;
    if (info.truncatedSegment) return failure(SPOfflineErrorIncompleteSource, @"Incomplete source movie");
    if (NSError *changed = [info checkSource]) return changed;
    // MP4 and MOV seek by decode time. That can end at a keyframe shown after the wanted picture, which the
    // decoder then leaves out. A second earlier there is always one before it.
    CMTime from = info.matroskaURL ? range.start : CMTimeSubtract(range.start, CMTimeMake(1, 1));
    if (!_video.open(info.matroskaURL ?: info.asset.URL, cancelled, info.matroskaURL ? "matroska" : "mov") ||
        !_video.select(info.tracks.firstObject.index, from, true))
        return failure(SPOfflineErrorUnreadable, @"Cannot seek video");
    auto stream = _video.stream;
    auto par = stream->codecpar;
    _decoder = videoDecoder(stream, 0);
    if (!_decoder) return failure(info.hdr ? SPOfflineErrorHDRBitDepth : SPOfflineErrorUnreadable, @"Cannot open video decoder");
    _lastRPU = info.firstRPU;
    if ([info.dolbyVision isEqual:@"5"]) {
        _p5 = [SPOfflineP5 new];
        if (!_p5) return failure(SPOfflineErrorProcessing, @"Cannot prepare Dolby Vision conversion");
    }
    _frame = av_frame_alloc();
    _preceding = av_frame_alloc();
    NSMutableDictionary *pixel = [attributes mutableCopy];
    pixel[(id)kCVPixelBufferWidthKey] = @(par->width);
    pixel[(id)kCVPixelBufferHeightKey] = @(par->height);
    pixel[(id)kCVPixelBufferPixelFormatTypeKey] = @(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange);
    if (_p5) pixel[(id)kCVPixelBufferIOSurfacePropertiesKey] = @{};
    if (CVPixelBufferPoolCreate(nullptr, nullptr, (__bridge CFDictionaryRef)pixel, &_pool))
        return failure(SPOfflineErrorProcessing, @"Cannot create video buffer pool");
    return nil;
}

- (id)convert:(AVFrame *)frame rpu:(NSData *)rpu {
    int w = frame->width, h = frame->height;
    _scale = sws_getCachedContext(_scale, w, h, (AVPixelFormat)frame->format, w, h, AV_PIX_FMT_P010LE,
                                  SWS_BILINEAR, nullptr, nullptr, nullptr);
    if (!_scale) return nil;
    auto par = _video.stream->codecpar;
    bool full = (par->color_range == AVCOL_RANGE_UNSPECIFIED ? frame->color_range : par->color_range) == AVCOL_RANGE_JPEG;
    const int *matrix = sws_getCoefficients(_info.hdr ? SWS_CS_BT2020 : SWS_CS_DEFAULT);
    // The planar 10-bit to P010 fast path ignores a range change. Request a
    // same-range conversion and map full-range HDR explicitly after packing.
    if (_p5) full = true;
    bool mapRange = full && _info.hdr;
    if (sws_setColorspaceDetails(_scale, matrix, full, matrix, mapRange, 0, 1 << 16, 1 << 16) < 0) return nil;
    CVPixelBufferRef buffer = nullptr;
    if (CVPixelBufferPoolCreatePixelBuffer(nullptr, _pool, &buffer)) return nil;
    id result = CFBridgingRelease(buffer);
    if (CVPixelBufferLockBaseAddress(buffer, 0)) return nil;
    uint8_t *planes[4] = {};
    int stride[4] = {};
    for (int i = 0; i < 2; ++i) {
        planes[i] = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(buffer, i);
        stride[i] = (int)CVPixelBufferGetBytesPerRowOfPlane(buffer, i);
    }
    int lines = sws_scale(_scale, frame->data, frame->linesize, 0, h, planes, stride);
    if (mapRange && !_p5 && lines == h) {
        for (int i = 0; i < 2; ++i) {
            int center = i ? 512 : 0, span = i ? 896 : 876;
            for (int y = 0; y < (h >> i); ++y) {
                auto row = (uint16_t *)(planes[i] + y * stride[i]);
                for (int x = 0; x < w; ++x) {
                    int delta = ((row[x] >> 6) - center) * span;
                    row[x] = ((i ? 512 : 64) + (delta + (delta < 0 ? -511 : 511)) / 1023) << 6;
                }
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    if (lines != h) return nil;
    if (_p5) {
        CVPixelBufferRef converted = nullptr;
        if (CVPixelBufferPoolCreatePixelBuffer(nullptr, _pool, &converted)) return nil;
        id output = CFBridgingRelease(converted);
        if (![_p5 convert:buffer into:converted rpu:rpu]) return nil;
        result = output;
        buffer = converted;
    }
    CVBufferSetAttachments(buffer, (__bridge CFDictionaryRef)_info.colors, kCVAttachmentMode_ShouldPropagate);
    auto location = _p5 ? kCVImageBufferChromaLocation_Center : chromaLocation(par->chroma_location == AVCHROMA_LOC_UNSPECIFIED ?
                                   frame->chroma_location : par->chroma_location);
    if (location) {
        CVBufferSetAttachment(buffer, kCVImageBufferChromaLocationTopFieldKey, location, kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(buffer, kCVImageBufferChromaLocationBottomFieldKey, location, kCVAttachmentMode_ShouldPropagate);
    }
    return result;
}

- (Frame)nextFrame:(NSError **)error {
    if (_pending.pixels) return std::exchange(_pending, Frame{});
    auto leading = [&]() -> Frame {
        if (!_preceding->data[0]) return {};
        auto metadata = std::move(_precedingMetadata);
        id pixels = [self convert:_preceding rpu:metadata ? metadata->rpu : nil];
        av_frame_unref(_preceding);
        if (!pixels) *error = failure(SPOfflineErrorProcessing, @"Cannot convert video range");
        return {pixels, _range.start, metadata};
    };
    while (!_video.cancelled->load()) {
        int status = avcodec_receive_frame(_decoder, _frame);
        if (status == AVERROR_EOF) {
            CMTime observed = CMTimeMaximum(_lastEnd, _video.otherEnd);
            auto missing = [&] { return CMTimeCompare(CMTimeSubtract(_info.videoEnd, observed), CMTimeMake(2, 1)) > 0; };
            // A subtitle from before the seek may outlast everything read since.
            if (_info.matroskaURL && missing() && _range.start.value > 0) observed = CMTimeMaximum(observed, subtitleEnd(_info, _video.cancelled));
            if (missing() && !_video.cancelled->load()) {
                *error = failure(SPOfflineErrorIncompleteSource, @"Incomplete source movie");
                return {};
            }
            // An AAC track can extend the container a few milliseconds past
            // the last picture. PTS and frame duration each round to milliseconds.
            // Keep deliberate holds, longer gaps and variable timing unchanged.
            if (_info.matroskaURL && _regularTail) {
                CMTime extra = CMTimeSubtract(_info.movieEnd, _nextGridPTS);
                CMTime mismatch = CMTimeAbsoluteValue(CMTimeSubtract(_lastEnd, _nextGridPTS));
                if (extra.value > 0 && CMTimeCompare(extra, _info.frameDuration) < 0 &&
                    CMTimeCompare(mismatch, CMTimeMake(2, 1000)) <= 0)
                    _regularVideoEnd = _nextGridPTS;
            }
            return leading();
        }
        if (status == AVERROR(EAGAIN) && !_draining) {
            NSError *readError = nil;
            auto pkt = _video.next(readError);
            if (readError) { *error = readError; return {}; }
            _draining = !pkt;
            if (avcodec_send_packet(_decoder, pkt) >= 0) continue;
        }
        if (status < 0 || _frame->best_effort_timestamp == AV_NOPTS_VALUE) {
            *error = failure(SPOfflineErrorUnreadable, @"Video decode failed");
            return {};
        }
        if (_frame->width != _info.coded.width || _frame->height != _info.coded.height) {
            *error = failure(SPOfflineErrorUnsupportedSize, @"Changing video size");
            return {};
        }
        if ((*error = checkHDRFrame(_info, _video.stream->codecpar, _frame, false))) return {};
        if (_frame->flags & AV_FRAME_FLAG_INTERLACED) {
            *error = failure(SPOfflineErrorInterlaced, @"Interlaced video");
            return {};
        }
        if (_lastRPU) _lastRPU = frameRPU(_frame) ?: _lastRPU;
        CMTime pts = timestamp(_frame->best_effort_timestamp, _video.stream->time_base);
        CMTime period = _info.frameDuration;
        CMTime duration = _frame->duration > 0 ? timestamp(_frame->duration, _video.stream->time_base) : period;
        _lastEnd = CMTimeMaximum(_lastEnd, CMTIME_IS_NUMERIC(duration) ? CMTimeAdd(pts, duration) : pts);
        if (CMTIME_IS_NUMERIC(period) && CMTIME_IS_NUMERIC(_info.firstPTS)) {
            int64_t n = llround(CMTimeGetSeconds(CMTimeSubtract(pts, _info.firstPTS)) / CMTimeGetSeconds(period));
            CMTime grid = CMTimeAdd(_info.firstPTS, CMTimeMake(n * period.value, period.timescale));
            // Check the final adjacent pictures, not the whole decoding
            // history: a resumed job may start after an earlier timing gap.
            if (CMTimeCompare(CMTimeAbsoluteValue(CMTimeSubtract(pts, grid)), CMTimeMake(1, 1000)) <= 0) {
                pts = grid;
                _regularTail = CMTIME_IS_NUMERIC(_nextGridPTS) && CMTimeCompare(pts, _nextGridPTS) == 0;
                _nextGridPTS = CMTimeAdd(pts, period);
            } else {
                _regularTail = NO;
                _nextGridPTS = kCMTimeInvalid;
            }
        }
        NSData *sei = hdr10PlusSEI(_frame);
        if (!sei && av_frame_get_side_data(_frame, AV_FRAME_DATA_DYNAMIC_HDR_PLUS)) {
            *error = failure(SPOfflineErrorHDRMetadata, @"Cannot serialize HDR10+ metadata");
            return {};
        }
        std::shared_ptr<const DynamicMetadata> metadata;
        if (_lastRPU || sei) metadata = std::make_shared<DynamicMetadata>(_lastRPU, sei);
        int order = CMTimeCompare(pts, _range.start);
        if (order < 0) {
            av_frame_unref(_preceding);
            av_frame_move_ref(_preceding, _frame);
            _precedingMetadata = metadata;
            [_p5 skip:_lastRPU];
            continue;
        }
        if (order == 0) av_frame_unref(_preceding);
        if (CMTimeCompare(pts, CMTimeRangeGetEnd(_range)) >= 0) return leading();
        Frame first = leading();
        if (*error) return {};
        id converted = [self convert:_frame rpu:_lastRPU];
        if (!converted) {
            *error = failure(SPOfflineErrorProcessing, @"Cannot convert video range");
            return {};
        }
        if (first.pixels) {
            _pending = {converted, pts, metadata};
            return first;
        }
        return {converted, pts, metadata};
    }
    return {};
}

- (void)dealloc {
    if (_pool) CFRelease(_pool);
    sws_freeContext(_scale);
    av_frame_free(&_preceding);
    av_frame_free(&_frame);
    avcodec_free_context(&_decoder);
}
@end
