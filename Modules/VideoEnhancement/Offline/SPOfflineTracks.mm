#import "SPOfflinePackets.hpp"

using namespace sp::offline;

NSDictionary *sp::offline::aacSettings(CMFormatDescriptionRef format) {
    const AudioStreamBasicDescription *source = CMAudioFormatDescriptionGetStreamBasicDescription(format);
    const UInt32 channels = source->mChannelsPerFrame;
    const double rate = source->mSampleRate > 0 ? std::min(source->mSampleRate, 48000.0) : 48000;
    AudioChannelLayout layout = {};
    static constexpr AudioChannelLayoutTag layouts[] = {
        kAudioChannelLayoutTag_Mono, kAudioChannelLayoutTag_Stereo,
        kAudioChannelLayoutTag_AAC_3_0, kAudioChannelLayoutTag_AAC_4_0,
        kAudioChannelLayoutTag_AAC_5_0, kAudioChannelLayoutTag_AAC_5_1,
        kAudioChannelLayoutTag_AAC_6_1, kAudioChannelLayoutTag_AAC_7_1_B
    };
    layout.mChannelLayoutTag = layouts[channels-1];
    const UInt32 kept = AudioChannelLayoutTag_GetNumberOfChannels(layout.mChannelLayoutTag);
    NSMutableDictionary *settings = [@{AVFormatIDKey:@(kAudioFormatMPEG4AAC), AVSampleRateKey:@(rate), AVNumberOfChannelsKey:@(kept),
        AVChannelLayoutKey:[NSData dataWithBytes:&layout length:offsetof(AudioChannelLayout, mChannelDescriptions)]} mutableCopy];
    // Lower sample rates have lower limits, so leave those to the encoder.
    if (rate >= 44100) settings[AVEncoderBitRateKey] = @(std::min(128000u * kept, 384000u));
    return settings;
}

CMSampleBufferRef sp::offline::makeSample(const void *data, size_t size, CMFormatDescriptionRef format,
                                         CMTime pts, CMTime duration, CMItemCount count) {
    CMBlockBufferRef block = nullptr;
    if (CMBlockBufferCreateWithMemoryBlock(nullptr, nullptr, size, nullptr, nullptr, 0, size,
                                           kCMBlockBufferAssureMemoryNowFlag, &block)) return nullptr;
    CMSampleTimingInfo timing = {duration, pts, pts};
    size_t bytes = size / count;
    CMSampleBufferRef sample = nullptr;
    if (!CMBlockBufferReplaceDataBytes(data, block, 0, size))
        CMSampleBufferCreateReady(nullptr, block, format, count, 1, &timing, 1, &bytes, &sample);
    CFRelease(block);
    return sample;
}

bool sp::offline::containerAccepts(AVFileType container, CMFormatDescriptionRef format, AVMediaType type) {
    // canAddInput checks the container without opening a file or starting an encoder.
    auto url = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString]];
    auto writer = [[AVAssetWriter alloc] initWithURL:url fileType:container error:nil];
    auto input = [AVAssetWriterInput assetWriterInputWithMediaType:type outputSettings:nil sourceFormatHint:format];
    return [writer canAddInput:input];
}

static bool listsChapters(AVAssetTrack *track) {
    if ([track.mediaType isEqual:AVMediaTypeText])
        for (AVAssetTrack *video in [track.asset tracksWithMediaType:AVMediaTypeVideo])
            if ([[video associatedTracksOfType:AVTrackAssociationTypeChapterList] containsObject:track]) return true;
    return false;
}

SPOfflineTrack *sp::offline::assetTrackInfo(AVAssetTrack *track) {
    auto meta = [SPOfflineTrack new];
    meta.assetTrack = track;
    meta.type = [track.mediaType isEqual:AVMediaTypeAudio] ? @"audio" :
        [track.mediaType isEqual:AVMediaTypeVideo] ? @"video" : listsChapters(track) ? @"chapters" : @"subtitle";
    meta.language = track.languageCode ?: track.extendedLanguageTag ?: @"und";
    meta.defaultTrack = track.enabled;
    meta.title = @"";
    for (AVMetadataItem *item in track.commonMetadata)
        if ([item.commonKey isEqual:AVMetadataCommonKeyTitle]) meta.title = item.stringValue ?: @"";
    for (AVMetadataItem *item in track.metadata) {
        if ([item.identifier isEqual:@"uiso/name"])
            meta.title = [[NSString alloc] initWithData:item.dataValue encoding:NSUTF8StringEncoding] ?: meta.title;
        if ([item.identifier isEqual:AVMetadataIdentifierQuickTimeUserDataTrackName])
            meta.title = item.stringValue ?: meta.title;
    }
    auto desc = (__bridge CMFormatDescriptionRef)track.formatDescriptions.firstObject;
    uint32_t code = desc ? CFSwapInt32HostToBig(CMFormatDescriptionGetMediaSubType(desc)) : 0;
    meta.codec = [[[NSString alloc] initWithBytes:&code length:4 encoding:NSISOLatin1StringEncoding]
        stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    meta.handling = [meta.type isEqual:@"video"] ? SPOfflineTrackHandlingTranscode : SPOfflineTrackHandlingKeep;
    if (!desc) meta.handling = SPOfflineTrackHandlingUnsupported;
    else if (meta.handling == SPOfflineTrackHandlingKeep && !containerAccepts(AVFileTypeMPEG4, desc, track.mediaType))
        meta.handling = [meta.type isEqual:@"audio"] ? SPOfflineTrackHandlingTranscode : SPOfflineTrackHandlingUnsupported;
    return meta;
}

static NSError *assetInput(AuxiliaryTrack &track, AVAssetReader *reader, AVAssetWriter *writer, AVAssetTrack *asset) {
    auto format = (__bridge CMFormatDescriptionRef)asset.formatDescriptions.firstObject;
    if (!format) return failure(SPOfflineErrorUnreadable, @"Missing track format");
    track.writer = [AVAssetWriterInput assetWriterInputWithMediaType:asset.mediaType outputSettings:nil sourceFormatHint:format];
    NSDictionary *decoded = nil;
    if (![writer canAddInput:track.writer] && [asset.mediaType isEqual:AVMediaTypeAudio]) {
        auto source = CMAudioFormatDescriptionGetStreamBasicDescription(format);
        if (!source || !source->mChannelsPerFrame || source->mChannelsPerFrame > 8)
            return failure(SPOfflineErrorUnsupportedOutput, @"Cannot preserve audio channels");
        track.writer = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:aacSettings(format)];
        decoded = @{AVFormatIDKey:@(kAudioFormatLinearPCM), AVLinearPCMIsFloatKey:@YES, AVLinearPCMBitDepthKey:@32,
                    AVLinearPCMIsBigEndianKey:@NO, AVLinearPCMIsNonInterleaved:@NO};
    }
    track.reader = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:asset outputSettings:decoded];
    track.reader.alwaysCopiesSampleData = NO;
    if (![reader canAddOutput:track.reader]) return failure(SPOfflineErrorUnreadable, @"Cannot read movie track");
    [reader addOutput:track.reader];
    return nil;
}

NSError *SourceTracks::open(SPOfflineMediaInfo *info, AVAssetReader *reader, AVAssetWriter *writer,
                            NSURL *directory, CMTimeRange range, std::atomic_bool *cancelled) {
    if (info.matroskaURL) {
        NSError *error = openSubtitles(*this, info, directory, range, cancelled);
        if (error || cancelled->load()) return error;
    }
    size_t subtitle = 0;
    auto codec = [writer.outputFileType isEqual:AVFileTypeQuickTimeMovie] ? SPOfflineCodecProRes422HQ : SPOfflineCodecHEVC10;
    for (SPOfflineTrack *meta in info.tracks) {
        if ([meta.type isEqual:@"video"] || meta.handling == SPOfflineTrackHandlingSidecar) continue;
        if (![meta isKeptInCodec:codec]) continue;
        bool embedded = info.matroskaURL && [meta.type isEqual:@"subtitle"];
        AuxiliaryTrack &track = embedded ? inputs.at(subtitle++) : inputs.emplace_back();
        NSError *error = nil;
        if (meta.assetTrack) error = assetInput(track, reader, writer, meta.assetTrack);
        else if (!embedded) {
            if (NSError *changed = [info checkSource]) return changed;
            error = openAudio(track, meta, info.matroskaURL, writer, range, cancelled);
        }
        if (error) return error;
        auto input = track.writer;
        if (meta.language.length == 3) input.languageCode = meta.language;
        input.extendedLanguageTag = meta.assetTrack.extendedLanguageTag ?: (meta.language.length == 3 ? nil : meta.language);
        input.marksOutputTrackAsEnabled = meta.defaultTrack;
        if (meta.title.length) {
            auto item = [AVMutableMetadataItem metadataItem];
            item.identifier = AVMetadataCommonIdentifierTitle;
            item.value = meta.title;
            input.metadata = @[item];
        }
        if (![writer canAddInput:input])
            return failure(SPOfflineErrorUnsupportedOutput, [@"Cannot write track: " stringByAppendingString:meta.codec]);
        [writer addInput:input];
        if ([meta.type isEqual:@"chapters"] &&
            [[info.video associatedTracksOfType:AVTrackAssociationTypeChapterList] containsObject:meta.assetTrack]) {
            auto video = writer.inputs.firstObject;
            if ([video canAddTrackAssociationWithTrackOfInput:input type:AVTrackAssociationTypeChapterList])
                [video addTrackAssociationWithTrackOfInput:input type:AVTrackAssociationTypeChapterList];
        }
    }
    auto group = [&](AVMediaType type, NSArray *ids) {
        NSMutableArray *members = [NSMutableArray array];
        AVAssetWriterInput *selected = nil;
        for (auto &track : inputs) {
            if (![track.writer.mediaType isEqual:type] ||
                (ids && ![ids containsObject:@(track.reader.track.trackID)])) continue;
            [members addObject:track.writer];
            if (!selected && track.writer.marksOutputTrackAsEnabled) selected = track.writer;
        }
        if (members.count < 2) return;
        auto group = [AVAssetWriterInputGroup assetWriterInputGroupWithInputs:members defaultInput:selected];
        if ([writer canAddInputGroup:group]) [writer addInputGroup:group];
    };
    for (AVMediaType type in @[AVMediaTypeAudio, AVMediaTypeSubtitle]) {
        if (info.matroskaURL) group(type, nil);
        for (AVAssetTrackGroup *source in info.asset.trackGroups) group(type, source.trackIDs);
    }
    return info.matroskaURL ? openChapters(*this, info, writer, range) : nil;
}

// Publish companions before the movie, so a failed companion cannot replace an approved destination.
NSURL *SourceTracks::publish(OutputFiles &files, SPOfflineRequest *request, NSArray<NSURL *> **urls) {
    auto src = request.sourceURL, dst = request.destinationURL;
    files.protectSubtitles = true;
    if (sidecars.empty()) {
        files.subtitleSuffixes = nil;
        *urls = @[];
        return files.publish(src, dst);
    }
    NSMutableArray<NSString *> *suffixes = [NSMutableArray array];
    NSMutableSet<NSString *> *used = [NSMutableSet set];
    std::vector<std::optional<FileID>> originals;
    for (auto &item : sidecars) {
        NSString *name = [item.language stringByAppendingPathExtension:item.file.pathExtension];
        NSString *suffix = name;
        for (NSUInteger n = 2; [used containsObject:suffix.lowercaseString]; ++n) suffix = numberedName(name, n);
        [used addObject:suffix.lowercaseString];
        [suffixes addObject:suffix];
        originals.push_back(identity(item.file));
    }
    NSMutableArray<NSURL *> *saved = [NSMutableArray array];
    files.subtitleSuffixes = suffixes;
    NSURL *result = files.publishGroup(src, dst, [&](NSURL *movie, bool replace) {
        if (!replace && identity(movie)) return Placement::occupied;
        NSString *stem = movie.lastPathComponent.stringByDeletingPathExtension;
        Placement status = Placement::saved;
        for (NSUInteger i = 0; i < sidecars.size(); ++i) {
            NSString *name = [stem stringByAppendingFormat:@".%@", suffixes[i]];
            auto target = [movie.URLByDeletingLastPathComponent URLByAppendingPathComponent:name];
            status = placeExclusive(sidecars[i].file, target);
            if (status != Placement::saved) break;
            [saved addObject:target];
        }
        if (status == Placement::saved) status = files.placeMovie(src, movie, replace);
        if (status == Placement::saved) return status;
        // A competing export can take the name after the directory scan.
        // Roll back this group's staged files before trying the next movie name.
        for (NSUInteger i = 0; i < saved.count; ++i) {
            if (identity(saved[i]) != originals[i] ||
                placeExclusive(saved[i], sidecars[i].file) != Placement::saved) status = Placement::failed;
        }
        [saved removeAllObjects];
        return status;
    });
    *urls = saved;
    return result;
}
