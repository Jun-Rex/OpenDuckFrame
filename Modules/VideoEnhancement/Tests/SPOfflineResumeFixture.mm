#import "../Offline/SPOfflineProgress.hpp"
#include <cassert>

using namespace sp::offline;

// Seed two real, closed GOPs to exercise finishing recovery without a GPU.
int main(int argc, char **argv) {
    assert(argc == 5);
    @autoreleasepool {
        auto file = [](const char *path) { return [NSURL fileURLWithPath:@(path)]; };
        NSURL *source = file(argv[1]), *target = file(argv[2]);
        Checkpoints saved;
        auto codec = [target.pathExtension isEqual:@"mov"] ? SPOfflineCodecProRes422HQ : SPOfflineCodecHEVC10;
        assert(saved.openFor(target, recipe(source, target, SPOfflineRateOriginal, 1, 0, 4, SPOfflineUpscaleNone, codec)));
        for (int i = 0; i < 2; ++i) {
            assert([NSFileManager.defaultManager copyItemAtURL:file(argv[3+i]) toURL:saved.segment(i) error:nil]);
            assert(saved.commit(CMTimeMake(i*2,1), CMTimeMake((i+1)*2,1), kCMTimeZero, i == 1));
        }
    }
}
