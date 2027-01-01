#import <AVFoundation/AVFoundation.h>
#include <cassert>
#include <cstdlib>

// usage: SPOfflineJoinedFixture IN OUT START END [[+IN] START END]...
// Joins parts of movies without encoding them again, as editors do. Every part becomes an edit of its own.
// +IN takes the parts after it from another movie.
int main(int argc, char **argv) {
    assert(argc >= 7);
    @autoreleasepool {
        __block AVURLAsset *asset = nil; // A track does not keep its movie alive.
        auto open = ^(const char *path) {
            asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:@(path)] options:@{AVURLAssetPreferPreciseDurationAndTimingKey:@YES}];
            return [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
        };
        AVAssetTrack *video = open(argv[1]);
        AVMutableComposition *joined = [AVMutableComposition composition];
        AVMutableCompositionTrack *track = [joined addMutableTrackWithMediaType:AVMediaTypeVideo preferredTrackID:kCMPersistentTrackID_Invalid];
        for (int i = 3; i < argc; i += 2) {
            if (*argv[i] == '+') video = open(argv[i++] + 1);
            assert(i + 1 < argc);
            CMTime start = CMTimeMakeWithSeconds(atof(argv[i]), 30000), end = CMTimeMakeWithSeconds(atof(argv[i+1]), 30000);
            assert([track insertTimeRange:CMTimeRangeFromTimeToTime(start, end) ofTrack:video atTime:track.timeRange.duration error:nil]);
        }
        AVAssetExportSession *session = [AVAssetExportSession exportSessionWithAsset:joined presetName:AVAssetExportPresetPassthrough];
        session.outputURL = [NSURL fileURLWithPath:@(argv[2])];
        session.outputFileType = AVFileTypeQuickTimeMovie;
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        [session exportAsynchronouslyWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
        dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
        assert(session.status == AVAssetExportSessionStatusCompleted);
    }
}
