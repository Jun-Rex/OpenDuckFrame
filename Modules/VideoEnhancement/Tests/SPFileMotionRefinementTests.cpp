#include "SPFileMotionRefinement.hpp"
#include <cassert>
#include <chrono>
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
            // A flat model region provides no evidence of visible motion.
            // Only the independently verified screen-fixed title can change.
            auto expected = model;
            for (int y = 32; y < 36; ++y)
                for (int x = 400; x < 440; ++x)
                    if (x < 408 || (x >= 424 && x < 428) || (x >= 432 && x < 436))
                        *expected.frame().y(x, y) = *a.frame().y(x, y);
            assert(out.pixels == expected.pixels);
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

void slowPan(int dx) {
    // Analytic motion gives a reference independent of the resampling filter.
    auto luma = [](double x, int y) {
        return 120 + 28 * std::sin(1.4 * x + .6 * y) + 24 * std::sin(.9 * x + 2.1 * y);
    };
    auto a = source(0, 0), b = source(dx, 0);
    for (int y = 176; y < 216; ++y)
        for (int x = 176; x < 600; ++x) {
            *a.frame().y(x, y) = std::lround(luma(x, y));
            *b.frame().y(x, y) = std::lround(luma(x - dx, y));
        }
    // A disocclusion at the future endpoint breaks correspondence.
    *b.frame().y(483, 192) = 235;
    PairAnalysis pair;
    for (int e = 1; e < 8; ++e) {
        if (dx * e % 8 == 0) continue;
        Image model;
        const double shift = dx * e / 8.;
        for (int y = 176; y < 216; ++y)
            for (int x = 192; x < 584; ++x) {
                int soft = std::lround(120 + .65 * (luma(x - shift, y) - 120));
                if (x >= 400 && x < 416) soft = 120;
                if (x >= 416 && x < 432) soft = 240 - soft;
                *model.frame().y(x, y) = soft;
            }
        auto out = model;
        refine(a.frame(), b.frame(), out.frame(), w, h, full, e, pair);
        int before = 0, after = 0;
        for (int y = 176; y < 216; ++y) {
            for (int x = 192; x < 400; ++x) {
                int truth = std::lround(luma(x - shift, y));
                before += std::abs(*model.frame().y(x, y) - truth);
                after += std::abs(*out.frame().y(x, y) - truth);
            }
            for (int x = 400; x < 432; ++x)
                assert(*out.frame().y(x, y) == *model.frame().y(x, y));
        }
        for (int y = 192; y < 196; ++y)
            for (int x = 480; x < 488; ++x)
                assert(*out.frame().y(x, y) == *model.frame().y(x, y));
        assert(after * 4 < before * 3);
        assert(pair.move.x == dx && pair.move.y == 0);
        assert(!memcmp(out.frame().uv.data, model.frame().uv.data, stride * h / 2));
    }
}

void titlesWithoutPan() {
    auto a = source(0, 0), b = source(0, 0);
    Image model;
    for (int y = 92; y < 96; ++y)
        for (int x = 320; x < 336; ++x) {
            int ink = (x & 1) ? 232 : 18;
            *a.frame().y(x, y) = *b.frame().y(x, y) = ink;
            *model.frame().y(x, y) = x < 328 ? (ink + 128) / 2 : 250 - ink;
        }
    // A one-pixel-wide stroke on a changing background: only two
    // 2x2 cells match exactly, and the second is occluded mid-frame.
    for (int y = 92; y < 94; ++y)
        for (int x = 340; x < 344; ++x) {
            int ink = x & 1 ? 232 : 18;
            *a.frame().y(x, y) = *b.frame().y(x, y) = ink;
            *model.frame().y(x, y) = x < 342 ? (ink + 128) / 2 : 250 - ink;
        }
    *b.frame().y(337, 92) = 235;
    PairAnalysis pair;
    for (int e = 1; e <= 7; ++e) {
        auto out = model;
        refine(a.frame(), b.frame(), out.frame(), w, h, full, e, pair);
        assert(!pair.move.moved());
        for (int y = 92; y < 96; ++y)
            for (int x = 320; x < 336; ++x)
                assert(*out.frame().y(x, y) == *(x < 328 ? a : model).frame().y(x, y));
        for (int y = 92; y < 94; ++y)
            for (int x = 340; x < 344; ++x)
                assert(*out.frame().y(x, y) == *(x < 342 ? a : model).frame().y(x, y));
    }
}

void ambiguousPan() {
    Image a, b, model;
    for (int y = 0; y < h; ++y) {
        for (int x = 0; x < w; ++x) {
            *a.frame().y(x, y) = (x & 4) ? 164 : 70;
            *b.frame().y(x, y) = ((x + 1) & 4) ? 164 : 70;
            *model.frame().y(x, y) = (x & 4) ? 145 : 96;
        }
    }
    PairAnalysis pair;
    auto out = model;
    refine(a.frame(), b.frame(), out.frame(), w, h, full, 3, pair);
    assert(!pair.move.moved());
    assert(out.pixels == model.pixels);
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

// Full-res captures often include a large high-contrast layer over a
// solid matte. The motion bounds do not begin at the frame origin.
constexpr Rect layerBox{552, 144, 1288, 920};
constexpr int hdStride = 1920 + 13, hdHeight = 1080;
struct Layer {
    std::vector<uint8_t> pixels = std::vector<uint8_t>(hdStride * hdHeight * 3 / 2, 0xcd);
    Frame frame() { return {{pixels.data(), hdStride}, {pixels.data() + hdStride * hdHeight, hdStride}}; }

    Layer() = default;
    Layer(int dx, int dy, bool colored) {
        auto f = frame();
        for (int y = layerBox.top; y < layerBox.bottom; ++y)
            memset(f.y(layerBox.left, y), 24, layerBox.width());
        for (int y = layerBox.top / 2; y < layerBox.bottom / 2; ++y)
            for (int x = layerBox.left; x < layerBox.right; x += 2) {
                *f.uv(x, y) = 90;
                *f.uv(x + 1, y) = 172;
            }
        // Odd layer origin and thin strokes exercise both cell edges.
        for (int y = 0; y < 680; ++y)
            for (int x = 0; x < 640; ++x) {
                bool ink = x == 0 || y == 0 || x == 639 || y == 679 ||
                           (y % 16 < 12 && (x % 11 == 1 || x % 11 == 5 || y % 16 == 7));
                if (ink) *f.y(601 + x + dx, 193 + y + dy) = 232;
            }
        if (colored) {
            for (int y = 0; y < 341; ++y)
                for (int x = 0; x < 642; x += 2) {
                    *f.uv(600 + x + dx, 96 + y + dy / 2) = 100 + y % 31;
                    *f.uv(601 + x + dx, 96 + y + dy / 2) = 112 + x % 15;
                }
        }
    }
};

void layerGroup(int dx, int dy, bool colored, unsigned mask) {
    Layer a(0, 0, colored), b(dx, dy, colored);
    auto before = a.pixels, after = b.pixels;
    Translation plan;
    assert(planTranslation(a.frame(), b.frame(), layerBox, mask, plan));
    assert(plan.move.x == dx && plan.move.y == dy);
    for (int e = 1; e <= 7; ++e) {
        if (!(mask & (1u << e))) continue;
        Layer out, truth(dx * e / 8, dy * e / 8, colored);
        renderTranslation(a.frame(), out.frame(), layerBox, e, plan);
        assert(out.pixels == truth.pixels); // Includes padding, both planes and the entire exterior.
    }
    assert(a.pixels == before && b.pixels == after);
}

void invalidGroup() {
    Layer a(0, 0, false), b(8, 0, false);
    Translation plan;
    auto valid = [&](unsigned mask) {
        return planTranslation(a.frame(), b.frame(), layerBox, mask, plan);
    };
    assert(!valid(0) && !valid(1) && !valid(0x100u) && !valid(0x102u));
    assert(!planTranslation(a.frame(), a.frame(), layerBox, 0xfe, plan));
    assert(!planTranslation(a.frame(), b.frame(), {602, 144, 1288, 920}, 0xfe, plan));
    // A single altered luma or chroma byte inside, outside, or at the edge
    // is enough to reject the whole group.
    for (auto p : {b.frame().y(755, 300), b.frame().y(557, 785),
                   b.frame().uv(1011, 263), b.frame().uv(554, 454)}) {
        *p ^= 1;
        assert(!valid(0xfe) && !valid(1u << 4));
        *p ^= 1;
    }
    *a.frame().y(1272, 600) = *b.frame().y(1272, 600) = 235;
    assert(!valid(0xfe)); // Stationary content outside the moving layer.
    a = Layer(0, 0, false);
    b = Layer(2, 0, false);
    assert(valid(1u << 4));
    assert(!valid((1u << 4) | (1u << 5))); // Fractional Y in one requested phase.
    a = Layer(0, 0, true);
    b = Layer(8, 0, true);
    assert(valid(1u << 4));
    assert(!valid((1u << 4) | (1u << 5))); // Fractional UV with nonuniform color.
    assert(!planTranslation(b.frame(), a.frame(), layerBox, 0xfe, plan));
    *b.frame().uv(901, 246) ^= 1;
    assert(!valid(1u << 4));
}

void timeLayerGroup() {
    using Clock = std::chrono::steady_clock;
    Layer a(0, 0, false), b(8, 0, false), out[4];
    constexpr int phases[] = {1, 3, 5, 7};
    double verify[17], render[17];
    Translation plan;
    for (int n = 0; n < 17; ++n) {
        const auto start = Clock::now();
        assert(planTranslation(a.frame(), b.frame(), layerBox, 0xaa, plan));
        const auto checked = Clock::now();
        for (int i = 0; i < 4; ++i)
            renderTranslation(a.frame(), out[i].frame(), layerBox, phases[i], plan);
        const auto done = Clock::now();
        verify[n] = std::chrono::duration<double, std::micro>(checked - start).count();
        render[n] = std::chrono::duration<double, std::micro>(done - checked).count();
    }
    for (int i = 0; i < 4; ++i) assert(out[i].pixels == Layer(phases[i], 0, false).pixels);
    std::sort(verify, verify + 17);
    std::sort(render, render + 17);
    std::printf("1080p 640x680 layer: median verify %.1f us, render 4 phases %.1f us\n", verify[8], render[8]);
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

static void verifyInkCells() {
    uint8_t block[4][16];
    Plane luma{&block[0][0],16};
    for (int dark=0; dark<64; ++dark) for (int light=0; light<64; ++light) {
        std::memset(block,128,sizeof(block));
        block[dark/16][dark%16]=55;
        block[light/16][light%16]=203;
        const bool same=dark!=light && dark/32==light/32 && dark%16/2==light%16/2;
        assert(hasInk(luma,0,0)==same);
    }
}

static void compareRowGroups() {
    constexpr int width=2050,height=1086,pitch=width+19;
    constexpr Rect box{0,0,width,height};
    std::vector<uint8_t> left(pitch*height*3/2,0x5a), right=left, generated=left;
    auto frame=[](std::vector<uint8_t> &v) -> Frame {
        return {{v.data(),pitch},{v.data()+pitch*height,pitch}};
    };
    for (int y=0;y<height+height/2;++y) for (int x=0;x<width;++x) {
        const int i=y*pitch+x;
        left[i]=texture(x,y);
        right[i]=x<width/2 ? left[i] : texture(x-12,y);
        generated[i]=uint8_t((left[i]+right[i])/2+3);
    }
    // A hard subtitle straddles the first proposed boundary. The next
    // candidate runs through a solid occluder. Keep the original ordering
    // at both edges and accept another seam when the outline is gone.
    const int seam=height/16*4;
    for (int y=seam-4;y<seam+8;++y) for(int x=0;x<48;++x) {
        const int i=y*pitch+x;
        left[i]=right[i]=(x%4<2 ? 20 : 226);
        generated[i]=y>=seam+4 ? 100 : (x%4<2 ? 50 : 180);
    }
    Frame a=frame(left),b=frame(right);
    assert(!canSplitRows(a.y,b.y,box,seam));
    assert(!canSplitRows(a.y,b.y,box,seam+8));
    assert(canSplitRows(a.y,b.y,box,seam+12));
    for (int eighth=0;eighth<=7;++eighth) {
        auto serial=generated,parallel=generated;
        PairAnalysis pair;
        if (eighth) refine(a,b,frame(parallel),width,height,box,eighth,pair);
        else refineBands(a,b,frame(parallel),width,height,box,0,pair);
        refineRows(a,b,frame(serial),width,height,box,eighth,pair);
        assert(serial==parallel);
    }
}

int main() {
    verifyInkCells();
    compareRowGroups();
    pan(192, 48);
    pan(-136, -40);
    pan(24, 0);  // Odd luma offsets must not be rounded to whole UV pixels.
    pan(10, 0);  // An occluded fractional shift must stay with the model.
    for (int dx : {1, -1, 2, -3}) slowPan(dx);
    titlesWithoutPan();
    ambiguousPan();
    occlusion();
    object();
    layerGroup(8, 0, false, 0xfe);
    layerGroup(-8, 8, false, 0xfe);
    layerGroup(0, -8, false, 0xfe);
    layerGroup(16, 0, true, 0xfe);
    layerGroup(16, -16, true, 0xfe);
    layerGroup(-8, 0, true, 0x54);
    invalidGroup();
    timeLayerGroup();
    puts("PASS file motion refinement: 7 phases, fractional translation, ambiguous pans, subtitles, occlusions, chroma and padding");
}
