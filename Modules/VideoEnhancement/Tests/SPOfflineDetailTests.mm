#import "../Offline/SPOfflineDetail.h"
#import "../Offline/SPOfflineResample.hpp"
#import "SPOfflineDetailReference.h"
#import "SPOfflineResampleReference.hpp"
#import "../SPFileColorTransfer.h"
#import <Metal/Metal.h>
#include <cassert>
#include <cmath>
#include <cstdio>
#include <random>

static CVPixelBufferRef frame(size_t w, size_t h, float (^value)(size_t x, size_t y, int c), bool metal = false) {
    CVPixelBufferRef p = nullptr;
    NSDictionary *attrs = metal ? @{(id)kCVPixelBufferIOSurfacePropertiesKey:@{},
        (id)kCVPixelBufferMetalCompatibilityKey:@YES, (id)kCVPixelBufferBytesPerRowAlignmentKey:@256} : nil;
    assert(!CVPixelBufferCreate(nullptr, w, h, kCVPixelFormatType_64RGBAHalf, (__bridge CFDictionaryRef)attrs, &p));
    CVPixelBufferLockBaseAddress(p, 0);
    for (size_t y = 0; y < h; ++y) {
        auto *t = reinterpret_cast<_Float16 *>(static_cast<uint8_t *>(CVPixelBufferGetBaseAddress(p)) + y * CVPixelBufferGetBytesPerRow(p));
        for (size_t x = 0; x < w; ++x) for (int c = 0; c < 4; ++c) t[4*x+c] = c == 3 ? 1 : value(x, y, c);
    }
    CVPixelBufferUnlockBaseAddress(p, 0);
    return p;
}

// Mean and largest color difference between the original and the result at its size.
static void compare(CVPixelBufferRef original, CVPixelBufferRef result, double &mean, double &worst) {
    const size_t w = CVPixelBufferGetWidth(original), h = CVPixelBufferGetHeight(original);
    CVPixelBufferLockBaseAddress(original, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(result, kCVPixelBufferLock_ReadOnly);
    vImage_Buffer in{CVPixelBufferGetBaseAddress(result), CVPixelBufferGetHeight(result), CVPixelBufferGetWidth(result), CVPixelBufferGetBytesPerRow(result)}, small;
    assert(!vImageBuffer_Init(&small, h, w, 64, kvImageNoFlags));
    sp::offline::Resampler down;
    down.prepare(in.width, in.height, w, h);
    down.run(in, small);
    mean = worst = 0;
    for (size_t y = 8; y < h - 8; ++y) {
        auto *a = reinterpret_cast<const _Float16 *>(static_cast<const uint8_t *>(CVPixelBufferGetBaseAddress(original)) + y * CVPixelBufferGetBytesPerRow(original));
        auto *b = reinterpret_cast<const _Float16 *>(static_cast<const uint8_t *>(small.data) + y * small.rowBytes);
        for (size_t i = 32; i < 4 * (w - 8); ++i) {
            if (i % 4 == 3) continue; // alpha
            const double d = std::abs(double(a[i]) - b[i]) * 255;
            mean += d;
            worst = std::max(worst, d);
        }
    }
    mean /= double(h - 16) * 3 * (w - 16);
    free(small.data);
    CVPixelBufferUnlockBaseAddress(result, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferUnlockBaseAddress(original, kCVPixelBufferLock_ReadOnly);
}

// Doubling, then halving, must keep position and brightness. A shifted grid would
// move the slope and show up as a constant difference.
static void testResampler() {
    const size_t w = 96, h = 64;
    CVPixelBufferRef a = frame(w, h, ^float(size_t x, size_t y, int c) { return 0.2f + 0.006f * x + 0.002f * y + 0.05f * c; });
    CVPixelBufferRef b = frame(2*w, 2*h, ^float(size_t, size_t, int) { return 0; });
    CVPixelBufferLockBaseAddress(a, 0);
    CVPixelBufferLockBaseAddress(b, 0);
    auto view = [](CVPixelBufferRef p) { return vImage_Buffer{CVPixelBufferGetBaseAddress(p), CVPixelBufferGetHeight(p), CVPixelBufferGetWidth(p), CVPixelBufferGetBytesPerRow(p)}; };
    sp::offline::Resampler up;
    up.prepare(w, h, 2*w, 2*h);
    up.run(view(a), view(b));
    auto *p = reinterpret_cast<const _Float16 *>(static_cast<const uint8_t *>(view(b).data) + 60 * view(b).rowBytes);
    assert(std::abs(p[4*80] - (0.2 + 0.006 * 39.75 + 0.002 * 29.75)) < 1e-3);
    CVPixelBufferUnlockBaseAddress(b, 0);
    CVPixelBufferUnlockBaseAddress(a, 0);
    double mean, worst;
    compare(a, b, mean, worst);
    assert(worst < 0.3);
    CVPixelBufferRelease(a);
    CVPixelBufferRelease(b);
}

// Probe the actual phase bins, support and clamped edges independently of Metal.
static void testLanczos() {
    using namespace sp::offline;
    for (unsigned width : {48, 64, 47, 24, 19, 13}) {
        Axis axis(32, width, Filter::lanczos5);
        float input[32] = {}, output[64];
        vImage_Buffer a{input, 1, 32, sizeof(input)}, b{output, 1, width, sizeof(output)};
        for (unsigned i = 0; i < 32; ++i) {
            input[i] = 1;
            assert(!vImageScale_PlanarF(&a, &b, nullptr, kvImageHighQualityResampling));
            input[i] = 0;
            for (unsigned j = 0; j < width; ++j) {
                float weight = 0;
                for (unsigned k = 0; k < axis.taps; ++k) {
                    auto t = axis.table[j * axis.taps + k];
                    if (t.index == i) weight += t.weight;
                }
                assert(std::abs(output[j] - weight) <= 0.001f);
            }
        }
    }
    // A double-precision scale ratio chooses different phase bins near 4K.
    for (auto [from, to] : {std::pair{3821u, 3840u}, {3840u, 3821u}}) {
        Axis axis(from, to, Filter::lanczos5);
        std::vector<float> input(from), output(to);
        for (unsigned i = 0; i < from; ++i) input[i] = float((i*26123u) % 1513) / 1512;
        vImage_Buffer a{input.data(), 1, from, from*sizeof(float)}, b{output.data(), 1, to, to*sizeof(float)};
        assert(!vImageScale_PlanarF(&a, &b, nullptr, kvImageHighQualityResampling));
        for (unsigned j = 0; j < to; ++j) {
            float sum = 0;
            for (unsigned k = 0; k < axis.taps; ++k) {
                auto t = axis.table[j * axis.taps + k];
                sum += t.weight * input[t.index];
            }
            assert(std::abs(output[j] - sum) <= 0.01f);
        }
    }
    fprintf(stderr, "Lanczos5 impulse comparisons passed\n");
}

static void checkPixels(CVPixelBufferRef expected, CVPixelBufferRef actual) {
    const size_t w = CVPixelBufferGetWidth(expected), h = CVPixelBufferGetHeight(expected);
    assert(!CVPixelBufferLockBaseAddress(expected, kCVPixelBufferLock_ReadOnly));
    assert(!CVPixelBufferLockBaseAddress(actual, kCVPixelBufferLock_ReadOnly));
    auto line = [](CVPixelBufferRef p, size_t y) {
        return reinterpret_cast<const _Float16 *>(static_cast<const uint8_t *>(CVPixelBufferGetBaseAddress(p))
                                                 + y * CVPixelBufferGetBytesPerRow(p));
    };
    double squares = 0, worst = 0;
    for (size_t y = 0; y < h; ++y) {
        auto a = line(expected, y), b = line(actual, y);
        for (size_t i = 0; i < 4*w; ++i) {
            double d = double(a[i]) - b[i];
            assert(std::isfinite(d));
            worst = std::max(worst, std::abs(d));
            if (i % 4 != 3) squares += d*d;
        }
    }
    CVPixelBufferUnlockBaseAddress(actual, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferUnlockBaseAddress(expected, kCVPixelBufferLock_ReadOnly);
    double psnr = -10 * std::log10(squares / (3*w*h));
    fprintf(stderr, "%zux%zu RGB PSNR %.2f dB, max RGBA %.6f\n", w, h, psnr, worst);
    assert(psnr >= 55 && worst <= 0.01);
}

static CVPixelBufferRef colorFrame(size_t w, size_t h, bool yuv, NSDictionary *colors, bool surface = true);
static bool compareColor(CVPixelBufferRef src, CVPixelBufferRef actual, NSDictionary *colors);

static bool testPair(size_t w, size_t h, size_t width, size_t height, bool resizeOnly) {
    CGSize src = CGSizeMake(w, h), dst = CGSizeMake(width, height);
    NSDictionary *colors = @{(id)kCVImageBufferYCbCrMatrixKey:(id)kCVImageBufferYCbCrMatrix_ITU_R_601_4};
    NSError *error = nil;
    SPOfflineDetail *detail = resizeOnly ? [[SPOfflineDetail alloc] initForResize:src target:dst error:&error]
        : [[SPOfflineDetail alloc] initWithSource:src target:dst colors:colors error:&error];
    if (!detail) { NSLog(@"%@", error); exit(1); }
    SPOfflineDetailReference *cpu = resizeOnly ? nil :
        [[SPOfflineDetailReference alloc] initWithSource:src target:dst colors:colors error:&error];
    assert(resizeOnly || cpu);
    CVPixelBufferRef input[2], output[2];
    SPOfflineDetailTask *tasks[2];
    auto blank = ^float(size_t, size_t, int) { return 0; };
    for (int i = 0; i < 2; ++i) {
        input[i] = frame(w, h, ^float(size_t x, size_t y, int c) {
            float v = 0.17f + 0.12f*c + 0.27f*(x >= w/2) + 0.16f*sinf(x*1.71f)*cosf(y*0.7f);
            return i ? roundf(v*24)/24 + ((x/8+y/8)%2 ? 0.012f : -0.012f) : v;
        }, true);
        if (w % 32) assert(CVPixelBufferGetBytesPerRow(input[i]) > 8*w);
        output[i] = frame(width, height, blank, true);
        tasks[i] = [detail submit:input[i] into:output[i]];
    }
    for (int i = 0; i < 2; ++i) {
        BOOL ok = [tasks[i] wait:&error];
        if (!ok) NSLog(@"%@", error);
        assert(ok);
        CVPixelBufferRef expected = frame(width, height, blank);
        if (resizeOnly) {
            auto view = [](CVPixelBufferRef p) {
                return vImage_Buffer{CVPixelBufferGetBaseAddress(p), CVPixelBufferGetHeight(p),
                                     CVPixelBufferGetWidth(p), CVPixelBufferGetBytesPerRow(p)};
            };
            CVPixelBufferLockBaseAddress(input[i], kCVPixelBufferLock_ReadOnly);
            CVPixelBufferLockBaseAddress(expected, 0);
            auto a = view(input[i]), b = view(expected);
            assert(!vImageScale_ARGB16F(&a, &b, nullptr, kvImageHighQualityResampling));
            CVPixelBufferUnlockBaseAddress(expected, 0);
            CVPixelBufferUnlockBaseAddress(input[i], kCVPixelBufferLock_ReadOnly);
        } else assert([cpu upscale:input[i] into:expected error:&error]);
        checkPixels(expected, output[i]);
        CVPixelBufferRelease(expected);
    }
    // Check both in-flight outputs against VT on the same scaled RGB frames.
    if (width % 2 == 0 && height % 2 == 0) {
        CVPixelBufferRef encoded[2];
        for (int i = 0; i < 2; ++i) {
            encoded[i] = colorFrame(width, height, true, colors);
            tasks[i] = [detail submit:input[i] into:encoded[i]];
        }
        for (int i = 0; i < 2; ++i) {
            assert([tasks[i] wait:&error]);
            assert(compareColor(output[i], encoded[i], colors));
            CVPixelBufferRelease(encoded[i]);
        }
    }
    // Cancel with both slots submitted. A completed frame may win the race.
    for (int i = 0; i < 2; ++i) {
        tasks[i] = [detail submit:input[i] into:output[i]];
        CVPixelBufferRelease(input[i]);
        CVPixelBufferRelease(output[i]);
    }
    [detail cancelAndWait];
    bool cancelled = false;
    for (SPOfflineDetailTask *task : tasks) {
        if ([task wait:&error]) continue;
        assert([error.domain isEqual:NSCocoaErrorDomain] && error.code == NSUserCancelledError);
        cancelled = true;
    }
    return cancelled;
}

/// A portrait picture must come out as the same picture lying down does, up to the largest size.
static void testPortrait(size_t across, size_t down, size_t scale = 2) {
    NSDictionary *colors = @{(id)kCVImageBufferYCbCrMatrixKey:(id)kCVImageBufferYCbCrMatrix_ITU_R_709_2};
    auto value = [](size_t x, size_t y, int c) {
        return 0.25f + 0.1f*c + 0.2f*((x/37 + y/23) % 2) + 0.12f*sinf(x*0.9f)*cosf(y*0.37f);
    };
    CVPixelBufferRef results[2];
    for (bool portrait : {false, true}) {
        const size_t w = portrait ? down : across, h = portrait ? across : down;
        NSError *error = nil;
        SPOfflineDetail *detail = [[SPOfflineDetail alloc] initWithSource:CGSizeMake(w, h) target:CGSizeMake(scale*w, scale*h) colors:colors error:&error];
        if (!detail) { NSLog(@"%@", error); exit(1); }
        CVPixelBufferRef input = frame(w, h, ^float(size_t x, size_t y, int c) { return portrait ? value(y, x, c) : value(x, y, c); }, true);
        results[portrait] = frame(scale*w, scale*h, ^float(size_t, size_t, int) { return 0; }, true);
        assert([detail upscale:input into:results[portrait] error:&error]);
        CVPixelBufferRelease(input);
    }
    assert(!CVPixelBufferLockBaseAddress(results[1], kCVPixelBufferLock_ReadOnly));
    const auto base = static_cast<const uint8_t *>(CVPixelBufferGetBaseAddress(results[1]));
    const size_t stride = CVPixelBufferGetBytesPerRow(results[1]);
    CVPixelBufferRef turned = frame(scale*across, scale*down, ^float(size_t x, size_t y, int c) {
        return reinterpret_cast<const _Float16 *>(base + x*stride)[4*y + c];
    });
    CVPixelBufferUnlockBaseAddress(results[1], kCVPixelBufferLock_ReadOnly);
    checkPixels(results[0], turned);
    for (auto p : {results[0], results[1], turned}) CVPixelBufferRelease(p);
}

/// The generated frame gets back a quarter of what a 1-2-1 blur removes from its luma, and only that.
static void testSharpen() {
    const size_t w = 131, h = 75;
    NSDictionary *colors = @{(id)kCVImageBufferYCbCrMatrixKey:(id)kCVImageBufferYCbCrMatrix_ITU_R_709_2};
    auto value = [](size_t x, size_t y, int c) { return float(0.2f + 0.1f*c + 0.3f*(x > 60) + 0.1f*sinf(x*1.3f)*cosf(y*0.9f)); };
    auto luma = [&](long x, long y) {
        const size_t i = std::clamp(x, 0L, long(w) - 1), j = std::clamp(y, 0L, long(h) - 1);
        return 0.2126f*value(i, j, 0) + 0.7152f*value(i, j, 1) + 0.0722f*value(i, j, 2);
    };
    CVPixelBufferRef input = frame(w, h, ^float(size_t x, size_t y, int c) { return value(x, y, c); }, true);
    CVPixelBufferRef output = frame(w, h, ^float(size_t, size_t, int) { return 0; }, true);
    CVPixelBufferRef expected = frame(w, h, ^float(size_t x, size_t y, int c) {
        float blur = 0;
        for (long j = -1; j <= 1; ++j) for (long i = -1; i <= 1; ++i) blur += luma(long(x)+i, long(y)+j) * (2-labs(i)) * (2-labs(j)) / 16;
        return value(x, y, c) + 0.25f*(luma(x, y) - blur);
    });
    NSError *error = nil;
    if (!SPOfflineSharpenGenerated(input, output, nullptr, nullptr, CGPointZero, colors, &error)) { NSLog(@"%@", error); exit(1); }
    checkPixels(expected, output);

    // The same sharpened picture inset in an original with colored marks in all four bars.
    auto mark = [](size_t x, size_t y, int c) { return float((x+y+c)%7) / 16; };
    CVPixelBufferRef original = frame(w+24, h+16, ^float(size_t x, size_t y, int c) { return mark(x,y,c); }, true);
    CVPixelBufferRef composed = frame(w+24, h+16, ^float(size_t, size_t, int) { return 0; }, true);
    CGPoint origin = CGPointMake(8, 10);
    assert(SPOfflineSharpenGenerated(input, composed, nullptr, original, origin, colors, &error));
    assert(SPOfflineCrop(composed, output, origin));
    checkPixels(expected, output);
    for (auto p : {original, composed}) assert(!CVPixelBufferLockBaseAddress(p, kCVPixelBufferLock_ReadOnly));
    for (size_t y = 0; y < h+16; ++y) {
        auto row = [&](CVPixelBufferRef p) {
            return static_cast<uint8_t *>(CVPixelBufferGetBaseAddress(p)) + y*CVPixelBufferGetBytesPerRow(p);
        };
        for (size_t x = 0; x < w+24; ++x)
            if (x < 8 || x >= 8+w || y < 10 || y >= 10+h)
                assert(!memcmp(row(original)+8*x, row(composed)+8*x, 8));
    }
    for (auto p : {original, composed}) {
        CVPixelBufferUnlockBaseAddress(p, kCVPixelBufferLock_ReadOnly);
        CVPixelBufferRelease(p);
    }
    CVPixelBufferRelease(input); CVPixelBufferRelease(output); CVPixelBufferRelease(expected);

    input = frame(130, 74, ^float(size_t x, size_t y, int c) { return value(x, y, c); }, true);
    output = colorFrame(130, 74, false, colors);
    CVPixelBufferRef encoded = colorFrame(130, 74, true, colors);
    assert(SPOfflineSharpenGenerated(input, output, encoded, nullptr, CGPointZero, colors, &error));
    assert(compareColor(output, encoded, colors));
    // The same commands can add the requested sharpness. The P010 picture is the sharpened one, the RGB one isn't.
    CVPixelBufferRef sharp = colorFrame(130, 74, false, colors);
    assert(SPOfflineSharpenGenerated(input, output, encoded, nullptr, CGPointZero, colors, &error, 0.8f));
    assert(SPOfflineSharpenPicture(output, sharp, 0.8f, colors, &error));
    assert(compareColor(sharp, encoded, colors));
    CVPixelBufferRelease(input); CVPixelBufferRelease(output); CVPixelBufferRelease(encoded); CVPixelBufferRelease(sharp);
}

/// The requested sharpness changes luma only, never leaves the range of the neighbours, and is the same
/// on the way to P010 as on a finished RGB picture.
static void testSharpness() {
    const size_t w = 130, h = 74;
    for (NSDictionary *colors in @[@{(id)kCVImageBufferYCbCrMatrixKey:(id)kCVImageBufferYCbCrMatrix_ITU_R_709_2},
            @{(id)kCVImageBufferYCbCrMatrixKey:(id)kCVImageBufferYCbCrMatrix_ITU_R_2020,
              (id)kCVImageBufferTransferFunctionKey:(id)kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ}]) {
        const bool wide = colors.count > 1;
        const float r = wide ? 0.2627f : 0.2126f, b = wide ? 0.0593f : 0.0722f;
        // Black bars above and below, an edge and fine texture.
        auto value = [](size_t x, size_t y, int c) {
            return y < 10 || y >= 64 ? 0 : float(0.2f + 0.05f*c + 0.3f*(x > 60) + 0.1f*sinf(x*1.3f)*cosf(y*0.9f));
        };
        auto luma = [&](long x, long y) {
            const size_t i = std::clamp(x, 0L, long(w) - 1), j = std::clamp(y, 0L, long(h) - 1);
            return r*value(i, j, 0) + (1-r-b)*value(i, j, 1) + b*value(i, j, 2);
        };
        CVPixelBufferRef input = frame(w, h, ^float(size_t x, size_t y, int c) { return value(x, y, c); }, true);
        CVPixelBufferRef output = frame(w, h, ^float(size_t, size_t, int) { return 0; }, true);
        NSError *error = nil;
        for (float amount : {0.25f, 1.0f}) {
            CVPixelBufferRef expected = frame(w, h, ^float(size_t x, size_t y, int c) {
                const float own = luma(x, y), near[] = {luma(x, long(y)-1), luma(x, y+1), luma(long(x)-1, y), luma(x+1, y)};
                const float lo = std::min(own, *std::min_element(near, near+4)), hi = std::max(own, *std::max_element(near, near+4));
                return value(x, y, c) + std::clamp(own + amount*(own - (near[0]+near[1]+near[2]+near[3])/4), lo, hi) - own;
            });
            assert(SPOfflineSharpenPicture(input, output, amount, colors, &error));
            checkPixels(expected, output);
            CVBufferSetAttachments(input, (__bridge CFDictionaryRef)colors, kCVAttachmentMode_ShouldPropagate);
            CVPixelBufferRef encoded = colorFrame(w, h, true, colors);
            assert(SPOfflineConvertColor(input, encoded, amount) && compareColor(output, encoded, colors));
            CVPixelBufferRelease(expected); CVPixelBufferRelease(encoded);
        }
        CVPixelBufferRelease(input); CVPixelBufferRelease(output);
    }
}

static CVPixelBufferRef colorFrame(size_t w, size_t h, bool yuv, NSDictionary *colors, bool surface) {
    NSMutableDictionary *attrs = [@{(id)kCVPixelBufferBytesPerRowAlignmentKey:@256} mutableCopy];
    if (surface) {
        attrs[(id)kCVPixelBufferIOSurfacePropertiesKey] = @{};
        attrs[(id)kCVPixelBufferMetalCompatibilityKey] = @YES;
    }
    CVPixelBufferRef p = nullptr;
    OSType type = yuv ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_64RGBAHalf;
    assert(!CVPixelBufferCreate(nullptr, w, h, type, (__bridge CFDictionaryRef)attrs, &p));
    CVBufferSetAttachments(p, (__bridge CFDictionaryRef)colors, kCVAttachmentMode_ShouldPropagate);
    return p;
}

static uint16_t *planeRow(CVPixelBufferRef p, int plane, size_t y) {
    auto base = static_cast<uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(p, plane));
    return reinterpret_cast<uint16_t *>(base + y * CVPixelBufferGetBytesPerRowOfPlane(p, plane));
}

static _Float16 *rgbRow(CVPixelBufferRef p, size_t y) {
    auto base = static_cast<uint8_t *>(CVPixelBufferGetBaseAddress(p));
    return reinterpret_cast<_Float16 *>(base + y * CVPixelBufferGetBytesPerRow(p));
}

static CVPixelBufferRef plainCopy(CVPixelBufferRef src, NSDictionary *colors) {
    bool yuv = CVPixelBufferIsPlanar(src);
    CVPixelBufferRef dst = colorFrame(CVPixelBufferGetWidth(src), CVPixelBufferGetHeight(src), yuv, colors, false);
    assert(!CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly) && !CVPixelBufferLockBaseAddress(dst, 0));
    for (int plane = 0; plane < (yuv ? 2 : 1); ++plane) {
        size_t h = yuv ? CVPixelBufferGetHeightOfPlane(src, plane) : CVPixelBufferGetHeight(src);
        size_t bytes = yuv ? CVPixelBufferGetWidthOfPlane(src, plane) * (2 << plane) : CVPixelBufferGetWidth(src) * 8;
        for (size_t y = 0; y < h; ++y)
            yuv ? memcpy(planeRow(dst, plane, y), planeRow(src, plane, y), bytes) : memcpy(rgbRow(dst, y), rgbRow(src, y), bytes);
    }
    CVPixelBufferUnlockBaseAddress(dst, 0);
    CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
    return dst;
}

static void fillColor(CVPixelBufferRef p, int pattern) {
    std::mt19937 random(42);
    auto value = [&](size_t x, size_t y, size_t w, size_t h, int c) -> float {
        switch (pattern) {
            case 0: return float(random() % 65536) / 65535;
            case 1: return c == 0 ? float(x)/(w-1) : c == 1 ? float(y)/(h-1) : float(x+y)/(w+h-2);
            case 2: return (8*x/w >> c) & 1;
            default: return ((x/7 + y/5) & 1) ^ (c == 0);
        }
    };
    assert(!CVPixelBufferLockBaseAddress(p, 0));
    size_t w = CVPixelBufferGetWidth(p), h = CVPixelBufferGetHeight(p);
    if (CVPixelBufferIsPlanar(p)) {
        for (int plane : {0, 1}) {
            w = CVPixelBufferGetWidthOfPlane(p, plane);
            h = CVPixelBufferGetHeightOfPlane(p, plane);
            for (size_t y = 0; y < h; ++y) {
                auto dst = planeRow(p, plane, y);
                for (size_t x = 0; x < w; ++x) for (int c = 0; c <= plane; ++c)
                    *dst++ = (64 + lroundf((plane ? 896 : 876) * value(x, y, w, h, plane+c))) << 6;
            }
        }
    } else for (size_t y = 0; y < h; ++y) {
        auto dst = rgbRow(p, y);
        for (size_t x = 0; x < w; ++x) {
            for (int c = 0; c < 3; ++c) {
                float v = value(x, y, w, h, c);
                *dst++ = pattern == 0 ? 1.2f*v - 0.1f : v; // include ringing outside [0,1]
            }
            *dst++ = 1;
        }
    }
    CVPixelBufferUnlockBaseAddress(p, 0);
}

static bool compareColor(CVPixelBufferRef src, CVPixelBufferRef actual, NSDictionary *colors) {
    bool yuv = CVPixelBufferIsPlanar(actual);
    size_t w = CVPixelBufferGetWidth(actual), h = CVPixelBufferGetHeight(actual);
    // With IOSurfaces VideoToolbox may pick hardware that filters chroma in only one
    // direction, which shifts color by half a pixel. Its plain path treats both alike.
    CVPixelBufferRef input = plainCopy(src, colors), ref = colorFrame(w, h, yuv, colors, false);
    VTPixelTransferSessionRef vt = nullptr;
    assert(!VTPixelTransferSessionCreate(nullptr, &vt));
    assert(SPConfigureFileColorTransfer(vt, yuv ? ref : input, yuv));
    OSStatus status = VTPixelTransferSessionTransferImage(vt, input, ref);
    CFRelease(vt);
    CVPixelBufferRelease(input);
    if (status) {
        fprintf(stderr, " VT %s failed (%d)\n", yuv ? "encode" : "decode", status);
        CVPixelBufferRelease(ref);
        return false;
    }
    assert(!CVPixelBufferLockBaseAddress(ref, kCVPixelBufferLock_ReadOnly));
    assert(!CVPixelBufferLockBaseAddress(actual, kCVPixelBufferLock_ReadOnly));
    double sum[3]{}, worst[3]{};
    auto add = [&](int c, double d) {
        assert(std::isfinite(d));
        sum[c] += std::abs(d);
        worst[c] = std::max(worst[c], std::abs(d));
    };
    for (size_t y = 0; y < h; ++y) {
        if (yuv) {
            for (int plane = 0; plane < (y < h/2 ? 2 : 1); ++plane) {
                auto a = planeRow(ref, plane, y), b = planeRow(actual, plane, y);
                for (size_t x = 0; x < w; ++x) {
                    assert(!(b[x] & 63));
                    add(plane ? 1+x%2 : 0, (a[x] >> 6) - (b[x] >> 6));
                }
            }
        } else {
            auto a = rgbRow(ref, y), b = rgbRow(actual, y);
            for (size_t x = 0; x < 4*w; x += 4) {
                assert(a[x+3] == b[x+3]);
                for (int c = 0; c < 3; ++c) add(c, (double(a[x+c]) - b[x+c]) * 1023);
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(actual, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferUnlockBaseAddress(ref, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferRelease(ref);
    bool ok = true;
    fprintf(stderr, " %s mean/max", yuv ? "Y,Cb,Cr" : "R,G,B");
    for (int c = 0; c < 3; ++c) {
        double mean = sum[c] / (yuv && c ? w*h/4 : w*h);
        fprintf(stderr, " %.6f/%.4f", mean, worst[c]);
        // Its rounding is about one code short of the standard range.
        ok &= mean <= 1.25 && worst[c] <= 3;
    }
    fprintf(stderr, "%s\n", ok ? "" : " FAILED");
    return ok;
}

// Untouched pictures bypass conversion, so generated ones must not drift from them.
static bool roundTrip(CVPixelBufferRef src, CVPixelBufferRef rgb, NSDictionary *colors) {
    CVPixelBufferRef back = colorFrame(CVPixelBufferGetWidth(src), CVPixelBufferGetHeight(src), true, colors);
    assert(SPOfflineConvertColor(rgb, back));
    assert(!CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly));
    assert(!CVPixelBufferLockBaseAddress(back, kCVPixelBufferLock_ReadOnly));
    double sum = 0;
    int worst = 0;
    for (int plane : {0, 1}) for (size_t y = 0; y < CVPixelBufferGetHeightOfPlane(src, plane); ++y) {
        auto a = planeRow(src, plane, y), b = planeRow(back, plane, y);
        for (size_t x = 0; x < CVPixelBufferGetWidth(src); ++x) {
            int d = std::abs((a[x] >> 6) - (b[x] >> 6));
            sum += d;
            worst = std::max(worst, d);
        }
    }
    CVPixelBufferUnlockBaseAddress(back, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
    double mean = sum / (1.5 * CVPixelBufferGetWidth(src) * CVPixelBufferGetHeight(src));
    CVPixelBufferRelease(back);
    bool ok = worst <= 1 && mean <= 0.01;
    fprintf(stderr, " round trip mean/max %.6f/%d%s\n", mean, worst, ok ? "" : " FAILED");
    return ok;
}

static bool testColor() {
    bool ok = true;
    const char *patterns[] = {"noise", "ramp", "bars", "edges"};
    // VideoToolbox rejects 240M in both directions, so there is no reference for it.
    for (NSString *matrix in @[(id)kCVImageBufferYCbCrMatrix_ITU_R_601_4, (id)kCVImageBufferYCbCrMatrix_ITU_R_709_2,
            (id)kCVImageBufferYCbCrMatrix_ITU_R_2020]) {
        NSDictionary *colors = @{(id)kCVImageBufferYCbCrMatrixKey:matrix,
            (id)kCVImageBufferColorPrimariesKey:(id)kCVImageBufferColorPrimaries_ITU_R_709_2,
            (id)kCVImageBufferTransferFunctionKey:(id)kCVImageBufferTransferFunction_ITU_R_709_2};
        // 65x37 chroma has an odd last column and row, with padding on both planes.
        for (auto [w,h] : {std::pair{130,74}, {1920,800}, {1920,1080}, {3840,2160}}) {
            for (int i = 0; i < 4; ++i) for (bool encode : {false, true}) @autoreleasepool {
                CVPixelBufferRef src = colorFrame(w, h, !encode, colors), dst = colorFrame(w, h, encode, colors);
                fillColor(src, i);
                fprintf(stderr, "%s %dx%d %s", matrix.UTF8String, w, h, patterns[i]);
                assert(SPOfflineConvertColor(src, dst));
                ok &= compareColor(src, dst, colors);
                if (!encode) ok &= roundTrip(src, dst, colors);
                CVPixelBufferRelease(src);
                CVPixelBufferRelease(dst);
            }
        }
    }
    // A joined movie keeps one output matrix while its pictures carry their own.
    NSDictionary *sd = @{(id)kCVImageBufferYCbCrMatrixKey:(id)kCVImageBufferYCbCrMatrix_ITU_R_601_4};
    NSDictionary *hd = @{(id)kCVImageBufferYCbCrMatrixKey:(id)kCVImageBufferYCbCrMatrix_ITU_R_709_2};
    CVPixelBufferRef src = colorFrame(130, 74, true, sd), mixed = colorFrame(130, 74, false, hd);
    fillColor(src, 2);
    assert(SPOfflineConvertColor(src, mixed));
    ok &= compareColor(src, mixed, sd);
    CVPixelBufferRelease(src);
    CVPixelBufferRelease(mixed);
    return ok;
}

int main() {
    @autoreleasepool {
        testResampler();
        testLanczos();
        if (!MTLCreateSystemDefaultDevice()) {
            fprintf(stderr, "No Metal device for offline color and detail tests\n");
            return 1;
        }
        bool colorOK = testColor();
        testSharpen();
        testSharpness();
        bool cancelled = false;
        for (bool resizeOnly : {true, false}) {
            @autoreleasepool { cancelled |= testPair(130, 74, 195, 111, resizeOnly); }
            @autoreleasepool { cancelled |= testPair(128, 72, 256, 144, resizeOnly); }
            @autoreleasepool { cancelled |= testPair(127, 73, 381, 219, resizeOnly); }
            @autoreleasepool { cancelled |= testPair(151, 83, 293, 157, resizeOnly); }
            // The doubled width exceeds the model limit, so 3x needs a Lanczos enlargement.
            @autoreleasepool { cancelled |= testPair(962, 72, 2886, 216, resizeOnly); }
            // Portrait, also where two runs of the model are needed.
            @autoreleasepool { cancelled |= testPair(74, 130, 111, 195, resizeOnly); }
            @autoreleasepool { cancelled |= testPair(83, 151, 293, 533, resizeOnly); }
            @autoreleasepool { cancelled |= testPair(72, 962, 216, 2886, resizeOnly); }
        }
        assert(cancelled);
        testPair(193, 111, 127, 79, true);
        @autoreleasepool { testPortrait(1920, 1080); }
        @autoreleasepool { testPortrait(1440, 1080); }
        // Three runs of the model. Its rows then need more room than any other step.
        @autoreleasepool { testPortrait(480, 270, 8); }
        const size_t w = 256, h = 144;
        // At 4x the model runs twice.
        for (size_t scale : {2, 4}) for (id matrix in @[(id)kCVImageBufferYCbCrMatrix_ITU_R_709_2,
                (id)kCVImageBufferYCbCrMatrix_ITU_R_601_4, (id)kCVImageBufferYCbCrMatrix_ITU_R_2020]) {
            NSError *error = nil;
            SPOfflineDetail *detail = [[SPOfflineDetail alloc] initWithSource:CGSizeMake(w, h) target:CGSizeMake(scale*w, scale*h)
                colors:@{(id)kCVImageBufferYCbCrMatrixKey:matrix} error:&error];
            if (!detail) { fprintf(stderr, "%s\n", error.description.UTF8String); return 1; }
            // Fine cloth-like texture over a bright, saturated ramp.
            CVPixelBufferRef original = frame(w, h, ^float(size_t x, size_t y, int c) {
                return 0.35f + 0.5f * float(x) / w - 0.12f * c + 0.05f * sinf(x * 1.3f) * sinf(y * 1.1f);
            });
            CVPixelBufferRef result = frame(scale*w, scale*h, ^float(size_t, size_t, int) { return 0; });
            assert([detail upscale:original into:result error:&error]);
            double mean, worst;
            compare(original, result, mean, worst);
            printf("%zux keeps detail and tone: mean %.2f codes off, worst %.2f\n", scale, mean, worst);
            assert(mean < 0.6 && worst < 2);
            CVPixelBufferRelease(original);
            CVPixelBufferRelease(result);
        }
        if (!colorOK) return 1;
    }
    puts("Offline detail tests passed");
}
