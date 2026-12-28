#pragma once
#include <algorithm>
#include <cmath>
#include <cstdint>

namespace sp {
// The coarse model and its Metal passes share a single frame deadline.
// Intermittent overruns also matter. Count three in the last eight calls.
struct GameMotionBudget {
    double retryAfter = 0;
    unsigned retrySeconds = 2, onTime = 0;
    uint8_t late = 0;

    bool available(double now) const { return now >= retryAfter; }

    void record(double now, bool success, double elapsedMs, double budgetMs) {
        const bool slow = elapsedMs > budgetMs;
        late = uint8_t((late << 1) | slow);
        if (!success || __builtin_popcount(unsigned(late)) >= 3) {
            retryAfter = now + retrySeconds;
            retrySeconds = std::min(32u, 2 * retrySeconds);
            late = onTime = 0;
        } else {
            onTime = slow ? 0 : std::min(8u, onTime + 1);
            if (onTime == 8) retrySeconds = 2;
        }
    }
};

// Ratio of candidate slots, not an estimate of frames shown. A half-step
// forecast cannot see the next capture. Use only motion already observed.
struct GamePredictionPolicy {
    int share = 60;
    int suppressed = 0;
    double dx = 0, dy = 0;
    int64_t previousHost = 0;

    int target(int ceiling) const { return std::min(share, ceiling); }

    // A measurement of the previous pan must refer to an adjacent pair.
    // Never compare two pans across a skipped capture or an engine restart.
    bool observe(double x, double y, double confidence, bool usable, bool inputVeto,
                 bool overBudget, int64_t first, int64_t second) {
        const double before = std::hypot(dx, dy), speed = std::hypot(x, y);
        const bool turn = previousHost && previousHost == first && before >= 3 && speed >= 3 &&
            dx*x + dy*y < 0.5 * before * speed;
        dx = x; dy = y;
        previousHost = usable && second > first ? second : 0;
        if (inputVeto || turn) {
            share = 25;
            ++suppressed;
            return true;
        }
        // Keep sampling after a still, a cut or a long GPU task so we can
        // recover. Raise the prediction share gradually on coherent motion.
        if (!usable || confidence < 0.45 || overBudget)
            share = std::max(25, share - 25);
        else if (confidence >= 0.75)
            share = std::min(100, share + 10);
        else
            share = std::max(40, share - 5);
        return false;
    }
};
}
