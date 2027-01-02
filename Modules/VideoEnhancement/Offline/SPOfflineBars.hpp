#pragma once
#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <optional>
#include <utility>
#include <vector>

namespace sp::offline {
// Even, half-open coordinates relative to the clean aperture.
struct BarRect {
    int left, top, right, bottom;
    bool operator==(const BarRect &) const = default;
    int area() const { return (right-left) * (bottom-top); }
    // Compression can smear a detected edge a few lines past the picture. The original fills those lines.
    bool holds(BarRect b, int smear = 8) const {
        return b.left >= left-smear && b.top >= top-smear && b.right <= right+smear && b.bottom <= bottom+smear;
    }
    BarRect united(BarRect b) const {
        return {std::min(left,b.left), std::min(top,b.top), std::max(right,b.right), std::max(bottom,b.bottom)};
    }
};

struct BarDetection {
    BarRect rect;
    bool trusted;
};

// Pitches in 16-bit words. Look across every pair of rows and columns, checking
// both luma lines of each sampled P010 block, including a one-pixel bright rule.
inline std::optional<BarDetection> detectBars(const uint16_t *y, size_t pitch, const uint16_t *uv, size_t uvPitch,
                                              int left, int top, int width, int height) {
    y += top*pitch + left;
    uv += top/2*uvPitch + left;
    auto contrast = [&](int x, int row) {
        const auto *p = y + row*pitch + x, *c = uv + row/2*uvPitch + x;
        auto delta = [](uint16_t word, int code) { return std::abs((word >> 6) - code); };
        return std::max({delta(p[0],64), delta(p[1],64), delta(p[pitch],64), delta(p[pitch+1],64),
                         delta(c[0],512), delta(c[1],512)});
    };
    // Measured on 2 Mb/s to 4K encodes: smears reach 16 lines into a bar, but past the nearest two
    // they stay under `edge` in most of the line. The picture's own first line is above it throughout.
    constexpr int noise = 4, edge = 24, smearPairs = 16 / 2;
    bool black = true;
    struct Inset { int line; bool sharp, clean; };
    auto inset = [&](bool vertical, bool reverse, int begin, int end) -> Inset {
        int depth = vertical ? width : height, step = 2 * std::max(1, (end-begin) / 256);
        int samples = (end - begin + step - 1) / step;
        int first = -1, lit = 0, faint = 0;
        std::pair<int, int> recent[smearPairs]{}; // not counted, they may be smears
        for (int d = 0; d < depth; d += 2) {
            int line = reverse ? depth-2-d : d, over = 0, above = 0;
            for (int i = begin; i < end && over*2 < samples; i += step) {
                int value = vertical ? contrast(line,i) : contrast(i,line);
                above += value > noise;
                over += value > edge;
            }
            if (above) black = false;
            bool sharp = over*2 >= samples;
            // Captions and logos may sit in a bar. More than they cover is a dark part of the picture.
            int most = samples * std::max(0, d/2-smearPairs) / 12;
            if (sharp && lit <= most) return {d, true, faint <= most};
            if (first < 0 && over*12 >= samples) first = d;
            if (sharp) break;
            auto last = std::exchange(recent[d/2 % smearPairs], {over, above});
            lit += last.first;
            faint += last.second;
        }
        return {first, false, false};
    };
    Inset t = inset(false, false, 0, width), l = inset(true, false, 0, height), b, r;
    if (black) return std::nullopt;
    // A portrait covers less than half of every row, so measure its rows between its columns, and
    // a shallow letterbox the other way round.
    auto rows = [&] { b = inset(false, true, std::max(0, l.line), width - std::max(0, r.line)); };
    auto columns = [&] { r = inset(true, true, std::max(0, t.line), height - std::max(0, b.line)); };
    if (!t.sharp && l.sharp) {
        r = inset(true, true, 0, height);
        t = inset(false, false, l.line, width - std::max(0, r.line));
        rows();
    } else {
        b = inset(false, true, 0, width);
        if (t.sharp && !l.sharp) l = inset(true, false, t.line, height - std::max(0, b.line));
        columns();
    }
    // Too dark to tell. A few lights say nothing about the edges.
    if (t.line < 0 && l.line < 0) return std::nullopt;
    for (auto side : {&t, &l, &b, &r}) side->line = std::max(0, side->line);
    bool trusted = std::abs(l.line - r.line) <= 8 && std::abs(t.line - b.line) <= 8;
    for (auto &side : {t, l, b, r}) trusted &= side.sharp && side.clean;
    return BarDetection{{l.line, t.line, width - r.line, height - b.line}, trusted};
}

class BarTracker {
    BarRect full;
    std::optional<BarRect> current, candidate;
    BarRect inner{};
    double since = 0;
    std::vector<BarRect> confirmed;

    BarRect confirm(BarRect rect) {
        if (rect != full && std::find(confirmed.begin(), confirmed.end(), rect) == confirmed.end())
            confirmed.push_back(rect);
        candidate.reset();
        current = rect;
        return rect;
    }

public:
    explicit BarTracker(BarRect full) : full(full) {}

    BarRect pair(std::optional<BarDetection> a, std::optional<BarDetection> b, double seconds) {
        bool trusted = a && b && a->trusted && b->trusted;
        BarRect required = a ? a->rect : current.value_or(full);
        if (b) required = a ? required.united(b->rect) : b->rect;
        if (!current) return confirm(trusted ? required : full);
        if (!current->holds(required)) {
            BarRect next = full;
            for (auto rect : confirmed)
                if (rect.holds(required) && rect.area() < next.area()) next = rect;
            candidate.reset();
            current = next;
        } else if (!trusted || required.holds(*current, 4)) { // a few lines aren't worth a new session
            candidate.reset();
        } else {
            // Track the full range on each edge so repeated small steps cannot drift.
            if (candidate) {
                candidate = candidate->united(required);
                inner = {std::max(inner.left, required.left), std::max(inner.top, required.top),
                         std::min(inner.right, required.right), std::min(inner.bottom, required.bottom)};
            }
            if (!candidate || inner.left - candidate->left > 4 || inner.top - candidate->top > 4 ||
                candidate->right - inner.right > 4 || candidate->bottom - inner.bottom > 4) {
                candidate = inner = required;
                since = seconds;
            } else if (seconds - since >= 1) return confirm(inner);
        }
        return *current;
    }
};
}
