#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

/// Renders an enhanced copy of a local movie. Not tied to playback: no frame is
/// dropped or reduced to keep up with a clock, and the source is never modified.

typedef NS_ENUM(NSInteger, SPOfflineUpscale) {
    SPOfflineUpscaleNone = 0,
    SPOfflineUpscale1440 = 1440,   // fits inside 2560 x 1440, or 1440 x 2560 for portrait
    SPOfflineUpscale2160 = 2160,   // fits inside 3840 x 2160, or 2160 x 3840 for portrait
};

typedef NS_ENUM(NSInteger, SPOfflineRate) {
    SPOfflineRateOriginal = 0,
    SPOfflineRateTwice = 2,
    SPOfflineRate60 = 60,
    SPOfflineRate120 = 120,
};

typedef NS_ENUM(NSInteger, SPOfflineCleanup) {
    SPOfflineCleanupNone = 0,
    SPOfflineCleanupNoise = 1,
    SPOfflineCleanupCompression = 2,
    SPOfflineCleanupLightNoise = 3, // leaves most film grain and skin texture
};

typedef NS_ENUM(NSInteger, SPOfflineCodec) {
    SPOfflineCodecHEVC10 = 0,      // .mp4, 10-bit
    SPOfflineCodecProRes422HQ = 1, // .mov
};

/// How much data an HEVC picture gets. ProRes has a rate of its own.
typedef NS_ENUM(NSInteger, SPOfflineBitrate) {
    SPOfflineBitrateHigh = 0,
    SPOfflineBitrateMedium = 1, // half of it; 4K at 60 FPS fits HEVC level 5.2
    SPOfflineBitrateLow = 2,    // a third; 4K at 60 FPS fits level 5.1, the one most TVs play
};

typedef NS_ENUM(NSInteger, SPOfflinePhase) {
    SPOfflinePhasePreparing = 0,
    SPOfflinePhaseRendering = 1,
    SPOfflinePhaseFinishing = 2,
};

FOUNDATION_EXPORT NSErrorDomain const SPOfflineErrorDomain;
typedef NS_ERROR_ENUM(SPOfflineErrorDomain, SPOfflineError) {
    SPOfflineErrorUnsupportedSystem = 1,
    SPOfflineErrorUnreadable = 2,      // damaged, no video track, or unsupported container
    SPOfflineErrorProtected = 3,
    SPOfflineErrorHDR = 4,
    SPOfflineErrorInterlaced = 5,
    SPOfflineErrorUnsupportedSize = 6,
    SPOfflineErrorNothingToDo = 7,     // no requested change, or target not larger than the source
    SPOfflineErrorUnsupportedRate = 8,
    SPOfflineErrorDiskSpace = 9,
    SPOfflineErrorProcessing = 10,
    SPOfflineErrorWriting = 11,
    SPOfflineErrorCancelled = 12,
    SPOfflineErrorSourceChanged = 13,
    SPOfflineErrorIncompleteSource = 14,
    SPOfflineErrorDolbyVision = 15,
    SPOfflineErrorLinearHDR = 16,
    SPOfflineErrorHDRBitDepth = 17,
    SPOfflineErrorCleanup = 18,        // the cleaned pictures were not usable
    SPOfflineErrorHDRMetadata = 19,
    SPOfflineErrorUnsupportedOutput = 20, // the system refuses this picture, sound or subtitle format
};

typedef NS_ENUM(NSInteger, SPOfflineTrackHandling) {
    SPOfflineTrackHandlingKeep,
    SPOfflineTrackHandlingTranscode,
    SPOfflineTrackHandlingSidecar,
    SPOfflineTrackHandlingUnsupported,
};

@interface SPOfflineTrack : NSObject
/// "video", "audio", "subtitle" or "chapters". Handling describes the default MP4 export.
@property (nonatomic, copy, readonly) NSString *type;
@property (nonatomic, copy, readonly) NSString *language;
@property (nonatomic, copy, readonly) NSString *title;
@property (nonatomic, copy, readonly) NSString *codec;
@property (nonatomic, readonly) BOOL defaultTrack;
@property (nonatomic, readonly) SPOfflineTrackHandling handling;
/// ASS has both an embedded text track and a styled sidecar.
@property (nonatomic, copy, readonly, nullable) NSString *sidecarExtension;
/// A MOV holds some text tracks that an MP4 can't.
- (BOOL)isKeptInCodec:(SPOfflineCodec)codec NS_SWIFT_NAME(isKept(in:));
@end

@interface SPOfflineMediaInfo : NSObject
@property (nonatomic, copy, readonly) NSArray<SPOfflineTrack *> *tracks;
/// Upright display dimensions, after rotation and pixel aspect ratio.
@property (nonatomic, readonly) CGSize displaySize;
@property (nonatomic, readonly) double nominalFrameRate;
@property (nonatomic, readonly) double duration;
@property (nonatomic, readonly) BOOL hasAudio;
/// The selected HEVC track uses the hev1 sample entry, which a system
/// reader or comparison player can recognize but fail to decode.
@property (nonatomic, readonly) BOOL hasHEV1Video;
/// The exported base layer: "sdr", "hdr10" or "hlg".
@property (nonatomic, copy, readonly) NSString *dynamicRange;
/// "5", "8.1", "8.4" or empty.
@property (nonatomic, copy, readonly) NSString *dolbyVision;
@property (nonatomic, readonly) BOOL hdr10Plus;
/// What an export in this format can't keep. The property below describes the default HEVC export.
- (BOOL)dropsDynamicMetadataInCodec:(SPOfflineCodec)codec NS_SWIFT_NAME(dropsDynamicMetadata(in:));
@property (nonatomic, readonly) BOOL dropsDynamicMetadata;
/// Its HDR10 metadata describes a PQ picture, but the movie names no transfer function. Exported as SDR before 0.31.
@property (nonatomic, readonly) BOOL assumesPQ;
- (BOOL)supportsRate:(SPOfflineRate)rate slowdown:(NSInteger)slowdown NS_SWIFT_NAME(supportsRate(_:slowdown:));
- (double)outputFrameRateForRate:(SPOfflineRate)rate slowdown:(NSInteger)slowdown NS_SWIFT_NAME(outputFrameRate(for:slowdown:));
/// Upright output dimensions for a choice; CGSizeZero when that choice does not apply.
- (CGSize)outputSizeForUpscale:(SPOfflineUpscale)upscale NS_SWIFT_NAME(outputSize(for:));
/// The displayed picture already fills that size, so there is nothing to upscale.
- (BOOL)reachesUpscale:(SPOfflineUpscale)upscale NS_SWIFT_NAME(reaches(_:));
/// Completion runs on the main queue. Rejections use SPOfflineError codes.
+ (void)inspectURL:(NSURL *)url
        completion:(void (NS_SWIFT_UI_ACTOR ^)(SPOfflineMediaInfo * _Nullable info, NSError * _Nullable error))completion;
- (instancetype)init NS_UNAVAILABLE;
@end

@interface SPOfflineRequest : NSObject <NSCopying>
@property (nonatomic, copy) NSURL *sourceURL;
/// Must differ from the source. Only the file present here at start may be replaced.
/// If the destination changes during rendering, the result gets a numbered sibling name.
@property (nonatomic, copy) NSURL *destinationURL;
@property (nonatomic) SPOfflineUpscale upscale;
@property (nonatomic) SPOfflineRate rate;
@property (nonatomic) NSInteger slowdown; // 1, 2 or 4
@property (nonatomic) double startTime;
@property (nonatomic) double duration; // Source seconds. Zero runs to the end.
@property (nonatomic) BOOL keepsProgress;
/// The exporter's content fingerprint, shared with saved-result and transfer checks.
@property (nonatomic, copy, nullable) NSString *sourceFingerprint;
/// Space for a downloaded original being saved on the same volume.
@property (nonatomic) int64_t additionalBytes;
@property (nonatomic) SPOfflineCleanup cleanup; // Before anything else, at the source size.
/// Hand-drawn animation: new pictures go between drawings, also when each is held for a few pictures.
@property (nonatomic) BOOL animation;
@property (nonatomic) SPOfflineCodec codec;
@property (nonatomic) SPOfflineBitrate bitrate;
/// 0...1, at the output size. The same sharpening as the Sharpness control for windows and displays.
@property (nonatomic) double sharpness;
/// Nil by default. When set, only the file with this file number may be replaced at the destination.
/// Any other file there stays and the result gets a numbered sibling name. Zero replaces nothing.
@property (nonatomic, copy, nullable) NSNumber *replaceableFile;
/// A late collision can redirect publication to a numbered path held by
/// another job. Called off the main thread. Nil result means lookup failed.
@property (nonatomic, copy, nullable) NSNumber * _Nullable (^reservedSibling)(NSURL *candidate);
/// Zero selects the default (full speed and unrestricted frame concurrency).
@property (nonatomic) NSUInteger loadPercent;
@property (nonatomic) NSUInteger threads;
@property (nonatomic) BOOL pauseOnBattery;
@property (nonatomic) BOOL pauseWhenHot;
/// Main queue. Nil reason means rendering has resumed.
@property (nonatomic, copy, nullable) void (NS_SWIFT_UI_ACTOR ^pauseChanged)(NSString * _Nullable reason);
@end

/// The same admission estimate and collision policy for copies staged on another volume.
@interface SPOfflineMediaInfo (Space)
- (int64_t)estimatedBytesForRequest:(SPOfflineRequest *)request NS_SWIFT_NAME(estimatedBytes(for:));
@end

NS_SWIFT_SENDABLE
@interface SPOfflinePlacement : NSObject
- (nullable instancetype)initWithRequest:(SPOfflineRequest *)request error:(NSError **)error;
- (nullable NSURL *)publishTemporaryFile:(NSURL *)file;
- (nullable NSURL *)publishTemporaryFile:(NSURL *)file subtitleSuffixes:(NSArray<NSString *> *)suffixes;
@end

@interface SPOfflineProgress : NSObject
@property (nonatomic, readonly) SPOfflinePhase phase;
@property (nonatomic, readonly) double fraction;          // 0...1 within the whole job
@property (nonatomic, readonly) double secondsRemaining;  // negative while unknown
@end

@interface SPOfflineRender : NSObject
@property (class, nonatomic, readonly) BOOL supportsFrameDoubling;
+ (BOOL)supportsCleanup:(SPOfflineCleanup)cleanup NS_SWIFT_NAME(supportsCleanup(_:));
/// Source seconds per wall second after warm-up. Both estimates are zero until available.
@property (atomic, readonly) double processingRate;
- (int64_t)estimatedBytesForWholeMovie;
/// Actual destination, including any collision suffix. Nil until successful publication.
@property (atomic, copy, readonly, nullable) NSURL *outputURL;
@property (atomic, copy, readonly) NSArray<NSURL *> *sidecarURLs;
/// Also set when dynamic metadata first appears after the start. Complete with outputURL.
@property (atomic, readonly) BOOL droppedDynamicMetadata;
- (instancetype)initWithRequest:(SPOfflineRequest *)request NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
/// One use per object. Both blocks run on the main queue; completion runs exactly once.
- (void)startWithProgress:(void (NS_SWIFT_UI_ACTOR ^)(SPOfflineProgress *progress))progress
               completion:(void (NS_SWIFT_UI_ACTOR ^)(NSError * _Nullable error))completion;
/// Stop before publication, report SPOfflineErrorCancelled and discard progress.
- (void)cancel;
/// Like cancel, but keep completed video segments when keepsProgress is set.
- (void)suspend;
/// A job cancelled while the encoder starts removes its temporary folder after completion.
/// Runs the block on the main queue once no job has that left to do, so a process can exit cleanly.
+ (void)afterCleanup:(void (^)(void))block;
@end

NS_ASSUME_NONNULL_END
