#include "SPLiveSceneCut.hpp"
#include "SPRateSchedule.hpp"
#include <cstdio>
#include <cstdlib>

using namespace sp;
using Cell = SPFileSceneSignature::Cell;

static void check(bool ok, const char *name) {
    if (!ok) {
        std::fprintf(stderr, "FAIL: %s\n", name);
        std::exit(1);
    }
}

static constexpr Cell cool{120, 176, 80}, warm{120, 80, 176};
static constexpr int width = 320, height = 192;

template<typename Pattern>
static SPLiveVideoScene sample(OSType format, int bars, Pattern pixel) {
    CVPixelBufferRef frame = nullptr;
    check(CVPixelBufferCreate(nullptr, width, height, format, nullptr, &frame) == kCVReturnSuccess, "create");
    check(CVPixelBufferLockBaseAddress(frame, 0) == kCVReturnSuccess, "lock");
    const Cell black{uint8_t(format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ? 16 : 0), 128, 128};
    auto *luma = static_cast<uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(frame, 0));
    auto *color = static_cast<uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(frame, 1));
    const auto pitch = CVPixelBufferGetBytesPerRowOfPlane(frame, 0);
    for (int y = 0; y < height; y += 2) {
        for (int x = 0; x < width; x += 2) {
            const auto c = y < bars || y >= height-bars ? black : pixel(x, y);
            luma[x] = luma[x+1] = luma[pitch+x] = luma[pitch+x+1] = c.y;
            color[x] = c.u;
            color[x+1] = c.v;
        }
        luma += 2*pitch;
        color += CVPixelBufferGetBytesPerRowOfPlane(frame, 1);
    }
    const auto scene = spLiveVideoSceneLocked(frame);
    CVPixelBufferUnlockBaseAddress(frame, 0);
    const auto file = spFileSceneSignature(frame);
    CVPixelBufferRelease(frame);
    check(file.valid, "file scene sample");
    for (int i=0;i<file.count;++i)
        check(!file.cells[i].distance(scene.signature.cells[i]), "match file and live active picture");
    check(scene.signature.valid && scene.inset == size_t(bars), "detect active rows");
    return scene;
}

static void testLetterbox(OSType format) {
    const auto a = sample(format, 24, [](int, int) { return cool; });
    const auto b = sample(format, 24, [](int, int) { return warm; });
    check(b.cutFrom(a) && a.cutFrom(b), "letterboxed equal-luma colour cut");
    check(!a.cutFrom({}) && !a.cutFrom(a), "no history or identical frame");
    const auto full = sample(format, 0, [](int, int) { return warm; });
    check(!full.cutFrom(a) && full.changeFrom(a) < 0, "do not compare different sample areas");
    const auto flash = sample(format, 24, [](int, int) { return Cell{215, cool.u, cool.v}; });
    const auto captions = sample(format, 24, [](int x, int y) {
        return y > 138 && x % 12 < 8 ? Cell{235, 128, 128} : cool;
    });
    const auto controls = sample(format, 24, [](int x, int y) {
        return y >= 140 || (x > 125 && x < 195 && y > 60 && y < 120) ? warm : cool;
    });
    check(!flash.cutFrom(a) && !captions.cutFrom(a) && !controls.cutFrom(a), "no additional cut on overlays or exposure");

    for (int multiplier : {2, 4}) {
        SPRateRequest request;
        request.multiplier = multiplier;
        SPRateScheduler scheduler;
        check(scheduler.reset(request, 1, spMake(1, 2)), "reset");
        scheduler.push({spMake(0, 24), 1, 1});
        SPScheduleInput next{spMake(1, 24), 2, 1};
        next.sceneCutBefore = b.cutFrom(a);
        const auto cut = scheduler.push(next).events;
        check(cut.size() == size_t(multiplier), "cut preserves schedule");
        for (int i = 0; i < multiplier-1; ++i)
            check(cut[i].action == SPScheduleAction::Hold && cut[i].sourceIdentity == 1 &&
                  cut[i].skipReason == SPScheduleSkipReason::SceneCut, "hold the old shot");
        check(cut.back().action == SPScheduleAction::PresentSource && cut.back().sourceIdentity == 2 &&
              spCmp(cut.back().pts, next.pts) == 0, "preserve the new original and its timestamp");
        const auto resume = scheduler.push({spMake(2, 24), 3, 1}).events;
        check(resume.size() == size_t(multiplier) && resume[0].action == SPScheduleAction::Interpolate &&
              resume[0].frameA == 2 && resume[0].frameB == 3, "next pair resumes");
    }
}

static void testMotion() {
    const auto format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    const Cell middle{145, 100, 190}, edge{115, 90, 80};
    auto continuous = [](const SPLiveVideoScene &a, const SPLiveVideoScene &b) {
        check(spFileSceneCut(a.signature, b.signature), "motion must challenge the colour classifier");
        check(!a.cutFrom(b) && !b.cutFrom(a), "motion must not interrupt interpolation");
    };
    for (bool vertical : {false, true}) {
        auto left = [=](int x, int y) { return vertical ? y < height/2 : x < width/2; };
        const auto a = sample(format, 24, [=](int x, int y) { return left(x, y) ? cool : middle; });
        const auto b = sample(format, 24, [=](int x, int y) { return left(x, y) ? middle : edge; });
        continuous(a, b);
    }
    const auto wide = sample(format, 0, [=](int x, int y) {
        if (x < width/4 || x >= 3*width/4 || y < height/4 || y >= 3*height/4) return Cell{90, cool.u, cool.v};
        return x < width/2 ? middle : edge;
    });
    const auto close = sample(format, 0, [=](int x, int) { return x < width/2 ? middle : edge; });
    continuous(wide, close);

    // A centre crop can hide the background of a new shot. Reducing
    // the total error alone is not evidence that its subject matches.
    const auto changedSubject = sample(format, 0, [=](int x, int) {
        return x < width/2 ? Cell{145, 145, 190} : Cell{115, 135, 80};
    });
    check(changedSubject.cutFrom(wide) && wide.cutFrom(changedSubject), "different subject inside a similar zoom");

    // A similar change in mean brightness can still be a genuine cut.
    const auto side = sample(format, 24, [](int x, int) {
        return Cell{uint8_t(x < width/2 ? 134 : 80), 144, 128};
    });
    const auto top = sample(format, 24, [](int, int y) {
        return Cell{uint8_t(y < height/2 ? 166 : 112), 136, 128};
    });
    check(top.cutFrom(side) && side.cutFrom(top), "structural cut with exposure change");
}

// One white flash during a continuous pan. Both its onset and its
// disappearance can change the palette without changing the shot.
static void testPanWithFlash(int columns, int rows, int contrast, int u, int v, bool subtitle = false) {
    SPLiveVideoScene previous;
    for (int offset : {-10, 0, 10, 20, 30}) {
        auto current = sample(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, 24, [=](int x, int y) {
            if (subtitle && x >= 96 && x < 224 && y >= 136 && y < 148) {
                const bool text = y >= 138 && y < 146 && x % 10 < 6;
                return Cell{uint8_t(text ? 235 : 16), 128, 128};
            }
            int luma = 25 + (((x+offset+width)%width)/columns + y/rows)%4 * contrast;
            auto tint = [=](int c, int white) { return uint8_t(offset == 10 ? (4*c + white + 2)/5 : c); };
            return Cell{tint(luma, 235), tint(u, 128), tint(v, 128)};
        });
        check(!current.cutFrom(previous), "white flash while panning");
        current.change = current.changeFrom(previous);
        previous = current;
    }
}

// Two shots of one scene share a palette. Only the jump compared with the
// frame before tells them apart from motion.
static void testShotsWithinScene() {
    const auto format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    const Cell light{170, 120, 140}, dark{60, 132, 122};
    const auto wide = sample(format, 24, [=](int x, int y) { return (x/53 + y/29) % 2 ? light : dark; });
    const auto close = sample(format, 24, [=](int x, int y) { return (x/53 + y/29) % 2 ? dark : light; });
    const auto black = sample(format, 0, [](int, int) { return Cell{16, 128, 128}; });
    check(!spFileSceneCut(wide.signature, close.signature), "the palette alone does not separate these shots");
    check(spSceneJump(wide.signature, close.signature, 0), "a sudden change of structure is a cut");
    check(!spSceneJump(wide.signature, close.signature, -1), "the first pair has nothing to stand out from");
    check(!spSceneJump(wide.signature, close.signature, spSceneDistance(wide.signature, close.signature)),
          "sustained motion is not a run of cuts");
    check(spSceneJump(wide.signature, black.signature, 0) && spSceneJump(black.signature, wide.signature, 0), "cut to and from black");

    SPFileSceneTracker tracker;
    check(!tracker.push(wide.signature) && !tracker.push(wide.signature), "first and repeated frames");
    check(tracker.push(close.signature) && !tracker.push(close.signature), "report the new shot once");
    check(!tracker.push({}) && !tracker.push(wide.signature), "no history after an unreadable frame");
}

// A cut to a new bright background can keep much of a dark subject.
// Compare the other midtones too: a local panel over an unchanged scene
// must not produce the same decision.
static void testPartialCut() {
    constexpr int n=SPFileSceneSignature::count;
    for (bool inverted:{false,true}) {
        SPLiveVideoScene before,after,overlay;
        before.signature.valid=after.signature.valid=overlay.signature.valid=true;
        before.change=after.change=30*n;
        auto color=[&](int code,int u=128,int v=128) {
            return Cell{uint8_t(inverted ? 252-code : code),uint8_t(u),uint8_t(v)};
        };
        uint32_t seed=41;
        auto shade=[&]() { seed=1664525*seed+1013904223; return 42+int(seed>>27); };
        for (int i=0;i<n;++i) {
            const int row=i/SPFileSceneSignature::columns;
            before.signature.cells[i]=color(shade());
            after.signature.cells[i]=row<3 ? color(214) : row<6 ? color(shade(),180,76) : color(shade());
            overlay.signature.cells[i]=row<6 ? color(211) : before.signature.cells[i];
        }
        check(!spFileSceneCut(before.signature,after.signature), "retained palette challenges the broad cut test");
        check(after.cutFrom(before) && before.cutFrom(after), "abrupt change of background in both directions");
        check(!overlay.cutFrom(before), "large panel over the same scene");
        before.change=spSceneDistance(before.signature,after.signature);
        check(!after.cutFrom(before), "no extra cut on continuing high motion");
        before.change=-1;
        check(!after.cutFrom(before), "no contrast jump without history");
    }
}

static void testFallback() {
    CVPixelBufferRef bgra = nullptr;
    check(CVPixelBufferCreate(nullptr, width, height, kCVPixelFormatType_32BGRA, nullptr, &bgra) ==
          kCVReturnSuccess, "create BGRA");
    check(CVPixelBufferLockBaseAddress(bgra, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess, "BGRA lock");
    check(!spLiveVideoSceneLocked(bgra).signature.valid, "BGRA keeps the luma path");
    CVPixelBufferUnlockBaseAddress(bgra, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferRelease(bgra);
    const auto dark = sample(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, 0,
                             [](int, int) { return Cell{16, 128, 128}; });
    check(!dark.cutFrom(dark), "dark scene");
}

int main() {
    testFallback();
    testPartialCut();
    testLetterbox(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
    testLetterbox(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange);
    testMotion();
    testShotsWithinScene();
    testPanWithFlash(16, 11, 32, 166, 78);
    testPanWithFlash(16, 11, 54, 166, 78);
    testPanWithFlash(15, 12, 54, 145, 124);
    testPanWithFlash(16, 11, 54, 166, 78, true);
    testPanWithFlash(15, 12, 54, 145, 124, true);
    std::puts("Live video scene tests passed");
}
