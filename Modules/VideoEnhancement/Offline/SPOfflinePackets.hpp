#pragma once
#import "SPOfflineSource.hpp"
#define AVMediaType FFMediaType
extern "C" {
#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>
#include <libavutil/intreadwrite.h>
}
#undef AVMediaType

namespace sp::offline {
inline CMTime timestamp(int64_t value, AVRational base) {
    return CMTimeMake(value * base.num, base.den);
}

// Each independently back-pressured reader owns its cursor. A sparse track
// must never force the video reader to buffer the rest of the movie.
struct Packets {
    AVFormatContext *file = nullptr;
    AVPacket *packet = av_packet_alloc();
    AVStream *stream = nullptr;
    std::atomic_bool *cancelled = nullptr;
    ~Packets() { av_packet_free(&packet); avformat_close_input(&file); }

    bool open(NSURL *url, std::atomic_bool *stop = nullptr, const char *format = "matroska") {
        cancelled = stop;
        file = avformat_alloc_context();
        file->interrupt_callback = {[](void *ctx) -> int {
            auto flag = static_cast<std::atomic_bool *>(ctx);
            return flag && flag->load();
        }, stop};
        return avformat_open_input(&file, url.fileSystemRepresentation, av_find_input_format(format), nullptr) >= 0;
    }
    CMTime otherEnd = kCMTimeZero;
    bool select(int index, CMTime start, bool observeOtherTracks = false) {
        if (unsigned(index) >= file->nb_streams) return false;
        stream = file->streams[index];
        for (unsigned i = 0; i < file->nb_streams; ++i)
            if (!observeOtherTracks && int(i) != index) file->streams[i]->discard = AVDISCARD_ALL;
        return seek(stream, start);
    }
    bool seek(AVStream *anchor, CMTime start) {
        if (start.value <= 0) return true;
        int64_t target = av_rescale_q_rnd(start.value, {1, start.timescale}, anchor->time_base, AV_ROUND_DOWN);
        return av_seek_frame(file, anchor->index, target, AVSEEK_FLAG_BACKWARD) >= 0;
    }
    AVPacket *next(NSError *__strong &error) {
        while (!cancelled || !cancelled->load()) {
            av_packet_unref(packet);
            int result = av_read_frame(file, packet);
            if (result < 0) {
                if (result != AVERROR_EOF || file->pb->error)
                    error = failure(SPOfflineErrorUnreadable, @"Cannot read movie packet");
                break;
            }
            if (stream && stream->index != packet->stream_index) {
                if (packet->pts != AV_NOPTS_VALUE)
                    otherEnd = CMTimeMaximum(otherEnd, timestamp(packet->pts + packet->duration,
                                                                file->streams[packet->stream_index]->time_base));
                continue;
            }
            if (packet->pts == AV_NOPTS_VALUE || (packet->flags & AV_PKT_FLAG_CORRUPT)) {
                error = failure(SPOfflineErrorUnreadable, @"Invalid movie packet");
                break;
            }
            return packet;
        }
        return nullptr;
    }
};

AVCodecContext *videoDecoder(AVStream *stream, int threads);
NSError *checkHDRFrame(SPOfflineMediaInfo *info, const AVCodecParameters *par, AVFrame *frame, bool inspecting);
NSDictionary *aacSettings(CMFormatDescriptionRef format);
SPOfflineTrackHandling audioHandling(AVCodecParameters *par);
NSError *openAudio(AuxiliaryTrack &track, SPOfflineTrack *meta, NSURL *url, AVAssetWriter *writer,
                   CMTimeRange range, std::atomic_bool *cancelled);
NSError *openSubtitles(SourceTracks &tracks, SPOfflineMediaInfo *info, NSURL *directory,
                       CMTimeRange range, std::atomic_bool *cancelled);
NSError *openChapters(SourceTracks &tracks, SPOfflineMediaInfo *info, AVAssetWriter *writer, CMTimeRange range);
CMSampleBufferRef makeSample(const void *data, size_t size, CMFormatDescriptionRef format,
                             CMTime pts, CMTime duration, CMItemCount count = 1) CF_RETURNS_RETAINED;
}
