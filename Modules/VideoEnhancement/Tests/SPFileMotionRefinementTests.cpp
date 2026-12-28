#include "SPFileMotionRefinement.hpp"
#include <cassert>
#include <cstdio>
#include <vector>

using namespace SPFileMotion;

namespace {
// Deliberately leave partial edge blocks and unaligned, padded rows.
constexpr int w = 1298, h = 482, stride = w + 13;
constexpr Rect full{0, 0, w, h};
struct Image {
    std::vector<uint8_t> pixels = std::vector<uint8_t>(stride * (h + h / 2), 190);
    Frame frame() { return {{pixels.data(), stride}, {pixels.data() + stride * h, stride}}; }
};

int texture(int x, int y) {
    uint32_t hash = uint32_t(x + 771 + y * 7837) * 0x9e3779b9u;
    hash = (hash ^ (hash >> 16)) * 0x85ebca6bu;
    return 70 + ((hash >> 17) % 96);
}

Image source(int dx, int dy) {
    Image image;
    auto frame = image.frame();
    for (int y = 0; y < h; ++y)
        for (int x = 0; x < w; ++x) *frame.y(x, y) = texture(x - dx, y - dy);
    for (int y = 0; y < h / 2; ++y)
        for (int x = 0; x < w; ++x) *frame.uv(x, y) = 30 * (x & 1) + texture(x - dx, y - dy / 2);
    return image;
}

void pan(int dx, int dy) {
    auto a = source(0, 0), b = source(dx, dy);
    // Screen-fixed strokes. Simulate softened strokes, a solid occluder,
    // opposite-polarity stripes, and both types of partial occlusion
    // within a single 8x4 block.
    Image model;
    for (int y = 32; y < 36; ++y) {
        for (int x = 400; x < 440; ++x) {
            int stroke = x & 1 ? 232 : 18;
            *a.frame().y(x, y) = *b.frame().y(x, y) = stroke;
            auto &pixel = *model.frame().y(x, y);
            pixel = (stroke + 128) / 2;
            if ((x >= 408 && x < 416) || (x >= 428 && x < 432)) pixel = 128;
            if ((x >= 416 && x < 424) || x >= 436) pixel = 250 - stroke;
        }
    }
    auto before = a.pixels, after = b.pixels;
    PairAnalysis pair;
    for (int e = 1; e <= 7; ++e) {
        auto out = model;
        refine(a.frame(), b.frame(), out.frame(), w, h, full, e, pair);
        assert(pair.move.x == dx && pair.move.y == dy);
        if (dx * e % 8 || dy * e % 8) {
            assert(out.pixels == model.pixels);
            continue;
        }
        for (int y = 32; y < 36; ++y)
            for (int x = 400; x < 440; ++x) {
                const bool visible = x < 408 || (x >= 424 && x < 428) || (x >= 432 && x < 436);
                assert(*out.frame().y(x, y) == *(visible ? a : model).frame().y(x, y));
            }
        const int hx = dx * e / 8, hy = dy * e / 8;
        // Compare against the known intermediate location, never an endpoint.
        for (int y = 128; y < 352; ++y) {
            for (int x = 248; x < w - 248; ++x) {
                assert(*out.frame().y(x, y) == texture(x - hx, y - hy));
                auto expected = (hx | hy) & 1 ? *model.frame().uv(x, y / 2)
                                              : *a.frame().uv(x - hx, (y - hy) / 2);
                assert(*out.frame().uv(x, y / 2) == expected);
            }
        }
        for (int y = 0; y < h + h / 2; ++y)
            for (int x = w; x < stride; ++x) assert(out.pixels[y * stride + x] == 190);
    }
    assert(a.pixels == before && b.pixels == after);
}

void occlusion() {
    auto a = source(0, 0), b = source(48, 0);
    Image out;
    // At 3/8 the future reference lies 30 pixels to the right. One
    // disocclusion invalidates the entire block, including both UV bytes.
    *b.frame().y(400 + 30, 80) = 235;
    PairAnalysis pair;
    refine(a.frame(), b.frame(), out.frame(), w, h, full, 3, pair);
    assert(pair.move.x == 48);
    for (int y = 80; y < 84; ++y)
        for (int x = 400; x < 408; ++x) {
            assert(*out.frame().y(x, y) == 190);
            assert(*out.frame().uv(x, y / 2) == 190);
        }
}

void object() {
    Image a, b;
    for (int y = 48; y < 72; ++y)
        for (int x = 32; x < 56; ++x) {
            *a.frame().y(x, y) = *b.frame().y(x + 128, y + 16) = 36;
            *a.frame().uv(x, y / 2) = *b.frame().uv(x + 128, y / 2 + 8) = (x & 1) ? 96 : 160;
        }
    PairAnalysis pair;
    for (int e = 1; e <= 7; ++e) {
        Image out;
        refine(a.frame(), b.frame(), out.frame(), w, h, {0, 0, 192, 128}, e, pair);
        for (int y = 0; y < 128; ++y)
            for (int x = 0; x < 192; ++x) {
                const int u = x - 16 * e, v = y - 2 * e;
                const bool inside = u >= 32 && u < 56 && v >= 48 && v < 72;
                assert(*out.frame().y(x, y) == (inside ? 36 : 190));
                assert(*out.frame().uv(x, y / 2) == (inside ? ((x & 1) ? 96 : 160) : 190));
            }
    }
}
} // namespace

int main() {
    pan(192, 48);
    pan(-136, -40);
    pan(24, 0);  // Odd luma offsets must not be rounded to whole UV pixels.
    pan(10, 0);  // Subpixel offsets must stay with the model.
    occlusion();
    object();
    puts("PASS file motion refinement: 7 phases, translation, subtitles, occlusions, chroma and padding");
}
