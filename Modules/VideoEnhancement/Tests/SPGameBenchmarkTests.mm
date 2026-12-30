#import "SPGameBenchmark.h"
#import "SPGameBenchmarkPolicy.hpp"
#include <cassert>
#include <cstdio>
#include <dlfcn.h>

@protocol GameCheckAvailability
+ (BOOL)isSupported;
@end

static void checkPolicy() {
    using namespace sp::gameCheck;
    std::array<double,sampleCount> input;
    for (int i=0; i<sampleCount; ++i) input[i] = sampleCount-i;
    auto values = summarize(input);
    assert(values.median==10.5 && values.p95==19);
    Timing good{4,6}, moderate{8,13}, heavy{18,27};
    auto a = recommend(60,good,good,moderate,good);
    assert(a.predict && !a.interpolate && a.scale);
    auto b = recommend(120,good,good,moderate,good);
    assert(b.predict && !b.interpolate && !b.scale);
    auto c = recommend(120,heavy,good,{},good);
    assert(c.interpolate && !c.predict && !c.scale);
    auto d = recommend(120,{},{},{},good);
    assert(!d.predict && !d.interpolate && d.scale);
    auto e = recommend(120,{},{},{},moderate);
    assert(!e.predict && !e.interpolate && !e.scale);
    auto f = recommend(60,{},{},good,{});
    assert(!f.predict && !f.interpolate && !f.scale);
}

int main(int argc,char **argv) { @autoreleasepool {
    checkPolicy();
    puts("Game performance recommendation and P95 budget checks passed.");
    if (argc==1) return 0;
    assert(argc==2);
    if (!dlopen(argv[1],RTLD_NOW|RTLD_LOCAL)) {
        fprintf(stderr,"%s\n",dlerror()); return 2;
    }
    Class type=NSClassFromString(@"SPGameBenchmark");
    Class<GameCheckAvailability> engine = NSClassFromString(@"SPLowLatencyEngine");
    assert(type && engine);
    NSOperationQueue *queue=[NSOperationQueue new];
    queue.maxConcurrentOperationCount=1;
    SPGameBenchmark *cancelled=[[type alloc] initWithDisplayHz:120];
    [cancelled cancel];
    [queue addOperations:@[cancelled] waitUntilFinished:YES];
    assert(cancelled.cancelled && cancelled.finished && !cancelled.timings.count);
    for (int hz : {60,120}) {
        SPGameBenchmark *job=[[type alloc] initWithDisplayHz:hz];
        [queue addOperations:@[job] waitUntilFinished:YES];
        assert(job.finished && !job.cancelled && job.targetFPS==hz);
        NSDictionary *report=@{@"targetFPS":@(hz),@"timings":job.timings,@"scaler":job.scalerID,
            @"predict":@(job.usePrediction),@"interpolate":@(job.useInterpolation),@"scale":@(job.useScaling)};
        NSData *data=[NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingSortedKeys error:nullptr];
        fwrite(data.bytes,1,data.length,stdout); putchar('\n'); fflush(stdout);
        assert(job.timings[@"scale"] && job.scalerID.length);
        if ([engine isSupported])
            assert(job.timings[@"interpolate"] && job.timings[@"predict"] && job.timings[@"duo"]);
        assert(!job.usePrediction || job.timings[@"predict"]);
        assert(!job.useInterpolation || job.timings[@"interpolate"]);
        assert(!job.usePrediction || !job.useScaling || job.timings[@"duo"]);
        for (NSArray<NSNumber *> *pair in job.timings.allValues)
            assert(pair.count==2 && pair[0].doubleValue>0 && pair[1].doubleValue>=pair[0].doubleValue);
    }
}}
