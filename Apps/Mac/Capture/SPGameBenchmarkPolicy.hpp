#pragma once

#include <algorithm>
#include <array>

namespace sp::gameCheck {
constexpr int sampleCount = 20;
struct Timing {
    double median = 0, p95 = 0;
};
inline Timing summarize(std::array<double, sampleCount> values) {
    std::sort(values.begin(), values.end());
    return {(values[9] + values[10]) / 2, values[18]};
}
struct Plan {
    bool predict = false, interpolate = false, scale = false;
};

// Leave 25% for presentation and other work. This is a processing
// recommendation, not a guarantee that capture or the game can keep up.
inline Plan recommend(int targetFPS, Timing prediction, Timing interpolation, Timing duo, Timing scale) {
    if (targetFPS <= 0) return {};
    const double perInput = 0.75 * 2000.0 / targetFPS;
    const auto fits = [=](Timing sample) { return sample.p95 > 0 && sample.p95 <= perInput; };
    if (fits(prediction)) return {true, false, fits(duo)};
    if (fits(interpolation)) return {false, true, false};
    // A scale-only plan may receive one source every display refresh.
    return {false, false, scale.p95 > 0 && scale.p95 <= perInput * 0.5};
}
} // namespace sp::gameCheck
