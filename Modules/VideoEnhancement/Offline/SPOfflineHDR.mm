#import "SPOfflinePackets.hpp"
#import "../../MediaCore/Bridge/SPVideoColorMetadata.hpp"
#import "../../MediaCore/Core/SPDoviConfig.hpp"
extern "C" {
#include <libavutil/mastering_display_metadata.h>
#include <libavutil/pixdesc.h>
}

namespace sp::offline {
AVCodecContext *videoDecoder(AVStream *stream, int threads) {
    auto par = stream->codecpar;
    auto codec = par->codec_id == AV_CODEC_ID_AV1 ? avcodec_find_decoder_by_name("libdav1d") :
                                                  avcodec_find_decoder(par->codec_id);
    if (!codec) return nullptr;
    auto decoder = avcodec_alloc_context3(codec);
    if (!decoder) return nullptr;
    decoder->thread_count = threads;
    decoder->pkt_timebase = stream->time_base;
    if (avcodec_parameters_to_context(decoder, par) < 0 || avcodec_open2(decoder, codec, nullptr) < 0)
        avcodec_free_context(&decoder);
    return decoder;
}

// CoreVideo uses the HEVC SEI payload, in G,B,R order and big endian.
static NSData *mastering(const AVMasteringDisplayMetadata &m) {
    if (!m.has_primaries || !m.has_luminance) return nil;
    uint8_t bytes[24];
    int i = 0;
    auto put = [&](AVRational v, int scale, int width) {
        if (v.den <= 0 || v.num < 0) return false;
        int64_t code = av_rescale(v.num, scale, v.den);
        if (code >= (1LL << (8 * width))) return false;
        if (width == 2) AV_WB16(bytes+i, code);
        else AV_WB32(bytes+i, code);
        i += width;
        return true;
    };
    for (int primary : {1, 2, 0})
        for (auto value : m.display_primaries[primary]) if (!put(value, 50000, 2)) return nil;
    for (auto value : m.white_point) if (!put(value, 50000, 2)) return nil;
    if (!put(m.max_luminance, 10000, 4) || !put(m.min_luminance, 10000, 4)) return nil;
    return [NSData dataWithBytes:bytes length:sizeof(bytes)];
}

static NSData *light(const AVContentLightMetadata &m) {
    if (m.MaxCLL > UINT16_MAX || m.MaxFALL > UINT16_MAX) return nil;
    uint8_t bytes[4];
    AV_WB16(bytes, m.MaxCLL);
    AV_WB16(bytes+2, m.MaxFALL);
    return [NSData dataWithBytes:bytes length:sizeof(bytes)];
}

static NSError *metadataError() {
    return failure(SPOfflineErrorHDRMetadata, @"Missing, conflicting or changing HDR color description");
}

static NSError *dolbyError() {
    return failure(SPOfflineErrorDolbyVision, @"Dolby Vision requires an HDR10 (8.1) or HLG (8.4) base layer");
}

static NSError *depthError() {
    return failure(SPOfflineErrorHDRBitDepth, @"Cannot decode a 10-bit HDR picture");
}

// HDR10 is PQ with the mastering display described. A movie can carry that description and name no
// transfer function, and taken for SDR it would lose its HDR. An SDR movie can describe its display too:
// that one is dimmer, or has the BT.709 green, whose y is 0.60. P3 has 0.69 and BT.2020 0.80.
static bool describesPQ(const AVCodecParameters *par, const AVFrame *frame, int primaries, int matrix) {
    auto stream = av_packet_side_data_get(par->coded_side_data, par->nb_coded_side_data, AV_PKT_DATA_MASTERING_DISPLAY_METADATA);
    auto picture = av_frame_get_side_data(frame, AV_FRAME_DATA_MASTERING_DISPLAY_METADATA);
    auto bright = [](const uint8_t *data) {
        auto &display = *(const AVMasteringDisplayMetadata *)data;
        return mastering(display) && av_q2d(display.max_luminance) >= 400 && av_q2d(display.display_primaries[1][1]) > 0.65;
    };
    auto desc = av_pix_fmt_desc_get((AVPixelFormat)frame->format);
    return ((stream && bright(stream->data)) || (picture && bright(picture->data))) && desc && desc->comp[0].depth >= 10 &&
        (primaries == AVCOL_PRI_UNSPECIFIED || primaries == AVCOL_PRI_BT2020) &&
        (matrix == AVCOL_SPC_UNSPECIFIED || matrix == AVCOL_SPC_BT2020_NCL);
}

NSError *checkHDRFrame(SPOfflineMediaInfo *info, const AVCodecParameters *par, AVFrame *frame, bool inspecting) {
    auto dv = sp::doviConfig(par);
    if (!dv && (av_frame_get_side_data(frame, AV_FRAME_DATA_DOVI_RPU_BUFFER) ||
                av_frame_get_side_data(frame, AV_FRAME_DATA_DOVI_METADATA))) return dolbyError();
    auto resolve = [](int stream, int decoded, int unspecified) { return stream == unspecified ? decoded : stream; };
    int transfer = resolve(par->color_trc, frame->color_trc, AVCOL_TRC_UNSPECIFIED);
    int primaries = resolve(par->color_primaries, frame->color_primaries, AVCOL_PRI_UNSPECIFIED);
    int matrix = resolve(par->color_space, frame->colorspace, AVCOL_SPC_UNSPECIFIED);
    int range = resolve(par->color_range, frame->color_range, AVCOL_RANGE_UNSPECIFIED);
    if (dv) {
        int compatibility = dv->dv_bl_signal_compatibility_id;
        sp::doviFillBaseColor(dv->dv_profile, compatibility, primaries, transfer, matrix, range);
        if (transfer != (compatibility == 1 ? AVCOL_TRC_SMPTE2084 : AVCOL_TRC_ARIB_STD_B67)) return dolbyError();
    }
    if (inspecting && !dv && transfer == AVCOL_TRC_UNSPECIFIED) info.assumesPQ = describesPQ(par, frame, primaries, matrix);
    if (info.assumesPQ) {
        if (transfer == AVCOL_TRC_UNSPECIFIED) transfer = AVCOL_TRC_SMPTE2084;
        if (primaries == AVCOL_PRI_UNSPECIFIED) primaries = AVCOL_PRI_BT2020;
        if (matrix == AVCOL_SPC_UNSPECIFIED) matrix = AVCOL_SPC_BT2020_NCL;
    }
    if (transfer == AVCOL_TRC_LINEAR || frame->color_trc == AVCOL_TRC_LINEAR)
        return failure(SPOfflineErrorLinearHDR, @"Linear HDR cannot be exported");
    if (!sp::spRendererTransferForAVTrc(transfer).hdr) {
        if (info.hdr || sp::spRendererTransferForAVTrc(frame->color_trc).hdr) return metadataError();
        return nil;
    }
    if (primaries != AVCOL_PRI_BT2020 || matrix != AVCOL_SPC_BT2020_NCL ||
        (frame->color_trc != AVCOL_TRC_UNSPECIFIED && transfer != frame->color_trc) ||
        (frame->color_primaries != AVCOL_PRI_UNSPECIFIED && primaries != frame->color_primaries) ||
        (frame->colorspace != AVCOL_SPC_UNSPECIFIED && matrix != frame->colorspace)) return metadataError();
    auto desc = av_pix_fmt_desc_get((AVPixelFormat)frame->format);
    if (!desc || desc->nb_components < 3 || (desc->flags & AV_PIX_FMT_FLAG_RGB)) return depthError();
    for (int i = 0; i < 3; ++i) if (desc->comp[i].depth < 10) return depthError();

    bool dynamic = dv || av_frame_get_side_data(frame, AV_FRAME_DATA_DYNAMIC_HDR_PLUS) ||
        av_packet_side_data_get(par->coded_side_data, par->nb_coded_side_data, AV_PKT_DATA_DYNAMIC_HDR10_PLUS);
    id tf = (__bridge id)sp::spCVTransferFunction(transfer);
    NSMutableDictionary *colors = nil;
    if (inspecting) {
        info.dynamicRange = transfer == AVCOL_TRC_SMPTE2084 ? @"hdr10" : @"hlg";
        info.dropsDynamicMetadata = dynamic;
        colors = [@{(id)kCVImageBufferColorPrimariesKey:(id)kCVImageBufferColorPrimaries_ITU_R_2020,
                    (id)kCVImageBufferTransferFunctionKey:tf,
                    (id)kCVImageBufferYCbCrMatrixKey:(id)kCVImageBufferYCbCrMatrix_ITU_R_2020} mutableCopy];
    } else {
        if (!info.hdr || ![info.colors[(id)kCVImageBufferTransferFunctionKey] isEqual:tf]) return metadataError();
        // Some movies start their dynamic metadata late. Keep exporting the base layer and report the loss.
        if (dynamic) info.dropsDynamicMetadata = YES;
        return nil;
    }

    // These describe the whole movie, so the first complete value stands. An incomplete one counts as absent.
    auto keep = [&](id key, AVPacketSideDataType streamType, AVFrameSideDataType frameType, auto pack) {
        if (auto side = av_packet_side_data_get(par->coded_side_data, par->nb_coded_side_data, streamType))
            colors[key] = pack(side->data);
        if (auto side = av_frame_get_side_data(frame, frameType); side && !colors[key]) colors[key] = pack(side->data);
    };
    keep((id)kCVImageBufferMasteringDisplayColorVolumeKey, AV_PKT_DATA_MASTERING_DISPLAY_METADATA,
         AV_FRAME_DATA_MASTERING_DISPLAY_METADATA, [](const uint8_t *p) { return mastering(*(const AVMasteringDisplayMetadata *)p); });
    keep((id)kCVImageBufferContentLightLevelInfoKey, AV_PKT_DATA_CONTENT_LIGHT_LEVEL,
         AV_FRAME_DATA_CONTENT_LIGHT_LEVEL, [](const uint8_t *p) { return light(*(const AVContentLightMetadata *)p); });
    info.colors = colors;
    return nil;
}

// Container tags alone miss in-band HEVC SEI and AV1 metadata OBUs. Decode
// the first picture with the same base-layer decoder used during export.
// A movie not labelled HDR stays ordinary when this decoder can't read it: AVFoundation still might.
NSError *inspectHDR(SPOfflineMediaInfo *info, bool hdr, bool dolby) {
    auto unread = [&](NSError *error) { return hdr || dolby ? error : nil; };
    auto track = info.tracks.firstObject;
    // A failed probe must not leave stream zero selected by default.
    if (!info.matroskaURL) track.index = -1;
    Packets packets;
    if (!packets.open(info.matroskaURL ?: info.asset.URL, nullptr, info.matroskaURL ? "matroska" : "mov"))
        return unread(failure(SPOfflineErrorUnreadable, @"Cannot inspect video stream"));
    if (!info.matroskaURL) {
        for (unsigned i = 0; i < packets.file->nb_streams; ++i)
            if (packets.file->streams[i]->id == info.video.trackID) track.index = i;
    }
    if (!packets.select(track.index, kCMTimeZero)) return unread(failure(SPOfflineErrorUnreadable, @"Missing video stream"));
    auto par = packets.stream->codecpar;
    auto dv = sp::doviConfig(par);
    if (dv || dolby) {
        if (!dv || dv->dv_profile != 8 || !dv->bl_present_flag || par->codec_id != AV_CODEC_ID_HEVC ||
            (dv->dv_bl_signal_compatibility_id != 1 && dv->dv_bl_signal_compatibility_id != 4)) return dolbyError();
    }
    auto decoder = videoDecoder(packets.stream, 1);
    if (!decoder) return unread(depthError());
    auto frame = av_frame_alloc();
    NSError *error = nil;
    int status = AVERROR(EAGAIN);
    while (status == AVERROR(EAGAIN)) {
        auto packet = packets.next(error);
        if (error || avcodec_send_packet(decoder, packet) < 0) break;
        status = avcodec_receive_frame(decoder, frame);
        if (!packet) break;
    }
    error = error || status < 0 ? unread(error ?: depthError()) : checkHDRFrame(info, par, frame, true);
    av_frame_free(&frame);
    avcodec_free_context(&decoder);
    if (!error && hdr && !info.hdr) return metadataError();
    return error;
}
}
