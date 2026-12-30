#import <AVFoundation/AVFoundation.h>
#include <cassert>
#include <cstdlib>

// usage: SPOfflineJoinedFixture IN OUT START END [START END]...
// Joins parts of a movie without encoding them again, as editors do. Every part becomes an edit of its own.
int main(int argc, char **argv) {
    assert(argc >= 7 && argc % 2);
    @autoreleasepool {
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:@(argv[1])]
                                                options:@{AVURLAssetPreferPreciseDurationAndTimingKey:@YES}];
        AVAssetTrack *video = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
        AVMutableComposition *joined = [AVMutableComposition composition];
        AVMutableCompositionTrack *track = [joined addMutableTrackWithMediaType:AVMediaTypeVideo preferredTrackID:kCMPersistentTrackID_Invalid];
        for (int i = 3; i < argc; i += 2) {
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
