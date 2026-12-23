#import "../Offline/SPOfflineThrottle.h"
#include <cassert>
#include <cmath>
#include <future>
using namespace sp::offline;

int main() {
    assert(Throttle::rest(1, 100) == 0);
    assert(Throttle::rest(1, 10) == 9);
    assert(std::abs(Throttle::rest(.3, 30) - .7) < 1e-9);
    assert(std::abs(Throttle::rest(.6, 60) - .4) < 1e-9);
    using std::chrono::milliseconds;
    const auto busy = std::future_status::timeout, ready = std::future_status::ready;
    auto later = [](Throttle &throttle) { return std::async(std::launch::async, [&] { return throttle.begin(); }); };
    double now = 1;
    Throttle throttle(50, 0, [&] { return now; });
    assert(throttle.begin() && throttle.begin()); // stages share a stretch of work
    now += Throttle::stretch;
    auto third = later(throttle);
    assert(third.wait_for(milliseconds(30)) == busy); // it is over, so nothing new starts
    throttle.end();
    assert(third.wait_for(milliseconds(30)) == busy); // one stage still works
    throttle.end();
    assert(third.wait_for(milliseconds(30)) == busy); // now everything rests for as long
    now += Throttle::stretch;
    assert(third.get());
    now += 1;
    throttle.end();
    auto stopped = later(throttle);
    assert(stopped.wait_for(milliseconds(30)) == busy);
    throttle.cancel();
    assert(stopped.wait_for(milliseconds(500)) == ready && !stopped.get() && !throttle.begin());
    // On the real clock, two stages together stay within the share.
    Throttle shared(30, 0);
    std::mutex mutex;
    int working = 0, together = 0;
    double total = 0, start = 0;
    auto clock = [] { return NSProcessInfo.processInfo.systemUptime; };
    const double opened = clock();
    auto stage = [&](double seconds) {
        while (shared.begin()) {
            { std::lock_guard lock(mutex); if (!working++) start = clock(); else ++together; }
            [NSThread sleepForTimeInterval:seconds];
            { std::lock_guard lock(mutex); if (!--working) total += clock() - start; }
            shared.end();
        }
    };
    auto one = std::async(std::launch::async, stage, 0.01), two = std::async(std::launch::async, stage, 0.004);
    [NSThread sleepForTimeInterval:1.5];
    shared.cancel();
    one.get();
    two.get();
    const double share = total / (clock() - opened);
    printf("Busy %.0f%% of the time at 30%%, %d shared turns.\n", share * 100, together);
    assert(together && share > 0.1 && share < 0.4);
    Throttle serial(100, 1);
    assert(serial.limited() && !Throttle(100, 0).limited() && serial.begin());
    auto other = later(serial);
    assert(other.wait_for(milliseconds(50)) == busy);
    serial.end();
    assert(other.get());
    NSMutableArray *events = [NSMutableArray array];
    int checks = 0;
    Throttle paused(100, 0, {}, [&]() -> NSString * {
        ++checks;
        return checks <= 2 ? @"battery" : checks == 3 ? @"hot" : nil;
    }, ^(NSString *reason) { [events addObject:reason ?: @"resumed"]; });
    auto waitingForPower = std::async(std::launch::async, [&] { return paused.begin(); });
    auto waitingForCooling = std::async(std::launch::async, [&] { return paused.begin(); });
    assert(waitingForPower.get() && waitingForCooling.get());
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    assert(([events isEqual:@[@"battery", @"hot", @"resumed"]]));
    Throttle unplugged(30, 0, {}, [] { return @"battery"; });
    auto suspended = std::async(std::launch::async, [&] { return unplugged.begin(); });
    assert(suspended.wait_for(std::chrono::milliseconds(50)) == std::future_status::timeout);
    unplugged.cancel();
    assert(suspended.wait_for(std::chrono::milliseconds(500)) == std::future_status::ready && !suspended.get());
    puts("Offline throttle passed.");
}
