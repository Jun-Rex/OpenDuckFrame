#import "SPFileAppleSRScaler.h"
#import "SPAppleLowLatencySR.h"
#include <cassert>
#include <cstdio>

static void preflight(int source, int target, int expected) {
    __block int began=0, ended=0;
    NSError *error = nil;
    SPFileAppleSRScaler *sr = [[SPFileAppleSRScaler alloc] initWithSourceWidth:1920 sourceHeight:1080
        outputWidth:0 outputHeight:0 variant:@"none" picturesPerSecond:target sourceFPS:source
        onTiming:^(BOOL active) { if (active) ++began; else ++ended; } error:&error];
    assert(sr && !error && began == 1 && ended == 1);
    NSDictionary *stats=sr.submissionDiagnostics;
    NSData *report=[NSJSONSerialization dataWithJSONObject:stats options:NSJSONWritingSortedKeys error:nil];
    printf("%.*s\n",(int)report.length,(const char *)report.bytes);
    fflush(stdout);
    assert([stats[@"maxBatch"] intValue] == expected && ![stats[@"reusePlayback"] boolValue]);
    assert([stats[@"sourceFPS"] intValue] == source && [stats[@"requestedFPS"] intValue] == target);
    assert([stats[@"sampledPairs"] intValue] && [stats[@"sampledPictures"] intValue]);
    assert([stats[@"generationMs"] doubleValue] > 0 && [stats[@"scaleMs"] doubleValue] > 0);
    bool sufficient = [stats[@"complete"] boolValue] && [stats[@"pressure"] doubleValue] <= .9;
    assert(sr.tooSlow != sufficient && sr.usesNativePassthrough == !sufficient);
    assert(sr.outputWidth == (sufficient ? 2880 : 1920) && sr.outputHeight == (sufficient ? 1620 : 1080));

    CVPixelBufferRef src = nullptr;
    CVPixelBufferCreate(nullptr,1920,1080,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        (__bridge CFDictionaryRef)@{(id)kCVPixelBufferIOSurfacePropertiesKey:@{}},&src);
    assert(src && !sr.submittedPictures && !sr.failedPictures);
    CVBufferSetAttachment(src,kCVImageBufferYCbCrMatrixKey,kCVImageBufferYCbCrMatrix_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(src,kCVImageBufferColorPrimariesKey,kCVImageBufferColorPrimaries_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(src,kCVImageBufferTransferFunctionKey,kCVImageBufferTransferFunction_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    BOOL accepted=[sr submit:src ptsUs:100000 completion:^(CVPixelBufferRef output, NSError *failure) {
        assert(output && !failure && CVPixelBufferGetWidth(output) == size_t(sr.outputWidth));
        CVPixelBufferRelease(output);
        dispatch_semaphore_signal(done);
    }];
    assert(accepted && !dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)));
    assert(sr.submittedPictures==uint64_t(sufficient) && !sr.failedPictures);
    assert(!sufficient || sr.processingMicros);
    if (sufficient) {
        BOOL invalid = [sr submit:src ptsUs:INT64_MIN completion:^(CVPixelBufferRef output, NSError *failure) {
            assert(!output && failure);
            dispatch_semaphore_signal(done);
        }];
        assert(invalid && !dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)));
        assert(sr.submittedPictures == 2 && sr.failedPictures == 1);
    }
    CVPixelBufferRelease(src);
}

static void retryAndCancellation() {
    // A retry uses the in-progress movie as its workload. Never create an
    // extra synthetic generator or claim that simulated frames were measured.
    SPFileAppleSRScaler *retry = [[SPFileAppleSRScaler alloc] initWithSourceWidth:1920 sourceHeight:1080
        outputWidth:0 outputHeight:0 variant:@"none" picturesPerSecond:60 sourceFPS:25 onTiming:nil error:nil];
    NSDictionary *stats = retry.submissionDiagnostics;
    assert([stats[@"reusePlayback"] boolValue] && [stats[@"sampledPairs"] intValue] == 0);
    assert([stats[@"sampledPictures"] intValue] > 0 && [stats[@"generationMs"] doubleValue] == 0);
    SPAppleLowLatencySR *engine = [SPAppleLowLatencySR new];
    __weak SPAppleLowLatencySR *weakEngine = engine;
    __block int begins=0, ends=0;
    engine.fileInputRate = 25; engine.fileOutputRate = 60;
    engine.onTiming = ^(BOOL present) {
        if (present) { ++begins; [weakEngine invalidate]; }
        else ++ends;
    };
    NSError *error = nil;
    assert(![engine prepareWidth:1920 height:1080 scale:1.5 error:&error]);
    assert(begins == 1 && ends == 1 && error.code == 9);
    SPFileAppleSRScaler *held = [[SPFileAppleSRScaler alloc] initWithSourceWidth:1600 sourceHeight:900
        outputWidth:0 outputHeight:0 variant:@"none" picturesPerSecond:INFINITY
        besideFrameGeneration:YES onTiming:nil error:nil];
    assert(held.usesNativePassthrough && held.tooSlow && held.outputWidth == 1600 && held.outputHeight == 900);
    puts("PASS file SR retry, cancellation and full-source fallback");
}

int main() {
    @autoreleasepool {
        NSSize size = [SPAppleLowLatencySR automaticOutputForWidth:1920 height:1080];
        if (size.width != 2880 || size.height != 1620 ||
            [SPAppleLowLatencySR sessionWidthForWidth:1920 height:1080 scale:1.5] == 1920) {
            fprintf(stderr,"requires a split 1080p to 1620p Apple SR session\n");
            return 77;
        }
    }
    @autoreleasepool { preflight(25,50,1); }
    @autoreleasepool { preflight(25,60,3); }
    @autoreleasepool { preflight(24,60,2); }
    @autoreleasepool { retryAndCancellation(); }
}
