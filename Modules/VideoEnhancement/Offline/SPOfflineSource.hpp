#pragma once
#import "SPOfflineInternal.hpp"
#import "SPOfflinePublication.hpp"
#import "SPOfflineProgress.hpp"
#include <vector>

@interface SPOfflineTrack ()
@property(nonatomic, copy) NSString *type, *language, *title, *codec, *sidecarExtension;
@property(nonatomic) BOOL defaultTrack;
@property(nonatomic) SPOfflineTrackHandling handling;
@property(nonatomic) int index;
@property(nonatomic) AVAssetTrack *assetTrack;
@end

@interface SPOfflineMediaInfo ()
@property(nonatomic, copy) NSArray<SPOfflineTrack *> *tracks;
@property(nonatomic) CGSize displaySize;
@property(nonatomic) double nominalFrameRate, duration, videoRate, audioRate;
@property(nonatomic) BOOL hasAudio;
@property(nonatomic, copy) NSString *dynamicRange;
@property(nonatomic, copy) NSString *dolbyVision;
@property(nonatomic) BOOL hdr10Plus, assumesPQ;
@property(nonatomic) NSData *firstRPU;
/// The system may read the pictures with other colors than `colors`. The track describes them in part, with a
/// number the system has no name for, or, in SD, not at all.
@property(nonatomic) BOOL overridesColors;
/// The parts of a joined movie have different colors. `colors` are those of the last.
@property(nonatomic) BOOL mixesColors;
@property(nonatomic, readonly) BOOL hdr;
/// The video track is put together from several parts of its file.
@property(nonatomic, readonly) BOOL joined;
@property(nonatomic) NSURL *matroskaURL;
@property(nonatomic) NSDictionary *sourceIdentity;
- (NSError *)checkSource;
@property(nonatomic) CGAffineTransform transform;
@property(nonatomic) CMTime movieEnd, videoEnd;
@property(nonatomic) CMTime frameDuration, firstPTS;
@property(nonatomic) BOOL truncatedSegment;
@property(nonatomic) CMTimeScale timeScale;
@end

@protocol SPOfflineSamples
- (CMSampleBufferRef)copyNextSampleBuffer CF_RETURNS_RETAINED;
@property(nonatomic, readonly) NSError *error;
@end

namespace sp::offline {
struct AuxiliaryTrack {
    AVAssetReaderTrackOutput *reader = nil;
    AVAssetWriterInput *writer = nil;
    id<SPOfflineSamples> samples = nil;
    bool done = false;
};
struct Sidecar {
    NSURL *file;
    NSString *language;
};
struct SourceTracks {
    std::vector<AuxiliaryTrack> inputs;
    std::vector<Sidecar> sidecars;
    NSError *open(SPOfflineMediaInfo *info, AVAssetReader *reader, AVAssetWriter *writer,
                  NSURL *directory, CMTimeRange range, std::atomic_bool *cancelled);
    NSURL *publish(OutputFiles &files, SPOfflineRequest *request, NSArray<NSURL *> **urls);
};
NSDictionary *knownColors(NSDictionary *tags);
NSError *inspectHDR(SPOfflineMediaInfo *info, bool hdr, bool dolby);
NSError *inspectMatroska(SPOfflineMediaInfo *info, NSURL *url);
SPOfflineTrack *assetTrackInfo(AVAssetTrack *track);
bool containerAccepts(AVFileType container, CMFormatDescriptionRef format, AVMediaType type);
}

@interface SPOfflineMatroska : NSObject
/// Available only at true EOF when decoded timestamps confirm a regular video grid.
@property(nonatomic, readonly) CMTime regularVideoEnd;
- (NSError *)open:(SPOfflineMediaInfo *)info range:(CMTimeRange)range attributes:(NSDictionary *)attributes
        cancelled:(std::atomic_bool *)cancelled;
- (sp::offline::Frame)nextFrame:(NSError **)error;
@end
