#import "../Offline/SPOfflinePublication.hpp"
#include "../Offline/SPOfflineHandoff.hpp"
#import "../Offline/SPOfflineProgress.hpp"
#include "SPOfflineResampleReference.hpp"
#import "../SPFileSceneCut.hpp"
#import "../Offline/SPOfflineColor.hpp"
#import "../Offline/SPOfflineDrawing.hpp"
#include "../SPPictureBars.hpp"
#import "../SPFRCLevels.hpp"
#include <cassert>
#include <chrono>
#include <cstdio>
#include <limits>
#include <thread>

using namespace sp::offline;
using namespace sp::picture;

static void testBars() {
    // P010 with different row pitches, bright coded padding outside the authored crop.
    constexpr int w = 960, h = 540, pitch = 1024, uvPitch = 1000;
    std::vector<uint16_t> y(pitch*(h+12), 940<<6), uv(uvPitch*(h+12)/2, 960<<6);
    const BarRect full{0,0,w,h}, wide{0,70,w,470}, tall{120,0,820,h}, both{32,64,912,460};
    auto paint = [&](BarRect r, int code, int cb = 512, int cr = 512) {
        for (int j = r.top; j < r.bottom; ++j) {
            auto line = y.data() + (j+6)*pitch + 8;
            std::fill(line+r.left, line+r.right, code<<6);
            for (int i = r.left; i+1 < r.right; i += 2) {
                auto chroma = uv.data() + (j/2+3)*uvPitch + 8;
                chroma[i] = cb<<6;
                chroma[i+1] = cr<<6;
            }
        }
    };
    auto detection = [&] { return detectBars(y.data(), pitch, uv.data(), uvPitch, 8, 6, w, h); };
    auto detect = [&]() -> std::optional<BarRect> {
        auto result = detection();
        if (result) return result->rect;
        return std::nullopt;
    };
    for (auto r : {wide, tall, both, full, BarRect{330,0,630,h}, BarRect{0,12,w,432}, BarRect{0,0,790,h}}) {
        paint(full, 67, 509, 515);
        paint(r, 500);
        assert(detect() == r);
        assert(detection()->trusted == (r == wide || r == full || r.left == 330));
    }
    // Compression smears up to 16 lines into a bar. The nearest two can pass for picture, and
    // those farther away stay faint or cover less than half the line.
    paint(full, 64);
    paint(wide, 500);
    paint({0,54,w,70}, 80);
    paint({0,470,400,486}, 120);
    assert(detect() == wide && detection()->trusted);
    paint({0,68,w,70}, 120);
    assert((detect() == BarRect{0,68,w,470}) && detection()->trusted);
    // A faint or sparse picture beyond a sharp line in it. It can't establish a crop.
    paint(wide, 76);
    paint({0,170,w,370}, 500);
    assert((detect() == BarRect{0,68,w,370}) && !detection()->trusted);
    paint(full, 64);
    paint({0,10,240,42}, 200);
    paint(wide, 500);
    assert((detect() == BarRect{0,10,w,470}) && !detection()->trusted);
    for (int delta : {8,10}) {
        paint(full, 64);
        paint({0,70,w,470-delta}, 200);
        assert(detection()->trusted == (delta == 8));
    }
    // SDR, PQ and HLG have the same limited-range black. A dark colored scene still counts.
    paint(full, 64);
    assert(!detect());
    paint(wide, 64, 512, 540);
    assert(detect() == wide);
    paint({0,17,w,18}, 940);
    assert((detect() == BarRect{0,16,w,470}));
    // Captions and a logo in a bar leave the crop alone.
    paint(full, 64);
    paint(wide, 200);
    for (int x = 320; x < 640; x += 16) paint({x,490,x+6,512}, 880);
    paint({30,16,90,38}, 780);
    assert(detect() == wide);
    paint(full, 64);
    for (int i = 0; i < h; i += 6) paint({i,i,i+12,i+4}, 100);
    assert(!detect()); // scattered lights at night, no clear edge
    paint(full, 64);
    paint({300,6,600,500}, 400); // a planet fills neither half of a line nor half of a column
    paint({300,120,600,420}, 64);
    assert(detect()->top == 6 && !detection()->trusted);

    // The reported UHD geometry, including the brightest measured black and an odd thin line.
    std::vector<uint16_t> film(3840*2160, 67<<6), chroma(3840*1080, 512<<6);
    std::fill_n(film.begin()+3840*280, 3840*1600, 400<<6);
    auto uhd = [&] { return detectBars(film.data(), 3840, chroma.data(), 3840, 0, 0, 3840, 2160)->rect; };
    assert((uhd() == BarRect{0,280,3840,1880}));
    std::fill_n(film.begin()+3840*237, 3840, 896<<6);
    assert((uhd() == BarRect{0,236,3840,1880}));

    BarTracker fade(full);
    paint(full, 64);
    auto last = detection();
    for (int code = 65; code <= 80; ++code) {
        paint(wide, code);
        auto next = detection();
        assert(fade.pair(last, next, (code-64)/24.) == full);
        last = next;
    }

    const BarDetection filmArea{wide,true}, screen{full,true}, dim{wide,false};
    const BarDetection inset{{0,72,w,468},true}, smaller{{0,100,w,440},true};
    BarTracker track(full);
    assert(track.pair(filmArea, filmArea, 0) == wide);
    // Seven scene cuts with slightly different first pictures must not reset the crop.
    for (int i = 1; i <= 7; ++i) {
        assert(track.pair(filmArea, inset, i) == wide);
        assert(track.pair(inset, inset, i+.04) == wide);
        assert(track.pair(inset, filmArea, i+.08) == wide);
    }
    assert(track.pair(filmArea, {}, 7.2) == wide);
    assert(track.pair({}, {}, 8) == wide);
    assert(track.pair(filmArea, screen, 8.04) == full);
    assert(track.pair(screen, filmArea, 8.08) == full);
    assert(track.pair(dim, dim, 8.12) == full);
    assert(track.pair(dim, dim, 10) == full);
    // Stable means four lines of jitter for a second, keeping the lines that were never smeared.
    assert(track.pair(inset, inset, 10.04) == full);
    assert(track.pair(filmArea, inset, 10.52) == full);
    assert(track.pair(inset, inset, 11) == full);
    assert(track.pair(inset, inset, 11.08) == inset.rect);
    assert(track.pair(smaller, smaller, 12) == inset.rect);
    assert(track.pair(smaller, smaller, 13) == smaller.rect);
    // A smear past the edge is no reason to grow. A real one grows to a picture seen before.
    const BarDetection smear{{0,92,w,448},false}, edge{{0,90,w,450},false};
    assert(track.pair(smaller, smear, 13.04) == smaller.rect);
    assert(track.pair(smaller, edge, 13.08) == inset.rect);
    const BarDetection outside{{0,60,w,480},true};
    assert(track.pair(edge, outside, 13.12) == full);
    BarTracker resumed(full);
    assert(resumed.pair(filmArea, filmArea, 9) == wide);
    BarTracker blackStart(full);
    assert(blackStart.pair({}, {}, 0) == full);
    assert(blackStart.pair({}, filmArea, .04) == full);
    assert(blackStart.pair(filmArea, filmArea, .08) == full);
    assert(blackStart.pair(filmArea, filmArea, 1.1) == wide);
    BarTracker darkStart(full);
    assert(darkStart.pair(dim, filmArea, 0) == full);
    for (int i = 1; i <= 60; ++i) {
        BarDetection dark{{0,i*2,w,h-i*2},true};
        assert(darkStart.pair(dark, dark, i/24.) == full);
    }
}

static void testHDRColor() {
    auto m = conversion((id)kCVImageBufferYCbCrMatrix_ITU_R_2020, true).value();
    auto decode = [&](int y, int u, int v) {
        float l = (y - 64) / 876.f;
        float r = 2 * (1 - m.weights.x) * (v - 512) / 896;
        float b = 2 * (1 - m.weights.z) * (u - 512) / 896;
        return simd_float3{l+r, l-(r*m.weights.x+b*m.weights.z)/m.weights.y, l+b};
    };
    // BT.2020 NCL red, rounded to the nearest video-range code.
    auto red = decode(294, 387, 960);
    assert(std::abs(red.x-1) < .001 && std::abs(red.y) < .001 && std::abs(red.z) < .001);
    assert(decode(16*4, 128*4, 128*4).x == 0 && decode(235*4, 128*4, 128*4).z == 1);
    assert(decode(16, 512, 512).x < 0 && decode(990, 512, 512).y > 1);
    for (int y = 4; y <= 1019; ++y) {
        auto half = __builtin_convertvector(decode(y, 600, 400), simd_half3);
        auto rgb = __builtin_convertvector(half, simd_float3);
        float l = std::clamp(roundf(simd_dot(rgb, m.weights)*876 + 64), m.limits.x, m.limits.y);
        float cb = 512 + (rgb.z-rgb.y)*448 + (rgb.y-rgb.x)*m.chroma.x;
        float cr = 512 + rgb.x*448 + rgb.y*m.chroma.y + rgb.z*m.chroma.z;
        assert(std::abs(l-y) <= 1 && std::abs(cb-600) <= 1 && std::abs(cr-400) <= 1);
    }
    auto sdr = conversion((id)kCVImageBufferYCbCrMatrix_ITU_R_709_2, false).value();
    assert(sdr.limits.x == 64 && sdr.limits.y == 940 && sdr.limits.z == 960);
}

// Chains AVAssetWriter reported on macOS 27 when a folder, a disk or the encoder failed.
static void testWritingErrors() {
    auto chain = [](NSArray *links) {
        NSError *error = nil;
        for (NSArray *link in links.reverseObjectEnumerator)
            error = [NSError errorWithDomain:link[0] code:[link[1] integerValue] userInfo:error ? @{NSUnderlyingErrorKey:error} : nil];
        return error;
    };
    for (NSArray *links in @[@[@[NSCocoaErrorDomain, @513], @[NSOSStatusErrorDomain, @-12204]],             // read-only folder
                             @[@[NSURLErrorDomain, @-3000], @[NSOSStatusErrorDomain, @-12143]],             // missing folder
                             @[@[AVFoundationErrorDomain, @-11823], @[NSOSStatusErrorDomain, @-12412]],     // existing file
                             @[@[AVFoundationErrorDomain, @-11800], @[NSPOSIXErrorDomain, @9]]])            // ejected disk
        assert(writingCode(chain(links)) == SPOfflineErrorWriting);
    assert(writingCode(chain(@[@[AVFoundationErrorDomain, @-11807], @[NSPOSIXErrorDomain, @28]])) == SPOfflineErrorDiskSpace);
    for (NSArray *links in @[@[@[AVFoundationErrorDomain, @-11800], @[NSOSStatusErrorDomain, @-12902]],     // refused picture
                             @[@[AVFoundationErrorDomain, @-11883], @[NSOSStatusErrorDomain, @-12912]]])    // encoder service gone
        assert(writingCode(chain(links)) == SPOfflineErrorProcessing);
}

// Stripes around a color, as bright and as contrasty as asked.
static SPFRCLevels striped(double red, double green, double blue, double spread) {
    const simd_double3 mean = {red, green, blue};
    CVPixelBufferRef picture = nullptr;
    assert(!CVPixelBufferCreate(nullptr, 1920, 1080, kCVPixelFormatType_64RGBAHalf, nullptr, &picture));
    CVPixelBufferLockBaseAddress(picture, 0);
    for (int y = 0; y < 1080; ++y) {
        auto row = (simd_half4 *)((char *)CVPixelBufferGetBaseAddress(picture) + y * CVPixelBufferGetBytesPerRow(picture));
        for (int x = 0; x < 1920; ++x) {
            simd_float3 value = simd_float(mean + (x / 32 % 2 ? spread : -spread));
            row[x] = simd_half(simd_make_float4(value, 1));
        }
    }
    CVPixelBufferUnlockBaseAddress(picture, 0);
    const SPFRCLevels levels = spFRCLevels(picture);
    CVPixelBufferRelease(picture);
    return levels;
}

static void testGeneratedLevels() {
    const auto dark = striped(.2, .2, .2, .1), bright = striped(.6, .6, .6, .2), black = striped(0, 0, 0, 0);
    assert(simd_reduce_max(simd_abs(bright.mean - .6)) < .001 && simd_reduce_max(simd_abs(bright.spread - .2)) < .001);
    auto took = [](SPFRCLevels made, SPFRCPairLevels pair, SPFRCPairLevels previous, double phase = .5) {
        return spFRCCheck(made, phase, pair, previous, false) == SPFRCAction::retry;
    };
    // A successful VT callback can deliver a non-finite first destination.
    const double nan = std::numeric_limits<double>::quiet_NaN(), inf = std::numeric_limits<double>::infinity();
    const auto greenFlash = striped(nan, nan, nan, 0);
    const auto badChannel = striped(.2, -inf, .2, .1);
    assert(took(greenFlash, {dark, dark}, {}));
    assert(took(badChannel, {dark, dark}, {dark, dark}));
    assert(spFRCCheck(greenFlash, .2, {dark, dark}, {}, true) == SPFRCAction::fail);
    assert(spFRCCheck(badChannel, .8, {dark, dark}, {}, true) == SPFRCAction::fail);
    assert(spFRCCheck(dark, .8, {dark, dark}, {}, true) == SPFRCAction::accept);
    // Finite out-of-gamut values and intentional solid colors are valid pictures.
    const auto extended = striped(-.03, .55, 1.12, .05);
    assert(!took(extended, {extended, extended}, {}));
    assert(!took(black, {black, black}, {}));
    // The pair before was another scene. The contrast can stay as it should be.
    assert(!took(dark, {dark, dark}, {bright, bright}) && took(bright, {dark, dark}, {bright, bright}));
    assert(took(striped(.6, .6, .6, .1), {dark, dark}, {bright, bright}));
    assert(!took(black, {black, black}, {bright, bright}) && took(bright, {black, black}, {bright, bright}));
    // A session's first pair has none before.
    assert(!took(dark, {dark, dark}, {}) && took(black, {dark, dark}, {}));
    // A fade: a third of the way to the next picture, or to the picture before.
    const auto before = striped(.37, .37, .37, .1), from = striped(.40, .40, .40, .1), to = striped(.43, .43, .43, .1);
    assert(!took(striped(.41, .41, .41, .1), {from, to}, {before, from}, 1 / 3.));
    assert(took(striped(.38, .38, .38, .1), {from, to}, {before, from}, 1 / 3.));
    // Equally bright in total, but of another color.
    const auto red = striped(.5, .3, .1, .1), blue = striped(.1, .3, .5, .1);
    assert(!took(blue, {blue, blue}, {red, red}) && took(red, {blue, blue}, {red, red}));
    // A picture that differs from both, like a flash of light, stays. So does what is too small to see.
    assert(!took(striped(.35, .35, .35, .1), {dark, bright}, {dark, dark}));
    assert(!took(striped(.2005, .2005, .2005, .1), {dark, dark}, {striped(.2005, .2005, .2005, .1), striped(.2005, .2005, .2005, .1)}));
}

static void testCleanedBrightness() {
    auto picture = [](auto luma) {
        CVPixelBufferRef buffer = nullptr;
        assert(!CVPixelBufferCreate(nullptr, 640, 360, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, nullptr, &buffer));
        CVPixelBufferLockBaseAddress(buffer, 0);
        for (int y = 0; y < 360; ++y) {
            auto row = (uint16_t *)((uint8_t *)CVPixelBufferGetBaseAddressOfPlane(buffer, 0) + y * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0));
            for (int x = 0; x < 640; ++x) row[x] = uint16_t(luma(x, y)) << 6;
        }
        for (int y = 0; y < 180; ++y) {
            auto row = (uint16_t *)((uint8_t *)CVPixelBufferGetBaseAddressOfPlane(buffer, 1) + y * CVPixelBufferGetBytesPerRowOfPlane(buffer, 1));
            std::fill_n(row, 640, uint16_t(512 << 6));
        }
        CVPixelBufferUnlockBaseAddress(buffer, 0);
        return (__bridge_transfer id)buffer;
    };
    auto changed = [](id a, id b) { return changedBrightness(fixedSignature((__bridge CVPixelBufferRef)a), fixedSignature((__bridge CVPixelBufferRef)b)); };
    auto flat = [&](int code) { return picture([=](int, int) { return code; }); };
    auto scene = [](int x, int y) { return 120 + (x + y) % 400; };
    const id source = picture(scene);
    // Grain that is gone moves single pixels far, and the average hardly at all.
    assert(!changed(source, source) && !changed(picture([&](int x, int y) { return scene(x, y) + (y % 4 < 2 ? 56 : -56); }), source));
    assert(changed(source, flat(0)) && changed(source, flat(64)) && changed(source, flat(940))); // never written, black, white
    // A black scene stays black, also when its codes below black come back as black.
    assert(!changed(flat(64), flat(68)) && !changed(flat(0), flat(64)));
    // Grain in black bars decides whether they count as bars. The same points are compared either way.
    auto bars = [&](int grain) { return picture([=](int x, int y) { return y < 60 || y >= 300 ? 64 + grain : scene(x, y); }); };
    assert(!changed(bars(24), bars(4)));
}

static void testHandoff() {
    Handoff<int> items;
    std::thread sender([&] { for (int i = 0; i < 1000; ++i) assert(items.send(i)); items.close(); });
    int item = -1;
    for (int i = 0; i < 1000; ++i) assert(items.receive(item) && item == i);
    assert(!items.receive(item));
    sender.join();

    // A receiver that gives up must release a sender waiting for room.
    Handoff<int> full;
    assert(full.send(1) && full.send(2));
    std::thread waiting([&] { assert(!full.send(3)); });
    std::this_thread::sleep_for(std::chrono::milliseconds(50));
    full.close();
    waiting.join();
    assert(full.receive(item) && full.receive(item) && item == 2 && !full.receive(item));
}

enum class Scenario { empty, occupied, replaced, original, approvedOriginal, approved, lateCollision, heldSibling, trackOwner };

static void testPublication(NSURL *root, Scenario scenario, int exclusiveError) {
    NSURL *dir = [root URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
    assert([NSFileManager.defaultManager createDirectoryAtURL:dir withIntermediateDirectories:NO attributes:nil error:nullptr]);
    auto file = [dir](NSString *name) { return [dir URLByAppendingPathComponent:name]; };
    auto put = [](NSURL *url, NSString *text) {
        assert([text writeToURL:url atomically:NO encoding:NSUTF8StringEncoding error:nullptr]);
    };
    auto read = [](NSURL *url) { return [NSString stringWithContentsOfURL:url encoding:NSUTF8StringEncoding error:nullptr]; };
    NSURL *src = file(@"source.mp4"), *dst = file(@"movie.mp4"), *second = file(@"movie 2.mp4");
    put(src, @"source");
    OutputFiles files;
    files.movie = file(@"render.mp4");
    put(files.movie, @"render");
    files.source = identity(src).value();
    if (scenario == Scenario::approved || scenario == Scenario::replaced || scenario == Scenario::approvedOriginal) {
        put(dst, @"approved");
        files.initial = identity(dst);
        int fd = open(dst.fileSystemRepresentation, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW);
        assert(fd >= 0);
        files.destinationHandle = [[NSFileHandle alloc] initWithFileDescriptor:fd closeOnDealloc:YES];
    }
    if (scenario == Scenario::replaced || scenario == Scenario::approvedOriginal) assert(!unlink(dst.fileSystemRepresentation));
    if (scenario == Scenario::occupied || scenario == Scenario::replaced) put(dst, @"other");
    if (scenario == Scenario::occupied) put(second, @"busy");
    if (scenario == Scenario::trackOwner) {
        files.protectSubtitles = true;
        files.subtitleSuffixes = @[@"en 2.ass"];
        put(file(@"Movie.EN.mkv"), @"different movie");
        put(file(@"movie 2.mkv"), @"unrelated");
    }
    if (scenario == Scenario::heldSibling) {
        files.protectSubtitles = true;
        put(file(@"movie.srt"), @"old");
        files.reservedSibling = ^NSNumber *(NSURL *candidate) { return @([candidate.lastPathComponent isEqual:@"movie 3.mp4"]); };
    }
    if (scenario == Scenario::original || scenario == Scenario::approvedOriginal) assert(!link(src.fileSystemRepresentation, dst.fileSystemRepresentation));

    bool raced = false;
    auto move = [&](int fromDir, const char *from, int toDir, const char *to, unsigned flags) {
        if (!raced && (scenario == Scenario::lateCollision || scenario == Scenario::heldSibling)) {
            put(scenario == Scenario::heldSibling ? second : dst, @"other");
            raced = true;
        }
        if (exclusiveError) { errno = exclusiveError; return -1; }
        return renameatx_np(fromDir, from, toDir, to, flags);
    };
    NSURL *result = files.publish(src, dst, move);
    NSURL *expected = scenario == Scenario::empty || scenario == Scenario::approved ? dst :
                      scenario == Scenario::occupied || scenario == Scenario::trackOwner ? file(@"movie 3.mp4") :
                      scenario == Scenario::heldSibling ? file(@"movie 4.mp4") : second;
    assert([result isEqual:expected] && [read(result) isEqual:@"render"]);
    assert(identity(src) == files.source && [read(src) isEqual:@"source"]);
    if (scenario == Scenario::original || scenario == Scenario::approvedOriginal) assert(identity(dst) == files.source);
    if (scenario == Scenario::occupied || scenario == Scenario::replaced || scenario == Scenario::lateCollision)
        assert([read(dst) isEqual:@"other"]);
    if (scenario == Scenario::occupied) assert([read(second) isEqual:@"busy"]);
    if (scenario == Scenario::heldSibling) assert([read(second) isEqual:@"other"] && !identity(file(@"movie 3.mp4")));
    assert(raced == (scenario == Scenario::lateCollision || scenario == Scenario::heldSibling));
}

static void testHeldDrawings() {
    // On threes at 24: the held grid emits the same times as three separate intervals.
    for (SPOfflineRate rate : {SPOfflineRateTwice, SPOfflineRate60, SPOfflineRate120}) for (int first : {0, 5, 7}) {
        Grid grid{24, rate, 1, kCMTimeZero};
        auto at = [&](int i) { return CMTimeMake(first + i, 24); };
        auto steps = grid.held(at(0), {at(1), at(2)}, at(3));
        std::vector<Step> apart;
        for (int i = 0; i < 3; ++i) for (auto step : grid.interval(at(i), at(i+1), false)) apart.push_back(step);
        assert(steps.size() == apart.size());
        for (size_t i = 0; i < steps.size(); ++i) {
            assert(CMTimeCompare(steps[i].pts, apart[i].pts) == 0);
            // The drawing itself appears once. Everything after it is on the way to the next one.
            const double phase = (CMTimeGetSeconds(steps[i].pts) - first / 24.) * 8;
            assert(std::abs(steps[i].phase - phase) < 1e-6 && steps[i].phase < 1);
            assert(steps[i].mode == (phase < 1e-9 ? Mode::none : Mode::generate));
        }
    }
    assert(withinHold(CMTimeMake(0, 24), CMTimeMake(3, 24)) && !withinHold(CMTimeMake(0, 24), CMTimeMake(4, 24)));

    const int w = 320, h = 180;
    auto picture = [&](int line, int noise) {
        CVPixelBufferRef p = nullptr;
        assert(!CVPixelBufferCreate(nullptr, w, h, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, nullptr, &p));
        CVPixelBufferLockBaseAddress(p, 0);
        auto y = (uint16_t *)CVPixelBufferGetBaseAddressOfPlane(p, 0);
        const size_t stride = CVPixelBufferGetBytesPerRowOfPlane(p, 0) / 2;
        for (int j = 0; j < h; ++j) for (int i = 0; i < w; ++i) {
            const bool ink = j >= 80 && j < 96 && i >= line && i < line + 3; // a mouth, not a character
            y[j*stride+i] = uint16_t((ink ? 120 : 760) + (noise ? ((i*7 + j*13) % (2*noise+1)) - noise : 0)) << 6;
        }
        auto uv = (uint16_t *)CVPixelBufferGetBaseAddressOfPlane(p, 1);
        const size_t chromaStride = CVPixelBufferGetBytesPerRowOfPlane(p, 1) / 2;
        for (int j = 0; j < h / 2; ++j) std::fill_n(uv + j * chromaStride, w, uint16_t(512 << 6));
        CVPixelBufferUnlockBaseAddress(p, 0);
        return p;
    };
    const CGRect all = CGRectMake(0, 0, w, h);
    auto drawn = picture(160, 0), again = picture(160, 60), moved = picture(166, 0);
    assert(sameDrawing(drawn, again, all) && !sameDrawing(drawn, moved, all));
    // Outside the visible area nothing counts.
    assert(sameDrawing(drawn, moved, CGRectMake(0, 0, w, 80)));
    for (auto p : {drawn, again, moved}) CVPixelBufferRelease(p);
}

static void testStillPairs() {
    // A one-bit change to a subtitle or a highlight must still reach FRC. Ignore only row padding.
    auto picture = [](uint8_t pad) {
        CVPixelBufferRef p = nullptr;
        assert(!CVPixelBufferCreate(nullptr, 18, 70, kCVPixelFormatType_64RGBAHalf, nullptr, &p));
        assert(!CVPixelBufferLockBaseAddress(p, 0));
        auto base = static_cast<uint8_t *>(CVPixelBufferGetBaseAddress(p));
        const auto stride = CVPixelBufferGetBytesPerRow(p);
        std::memset(base, pad, stride * 70);
        for (size_t y = 0; y < 70; ++y) std::memset(base + y * stride, 0, 18 * 8);
        CVPixelBufferUnlockBaseAddress(p, 0);
        return p;
    };
    auto a = picture(0), b = picture(255);
    assert(identicalInputs(a, b));
    for (size_t y : {0, 32, 47, 69}) {
        for (int i = 0; i < 2; ++i) {
            assert(!CVPixelBufferLockBaseAddress(b, 0));
            auto base = static_cast<uint8_t *>(CVPixelBufferGetBaseAddress(b));
            base[y * CVPixelBufferGetBytesPerRow(b) + 17 * 8 + 4] ^= 1;
            CVPixelBufferUnlockBaseAddress(b, 0);
            assert(identicalInputs(a, b) == (i == 1));
        }
    }
    CVPixelBufferRelease(a);
    CVPixelBufferRelease(b);

    // A fixed-rate hold uses copies. Other rates keep each timestamp, including slow motion.
    for (auto rate : {SPOfflineRateOriginal, SPOfflineRateTwice, SPOfflineRate60, SPOfflineRate120})
        for (int slow : {1, 2, 4}) {
            Grid grid{24000./1001, rate, slow, CMTimeMake(7,10)};
            const auto at = [&](int i) { return CMTimeAdd(grid.start, CMTimeMake(i * 1001, 24000)); };
            for (int i : {0, 1}) {
                auto moving = grid.interval(at(i), at(i+1), false);
                for (size_t first = 0; first < moving.size(); ++first) {
                    const auto resume = moving[first].pts;
                    auto held = grid.interval(at(i), at(i+1), false, false, resume, true);
                    size_t count = 0;
                    for (auto step : held) {
                        assert(step.mode == Mode::none && !step.next);
                        for (int64_t j = 0; j < step.copies; ++j) {
                            auto pts = j ? grid.fixedTick(step.pts, j) : step.pts;
                            if (CMTimeCompare(pts, resume) < 0) continue;
                            assert(first + count < moving.size() && CMTimeCompare(pts, moving[first + count].pts) == 0);
                            ++count;
                        }
                    }
                    assert(count == moving.size() - first);
                }
            }
        }
}

static void testGrid() {
    for (int fps : {24, 25, 30, 50, 60}) for (int slow : {1, 2, 4}) {
        for (auto rate : {SPOfflineRateOriginal, SPOfflineRateTwice, SPOfflineRate60, SPOfflineRate120}) {
            int output = rate >= 60 ? int(rate) : rate == SPOfflineRateTwice ? fps * 2 : fps;
            bool valid = (rate < 60 || output * slow >= 1.98 * fps) && output * slow <= 20 * fps;
            assert(supportsRate(fps, rate, slow) == valid);
            if (!valid) continue;
            Grid grid{double(fps), rate, slow, kCMTimeZero};
            int count = 0;
            for (int i = 0; i < fps; ++i) {
                auto steps = grid.interval(CMTimeMake(i, fps), CMTimeMake(i+1, fps), false);
                for (auto step : steps) {
                    assert(CMTimeCompare(step.pts, CMTimeMake(count, output)) == 0);
                    assert((step.mode == Mode::none) == (count * fps == i * output * slow));
                    ++count;
                }
            }
            assert(count == slow * output);
        }
    }
    assert(supportsRate(23.976, SPOfflineRate120, 4));
    assert(!supportsRate(20, SPOfflineRate120, 4));
    assert(!supportsRate(24, SPOfflineRate60, 3));
    assert(supportsRate(30.3, SPOfflineRate60, 1) && !supportsRate(30.4, SPOfflineRate60, 1));
    Grid film{24, SPOfflineRate60, 1, kCMTimeZero};
    auto first = film.interval(kCMTimeZero, CMTimeMake(1,24), false);
    auto second = film.interval(CMTimeMake(1,24), CMTimeMake(2,24), false);
    assert(first.size() == 3 && second.size() == 2 && first[0].mode == Mode::none);
    assert(std::abs(first[1].phase - .4) < 1e-6 && std::abs(second[0].phase - .2) < 1e-6);
    auto cut = film.interval(kCMTimeZero, CMTimeMake(1,24), true);
    assert(cut[1].mode == Mode::repeat && !cut[1].next && cut[2].mode == Mode::repeat && cut[2].next);
    // A recording paused for half a second must still have 120 pictures in two seconds.
    int written = 0;
    for (int i = 0; i < 48;) {
        int next = i == 11 ? 24 : i + 1;
        for (auto step : film.interval(CMTimeMake(i,24), CMTimeMake(next,24), false)) {
            if (i == 11) assert(step.mode == Mode::none && !step.next && step.copies == 32);
            for (int64_t j = 0; j < step.copies; ++j, ++written)
                assert(CMTimeCompare(film.fixedTick(step.pts, j), CMTimeMake(written,60)) == 0);
        }
        i = next;
    }
    assert(written == 120);
    for (auto rate : {SPOfflineRateOriginal, SPOfflineRateTwice}) {
        auto gap = Grid{24, rate, 1, kCMTimeZero}.interval(kCMTimeZero, CMTimeMake(1,2), false);
        assert(gap.size() == 1 && gap[0].copies == 1);
    }
    for (auto rate : {SPOfflineRate60, SPOfflineRate120}) {
        Grid pause{24000./1001, rate, 4, CMTimeMake(71,100)};
        CMTime end = CMTimeAdd(pause.start, CMTimeMake(1001,1000));
        auto gap = pause.interval(pause.start, end, true, true);
        assert(gap.size() == 1 && gap[0].copies == 4 * int(rate) && !gap[0].next && gap[0].mode == Mode::none);
        CMTime resume = CMTimeAdd(pause.start, CMTimeMake(1001,1000));
        auto rest = pause.interval(pause.start, end, true, false, resume);
        assert(rest.size() == 1 && rest[0].copies == 3 * int(rate) && CMTimeCompare(rest[0].pts, resume) == 0);
        assert(CMTimeCompare(pause.fixedTick(rest[0].pts, rest[0].copies), pause.output(end)) == 0);
        assert(pause.interval(pause.start, end, true, false, pause.output(end)).empty());
    }
    auto longGap = film.interval(kCMTimeZero, CMTimeMake(86400,1), false);
    assert(longGap.size() == 1 && longGap[0].copies == 86400 * 60);
    auto vfr = film.interval(CMTimeMake(10,1000), CMTimeMake(50,1000), false);
    assert(vfr.size() == 2 && std::abs(vfr[0].phase - 1.0/6) < 1e-6);
    for (int fps : {24, 30}) for (auto rate : {SPOfflineRate60, SPOfflineRate120}) {
        Grid ntsc{fps * 1000.0/1001, rate, 1, CMTimeMake(7,10)};
        auto start = CMTimeAdd(ntsc.start, CMTimeMake(1001LL * 36000, 1000));
        auto steps = ntsc.interval(start, CMTimeAdd(start, CMTimeMake(1001, fps*1000)), false);
        assert(steps[0].mode == Mode::none && CMTimeCompare(steps[0].pts, start) == 0);
        assert(CMTimeCompare(CMTimeSubtract(steps[1].pts, start), CMTimeMake(1001, rate * 1000)) == 0);
    }
    auto range = clipRange(CMTimeMake(10,1), 7.25, 5);
    assert(CMTimeGetSeconds(range.duration) == 2.75);
    assert(CMTimeGetSeconds(clipRange(CMTimeMake(10,1), 2, 0).duration) == 8);
    assert(!CMTIMERANGE_IS_VALID(clipRange(CMTimeMake(10,1), 10, 1)));
    Grid slow{30, SPOfflineRateOriginal, 2, range.start};
    assert(CMTimeGetSeconds(slow.output(CMTimeMake(10,1))) == 12.75);
}

static void testResume(NSURL *root) {
    NSURL *src = [root URLByAppendingPathComponent:@"in.mov"];
    NSURL *dst = [root URLByAppendingPathComponent:@"out.mov"];
    auto put = [&](NSString *s) { assert([s writeToURL:src atomically:NO encoding:NSUTF8StringEncoding error:nil]); };
    put(@"sample");
    auto key = [&] { return recipe(src, dst, SPOfflineRate60, 1, 0, 10, SPOfflineUpscaleNone, SPOfflineCodecHEVC10); };
    NSDictionary *initial = key();
    assert([initial isEqual:key()]);
    assert(![initial isEqual:recipe(src, dst, SPOfflineRate60, 1, 0, 10, SPOfflineUpscaleNone, SPOfflineCodecHEVC10,
                                     SPOfflineCleanupNone, false, nil, true)]);
    auto signedKey = [&](NSString *digest) {
        return recipe(src, dst, SPOfflineRate60, 1, 0, 10, SPOfflineUpscaleNone, SPOfflineCodecHEVC10,
                      SPOfflineCleanupNone, false, digest);
    };
    assert(![initial isEqual:signedKey(@"red")]);
    assert([signedKey(@"red") isEqual:signedKey(@"red")]);
    assert(![signedKey(@"red") isEqual:signedKey(@"blue")]); // Same file metadata, different content.
    assert(![initial isEqual:recipe(src, dst, SPOfflineRate60, 1, 0, 10, SPOfflineUpscaleNone, SPOfflineCodecHEVC10,
                                   SPOfflineCleanupNone, false, nil, false, true)]);
    assert(!initial[@"portrait"]); // landscape checkpoints of earlier versions still match
    assert(![initial isEqual:recipe(src, dst, SPOfflineRate120, 1, 0, 10, SPOfflineUpscaleNone, SPOfflineCodecHEVC10)]);
    assert(![initial isEqual:recipe(src, dst, SPOfflineRate60, 2, 0, 10, SPOfflineUpscaleNone, SPOfflineCodecHEVC10)]);
    assert(![initial isEqual:recipe(src, dst, SPOfflineRate60, 1, 1, 10, SPOfflineUpscaleNone, SPOfflineCodecHEVC10)]);
    assert(![initial isEqual:recipe(src, dst, SPOfflineRate60, 1, 0, 11, SPOfflineUpscaleNone, SPOfflineCodecHEVC10)]);
    assert(![initial isEqual:recipe(src, dst, SPOfflineRate60, 1, 0, 10, SPOfflineUpscaleNone, SPOfflineCodecHEVC10, SPOfflineCleanupNoise)]);
    assert([NSFileManager.defaultManager setAttributes:@{NSFileModificationDate:[NSDate distantPast]} ofItemAtPath:src.path error:nil]);
    assert(![initial isEqual:key()]);
    NSDictionary *dated = key();
    assert(!rename(src.fileSystemRepresentation, [root URLByAppendingPathComponent:@"old.mov"].fileSystemRepresentation));
    put(@"sample");
    assert([NSFileManager.defaultManager setAttributes:@{NSFileModificationDate:[NSDate distantPast]} ofItemAtPath:src.path error:nil]);
    assert(![dated isEqual:key()] && [dated[@"size"] isEqual:key()[@"size"]] && [dated[@"mtime"] isEqual:key()[@"mtime"]]);
    dated = key();
    put(@"longer sample");
    assert([NSFileManager.defaultManager setAttributes:@{NSFileModificationDate:[NSDate distantPast]} ofItemAtPath:src.path error:nil]);
    assert(![dated isEqual:key()] && [dated[@"inode"] isEqual:key()[@"inode"]]);
    assert(!expired(7*86400 - 1) && expired(7*86400 + 1));
    NSURL *directory;
    @autoreleasepool {
        Checkpoints progress;
        assert(progress.openFor(dst, key()));
        directory = progress.directory;
        assert([@"video" writeToURL:progress.segment(0) atomically:NO encoding:NSUTF8StringEncoding error:nil]);
        assert(progress.commit(kCMTimeZero, CMTimeMake(1001,24000), kCMTimeZero, false));
        assert([@"tail" writeToURL:progress.segment(1) atomically:NO encoding:NSUTF8StringEncoding error:nil]);
    }
    @autoreleasepool {
        Checkpoints resumed;
        assert(resumed.openFor(dst, key()) && resumed.parts.count == 1 && resumed.bytes == 5);
        assert(!identity(resumed.segment(1)) && CMTimeCompare(resumed.next(kCMTimeZero), CMTimeMake(1001,24000)) == 0);
        assert([@"end" writeToURL:resumed.segment(1) atomically:NO encoding:NSUTF8StringEncoding error:nil]);
        assert(resumed.commit(resumed.next(kCMTimeZero), CMTimeMake(1,1), kCMTimeZero, true));
    }
    @autoreleasepool {
        Checkpoints finishing;
        assert(finishing.openFor(dst, key()) && finishing.complete() && finishing.parts.count == 2);
    }
    assert([NSFileManager.defaultManager setAttributes:@{NSFileModificationDate:[NSDate distantPast]} ofItemAtPath:directory.path error:nil]);
    @autoreleasepool {
        Checkpoints fresh;
        assert(fresh.openFor(dst, key()) && !fresh.parts.count && !identity(directory));
        directory = fresh.directory;
    }
    auto orphan = [root URLByAppendingPathComponent:[NSString stringWithFormat:@".odf-%@.progress", NSUUID.UUID.UUIDString]];
    auto fm = NSFileManager.defaultManager;
    assert([fm createDirectoryAtURL:orphan withIntermediateDirectories:NO attributes:nil error:nil]);
    auto stray = [orphan URLByAppendingPathComponent:@"notes.txt"], part = [orphan URLByAppendingPathComponent:@"0.mov"], joined = [orphan URLByAppendingPathComponent:@"export.mp4"];
    assert([@"whole" writeToURL:joined atomically:NO encoding:NSUTF8StringEncoding error:nil]);
    assert([@"mine" writeToURL:stray atomically:NO encoding:NSUTF8StringEncoding error:nil]);
    assert([@"part" writeToURL:part atomically:NO encoding:NSUTF8StringEncoding error:nil]);
    assert([fm setAttributes:@{NSFileModificationDate:[NSDate distantPast]} ofItemAtPath:orphan.path error:nil]);
    for (bool missing : {true, false}) {
        @autoreleasepool {
            Checkpoints parts;
            assert(parts.openFor(dst, key()));
            for (int i = int(parts.parts.count); i < 3; ++i) {
                assert([@"video" writeToURL:parts.segment(i) atomically:NO encoding:NSUTF8StringEncoding error:nil]);
                assert(parts.commit(CMTimeMake(i,1), CMTimeMake(i+1,1), kCMTimeZero, i == 2));
            }
            if (missing) assert([fm removeItemAtURL:parts.segment(1) error:nil]);
            else assert([@"bad" writeToURL:parts.segment(1) atomically:NO encoding:NSUTF8StringEncoding error:nil]);
        }
        @autoreleasepool {
            Checkpoints repaired;
            assert(repaired.openFor(dst, key()) && repaired.parts.count == 1 && repaired.bytes == 5);
            assert(!identity(repaired.segment(1)) && !identity(repaired.segment(2)));
        }
    }
    assert(identity(stray) && !identity(part) && !identity(joined));
    assert([fm removeItemAtURL:stray error:nil]);
    Checkpoints::discard(orphan);
    assert(!identity(orphan));
    Checkpoints changed;
    assert(changed.openFor(dst, recipe(src, dst, SPOfflineRate60, 1, 0, 10, SPOfflineUpscaleNone, SPOfflineCodecProRes422HQ)));
    assert(!identity(directory) && !changed.parts.count);
}

int main(int argc, char **argv) {
    assert(argc == 2);
    @autoreleasepool {
        NSURL *root = [NSURL fileURLWithPath:@(argv[1]) isDirectory:YES];
        testBars();
        testHDRColor();
    testWritingErrors();
        testStillPairs();
        testGrid();
        testHeldDrawings();
        testResume(root);
        for (auto scenario : {Scenario::empty, Scenario::occupied, Scenario::replaced, Scenario::original,
                              Scenario::approvedOriginal, Scenario::approved, Scenario::lateCollision, Scenario::heldSibling,
                              Scenario::trackOwner})
            for (int error : {0, ENOTSUP, EINVAL}) testPublication(root, scenario, error);
        // A missing render forces the ordinary rename to fail after reservation.
        NSURL *missing = [root URLByAppendingPathComponent:@"missing.mp4"];
        NSURL *reserved = [root URLByAppendingPathComponent:@"reserved.mp4"];
        assert(reserveAndRename(missing.fileSystemRepresentation, reserved.fileSystemRepresentation) == Placement::failed);
        assert(!identity(reserved) && errno == ENOENT);
    }

    assert(CGSizeEqualToSize(target({1920,1080}, SPOfflineUpscale1440), {2560,1440}));
    assert(CGSizeEqualToSize(target({1440,1080}, SPOfflineUpscale2160), {2880,2160}));
    // Portrait gets the same size as the movie lying down.
    assert(CGSizeEqualToSize(target({1080,1920}, SPOfflineUpscale2160), {2160,3840}));
    assert(CGSizeEqualToSize(target({1080,1440}, SPOfflineUpscale2160), {2160,2880}));
    assert(CGSizeEqualToSize(target({1080,1440}, SPOfflineUpscale1440), {1440,1920}));
    for (CGSize s : {CGSize{1920,1080}, {1440,1080}, {1080,1080}, {1280,720}, {1920,800}, {854,480}, {640,360}})
        for (SPOfflineUpscale to : {SPOfflineUpscale1440, SPOfflineUpscale2160}) {
            const CGSize across = target(s, to), upright = target({s.height, s.width}, to);
            assert(across.width > 0 && across.width == upright.height && across.height == upright.width);
            assert(planError(s, s, to, false) == 0 && planError({s.height, s.width}, {s.height, s.width}, to, false) == 0);
            assert(detailPasses(s, across) == detailPasses({s.height, s.width}, upright));
        }
    assert(CGSizeEqualToSize(target({1440,2560}, SPOfflineUpscale1440), CGSizeZero));
    assert(CGSizeEqualToSize(target({2160,3840}, SPOfflineUpscale2160), CGSizeZero));
    assert(planError({1440,2560}, {1440,2560}, SPOfflineUpscale2160, true) == SPOfflineErrorUnsupportedSize);
    assert(planError({1080,1922}, {1080,1922}, SPOfflineUpscale2160, true) == SPOfflineErrorUnsupportedSize);
    assert(planError({1082,1920}, {1082,1920}, SPOfflineUpscale2160, true) == SPOfflineErrorUnsupportedSize);
    assert(planError({2160,3840}, {2160,3840}, SPOfflineUpscaleNone, true) == 0);
    assert(portrait({1080,1440}) && !portrait({1440,1080}) && !portrait({1080,1080}));
    // A phone clip stored lying down with a rotation.
    assert(planError({1920,1080}, {1080,1920}, SPOfflineUpscale2160, true) == 0);
    assert(CGSizeEqualToSize(target({853.33,480}, SPOfflineUpscaleNone), {854,480}));
    assert(CGSizeEqualToSize(target({2560,1440}, SPOfflineUpscale1440), CGSizeZero));
    assert(CGSizeEqualToSize(target({4096,2160}, SPOfflineUpscale2160), CGSizeZero));
    assert(planError({1920,1080}, {1920,1080}, SPOfflineUpscaleNone, false) == SPOfflineErrorNothingToDo);
    assert(planError({1922,1080}, {1922,1080}, SPOfflineUpscale2160, true) == SPOfflineErrorUnsupportedSize);
    assert(planError({3840,2160}, {3840,2160}, SPOfflineUpscaleNone, true) == 0);
    assert(planError({1920,1080}, {2560,1440}, SPOfflineUpscale1440, true) == SPOfflineErrorNothingToDo);
    const uint64_t gigabyte = 1ull << 30;
    assert(interpolationLanes(true, 4, 16 * gigabyte) == 1);
    assert(interpolationLanes(false, 4, 16 * gigabyte) == 2);
    assert(interpolationLanes(false, 4, 8 * gigabyte) == 1);
    assert(interpolationLanes(true, 6, 18 * gigabyte) == 2);
    assert(detailPasses({1920,1080}, {2560,1440}) == 1);
    assert(detailPasses({1920,1080}, {3840,2160}) == 1);
    assert(detailPasses({1280,720}, {3840,2160}) == 1); // 2560 x 1440 no longer fits the model
    assert(detailPasses({960,540}, {3840,2160}) == 2);
    assert(detailPasses({640,360}, {3840,2160}) == 2);
    assert(detailPasses({720,480}, {1440,1080}) == 2); // turned, with narrow pixels
    assert(withoutNoise(2.f/255) == 0 && withoutNoise(-1.f/255) == 0);
    assert(std::abs(withoutNoise(10.f/255) - 8.f/255) < 1e-6 && std::abs(withoutNoise(-10.f/255) + 8.f/255) < 1e-6);
    assert(mediaError(true, false, false) == SPOfflineErrorProtected);
    assert(mediaError(false, true, false) == SPOfflineErrorHDR);
    assert(mediaError(false, false, true) == SPOfflineErrorInterlaced);
    assert(mediaError(false, false, false) == 0);

    const CMTime pts[] = {CMTimeMake(11,30000), CMTimeMake(1012,30000), CMTimeMake(1400,30000),
                          CMTimeMake(1101,15000)};
    const int expectedTicks[] = {1023,2412,3602};
    sp::SPFileSceneSignature a, b;
    a.valid = b.valid = true;
    for (auto &p : a.cells) p = {100,40,128};
    for (auto &p : b.cells) p = {100,220,128};
    assert(sp::spFileSceneCut(a,b) && !sp::spFileSceneCut(a,a));
    int originals = 1, generated = 0, repeats = 0;
    for (int i = 0; i < 3; ++i) {
        const bool cut = sp::spFileSceneCut(a, i == 1 ? b : a);
        auto step = between(pts[i], pts[i+1], true, cut);
        assert(CMTimeCompare(step.pts, CMTimeMake(expectedTicks[i],60000)) == 0);
        assert(step.mode == (i == 1 ? Mode::repeat : Mode::generate));
        assert(between(pts[i], pts[i+1], false, cut).mode == Mode::none);
        ++originals;
        generated += step.mode == Mode::generate;
        repeats += step.mode == Mode::repeat;
    }
    assert(originals + generated + repeats == 7 && generated == 2 && repeats == 1);
    assert(!CMTIME_IS_VALID(between(pts[1],pts[0],true,false).pts));
    assert(between(CMTimeMake(1,3), CMTimeMake(7,12), true, false).mode == Mode::generate);
    assert(between(kCMTimeZero, CMTimeMake(1,4), true, true).mode == Mode::repeat);
    for (bool cut : {false, true}) {
        auto gap = between(CMTimeMake(1,3), CMTimeMake(17501,30000), true, cut);
        assert(gap.mode == Mode::none && !CMTIME_IS_VALID(gap.pts));
    }
    for (int fps : {2, 3, 4}) {
        assert(between(kCMTimeZero, CMTimeMake(1,fps), true, false, fps).mode == Mode::generate);
        assert(between(kCMTimeZero, CMTimeMake(3,2*fps), true, true, fps).mode == Mode::repeat);
        assert(between(kCMTimeZero, CMTimeMake(1501,1000*fps), true, false, fps).mode == Mode::none);
    }
    assert(between(kCMTimeZero, CMTimeMake(1,4), true, false, 30).mode == Mode::generate);
    assert(between(kCMTimeZero, CMTimeMake(251,1000), true, false, 30).mode == Mode::none);

    // Only progress and time since warm-up contribute to the measured rate.
    assert(remainingSeconds(2.99, 0.125, 0.25) == -1);
    assert(remainingSeconds(10, 0.125, 0.125) == -1);
    assert(remainingSeconds(3, 0.125, 0.25) == 18);
    assert(remainingSeconds(9, 0.125, 0.5) == 12);
    assert(remainingSeconds(21, 0.125, 1) == 0);

    const FileID source{1,12}, existing{1,42}, changed{1,43}, otherVolume{2,42};
    assert(publication(source, {}, {}) == Publication::exclusive);
    assert(publication(source, existing, existing) == Publication::replace);
    assert(publication(source, existing, changed) == Publication::numbered);
    assert(publication(source, existing, otherVolume) == Publication::numbered);
    assert(publication(source, existing, {}) == Publication::numbered);
    assert(publication(source, {}, changed) == Publication::numbered);
    assert(publication(source, {}, source) == Publication::numbered);
    assert(publication(source, existing, source) == Publication::numbered);
    assert(publication(source, source, source) == Publication::numbered);
    assert([numberedName(@"名字.mp4", 2) isEqual:@"名字 2.mp4"]);
    assert([numberedName(@"cut.v2.mov", 13) isEqual:@"cut.v2 13.mov"]);
    assert([numberedName(@"movie", 3) isEqual:@"movie 3"]);

    testGeneratedLevels();
    testCleanedBrightness();
    testHandoff();
    assert(validAperture({1920,1088}, {{0,4},{1920,1080}}));
    assert(validAperture({1920,1080}, {{12,6},{1888,1060}}));
    assert(!validAperture({1920,1080}, {{1,0},{1918,1080}}));
    assert(!validAperture({1920,1080}, {{0,0},{1919,1080}}));
    assert(!validAperture({1920,1080}, {{0,0.5},{1920,1078}}));
    assert(!validAperture({1920,1080}, {{2,0},{1920,1080}}));
    assert(!validAperture({1920,1080}, {{0,0},{0,1080}}));

    const CGSize hd = {1920,1080}, uhd = {3840,2160};
    double rate = videoRate(uhd, 30, SPOfflineCodecHEVC10, uhd, 20e6);
    assert(videoRate(uhd, 60, SPOfflineCodecHEVC10, uhd, 20e6) == 2 * rate);
    assert(videoRate(hd, 30, SPOfflineCodecHEVC10, hd, 6e6) == rate / 4);
    // An enlarged web movie needs half the data; one dense with grain keeps all of it.
    assert(videoRate(uhd, 30, SPOfflineCodecHEVC10, hd, 6e6) == rate / 2);
    assert(videoRate(uhd, 30, SPOfflineCodecHEVC10, hd, 40e6) == rate);
    assert(videoRate(uhd, 30, SPOfflineCodecProRes422HQ, hd, 6e6) > rate);
    // The smaller choices stay within the main tier of HEVC levels 5.2 and 5.1 at 4K and 59.94 pictures a second.
    const double film = 60000 / 1001.0;
    assert(videoRate(uhd, film, SPOfflineCodecHEVC10, uhd, 30e6, SPOfflineBitrateHigh) > 60e6);
    const double medium = videoRate(uhd, film, SPOfflineCodecHEVC10, uhd, 30e6, SPOfflineBitrateMedium);
    const double low = videoRate(uhd, film, SPOfflineCodecHEVC10, uhd, 30e6, SPOfflineBitrateLow);
    assert(medium > 55e6 && medium <= 60e6 && low > 38e6 && low <= 40e6);
    assert(videoRate(uhd, 30, SPOfflineCodecProRes422HQ, uhd, 6e6, SPOfflineBitrateLow) == videoRate(uhd, 30, SPOfflineCodecProRes422HQ, uhd, 6e6));
    int64_t bytes = estimateBytes(rate, 256000, 60);
    assert(bytes > (rate + 256000) * 60 / 8);
    assert(bytes > estimateBytes(rate, 128000, 60));
    assert(spaceError(bytes, bytes - 1) == SPOfflineErrorDiskSpace);
    assert(spaceError(bytes, bytes) == 0);
    // Room for swap files only counts on the disk that holds them, and a ten-second trial still fits.
    for (const char *device : {"/dev/disk3s5", "/dev/disk3s1s1", "/dev/disk3"}) assert(wholeDisk(device) == wholeDisk("/dev/disk3s6"));
    for (const char *device : {"/dev/disk4s1", "/dev/disk31s5", "//nas3/share", "map"}) assert(wholeDisk(device) != wholeDisk("/dev/disk3s6"));
    assert(roomForSwap(100'000'000, false) == 100'000'000 && roomForSwap(50'000'000'000, false) == swapReserve);
    assert(roomForSwap(50'000'000'000, true) == swapMinimum && swapMinimum < swapReserve);
    puts("Offline render policy passed");
}
