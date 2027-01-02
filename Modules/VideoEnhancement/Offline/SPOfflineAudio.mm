#import "SPOfflinePackets.hpp"
extern "C" {
#include <libswresample/swresample.h>
}

using namespace sp::offline;

static AudioFormatID audioID(AVCodecID codec) {
    switch (codec) {
        case AV_CODEC_ID_AAC: return kAudioFormatMPEG4AAC;
        case AV_CODEC_ID_AC3: return kAudioFormatAC3;
        case AV_CODEC_ID_EAC3: return kAudioFormatEnhancedAC3;
        case AV_CODEC_ID_ALAC: return kAudioFormatAppleLossless;
        case AV_CODEC_ID_FLAC: return kAudioFormatFLAC;
        case AV_CODEC_ID_MP3: return kAudioFormatMPEGLayer3;
        case AV_CODEC_ID_OPUS: return kAudioFormatOpus;
        default: return 0;
    }
}

static int eac3Samples(AVPacket *packet) {
    constexpr int blocks[] = {1, 2, 3, 6};
    auto code = packet->data[4];
    return 256 * (code >= 192 ? 6 : blocks[(code >> 4) & 3]);
}

// Core Audio's AAC cookie is an ES descriptor, Matroska stores only AudioSpecificConfig.
static NSData *cookie(AVCodecParameters *par, AVPacket *packet) {
    auto data = par->extradata;
    int size = par->extradata_size;
    if (par->codec_id == AV_CODEC_ID_AAC && size > 0 && size < 105) {
        uint8_t header[] = {3, uint8_t(23+size), 0, 1, 0, 4, uint8_t(15+size), 0x40, 0x15,
                            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 5, uint8_t(size)};
        auto result = [NSMutableData dataWithBytes:header length:sizeof(header)];
        [result appendBytes:data length:size];
        uint8_t sl[] = {6, 1, 2};
        [result appendBytes:sl length:sizeof(sl)];
        return result;
    }
    if (par->codec_id == AV_CODEC_ID_EAC3 && packet && packet->size >= 6) {
        // Core Media expects the complete dec3 atom for an independent E-AC-3 stream.
        auto p = packet->data;
        int frameBytes = ((AV_RB16(p+2) & 2047) + 1) * 2;
        if (AV_RB16(p) != 0x0b77 || (p[2] >> 3) || frameBytes != packet->size) return nil;
        int samples = eac3Samples(packet);
        int kbps = av_rescale(frameBytes * 8, par->sample_rate, samples * 1000);
        uint8_t atom[] = {0,0,0,13,'d','e','c','3', uint8_t(kbps >> 5), uint8_t(kbps << 3),
                          uint8_t((p[4] & 0xc0) | ((p[5] >> 3) << 1)), uint8_t((p[4] & 15) << 1), 0};
        return [NSData dataWithBytes:atom length:sizeof(atom)];
    }
    if (par->codec_id == AV_CODEC_ID_ALAC && size == 36) { data += 12; size -= 12; }
    return [NSData dataWithBytes:data length:size];
}

static id compressedFormat(AVCodecParameters *par, AVPacket *packet = nullptr) {
    AudioStreamBasicDescription asbd = {};
    asbd.mFormatID = audioID(par->codec_id);
    if (!asbd.mFormatID) return nil;
    asbd.mSampleRate = par->sample_rate;
    asbd.mChannelsPerFrame = par->ch_layout.nb_channels;
    asbd.mFramesPerPacket = av_get_audio_frame_duration2(par, 0);
    if (par->codec_id == AV_CODEC_ID_AAC && !asbd.mFramesPerPacket) asbd.mFramesPerPacket = 1024;
    NSData *extra = cookie(par, packet);
    if (!extra) return nil;
    if (par->codec_id == AV_CODEC_ID_EAC3) asbd.mFramesPerPacket = packet && packet->size >= 6 ? eac3Samples(packet) : 0;
    if (par->codec_id == AV_CODEC_ID_ALAC && extra.length == 24) {
        auto config = (const uint8_t *)extra.bytes;
        asbd.mFramesPerPacket = AV_RB32(config);
        asbd.mFormatFlags = config[5] == 16 ? 1 : config[5] == 20 ? 2 : config[5] == 24 ? 3 : 4;
    }
    CMAudioFormatDescriptionRef format = nullptr;
    if (CMAudioFormatDescriptionCreate(nullptr, &asbd, 0, nullptr, extra.length, extra.bytes, nullptr, &format))
        return nil;
    return CFBridgingRelease(format);
}

SPOfflineTrackHandling sp::offline::audioHandling(AVCodecParameters *par) {
    id format = compressedFormat(par);
    if (format && containerAccepts(AVFileTypeMPEG4, (__bridge CMFormatDescriptionRef)format, AVMediaTypeAudio))
        return SPOfflineTrackHandlingKeep;
    return avcodec_find_decoder(par->codec_id) ? SPOfflineTrackHandlingTranscode : SPOfflineTrackHandlingUnsupported;
}

@interface SPOfflineAudio : NSObject <SPOfflineSamples>
- (NSError *)open:(AuxiliaryTrack &)track meta:(SPOfflineTrack *)meta url:(NSURL *)url
           writer:(AVAssetWriter *)writer range:(CMTimeRange)range cancelled:(std::atomic_bool *)cancelled;
@end

@implementation SPOfflineAudio {
    Packets _packets;
    AVCodecContext *_decoder;
    AVFrame *_frame;
    SwrContext *_convert;
    CMTimeRange _range;
    id _format;
    CMTime _next, _priming;
    AVPacket *_first;
}
@synthesize error = _error;

- (void)dealloc {
    swr_free(&_convert);
    av_frame_free(&_frame);
    avcodec_free_context(&_decoder);
}

- (NSError *)open:(AuxiliaryTrack &)track meta:(SPOfflineTrack *)meta url:(NSURL *)url
           writer:(AVAssetWriter *)writer range:(CMTimeRange)range cancelled:(std::atomic_bool *)cancelled {
    _range = range;
    if (!_packets.open(url, cancelled) || unsigned(meta.index) >= _packets.file->nb_streams)
        return failure(SPOfflineErrorUnreadable, @"Cannot open audio");
    auto par = _packets.file->streams[meta.index]->codecpar;
    // Vorbis needs the preceding window to reconstruct the first audible block.
    int preroll = par->codec_id == AV_CODEC_ID_VORBIS ? 8192 : std::max(par->seek_preroll, av_get_audio_frame_duration2(par, 0));
    CMTime start = range.start;
    if (preroll && par->sample_rate) start = CMTimeSubtract(start, CMTimeMake(preroll, par->sample_rate));
    if (!_packets.select(meta.index, start))
        return failure(SPOfflineErrorUnreadable, @"Cannot seek audio");
    if (par->codec_id == AV_CODEC_ID_EAC3) {
        _first = _packets.next(_error);
        if (!_first) return _error ?: failure(SPOfflineErrorUnreadable, @"Empty E-AC-3 track");
    }
    _format = compressedFormat(par, _first);
    if (_format) {
        auto input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:nil
                                                    sourceFormatHint:(__bridge CMFormatDescriptionRef)_format];
        if ([writer canAddInput:input]) {
            track.writer = input;
            return nil;
        }
    }
    auto codec = avcodec_find_decoder(par->codec_id);
    _decoder = avcodec_alloc_context3(codec);
    if (!codec || !_decoder || avcodec_parameters_to_context(_decoder, par) < 0 ||
        avcodec_open2(_decoder, codec, nullptr) < 0)
        return failure(SPOfflineErrorUnreadable, @"Cannot open audio decoder");
    _decoder->pkt_timebase = _packets.stream->time_base;
    _frame = av_frame_alloc();
    // The first decoded frame resolves layouts missing from DTS/TrueHD headers.
    if (![self receive]) return _error ?: failure(SPOfflineErrorUnreadable, @"Empty audio track");
    auto &layout = _frame->ch_layout;
    int channels = layout.nb_channels, rate = _frame->sample_rate;
    if (channels < 1 || channels > 8 || rate <= 0)
        return failure(SPOfflineErrorUnsupportedOutput, @"Cannot preserve audio channel count");
    if (layout.order == AV_CHANNEL_ORDER_UNSPEC) av_channel_layout_default(&layout, channels);
    AudioChannelLayout source = {};
    source.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelBitmap;
    source.mChannelBitmap = AudioChannelBitmap(layout.u.mask);
    AudioStreamBasicDescription pcm = {};
    pcm.mFormatID = kAudioFormatLinearPCM;
    pcm.mFormatFlags = kAudioFormatFlagsNativeFloatPacked;
    pcm.mSampleRate = rate;
    pcm.mChannelsPerFrame = channels;
    pcm.mBitsPerChannel = 32;
    pcm.mBytesPerFrame = pcm.mBytesPerPacket = sizeof(float) * channels;
    pcm.mFramesPerPacket = 1;
    CMAudioFormatDescriptionRef format = nullptr;
    if (layout.order != AV_CHANNEL_ORDER_NATIVE ||
        CMAudioFormatDescriptionCreate(nullptr, &pcm, offsetof(AudioChannelLayout, mChannelDescriptions), &source,
                                       0, nullptr, nullptr, &format))
        return failure(SPOfflineErrorUnsupportedOutput, @"Cannot describe audio layout");
    _format = CFBridgingRelease(format);
    if (swr_alloc_set_opts2(&_convert, &layout, AV_SAMPLE_FMT_FLT, rate, &layout,
                            (AVSampleFormat)_frame->format, rate, 0, nullptr) < 0 || swr_init(_convert) < 0)
        return failure(SPOfflineErrorUnreadable, @"Cannot convert audio");
    track.writer = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio
        outputSettings:aacSettings(format) sourceFormatHint:format];
    return nil;
}

- (BOOL)receive {
    while (!_packets.cancelled->load()) {
        int status = avcodec_receive_frame(_decoder, _frame);
        if (!status) return YES;
        if (status == AVERROR_EOF) return NO;
        if (status != AVERROR(EAGAIN)) break;
        AVPacket *packet = _first ?: _packets.next(_error);
        _first = nullptr;
        if (_error) return NO;
        if (avcodec_send_packet(_decoder, packet) < 0) break;
    }
    _error = failure(SPOfflineErrorUnreadable, @"Audio decode failed");
    return NO;
}

- (CMSampleBufferRef)copyNextSampleBuffer {
    auto base = _packets.stream->time_base;
    auto format = (__bridge CMAudioFormatDescriptionRef)_format;
    const auto asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format);
    auto end = CMTimeRangeGetEnd(_range);
    while (!_packets.cancelled->load()) {
        CMSampleBufferRef sample = nullptr;
        if (!_decoder) {
            AVPacket *packet = _first ?: _packets.next(_error);
            _first = nullptr;
            if (!packet) return nullptr;
            CMTime pts = timestamp(packet->pts, base);
            UInt32 frames = asbd->mFramesPerPacket;
            if (asbd->mFormatID == kAudioFormatEnhancedAC3) {
                if (packet->size < 6) break;
                frames = eac3Samples(packet);
            }
            CMTime duration = frames ? CMTimeMake(frames, asbd->mSampleRate) : timestamp(packet->duration, base);
            size_t size = 0;
            auto skip = av_packet_get_side_data(packet, AV_PKT_DATA_SKIP_SAMPLES, &size);
            CMTime lead = CMTimeMake(size >= 8 ? AV_RL32(skip) : 0, asbd->mSampleRate);
            CMTime tail = CMTimeMake(size >= 8 ? AV_RL32(skip+4) : 0, asbd->mSampleRate);
            if (lead.value && fabs(CMTimeGetSeconds(CMTimeAdd(pts, lead))) <= av_q2d(base))
                pts = CMTimeSubtract(kCMTimeZero, lead);
            if (asbd->mFramesPerPacket && CMTIME_IS_NUMERIC(_next) &&
                fabs(CMTimeGetSeconds(CMTimeSubtract(pts, _next))) <= av_q2d(base)) pts = _next;
            _next = CMTimeAdd(pts, duration);
            if (CMTimeCompare(pts, end) >= 0) return nullptr;
            if (!lead.value && CMTimeCompare(_next, _range.start) <= 0) continue;
            if (lead.value) _priming = lead;
            CMTime media = CMTIME_IS_NUMERIC(_priming) ? CMTimeAdd(pts, _priming) : pts;
            sample = makeSample(packet->data, packet->size, format, media, duration);
            auto trim = [&](CFStringRef key, CMTime amount) {
                if (sample && amount.value) {
                    CFDictionaryRef value = CMTimeCopyAsDictionary(amount, nullptr);
                    CMSetAttachment(sample, key, value, kCMAttachmentMode_ShouldPropagate);
                    CFRelease(value);
                }
            };
            trim(kCMSampleBufferAttachmentKey_TrimDurationAtStart, lead);
            trim(kCMSampleBufferAttachmentKey_TrimDurationAtEnd, tail);
            if (sample && CMTIME_IS_NUMERIC(_priming))
                CMSampleBufferSetOutputPresentationTimeStamp(sample, CMTimeAdd(pts, lead));
            if (sample && asbd->mFormatID == kAudioFormatMPEG4AAC) {
                // Match AVAssetReader AAC attachments. Otherwise the writer inserts a duplicate packet.
                CMSetAttachment(sample, kCMSampleBufferAttachmentKey_GradualDecoderRefresh,
                                (__bridge CFNumberRef)@1, kCMAttachmentMode_ShouldPropagate);
                CMSetAttachment(sample, CFSTR("IsGradualDecoderRefreshAuthoritative"),
                                kCFBooleanTrue, kCMAttachmentMode_ShouldPropagate);
            }
        } else {
            if (!_frame->nb_samples && ![self receive]) return nullptr;
            int rate = _frame->sample_rate, count = _frame->nb_samples;
            if (_frame->pts == AV_NOPTS_VALUE || rate != asbd->mSampleRate ||
                _frame->ch_layout.nb_channels != (int)asbd->mChannelsPerFrame) break;
            CMTime pts = timestamp(_frame->pts, base);
            // Quantized packet times must not introduce a gap every AAC block.
            if (CMTIME_IS_NUMERIC(_next) && fabs(CMTimeGetSeconds(CMTimeSubtract(pts, _next))) <= av_q2d(base))
                pts = _next;
            _next = CMTimeAdd(pts, CMTimeMake(count, rate));
            if (CMTimeCompare(pts, end) >= 0) return nullptr;
            auto offset = [&](CMTime time) {
                auto delta = CMTimeConvertScale(CMTimeSubtract(time, pts), rate, kCMTimeRoundingMethod_RoundTowardPositiveInfinity);
                return (int)std::clamp<int64_t>(delta.value, 0, count);
            };
            int first = offset(_range.start), last = offset(end);
            if (last <= first) { av_frame_unref(_frame); continue; }
            std::vector<uint8_t> data(count * asbd->mBytesPerFrame);
            uint8_t *out = data.data();
            if (swr_convert(_convert, &out, count, (const uint8_t **)_frame->extended_data, count) != count) break;
            av_frame_unref(_frame);
            sample = makeSample(out + first * asbd->mBytesPerFrame, (last-first) * asbd->mBytesPerFrame,
                                format, CMTimeAdd(pts, CMTimeMake(first, rate)), CMTimeMake(1, rate), last-first);
        }
        if (sample) return sample;
        break;
    }
    _error = failure(SPOfflineErrorUnreadable, @"Invalid audio sample");
    return nullptr;
}
@end

NSError *sp::offline::openAudio(AuxiliaryTrack &track, SPOfflineTrack *meta, NSURL *url,
                               AVAssetWriter *writer, CMTimeRange range, std::atomic_bool *cancelled) {
    auto audio = [SPOfflineAudio new];
    track.samples = audio;
    return [audio open:track meta:meta url:url writer:writer range:range cancelled:cancelled];
}
