#import "SPPlaylistPoster.h"
#import "SPPlayerCore.h"
#include "SPSourceInput.hpp"
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
extern "C" {
#include <libswscale/swscale.h>
}

static CGImageRef SPScaledPoster(const AVFrame *frame) CF_RETURNS_RETAINED {
    if (frame->width <= 0 || frame->height <= 0) return nullptr;
    const double scale = std::min(192.0 / frame->width, 108.0 / frame->height);
    const int w = std::max(1, int(frame->width * scale));
    const int h = std::max(1, int(frame->height * scale));
    auto *sws = sws_getContext(frame->width, frame->height, AVPixelFormat(frame->format),
                               w, h, AV_PIX_FMT_RGBA, SWS_BILINEAR, nullptr, nullptr, nullptr);
    if (!sws) return nullptr;
    auto color = CGColorSpaceCreateDeviceRGB();
    auto bitmap = CGBitmapContextCreate(nullptr, w, h, 8, 0, color, kCGImageAlphaNoneSkipLast);
    CGColorSpaceRelease(color);
    CGImageRef image = nullptr;
    if (bitmap) {
        uint8_t *pixels[4] = {static_cast<uint8_t *>(CGBitmapContextGetData(bitmap))};
        int step[4] = {int(CGBitmapContextGetBytesPerRow(bitmap))};
        if (sws_scale(sws, frame->data, frame->linesize, 0, frame->height, pixels, step) == h)
            image = CGBitmapContextCreateImage(bitmap);
        CGContextRelease(bitmap);
    }
    sws_freeContext(sws);
    return image;
}

@implementation SPPlaylistPoster
- (instancetype)initWithURL:(NSURL *)url token:(SPProbeCancellationToken *)token {
    self = [super init];
    if (!self || !url.isFileURL || token.isCancelled) return self;
    const int fd = open(url.fileSystemRepresentation, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) return self;
    struct stat info;
    if (fstat(fd, &info) == 0 && S_ISREG(info.st_mode)) {
        sp::ReadSourceView source;
        source.size = source.physicalSize = info.st_size;
        source.current = [token] { return !token.isCancelled; };
        source.read = [fd](int64_t offset, uint8_t *data, size_t size) -> int64_t {
            auto n = pread(fd, data, size, offset);
            return n < 0 ? AVERROR(errno) : n;
        };
        sptrial::InterruptCtx limit;
        limit.deadlineUs = sptrial::monotonicNowUs() + 2000000;
        sptrial::SourceInput input(std::move(source), limit, 8 << 20);
        if (input.open() == 0) [self readPoster:input];
    }
    close(fd);
    return self;
}

- (void)readPoster:(sptrial::SourceInput &)input {
    AVFormatContext *format = input.get();
    if (format->duration > 0) _duration = double(format->duration) / AV_TIME_BASE;
    const int stream = av_find_best_stream(format, AVMEDIA_TYPE_VIDEO, -1, -1, nullptr, 0);
    if (stream < 0) return;
    auto *params = format->streams[stream]->codecpar;
    const auto *codec = avcodec_find_decoder(params->codec_id);
    auto *decoder = codec ? avcodec_alloc_context3(codec) : nullptr;
    if (!decoder) return;
    if (avcodec_parameters_to_context(decoder, params) >= 0) {
        decoder->thread_count = 1;
        decoder->max_pixels = 8192 * 4320;
        if (avcodec_open2(decoder, codec, nullptr) == 0) {
            if (_duration > 1) {
                const int64_t target = std::min<int64_t>(format->duration / 8, 60 * AV_TIME_BASE);
                av_seek_frame(format, -1, target, AVSEEK_FLAG_BACKWARD);
            }
            auto *packet = av_packet_alloc();
            auto *frame = av_frame_alloc();
            for (int i = 0; i < 128 && packet && frame && input.usable(); ++i) {
                if (av_read_frame(format, packet) < 0) break;
                if (packet->stream_index == stream && avcodec_send_packet(decoder, packet) >= 0 &&
                    avcodec_receive_frame(decoder, frame) == 0) {
                    _image = SPScaledPoster(frame);
                    break;
                }
                av_packet_unref(packet);
            }
            av_packet_free(&packet);
            av_frame_free(&frame);
        }
    }
    avcodec_free_context(&decoder);
}

- (void)dealloc { if (_image) CGImageRelease(_image); }
@end
