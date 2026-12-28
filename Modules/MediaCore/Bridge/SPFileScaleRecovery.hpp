#pragma once

#include <algorithm>
#include <cstdint>

namespace sp {

// Main-thread state for automatic file SR only. This clock never schedules
// playback. It decides when a background probe can share the current load.
struct FileScaleRecovery {
    enum class Preference { balanced, quality, smooth };
    struct Work { uint64_t count = 0, micros = 0, failed = 0; };
    Preference preference = Preference::balanced;
    Work last;
    double nextCheck = 0, retryAfter = 0;
    double pressure = 0;
    unsigned overload = 0, stable = 0, attempts = 0;
    unsigned backoff = 0;

    // A stable fallback to 2x may have room for SR even when the original
    // 60/120 Hz grid did not fit. Avoid competing with a stalled generator.
    static double effectiveFPS(double requested, double reduced) {
        return reduced > 0 ? std::min(requested, reduced) : requested;
    }

    void defer(double now) {
        const double delay = preference == Preference::quality ? 6 :
                             preference == Preference::smooth ? 20 : 10;
        retryAfter = now + std::min(180., delay * (1u << backoff));
        backoff = std::min(5u, backoff + 1);
        overload = stable = 0;
    }

    // A short stall or an isolated cancelled frame must not switch a plan.
    bool overloaded(Work current, double targetFPS) {
        const auto old = last;
        if (current.count < old.count || current.failed < old.failed || current.micros < old.micros) {
            last = current;
            overload = stable = 0;
            pressure = 0;
            return false;
        }
        // Accumulate across ticks even if the scaler is too slow to finish
        // six frames during a single tick.
        const auto count = current.count - old.count;
        if (count < 6) return false;
        last = current;
        pressure = double(current.micros - old.micros) * targetFPS / (1e6 * count);
        const bool failing = current.failed - old.failed >= (count + 3) / 4;
        const double limit = preference == Preference::smooth ? 0.96 : 1.05;
        if (failing || pressure > limit) {
            ++overload;
            stable = 0;
        } else {
            overload = 0;
            if (++stable >= 30) backoff = 0;
        }
        return overload >= (preference == Preference::quality ? 5u : 3u);
    }

    bool canRetry(double now, bool healthy) {
        if (!healthy) { stable = 0; return false; }
        ++stable;
        if (now < retryAfter || stable < (preference == Preference::smooth ? 5u : 3u))
            return false;
        ++attempts;
        defer(now);
        return true;
    }
};

} // namespace sp
