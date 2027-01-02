#import "SPOfflinePackets.hpp"
#include <map>
#include <string>

using namespace sp::offline;

namespace {
struct Cue {
    CMTime start, end;
    NSString *text;
};

static NSString *assTime(CMTime time) {
    int64_t t = CMTimeConvertScale(time, 100, kCMTimeRoundingMethod_Default).value;
    return [NSString stringWithFormat:@"%lld:%02lld:%02lld.%02lld", t/360000, t/6000%60, t/100%60, t%100];
}

static NSString *plainText(NSString *text, BOOL ass) {
    NSMutableString *plain = [text mutableCopy];
    if (ass) {
        for (NSString *key in @[@"\\N", @"\\n", @"\\h"])
            [plain replaceOccurrencesOfString:key withString:[key isEqual:@"\\h"] ? @" " : @"\n"
                                     options:0 range:NSMakeRange(0, plain.length)];
    }
    [plain replaceOccurrencesOfString:ass ? @"\\{\\\\[^}]*\\}" : @"</?[a-zA-Z][^>]*>"
                           withString:@"" options:NSRegularExpressionSearch range:NSMakeRange(0, plain.length)];
    return plain;
}

// The bundled FFmpeg has demuxers only. One BlockGroup per cluster keeps the
// relative timestamp zero and preserves VobSub's palette and PGS packet bytes.
using Bytes = std::string;
Bytes integer(uint64_t value) {
    Bytes bytes;
    do { bytes.insert(bytes.begin(), char(value)); value >>= 8; } while (value);
    return bytes;
}
Bytes element(uint32_t id, const Bytes &data) {
    uint64_t marker = 128;
    while (data.size() >= marker-1) marker <<= 7;
    return integer(id) + integer(marker | data.size()) + data;
}
Bytes header(AVCodecParameters *par, SPOfflineTrack *meta, CGSize size, double duration) {
    Bytes ebml = element(0x4282, "matroska") + element(0x4287, integer(4)) + element(0x4285, integer(2));
    auto length = CFConvertDoubleHostToSwapped(duration * 1000);
    Bytes info = element(0x2ad7b1, integer(1000000)) + element(0x4d80, "OpenDuckFrame") +
        element(0x5741, "OpenDuckFrame") + element(0x4489, Bytes((char *)&length, 8));
    Bytes track = element(0xd7, integer(1)) + element(0x73c5, integer(1)) + element(0x83, integer(17)) +
        element(0x86, par->codec_id == AV_CODEC_ID_DVD_SUBTITLE ? "S_VOBSUB" : "S_HDMV/PGS") +
        element(0x22b59c, meta.language.UTF8String) + element(0x536e, meta.title.UTF8String);
    if (par->extradata_size) track += element(0x63a2, Bytes((char *)par->extradata, par->extradata_size));
    else if (par->codec_id == AV_CODEC_ID_DVD_SUBTITLE)
        track += element(0x63a2, [NSString stringWithFormat:@"size: %.0fx%.0f\n", size.width, size.height].UTF8String);
    return element(0x1a45dfa3, ebml) + integer(0x18538067) + integer(0x01ffffffffffffff) +
        element(0x1549a966, info) + element(0x1654ae6b, element(0xae, track));
}
Bytes block(AVPacket *pkt, CMTime time, CMTime duration) {
    auto millis = [](CMTime t) { return CMTimeConvertScale(t, 1000, kCMTimeRoundingMethod_Default).value; };
    Bytes group = element(0xa1, Bytes("\x81\0\0\0", 4) + Bytes((char *)pkt->data, pkt->size));
    if (duration.value > 0) group += element(0x9b, integer(millis(duration)));
    return element(0x1f43b675, element(0xe7, integer(millis(time))) + element(0xa0, group));
}

struct Subtitle {
    SPOfflineTrack *meta;
    NSOutputStream *file;
    std::vector<Cue> cues;
    bool write(const Bytes &bytes) {
        return [file write:(const uint8_t *)bytes.data() maxLength:bytes.size()] == NSInteger(bytes.size());
    }
    ~Subtitle() { [file close]; }

    NSError *add(AVPacket *pkt, AVStream *stream, CMTimeRange range) {
        CMTime start = timestamp(pkt->pts, stream->time_base);
        CMTime end = CMTimeAdd(start, timestamp(pkt->duration, stream->time_base));
        CMTime limit = CMTimeRangeGetEnd(range);
        if (CMTimeCompare(start, limit) >= 0) return nil;
        if (CMTimeCompare(pkt->duration ? end : start, range.start) < 0) return nil;
        start = CMTimeMaximum(start, range.start);
        end = CMTimeMinimum(end, limit);
        CMTime time = CMTimeSubtract(start, range.start);
        if (meta.handling == SPOfflineTrackHandlingSidecar) {
            if (!write(block(pkt, time, CMTimeSubtract(end, start))))
                return failure(SPOfflineErrorWriting, @"Cannot write picture subtitle");
            return nil;
        }
        if (!pkt->duration) return failure(SPOfflineErrorUnreadable, @"Missing subtitle duration");
        if (CMTimeCompare(end, start) <= 0) return nil;
        NSString *text = [[NSString alloc] initWithBytes:pkt->data length:pkt->size encoding:NSUTF8StringEncoding];
        if (!text) return failure(SPOfflineErrorUnreadable, @"Invalid subtitle text");
        if (file) {
            NSArray *fields = [text componentsSeparatedByString:@","];
            if (fields.count < 9) return failure(SPOfflineErrorUnreadable, @"Invalid ASS dialogue");
            auto tail = ^NSString *(NSUInteger n) {
                return [[fields subarrayWithRange:NSMakeRange(n, fields.count-n)] componentsJoinedByString:@","];
            };
            NSString *dialogue = [NSString stringWithFormat:@"Dialogue: %@,%@,%@,%@\r\n",
                fields[1], assTime(time), assTime(CMTimeSubtract(end, range.start)), tail(2)];
            if (!write(dialogue.UTF8String)) return failure(SPOfflineErrorWriting, @"Cannot write ASS subtitle");
            text = tail(8);
        }
        cues.push_back({start, end, plainText(text, file != nil)});
        return nil;
    }
};
}

@interface SPOfflineText : NSObject <SPOfflineSamples>
- (AVAssetWriterInput *)input:(std::vector<Cue> &)cues range:(CMTimeRange)range;
- (AVAssetWriterInput *)chapters:(const std::vector<Cue> &)chapters;
@end

@implementation SPOfflineText {
    id _format;
    std::vector<Cue> _samples;
    size_t _index;
}
@synthesize error = _error;

static CMFormatDescriptionRef textFormat(CMMediaType type) CF_RETURNS_RETAINED {
    // ISO 14496-17 tx3g sample entry, centered white Sans, bottom aligned.
    static const uint8_t entry[] = {
        0,0,0,64, 't','x','3','g', 0,0,0,0,0,0,0,1,
        0,0,0,0, 1,255, 0,0,0,0, 0,0,0,0,0,0,0,0,
        0,0,0,0, 0,1,0,18, 255,255,255,255,
        0,0,0,18, 'f','t','a','b', 0,1,0,1,5, 'A','r','i','a','l'
    };
    CMFormatDescriptionRef format = nullptr;
    return CMTextFormatDescriptionCreateFromBigEndianTextDescriptionData(nullptr, entry, sizeof(entry), nullptr, type, &format)
        ? nullptr : format;
}

// Players find the chapters in a text track of their own, with one sample for each.
- (AVAssetWriterInput *)chapters:(const std::vector<Cue> &)chapters {
    _format = CFBridgingRelease(textFormat(kCMMediaType_Text));
    _samples = chapters;
    if (!_format) return nil;
    return [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeText outputSettings:nil
                                            sourceFormatHint:(__bridge CMFormatDescriptionRef)_format];
}

- (AVAssetWriterInput *)input:(std::vector<Cue> &)cues range:(CMTimeRange)range {
    _format = CFBridgingRelease(textFormat(kCMMediaType_Subtitle));
    if (!_format) return nil;
    // tx3g samples cannot overlap. Split only at cue boundaries, including empty gaps.
    std::stable_sort(cues.begin(), cues.end(), [](const Cue &a, const Cue &b) { return CMTimeCompare(a.start,b.start) < 0; });
    size_t next = 0;
    std::vector<Cue> active;
    CMTime t = range.start, limit = CMTimeRangeGetEnd(range);
    while (CMTimeCompare(t, limit) < 0) @autoreleasepool {
        std::erase_if(active, [=](const Cue &cue) { return CMTimeCompare(cue.end,t) <= 0; });
        while (next < cues.size() && CMTimeCompare(cues[next].start,t) <= 0) active.push_back(cues[next++]);
        CMTime end = next < cues.size() ? cues[next].start : limit;
        NSMutableArray *lines = [NSMutableArray array];
        for (auto &cue : active) {
            [lines addObject:cue.text];
            end = CMTimeMinimum(end, cue.end);
        }
        _samples.push_back({t, end, [lines componentsJoinedByString:@"\n"]});
        t = end;
    }
    return [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeSubtitle outputSettings:nil
                                            sourceFormatHint:(__bridge CMFormatDescriptionRef)_format];
}

- (CMSampleBufferRef)copyNextSampleBuffer {
    if (_index == _samples.size()) return nullptr;
    auto &cue = _samples[_index++];
    NSData *data = [cue.text dataUsingEncoding:NSUTF8StringEncoding];
    CMSampleBufferRef sample = nullptr;
    if (data.length <= UINT16_MAX) {
        uint16_t size = CFSwapInt16HostToBig(data.length);
        NSMutableData *packet = [NSMutableData dataWithBytes:&size length:2];
        [packet appendData:data];
        sample = makeSample(packet.bytes, packet.length, (__bridge CMFormatDescriptionRef)_format,
                            cue.start, CMTimeSubtract(cue.end, cue.start));
    }
    if (!sample) _error = failure(SPOfflineErrorUnsupportedOutput, @"Cannot encode timed text");
    return sample;
}
@end

NSError *sp::offline::openChapters(SourceTracks &tracks, SPOfflineMediaInfo *info, AVAssetWriter *writer, CMTimeRange range) {
    if (NSError *changed = [info checkSource]) return changed;
    Packets packets;
    if (!packets.open(info.matroskaURL)) return failure(SPOfflineErrorUnreadable, @"Cannot open chapters");
    std::vector<Cue> chapters;
    for (unsigned i = 0; i < packets.file->nb_chapters; ++i) {
        auto chapter = packets.file->chapters[i];
        auto title = av_dict_get(chapter->metadata, "title", nullptr, 0);
        NSString *text = title ? @(title->value) : nil;
        chapters.push_back({timestamp(chapter->start, chapter->time_base), kCMTimeInvalid,
                            text.length ? text : [NSString stringWithFormat:@"%u", i + 1]});
    }
    std::stable_sort(chapters.begin(), chapters.end(), [](const Cue &a, const Cue &b) { return CMTimeCompare(a.start,b.start) < 0; });
    // Each lasts until the next one. A clip starts inside a chapter.
    for (size_t i = 0; i < chapters.size(); ++i) {
        chapters[i].end = CMTimeMinimum(i+1 < chapters.size() ? chapters[i+1].start : CMTimeRangeGetEnd(range), CMTimeRangeGetEnd(range));
        chapters[i].start = CMTimeMaximum(chapters[i].start, range.start);
    }
    std::erase_if(chapters, [](const Cue &cue) { return CMTimeCompare(cue.end, cue.start) <= 0; });
    if (chapters.empty()) return nil;
    auto text = [SPOfflineText new];
    auto input = [text chapters:chapters], video = writer.inputs.firstObject;
    input.marksOutputTrackAsEnabled = NO;
    if (!input || ![writer canAddInput:input] ||
        ![video canAddTrackAssociationWithTrackOfInput:input type:AVTrackAssociationTypeChapterList])
        return failure(SPOfflineErrorUnsupportedOutput, @"Cannot create chapter track");
    [writer addInput:input];
    [video addTrackAssociationWithTrackOfInput:input type:AVTrackAssociationTypeChapterList];
    tracks.inputs.push_back({nil, input, text});
    return nil;
}

NSError *sp::offline::openSubtitles(SourceTracks &tracks, SPOfflineMediaInfo *info, NSURL *directory,
                                   CMTimeRange range, std::atomic_bool *cancelled) {
    if (NSError *changed = [info checkSource]) return changed;
    Packets packets;
    if (!packets.open(info.matroskaURL, cancelled)) return failure(SPOfflineErrorUnreadable, @"Cannot open tracks");
    std::map<int, Subtitle> subs;
    for (SPOfflineTrack *meta in info.tracks) {
        if (![meta.type isEqual:@"subtitle"]) continue;
        if (meta.handling == SPOfflineTrackHandlingUnsupported) continue;
        auto &sub = subs[meta.index];
        sub.meta = meta;
        if (!meta.sidecarExtension) continue;
        NSString *name = [NSString stringWithFormat:@"%d.%@", meta.index, meta.sidecarExtension];
        auto url = [directory URLByAppendingPathComponent:name];
        sub.file = [NSOutputStream outputStreamWithURL:url append:NO];
        [sub.file open];
        auto par = packets.file->streams[meta.index]->codecpar;
        Bytes bytes;
        if (meta.handling == SPOfflineTrackHandlingSidecar)
            bytes = header(par, meta, info.coded, CMTimeGetSeconds(range.duration));
        else {
            bytes.assign((char *)par->extradata, par->extradata_size);
            if (!bytes.ends_with("\n")) bytes += "\r\n";
        }
        if (!sub.write(bytes)) return failure(SPOfflineErrorWriting, @"Cannot create subtitle file");
        NSString *language = [NSLocale canonicalLanguageIdentifierFromString:meta.language];
        language = [language stringByReplacingOccurrencesOfString:@"/" withString:@"-"];
        tracks.sidecars.push_back({url, language.length ? language : @"und"});
    }

    if (subs.empty()) return nil;
    auto video = packets.file->streams[info.tracks.firstObject.index];
    for (unsigned i = 0; i < packets.file->nb_streams; ++i) {
        auto stream = packets.file->streams[i];
        if (stream == video) stream->discard = AVDISCARD_NONKEY;
        else if (!subs.contains(i)) stream->discard = AVDISCARD_ALL;
    }
    // A cue can start arbitrarily far before the clip and still be on screen.
    // Scan to the end bound without seeking past those starts.
    CMTime stop = CMTimeAdd(CMTimeRangeGetEnd(range), CMTimeMake(2, 1));
    NSError *error = nil;
    while (auto packet = packets.next(error)) @autoreleasepool {
        if (packet->stream_index == video->index && (packet->flags & AV_PKT_FLAG_KEY) &&
            CMTimeCompare(timestamp(packet->pts, video->time_base), stop) > 0) break;
        auto it = subs.find(packet->stream_index);
        if (it != subs.end()) {
            error = it->second.add(packet, packets.file->streams[packet->stream_index], range);
            if (error) return error;
        }
    }
    if (error || cancelled->load()) return error;
    for (auto &[index, sub] : subs) {
        if (sub.meta.handling == SPOfflineTrackHandlingSidecar) continue;
        auto text = [SPOfflineText new];
        auto input = [text input:sub.cues range:range];
        if (!input) return failure(SPOfflineErrorUnsupportedOutput, @"Cannot create timed text track");
        tracks.inputs.push_back({nil, input, text});
    }
    return nil;
}
