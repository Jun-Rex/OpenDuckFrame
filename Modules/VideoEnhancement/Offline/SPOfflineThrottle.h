#pragma once
#import <Foundation/Foundation.h>
#include <condition_variable>
#include <functional>
#include <mutex>

namespace sp::offline {
/// Limits how much of the time an export keeps this Mac busy. Stages run side by side
/// for a moment, then the whole pipeline rests: that gives other apps the machine and
/// finishes far sooner than stages taking turns.
class Throttle {
    using Now = std::function<double()>;
    using Reason = std::function<NSString *()>;
    unsigned load, limit, active = 0;
    double started = 0, until = 0; // the current stretch of work, and the end of the rest after the last one
    Now now;
    Reason reason;
    void (^changed)(NSString *);
    NSString *paused = nil;
    std::mutex mutex;
    std::condition_variable wake;
    bool stopped = false;

public:
    static constexpr double stretch = 0.06;
    Throttle(unsigned load, unsigned threads, Now now = {}, Reason reason = {}, void (^changed)(NSString *) = nil);
    static double rest(double busy, unsigned load);
    static NSString *pauseReason(bool battery, bool hot);
    dispatch_queue_t queue() const;
    /// Work that outlives its stage, such as a submitted GPU pass, must hold the stage's turn until it is done.
    bool limited() const { return load < 100 || limit; }
    /// Acquire only around frame work, never across a blocking handoff. False once cancelled.
    bool begin();
    void end();
    void cancel();
};
}
