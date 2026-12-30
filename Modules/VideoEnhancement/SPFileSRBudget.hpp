#pragma once

#include "SPFrameBudgetGeneratorRate.hpp"
#include <algorithm>
#include <cmath>
#include <vector>
#include <utility>

namespace sp {

// The same microsecond clock and eighths as file playback. In a 25 -> 60
// timeline, multiple added pictures share one inference on the original pair.
struct FileSRWorkload {
    struct Pair {
        int64_t firstUs, secondUs;
        std::vector<double> phases;
    };
    std::vector<Pair> pairs;
    int pictures = 0, largestGroup = 0;

    static FileSRWorkload plan(double input, double output) {
        if (!std::isfinite(input) || !std::isfinite(output) || input < 2 ||
            output <= input || output > 240) return {};
        SPRateRequest request;
        request.kind = SPRateKind::FixedFPS;
        request.fps = spMake(std::llround(output * 1000000), 1000000);
        SPFileCadence cadence;
        if (!spFileRateAllowed(request.fps, input) || !cadence.reset(request, 1)) return {};
        FileSRWorkload work;
        const int count = std::max(1, int(std::lround(input * 0.5)));
        work.pictures = std::max(1, int(std::lround(count * output / input)));
        int64_t previous = 0;
        cadence.push(0, 1, 1);
        for (int i = 1; i <= count; ++i) {
            const int64_t now = std::llround(i * 1000000.0 / input);
            auto group = cadence.push(now, i + 1, 1);
            if (group.reject != SPScheduleReject::None) return {};
            Pair pair{previous, now, {}};
            for (auto event : group.events) {
                spFileEighthPhase(event);
                if (event.action == SPScheduleAction::Interpolate)
                    pair.phases.push_back(double(event.phase.num) / event.phase.den);
            }
            if (pair.phases.size() > 6) return {};
            work.largestGroup = std::max(work.largestGroup, int(pair.phases.size()));
            work.pairs.push_back(std::move(pair));
            previous = now;
        }
        return work;
    }
};

// File generation and scaling have separate serial queues. Each queue must
// keep up on its own while both run. Retain the 10% reserve and the measured
// cost of repeated slow pairs, discounting only one scheduling outlier.
inline double fileSRServiceSeconds(const std::vector<double> &samples) {
    if (samples.empty()) return 0;
    double sum = 0, high = 0, next = 0;
    for (double seconds : samples) {
        if (seconds < 0 || !std::isfinite(seconds)) return INFINITY;
        sum += seconds;
        if (seconds >= high) { next = high; high = seconds; }
        else next = std::max(next, seconds);
    }
    if (samples.size() >= 8) sum -= high - next;
    return sum / samples.size();
}

inline bool fileSRFits(double scaleSeconds, double pairSeconds, double output, double input) {
    return std::isfinite(output) && std::isfinite(input) &&
        scaleSeconds > 0 && output > 0 && pairSeconds >= 0 && input > 0 &&
        std::max(scaleSeconds * output, pairSeconds * input) <= 0.90;
}

} // namespace sp
