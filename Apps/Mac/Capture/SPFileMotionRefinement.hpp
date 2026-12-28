#pragma once
#include <arm_neon.h>
#include <algorithm>
#include <cstdint>
#include <cstring>
#include <cmath>

// File-only refinement for the requested eighths. Coordinates are active NV12 bytes (including
// both chroma channels), with positive row strides independent of row padding.
// The caller holds both read locks and the exclusive output lock throughout.
namespace SPFileMotion {
struct Plane {
    uint8_t *data;
    size_t stride;
    uint8_t *operator()(int x, int y) const { return data + y * stride + x; }
};
struct Frame {
    Plane y, uv;
};
struct Rect {
    int left, top, right, bottom;
    int width() const { return right - left; }
    int height() const { return bottom - top; }
};
struct Shift {
    int x = 0, y = 0;
    bool moved() const { return x || y; }
};

// Shared only by the serial repairs for one original pair. Never reuse
// correspondence or bounds across a seek, a new pair or a new submission.
struct PairAnalysis {
    Rect box{};
    Shift move{};
    int delta = 0;
    bool boundsReady = false, analyzed = false;
};

// On a flat backdrop a small fast object can disappear in the generated
// midpoint. Only reconstruct a translation if the displaced image matches
// exactly, including chroma, and every other pixel is the same background.
// Require whole-pixel offsets on both Y and UV at the requested time.
inline void translateSingleObject(Frame a, Frame b, Frame dst, Rect box, int eighth) {
    const auto bg = *a.y(box.left, box.top);
    auto allBackground = [&](const uint8_t *pixels) {
        return !vmaxvq_u8(veorq_u8(vld1q_u8(pixels), vdupq_n_u8(bg)));
    };
    auto bounds = [&](Plane frame) {
        Rect out{box.right, box.bottom, box.left, box.top};
        for (int y = box.top; y < box.bottom; y++) {
            auto row = frame(0, y);
            // A foreground touching either edge is already disqualified.
            if (row[box.left] != bg || row[box.right - 1] != bg) return box;
            int x = box.left;
            while (x + 16 <= box.right && allBackground(row + x)) x += 16;
            while (x < box.right && row[x] == bg) ++x;
            if (x == box.right) continue;
            int last = box.right;
            while (last - x >= 16 && allBackground(row + last - 16)) last -= 16;
            while (row[last - 1] == bg) --last;
            out.left = std::min(out.left, x);
            out.right = std::max(out.right, last);
            out.top = std::min(out.top, y);
            out.bottom = y + 1;
        }
        return out;
    };
    Rect u = bounds(a.y), v = bounds(b.y);
    int dx = v.left - u.left, dy = v.top - u.top;
    if (std::min(u.left, v.left) <= box.left || std::min(u.top, v.top) <= box.top ||
        std::max(u.right, v.right) >= box.right || std::max(u.bottom, v.bottom) >= box.bottom ||
        u.width() < 8 || u.height() < 8 || u.width() != v.width() || u.height() != v.height() ||
        (dx * eighth) % 16 || (dy * eighth) % 16 || !(dx || dy))
        return;
    u.left &= ~1;
    u.right = (u.right + 1) & ~1;
    u.top &= ~1;
    u.bottom = (u.bottom + 1) & ~1;
    for (int p = 0; p < 2; p++) {
        Plane before = p ? a.uv : a.y, after = p ? b.uv : b.y;
        const auto *background = before(box.left, box.top >> p);
        for (int y = box.top >> p; y < (box.bottom >> p); y++) {
            auto old = before(0, y);
            auto now = after(0, y);
            if (y >= (u.top >> p) && y < (u.bottom >> p) &&
                memcmp(old + u.left, after(u.left + dx, y + dy / (1 << p)), u.width()))
                return;
            for (int x = box.left; x < box.right; x++) {
                int color = background[p ? x & 1 : 0];
                if ((y < (u.top >> p) || y >= (u.bottom >> p) || x < u.left || x >= u.right) && old[x] != color)
                    return;
                if ((y < ((u.top + dy) >> p) || y >= ((u.bottom + dy) >> p) || x < u.left + dx ||
                     x >= u.right + dx) &&
                    now[x] != color)
                    return;
            }
        }
    }
    for (int p = 0; p < 2; p++) {
        Plane before = p ? a.uv : a.y, out = p ? dst.uv : dst.y;
        const auto *background = before(box.left, box.top >> p);
        for (int y = box.top >> p; y < (box.bottom >> p); y++) {
            auto row = out(0, y);
            for (int x = box.left; x < box.right; x++) row[x] = background[p ? x & 1 : 0];
            int sy = y - dy * eighth / (8 << p);
            if (sy >= (u.top >> p) && sy < (u.bottom >> p))
                memcpy(row + u.left + dx * eighth / 8, before(u.left, sy), u.width());
        }
    }
}

// Sample 12 independent 16x16 patches, comparing four rows each.
// Reject weak or ambiguous matches and require an absolute majority
// for the same even displacement.
inline Shift camera(Plane a, Plane b, int width, int height) {
    if (width < 480 || height < 180) return {};
    Shift shifts[12];
    int votes[12] = {}, count = 0;
    int xs = std::min(240, width / 5 - 8) & ~1, ys = std::min(64, height / 4 - 8) & ~1;
    for (int i = 0; i < 12; i++) {
        int x = (i % 4 + 1) * width / 5 - 8, y = (i / 4 + 1) * height / 4 - 8;
        if (!memcmp(a(x, y), b(x, y), 16)) continue;
        const auto *r = a(x, y);
        auto lohi = std::minmax_element(r, r + 16);
        if ((*lohi.second - *lohi.first) < 28) continue;
        constexpr int maxSAD = 200, margin = 48;
        int best = maxSAD + margin + 1, second = best;
        Shift shift;
        for (int dy = -ys; dy <= ys; dy += 2) {
            const auto *q = b(x, y + dy);
            for (int base = -xs; base <= xs; base += 32) {
                // Reject 16 even offsets together using the same three
                // taps as the scalar test. Leave the short tail scalar.
                int end = std::min(base + 30, xs);
                if (end == base + 30) {
                    auto first = vabdq_u8(vld2q_u8(q + base).val[0], vdupq_n_u8(r[0]));
                    auto mid = vabdq_u8(vld2q_u8(q + base + 6).val[1], vdupq_n_u8(r[7]));
                    auto last = vabdq_u8(vld2q_u8(q + base + 14).val[1], vdupq_n_u8(r[15]));
                    if (vminvq_u8(vmaxq_u8(vmaxq_u8(first, mid), last)) > 8) continue;
                }
                for (int dx = base; dx <= end; dx += 2) {
                    if (std::abs(r[0] - q[dx]) > 8 || std::abs(r[15] - q[dx + 15]) > 8 ||
                        std::abs(r[7] - q[dx + 7]) > 8)
                        continue;
                    int score = 0;
                    for (int row = 0; row < 16; row += 5) {
                        auto s = a(x, y + row), t = b(x + dx, y + dy + row);
                        score += vaddlvq_u8(vabdq_u8(vld1q_u8(s), vld1q_u8(t)));
                        if (score > second) break;
                    }
                    if (score < best) {
                        second = best;
                        best = score;
                        shift = {dx, dy};
                    } else
                        second = std::min(second, score);
                }
            }
        }
        if (best > maxSAD || second <= best + margin || !shift.moved()) continue;
        int j = 0;
        while (j < count && (shifts[j].x != shift.x || shifts[j].y != shift.y)) ++j;
        if (j == count) shifts[count++] = shift;
        if (++votes[j] >= 7) return shift;
    }
    return {};
}

// Only nominate an exposure change if at least 29 of 40 samples
// agree. Every affected block must still match that offset exactly.
inline int fade(Plane a, Plane b, int width, int height) {
    int votes[129] = {};
    for (int y = 1; y <= 5; y++)
        for (int x = 1; x <= 8; x++) {
            int i = width * x / 9, j = height * y / 6, d = *b(i, j) - *a(i, j);
            if (std::abs(d) > 1 && std::abs(d) <= 64 && ++votes[d + 64] >= 29) return d;
        }
    return 0;
}

// No pan or fade. Process two independent 8x4 blocks together only if
// neither can contain outlined text. Text reads adjacent output pixels
// and must keep the original left-to-right order.
inline bool tryStillPair(Frame a, Frame b, Frame dst, int x, int y) {
    uint8x16_t u[4], v[4], m[4];
    auto maxY = vdupq_n_u8(0), invMinY = maxY, variation = maxY, error = maxY;
    for (int i = 0; i < 4; i++) {
        u[i] = vld1q_u8(a.y(x, y + i));
        if (i == 0 && vminvq_u8(u[i]) < 56 && vmaxvq_u8(u[i]) > 202) return false;
        v[i] = vld1q_u8(b.y(x, y + i));
        m[i] = vld1q_u8(dst.y(x, y + i));
        variation = vmaxq_u8(variation, vabdq_u8(u[i], v[i]));
        error = vmaxq_u8(error, vabdq_u8(u[i], m[i]));
        maxY = vmaxq_u8(maxY, u[i]);
        invMinY = vmaxq_u8(invMinY, vmvnq_u8(u[i]));
    }
    // Three pairwise maxima pack [variation L/R, error L/R, high L/R,
    // inverted low L/R]. Only lanes 0 and 1 of each decision are used.
    auto folded = vpmaxq_u8(vpmaxq_u8(variation, error), vpmaxq_u8(maxY, invMinY));
    auto stats = vpmax_u8(vget_low_u8(folded), vget_high_u8(folded));
    auto high = vext_u8(stats, stats, 4), low = vmvn_u8(vext_u8(stats, stats, 6));
    auto text = vand_u8(vclt_u8(low, vdup_n_u8(56)), vcgt_u8(high, vdup_n_u8(202)));
    if (vget_lane_u16(vreinterpret_u16_u8(text), 0)) return false;
    // A block eligible for still correction has variation <= 3 everywhere.
    // Its entire source is stable, so the unmasked extrema above are exact.
    auto err = vext_u8(stats, stats, 2);
    auto still = vand_u8(vcle_u8(stats, vdup_n_u8(3)), vcle_u8(err, vdup_n_u8(24)));
    auto gradient = vand_u8(vcgt_u8(stats, vdup_n_u8(0)),
                            vand_u8(vclt_u8(err, vdup_n_u8(2)), vclt_u8(vsub_u8(high, low), vdup_n_u8(8))));
    still = vbic_u8(still, gradient);
    if (!vget_lane_u16(vreinterpret_u16_u8(still), 0)) return true;
    auto soft = vorr_u8(vcgt_u8(stats, vdup_n_u8(2)), vcgt_u8(err, vdup_n_u8(12)));
    const uint8x16_t order = {0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1, 1, 1, 1};
    auto use = vqtbl1q_u8(vcombine_u8(still, still), order);
    auto taper = vqtbl1q_u8(vcombine_u8(soft, soft), order);
    for (int i = 0; i < 4; i++) {
        auto mean = vrhaddq_u8(u[i], v[i]);
        mean = vbslq_u8(taper, vrhaddq_u8(mean, m[i]), mean);
        vst1q_u8(dst.y(x, y + i), vbslq_u8(use, mean, m[i]));
    }
    for (int r = y / 2; r < y / 2 + 2; r++) {
        auto prev = vld1q_u8(a.uv(x, r)), next = vld1q_u8(b.uv(x, r)), mid = vld1q_u8(dst.uv(x, r));
        auto choose = vandq_u8(use, vcleq_u8(vabdq_u8(prev, next), vdupq_n_u8(4)));
        choose = vandq_u8(choose, vcleq_u8(vabdq_u8(mid, prev), vdupq_n_u8(24)));
        choose = vandq_u8(choose, vrev16q_u8(choose));
        vst1q_u8(dst.uv(x, r), vbslq_u8(choose, vrhaddq_u8(prev, next), mid));
    }
    return true;
}

inline void refine(Frame a, Frame b, Frame dst, int width, int height, Rect box,
                   int eighth, PairAnalysis &pair) {
    if (eighth < 1 || eighth > 7) return;
    // The motion bounds can enclose a fast object's entire trajectory.
    // No general still restoration inside a local object's path.
    if (int64_t(box.width()) * box.height() <= int64_t(width) * height / 4) {
        translateSingleObject(a, b, dst, box, eighth);
        return;
    }
    if (!pair.analyzed) {
        pair.delta = fade(a.y, b.y, width, height);
        if (!pair.delta) pair.move = camera(a.y, b.y, width, height);
        pair.analyzed = true;
    }
    const auto move = pair.move;
    const int delta = pair.delta;
    // Never round an offset onto the wrong pixel. Leave subpixel motion,
    // fractional fades and uncertain motion to the interpolation model.
    if (eighth != 4 && !move.moved()) return;
    if ((move.x * eighth) % 8 || (move.y * eighth) % 8) return;
    int hx = move.x * eighth / 8, hy = move.y * eighth / 8;
    int fx = move.x - hx, fy = move.y - hy;
    int left = std::max(hx, -fx), top = std::max(hy, -fy);
    int right = width - std::max(-hx, fx), bottom = height - std::max(-hy, fy);
    // One 8x4 block covers eight 2x2 chroma samples. Leave partial edges
    // to the model. All replacement values come from the two real frames.
    for (int y = box.top; y + 4 <= box.bottom; y += 4) {
        int nextWide = (!delta && !move.moved()) ? box.left : box.right;
        for (int x = box.left; x + 8 <= box.right; x += 8) {
            if (x >= nextWide && x + 16 <= box.right) {
                if (tryStillPair(a, b, dst, x, y)) {
                    x += 8;
                    continue;
                }
                // Retry after a short text run. Two consecutive misses leave this row on the ordered path.
                nextWide = (x == nextWide && x > box.left) ? box.right : x + 128;
            }
            uint8x8_t ua[4], ub[4], stable[4], out[4];
            uint8x8_t lowest = vdup_n_u8(255), highest = vdup_n_u8(0), diff = vdup_n_u8(0), peak = diff;
            for (int i = 0; i < 4; i++) {
                ua[i] = vld1_u8(a.y(x, y + i));
                ub[i] = vld1_u8(b.y(x, y + i));
                out[i] = vld1_u8(dst.y(x, y + i));
                auto d = vabd_u8(ua[i], ub[i]);
                diff = vmax_u8(diff, d);
                stable[i] = vcle_u8(d, vdup_n_u8(4));
                lowest = vmin_u8(lowest, vorr_u8(ua[i], vmvn_u8(stable[i])));
                highest = vmax_u8(highest, vand_u8(ua[i], stable[i]));
                peak = vmax_u8(peak, vabd_u8(out[i], ua[i]));
            }
            int variation = vmaxv_u8(diff), error = vmaxv_u8(peak);
            // Detect simultaneous stable dark and bright strokes, as in
            // outlined titles. A new foreground passing over an otherwise
            // fixed pattern must not be painted over by the background.
            bool text = vminv_u8(lowest) < 56 && vmaxv_u8(highest) > 202;
            if (text && !variation && move.moved()) {
                // Test polarity within each 2x2 cell. A visible stroke
                // next door cannot validate a reversed or hidden edge.
                auto low = vdup_n_u8(255), high = vdup_n_u8(0);
                for (int j = 0; j < 4; ++j) {
                    low = vmin_u8(low, vorr_u8(out[j], vcge_u8(ua[j], vdup_n_u8(56))));
                    high = vmax_u8(high, vand_u8(out[j], vcgt_u8(ua[j], vdup_n_u8(202))));
                }
                if (vmaxv_u8(high) - vminv_u8(low) >= 32) {
                    for (int i = 0; i < 4; i += 2) {
                        auto dark = [&](int j) { return vand_u8(out[j], vclt_u8(ua[j], vdup_n_u8(56))); };
                        auto light = [&](int j) { return vorr_u8(out[j], vcle_u8(ua[j], vdup_n_u8(202))); };
                        auto d = vmax_u8(dark(i), dark(i + 1)), l = vmin_u8(light(i), light(i + 1));
                        d = vmax_u8(d, vrev16_u8(d));
                        l = vmin_u8(l, vrev16_u8(l));
                        auto lo = vmin_u8(out[i], out[i + 1]), hi = vmax_u8(out[i], out[i + 1]);
                        lo = vmin_u8(lo, vrev16_u8(lo));
                        hi = vmax_u8(hi, vrev16_u8(hi));
                        auto visible = vand_u8(vcgt_u8(vsub_u8(hi, lo), vdup_n_u8(4)),
                                               vcgt_u8(vqsub_u8(l, d), vdup_n_u8(4)));
                        for (int j = i; j < i + 2; ++j)
                            vst1_u8(dst.y(x, y + j), vbsl_u8(visible, ua[j], out[j]));
                    }
                    continue;
                }
            }
            if (text) {
                // Require a visible edge in the generated frame. Matching
                // source strokes can be behind a solid foreground, even
                // when some other pixels in the same block are changing.
                for (int i = 0; i < 4; ++i) {
                    auto similar = [&](int px, int py) {
                        return vcle_u8(vabd_u8(out[i], vld1_u8(dst.y(px, py))), vdup_n_u8(4));
                    };
                    auto horizontal = vdup_n_u8(0), vertical = vdup_n_u8(0);
                    if (x > 0) horizontal = similar(x - 1, y + i);
                    if (x + 8 < width) horizontal = vorr_u8(horizontal, similar(x + 1, y + i));
                    if (y + i > 0) vertical = similar(x, y + i - 1);
                    if (y + i + 1 < height) vertical = vorr_u8(vertical, similar(x, y + i + 1));
                    auto stroke = vorr_u8(vclt_u8(ua[i], vdup_n_u8(56)), vcgt_u8(ua[i], vdup_n_u8(202)));
                    stable[i] = vbic_u8(vand_u8(stable[i], stroke), vand_u8(horizontal, vertical));
                    stable[i] = vand_u8(stable[i], vcle_u8(vabd_u8(ua[i], out[i]), vdup_n_u8(96)));
                }
            }
            // Suppress flickering in near-static texture. Leave subtle
            // moving gradients alone and taper uncertain corrections.
            bool still = variation <= 3 && error <= 24 && !move.moved() && !delta &&
                         (!variation || error >= 2 || vmaxv_u8(highest) - vminv_u8(lowest) >= 8);
            if (text || still) {
                for (int i = 0; i < 4; i++) {
                    auto avg = vrhadd_u8(ua[i], ub[i]);
                    if (!text && (variation > 2 || error > 12)) avg = vrhadd_u8(avg, out[i]);
                    vst1_u8(dst.y(x, y + i), vbsl_u8(stable[i], avg, out[i]));
                }
                for (int i = 0; i < 2; i++) {
                    auto u = vld1_u8(a.uv(x, y / 2 + i)), v = vld1_u8(b.uv(x, y / 2 + i)),
                         q = vld1_u8(dst.uv(x, y / 2 + i));
                    auto use = vand_u8(stable[i * 2], stable[i * 2 + 1]);
                    use = vand_u8(use, vcle_u8(vabd_u8(u, v), vdup_n_u8(4)));
                    use = vand_u8(use, vcle_u8(vabd_u8(q, u), vdup_n_u8(24)));
                    use = vand_u8(use, vrev16_u8(use));
                    vst1_u8(dst.uv(x, y / 2 + i), vbsl_u8(use, vrhadd_u8(u, v), q));
                }
                continue;
            }
            // A moving camera can expose a fixed foreground object over
            // a perfectly matching background. Do not project through a
            // patch that stayed put at both source times.
            if (move.moved() && variation <= 4) continue;
            // Verify the two projected patches against each other. Reject
            // disocclusions and unreliable matches, never warp one side alone.
            if ((!delta && !move.moved()) || x < left || y < top || x + 8 > right || y + 4 > bottom)
                continue;
            // Check correspondence before testing stationary foreground.
            // An exposure change still requires an exact match throughout.
            uint8x8_t past[4], future[4], residual[4];
            auto worst = vdup_n_u8(0);
            for (int i = 0; i < 4; ++i) {
                past[i] = vld1_u8(a.y(x - hx, y + i - hy));
                future[i] = vld1_u8(b.y(x + fx, y + i + fy));
                if (delta) {
                    auto change = vreinterpretq_s16_u16(vsubl_u8(future[i], past[i]));
                    residual[i] = vqmovun_s16(vabsq_s16(vsubq_s16(change, vdupq_n_s16(delta))));
                } else {
                    residual[i] = vabd_u8(past[i], future[i]);
                }
                worst = vmax_u8(worst, residual[i]);
            }
            const int mismatch = vmaxv_u8(worst);
            if (mismatch > (delta ? 0 : 12)) continue;
            // A small compression error in one chroma cell need not leave
            // the whole 8x4 block blurry. Keep the model's Y and UV in
            // that 2x2 cell. Reject more widespread disagreement.
            uint8x8_t keep[2] = {};
            if (mismatch > 4) {
                for (int r = 0; r < 2; ++r) {
                    auto bad = vcgt_u8(vmax_u8(residual[r*2], residual[r*2+1]), vdup_n_u8(4));
                    keep[r] = vorr_u8(bad, vrev16_u8(bad));
                }
                // A marked cell contributes two set bytes in exactly one row pair.
                if (vaddv_u8(vshr_n_u8(keep[0], 7)) + vaddv_u8(vshr_n_u8(keep[1], 7)) > 2) continue;
            }
            // An outline can straddle a block boundary, leaving only a
            // light or dark stroke here. Keep a softened stroke only if
            // another screen-aligned sample corroborates it.
            uint8x8_t fixed[4], ink[4];
            bool hasInk = vminv_u8(lowest) < 56 || vmaxv_u8(highest) > 202;
            if (move.moved()) {
                for (int i = 0; i < 4; ++i) {
                    fixed[i] = vand_u8(vceq_u8(ua[i], ub[i]), vceq_u8(ua[i], out[i]));
                    ink[i] = vdup_n_u8(0);
                    if (hasInk) {
                        auto stroke = vorr_u8(vclt_u8(ua[i], vdup_n_u8(56)), vcgt_u8(ua[i], vdup_n_u8(202)));
                        auto distance = vabd_u8(ua[i], out[i]);
                        stroke = vand_u8(stable[i], stroke);
                        ink[i] = vand_u8(stroke, vcle_u8(distance, vdup_n_u8(8)));
                        fixed[i] = vorr_u8(fixed[i], vand_u8(stroke, vcle_u8(distance, vdup_n_u8(24))));
                    }
                }
            }
            for (int i = 0; i < 4; ++i) {
                auto protect = keep[i/2];
                if (move.moved()) {
                    auto adjacent = vorr_u8(vext_u8(fixed[i], vdup_n_u8(0), 1), vext_u8(vdup_n_u8(0), fixed[i], 7));
                    if (i > 0) adjacent = vorr_u8(adjacent, fixed[i - 1]);
                    if (i < 3) adjacent = vorr_u8(adjacent, fixed[i + 1]);
                    protect = vorr_u8(protect, vorr_u8(ink[i], vand_u8(fixed[i], adjacent)));
                }
                stable[i] = protect;
                vst1_u8(dst.y(x, y + i), vbsl_u8(protect, out[i], vrhadd_u8(past[i], future[i])));
            }
            // A half-pixel UV shift stays with the original model output.
            if ((hx | hy) & 1) continue;
            for (int r = y / 2; r < y / 2 + 2; r++) {
                auto u = vld1_u8(a.uv(x - hx, r - hy / 2)), v = vld1_u8(b.uv(x + fx, r + fy / 2)),
                     q = vld1_u8(dst.uv(x, r));
                auto use = vcle_u8(vabd_u8(u, v), vdup_n_u8(4));
                int i = 2 * r - y;
                use = vbic_u8(use, vorr_u8(stable[i], stable[i + 1]));
                vst1_u8(dst.uv(x, r), vbsl_u8(vand_u8(use, vrev16_u8(use)), vrhadd_u8(u, v), q));
            }
        }
    }
}
} // namespace SPFileMotion
