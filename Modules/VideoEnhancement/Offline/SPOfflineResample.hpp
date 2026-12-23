#pragma once
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <vector>

namespace sp::offline {
enum class Filter { cubic, lanczos5 };

// Matches Tap in the runtime Metal source. Each destination coordinate has a
// contiguous run of taps, including repeated edge pixels.
struct Tap {
    uint32_t index;
    float weight;
};

struct Axis {
    uint32_t taps;
    std::vector<Tap> table;

    Axis(int from, int to, Filter filter) {
        const bool cubic = filter == Filter::cubic;
        // vImage starts from a float scale factor. Its reciprocal determines
        // which phase wins at a bin boundary, particularly on long rows.
        const double step = cubic ? double(from) / to : 1.0 / (float(to) / from);
        const double widen = std::max(step, 1.0);
        if (from == to) {
            taps = 1;
            for (int i = 0; i < to; ++i) table.push_back({uint32_t(i), 1});
            return;
        }
        taps = 2 * int(std::ceil((cubic ? 2 : 5) * widen));
        table.resize(size_t(to) * taps);
        // vImage bins Lanczos phases in 1/64 pixel steps, halving the
        // resolution at each further octave of minification.
        const double phases = std::ldexp(64., -std::ilogb(widen));
        for (int i = 0; i < to; ++i) {
            double center = (i + 0.5) * step - 0.5;
            if (!cubic) center = std::round(center * phases) / phases;
            const int first = int(std::floor(center)) - int(taps / 2) + 1;
            Tap *row = table.data() + size_t(i) * taps;
            float sum = 0;
            for (unsigned k = 0; k < taps; ++k) {
                const int x = first + int(k);
                const double d = std::abs(x - center) / widen;
                row[k].index = std::clamp(x, 0, from - 1);
                if (cubic) {
                    row[k].weight = d < 1 ? (1.5*d - 2.5)*d*d + 1 : d < 2 ? ((-0.5*d + 2.5)*d - 4)*d + 2 : 0;
                } else {
                    const double a = M_PI * d;
                    row[k].weight = d == 0 ? 1 : d >= 5 ? 0 : std::sin(a) * std::sin(a/5) * 5 / (a*a);
                }
                sum += row[k].weight;
            }
            for (unsigned k = 0; k < taps; ++k) row[k].weight /= sum;
        }
    }
};
}
