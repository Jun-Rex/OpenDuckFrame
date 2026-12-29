#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <dlfcn.h>
#import "SPStaticTileRestorer.h"
#include <array>
#include <cstring>
#include <cstdlib>
#include <cstdio>
#include <functional>

// Real GPU passes over synthetic buffers loaded from the built Debug app.
static CVPixelBufferRef makeBuffer(int width, int height, OSType format,
                                   const std::function<uint8_t(int, int)> &value) {
    CVPixelBufferRef buffer = NULL;
    NSDictionary *attributes = @{(id)kCVPixelBufferIOSurfacePropertiesKey: @{}, (id)kCVPixelBufferMetalCompatibilityKey: @YES};
    if (CVPixelBufferCreate(NULL, width, height, format, (__bridge CFDictionaryRef)attributes, &buffer) != kCVReturnSuccess) return NULL;
    if (format != kCVPixelFormatType_32BGRA) return buffer;
    CVPixelBufferLockBaseAddress(buffer, 0);
    uint8_t *base = (uint8_t *)CVPixelBufferGetBaseAddress(buffer);
    const size_t stride = CVPixelBufferGetBytesPerRow(buffer);
    for (int y = 0; y < height; ++y) for (int x = 0; x < width; ++x) {
        uint8_t *p = base + y * stride + x * 4, v = value(x, y);
        p[0] = v; p[1] = (uint8_t)(v ^ 0x5a); p[2] = (uint8_t)(255 - v); p[3] = 255;
    }
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    return buffer;
}

static bool samePixel(CVPixelBufferRef a, CVPixelBufferRef b, int x, int y) {
    const uint8_t *pa = (const uint8_t *)CVPixelBufferGetBaseAddress(a) + y * CVPixelBufferGetBytesPerRow(a) + x * 4;
    const uint8_t *pb = (const uint8_t *)CVPixelBufferGetBaseAddress(b) + y * CVPixelBufferGetBytesPerRow(b) + x * 4;
    return memcmp(pa, pb, 4) == 0;
}

static int failures = 0;
static void expect(bool condition, const char *what) {
    printf("%s %s\n", condition ? "PASS" : "FAIL", what);
    if (!condition) failures++;
}

static void testNV12(SPStaticTileRestorer *restorer, OSType format) {
    constexpr int W = 68, H = 36; // 5 x 3 tiles, including a 4 x 4 corner.
    using Pixels = std::array<uint8_t, W * (H + H / 2)>;
    const bool full = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
    printf("NV12 %s\n", full ? "420f" : "420v");
    CFStringRef matrix = full ? kCVImageBufferYCbCrMatrix_ITU_R_601_4 : kCVImageBufferYCbCrMatrix_ITU_R_709_2;
    auto frame = [&](const Pixels &pixels, uint8_t padding) {
        CVPixelBufferRef buffer = makeBuffer(W, H, format, {});
        if (!buffer) return buffer;
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, matrix, kCVAttachmentMode_ShouldPropagate);
        CVPixelBufferLockBaseAddress(buffer, 0);
        for (int plane = 0; plane < 2; ++plane) {
            auto *base = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(buffer, plane);
            size_t stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane);
            for (int y = 0; y < (H >> plane); ++y) {
                memcpy(base + y * stride, pixels.data() + (plane * H + y) * W, W);
                memset(base + y * stride + W, padding, stride - W);
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, 0);
        return buffer;
    };
    auto matches = [&](CVPixelBufferRef buffer, const Pixels &expected) {
        if (!buffer || CVPixelBufferGetPixelFormatType(buffer) != format ||
            CVPixelBufferGetWidth(buffer) != W || CVPixelBufferGetHeight(buffer) != H ||
            CVPixelBufferGetPlaneCount(buffer) != 2) return false;
        CFTypeRef actual = CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, NULL);
        bool equal = actual && CFEqual(matrix, actual);
        if (actual) CFRelease(actual);
        CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
        for (int plane = 0; plane < 2; ++plane) {
            auto *base = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(buffer, plane);
            size_t stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane);
            for (int y = 0; y < (H >> plane); ++y)
                equal &= memcmp(base + y * stride, expected.data() + (plane * H + y) * W, W) == 0;
        }
        CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
        return equal;
    };

    Pixels previous, generated, expected;
    for (size_t i = 0; i < previous.size(); ++i) {
        previous[i] = (uint8_t)(37 * i + 19);
        generated[i] = previous[i] ^ 0x93;
    }
    Pixels current = previous;
    current[15 * W + 15] ^= 1;       // Y only
    current[(H + 7) * W + 30] ^= 1;  // Cb only
    current[(H + 7) * W + 47] ^= 1;  // Cr only
    current[15 * W + W - 1] ^= 1;    // last luma column
    current.back() ^= 1;             // last Cr byte of the partial corner
    for (int row = 0; row < H + H / 2; ++row) for (int x = 0; x < W; ++x) {
        // UV rows contain interleaved bytes and cover two luma rows each.
        int y = row < H ? row : 2 * (row - H);
        bool moving = (y < 16 && (x < 48 || x >= 64)) || (y >= 32 && x >= 64);
        expected[row * W + x] = moving ? generated[row * W + x] : current[row * W + x];
    }
    CVPixelBufferRef a = frame(previous, 0), b = frame(current, 255), g = frame(generated, 85);
    expect(a && b && g, "NV12 fixture allocation");
    if (a && b && g) {
        uint32_t restored = 0, total = 0;
        CVPixelBufferRef held = [restorer copyRestoringNV12Generated:g previous:a current:b staticTiles:&restored totalTiles:&total];
        expect(total == 15 && restored == 10, "one-bit Y, Cb or Cr changes invalidate only the touched tiles, ignoring padding");
        expect(matches(held, expected), "both planes preserve generated motion and restore static pixels exactly, including edges and matrix");
        CVPixelBufferRef still = [restorer copyRestoringNV12Generated:g previous:a current:a staticTiles:&restored totalTiles:&total];
        expect(total == 15 && restored == total && matches(still, previous), "fully static output matches every source byte");
        expect(matches(held, expected), "a later pass cannot overwrite a held output");
        if (still) CVPixelBufferRelease(still);
        if (held) CVPixelBufferRelease(held);
        CVPixelBufferRef moved = [restorer copyRestoringNV12Generated:b previous:a current:g staticTiles:&restored totalTiles:&total];
        expect(!moved && total == 15 && restored == 0, "fully changed NV12 pair keeps the generated frame");
        if (moved) CVPixelBufferRelease(moved);

        OSType other = full ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
        CVPixelBufferRef small = makeBuffer(W / 2, H / 2, format, {});
        CVPixelBufferRef different = makeBuffer(W, H, other, {});
        restored = total = 99;
        CVPixelBufferRef mismatch = [restorer copyRestoringNV12Generated:small previous:a current:b staticTiles:&restored totalTiles:&total];
        expect(small && !mismatch && restored == 99 && total == 99, "half-size generated frame skips the NV12 pass");
        CVPixelBufferRef mixed = [restorer copyRestoringNV12Generated:g previous:different current:b staticTiles:&restored totalTiles:&total];
        expect(different && !mixed && restored == 99 && total == 99, "mixed NV12 ranges skip the pass");
        CFStringRef otherMatrix = full ? kCVImageBufferYCbCrMatrix_ITU_R_709_2 : kCVImageBufferYCbCrMatrix_ITU_R_601_4;
        CVBufferSetAttachment(g, kCVImageBufferYCbCrMatrixKey, otherMatrix, kCVAttachmentMode_ShouldPropagate);
        CVPixelBufferRef wrongColor = [restorer copyRestoringNV12Generated:g previous:a current:b staticTiles:&restored totalTiles:&total];
        expect(!wrongColor && restored == 99 && total == 99, "known 601 and 709 matrices cannot be combined");
        CVBufferSetAttachment(g, kCVImageBufferYCbCrMatrixKey, matrix, kCVAttachmentMode_ShouldPropagate);
        expect(matches(a, previous) && matches(b, current) && matches(g, generated), "all source and generated bytes and matrices stay unchanged");
        for (CVPixelBufferRef buffer : {small, different, mismatch, mixed, wrongColor}) if (buffer) CVPixelBufferRelease(buffer);
    }
    for (CVPixelBufferRef buffer : {a, b, g}) if (buffer) CVPixelBufferRelease(buffer);
}

static void testVerifiedMask(SPStaticTileRestorer *restorer) {
    const OSType bgra = kCVPixelFormatType_32BGRA;
    // Last row of tiles is only three pixels tall. One changed byte, in
    // any channel and even in the last row, must keep the generated tile.
    constexpr int w=96, h=35;
    auto value = [](int x,int y){return uint8_t(32+((x+3*y)&15));};
    auto a=makeBuffer(w,h,bgra,value), b=makeBuffer(w,h,bgra,value);
    CVPixelBufferLockBaseAddress(b,0);
    for (int c=0;c<4;++c) {
        int row=c==3 ? h-1 : 15;
        auto base=(uint8_t *)CVPixelBufferGetBaseAddress(b);
        base[row*CVPixelBufferGetBytesPerRow(b)+4*(16*c+15)+c]^=1;
    }
    CVPixelBufferUnlockBaseAddress(b,0);
    NSIndexSet *mask=[restorer staticMaskForPrevious:a current:b];
    expect(mask && mask.count==14, "BGRA mask verifies partial tiles and all channels");
    restorer.detail=0;
    for (int i=0;i<3;++i) {
        auto frame=makeBuffer(w,h,bgra,[&](int,int){return uint8_t(111+i);});
        uint32_t restored=0,total=0,count=0;
        auto gpu=[restorer copyRestoringGenerated:frame previous:a current:b staticTiles:&restored totalTiles:&total];
        bool same=gpu && restored==mask.count && total==18 &&
            [restorer restoreMask:mask current:b toPrivate:frame totalTiles:&count] && count==total;
        if (same) {
            for (auto p:{frame,gpu}) CVPixelBufferLockBaseAddress(p,kCVPixelBufferLock_ReadOnly);
            for (int y=0;y<h;++y) for (int x=0;x<w;++x) same &= samePixel(frame,gpu,x,y);
            for (auto p:{frame,gpu}) CVPixelBufferUnlockBaseAddress(p,kCVPixelBufferLock_ReadOnly);
        }
        expect(same, "verified motion matches Metal restoration byte for byte");
        if (gpu) CVPixelBufferRelease(gpu);
        CVPixelBufferRelease(frame);
    }
    auto odd=makeBuffer(w-1,h,bgra,value);
    expect(![restorer staticMaskForPrevious:odd current:b] &&
        ![restorer staticMaskForPrevious:odd current:odd], "partial vectors require Metal restoration");
    CVPixelBufferRelease(odd);
    CVPixelBufferRelease(a);
    CVPixelBufferRelease(b);
}

// A slow GPU can leave the small BGRA detail pass to the CPU.
// Integer luma and Metal UNorm may round opposite ways at a half-code.
// Static pixels, including alpha, must always come from the source.
static void testGameDetail(SPStaticTileRestorer *restorer, int w, int h) {
    const auto bgra=kCVPixelFormatType_32BGRA;
    auto first=[](int x,int y) { return uint8_t(56 + (x*31+y*7)%64); };
    auto a=makeBuffer(w,h,bgra,first);
    auto b=makeBuffer(w,h,bgra,[&](int x,int y) { return x<16 ? first(x,y) : uint8_t(128+first(x,y)); });
    auto g=makeBuffer(w,h,bgra,[](int x,int y) { return uint8_t((x*101+y*57)^(x+y*91)); });
    CVBufferSetAttachment(g,kCVImageBufferTransferFunctionKey,kCVImageBufferTransferFunction_ITU_R_709_2,
                          kCVAttachmentMode_ShouldPropagate);
    auto mask=[restorer staticMaskForPrevious:a current:b];
    expect(mask && mask.count==size_t((h+15)/16),"isolated HUD uses whole original tiles");
    for (float strength:{.4f,.9f,1.f}) {
        restorer.detail=strength;
        uint32_t fixed=0, tiles=0, measured=0;
        auto gpu=[restorer copyRestoringGenerated:g previous:a current:b staticTiles:&fixed totalTiles:&tiles];
        auto cpu=mask ? [restorer copyGameDetail:g current:b mask:mask totalTiles:&measured] : nullptr;
        bool matches=gpu && cpu && cpu!=g && fixed==mask.count && tiles==measured &&
            CVBufferHasAttachment(cpu,kCVImageBufferTransferFunctionKey);
        if (matches) {
            for (auto p:{cpu,gpu,b}) CVPixelBufferLockBaseAddress(p,kCVPixelBufferLock_ReadOnly);
            for (int y=0;y<h && matches;++y) {
                auto line=[&](CVPixelBufferRef p) {
                    return (const uint8_t *)CVPixelBufferGetBaseAddress(p)+y*CVPixelBufferGetBytesPerRow(p);
                };
                auto left=line(cpu), right=line(gpu);
                matches = !std::memcmp(left,line(b),16*4);
                for (int x=16*4;x<w*4;++x)
                    matches &= std::abs(int(left[x])-right[x]) <= (x%4==3 ? 0 : 1);
            }
            for (auto p:{cpu,gpu,b}) CVPixelBufferUnlockBaseAddress(p,kCVPixelBufferLock_ReadOnly);
        }
        expect(matches,"game detail retains HUD, metadata and alpha with at most one RGB code of rounding");
        if (gpu) CVPixelBufferRelease(gpu);
        if (cpu) CVPixelBufferRelease(cpu);
    }
    uint32_t tiles=0;
    auto tooSmall=makeBuffer(w-1,h,bgra,first);
    expect(![restorer copyGameDetail:g current:tooSmall mask:mask totalTiles:&tiles], "mismatched game surfaces fall back");
    auto wrong=[NSIndexSet indexSetWithIndex:((h+15)/16)*(w/16)];
    expect(![restorer copyGameDetail:g current:b mask:wrong totalTiles:&tiles], "invalid tile list falls back");
    restorer.detail=0;
    for (auto p:{a,b,g,tooSmall}) CVPixelBufferRelease(p);
}

static void testLargeMask(SPStaticTileRestorer *restorer) {
    constexpr int w=1280, h=851, columns=w/16, rows=(h+15)/16;
    auto plain=[](int,int){return uint8_t(110);};
    auto a=makeBuffer(w,h,kCVPixelFormatType_32BGRA,plain);
    auto b=makeBuffer(w,h,kCVPixelFormatType_32BGRA,plain);
    CVPixelBufferLockBaseAddress(b,0);
    auto bytes=(uint8_t *)CVPixelBufferGetBaseAddress(b);
    const auto pitch=CVPixelBufferGetBytesPerRow(b);
    for (int y=0;y<rows;++y)
        bytes[(y*16)*pitch+4*16*y+(y%4)]^=1;
    CVPixelBufferUnlockBaseAddress(b,0);
    auto mask=[restorer staticMaskForPrevious:a current:b];
    bool matches=mask && mask.count==rows*(columns-1);
    for (int y=0;y<rows;++y) matches &= ![mask containsIndex:y*columns+y];
    expect(matches,"concurrent tile runs retain every changed channel and partial row");
    // Only the last tile row has a potential outlined stroke.
    for (auto image : {a,b}) {
        CVPixelBufferLockBaseAddress(image,0);
        auto row=(uint8_t *)CVPixelBufferGetBaseAddress(image)+(h-1)*CVPixelBufferGetBytesPerRow(image);
        row[(rows-1)*64+1]=8;row[(rows-1)*64+5]=240;
        CVPixelBufferUnlockBaseAddress(image,0);
    }
    expect(![restorer staticMaskForPrevious:a current:b],"a stroke in any run requires the full Metal pass");
    CVPixelBufferRelease(a); CVPixelBufferRelease(b);
}

// Repeat a thin white stroke with a black outline on two different
// backgrounds. Every tile moves. No full-tile counter can keep the output alive.
static void testOutlinedStroke(SPStaticTileRestorer *restorer, OSType format) {
    const bool planar = format != kCVPixelFormatType_32BGRA;
    constexpr int W = 32, H = 16;
    auto make = [&](int picture) {
        CVPixelBufferRef buffer = makeBuffer(W, H, format, [](int,int) {return 0;});
        CVPixelBufferLockBaseAddress(buffer, 0);
        auto *base = (uint8_t *)(planar ? CVPixelBufferGetBaseAddressOfPlane(buffer,0) : CVPixelBufferGetBaseAddress(buffer));
        size_t stride = planar ? CVPixelBufferGetBytesPerRowOfPlane(buffer,0) : CVPixelBufferGetBytesPerRow(buffer);
        for (int y = 0; y < H; ++y) for (int x = 0; x < W; ++x) {
            const bool text = x >= 4 && x < 10 && y >= 2 && y < 14;
            const bool white = x == 6 || x == 7;
            int value = text ? (white ? 235 : 16) : (picture == 0 ? 64 : 144);
            if (picture == 2) value = white ? 165 : 85; // softened midpoint
            // A moving checker can have equal source values but the
            // opposite midpoint. Do not repaint it next to a letter.
            if (picture <= 2 && y >= 6 && y < 10) {
                if (x == 3) value = picture == 2 ? 38 : (y == 7 ? 235 : 225);
                if (x == 10) value = picture == 2 ? 220 : (y == 7 ? 16 : 36);
                if (x == 9) value = picture == 2 ? 95 : 128;
            }
            if (picture == 3) value = 128; // passing foreground
            if (picture == 4) value = 155; // next frame without the caption
            if (x < 2 && picture == 0) value = 16;
            if (x < 2 && picture == 5) value = 235; // moving, high-contrast pattern
            if (planar) base[y * stride + x] = value;
            else {
                uint8_t *p = base + y * stride + x * 4;
                p[0] = p[1] = p[2] = value;
                p[3] = 255;
            }
        }
        if (planar) {
            auto *uv = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(buffer,1);
            for (int y = 0; y < H/2; ++y)
                memset(uv + y * CVPixelBufferGetBytesPerRowOfPlane(buffer,1), picture == 2 ? 133 : 128, W);
        }
        CVPixelBufferUnlockBaseAddress(buffer, 0);
        return buffer;
    };
    auto a = make(0), b = make(1), g = make(2), cover = make(3), next = make(4), patterned = make(5);
    if (!planar) expect(![restorer staticMaskForPrevious:a current:b], "outlined text requires Metal restoration");
    auto run = [&](CVPixelBufferRef current, CVPixelBufferRef midpoint) {
        uint32_t restored = 99, total = 0;
        auto result = planar
            ? [restorer copyRestoringNV12Generated:midpoint previous:a current:current staticTiles:&restored totalTiles:&total]
            : [restorer copyRestoringGenerated:midpoint previous:a current:current staticTiles:&restored totalTiles:&total];
        expect(restored == 0 && total == 2, "partial stroke repair never counts as a still tile");
        return result;
    };
    auto output = run(b, g);
    expect(output != NULL, "stationary text survives a pan with no still tiles");
    if (output) {
        CVPixelBufferLockBaseAddress(output, kCVPixelBufferLock_ReadOnly);
        auto *base = (uint8_t *)(planar ? CVPixelBufferGetBaseAddressOfPlane(output,0) : CVPixelBufferGetBaseAddress(output));
        size_t stride = planar ? CVPixelBufferGetBytesPerRowOfPlane(output,0) : CVPixelBufferGetBytesPerRow(output);
        auto y = [&](int x) { return base[8 * stride + x * (planar ? 1 : 4)]; };
        expect(y(6) == 235 && y(5) == 16 && y(1) == 85 && y(22) == 85, "restore strokes but leave motion alone");
        expect(y(3) == 38 && y(10) == 220 && y(9) == 95, "coinciding background samples stay interpolated");
        expect(base[7 * stride + 3 * (planar ? 1 : 4)] == 38 && base[7 * stride + 10 * (planar ? 1 : 4)] == 220,
               "do not reverse the polarity of a moving black and white pattern");
        if (planar) expect(((uint8_t *)CVPixelBufferGetBaseAddressOfPlane(output,1))[6] == 133,
                           "mixed tiles keep generated chroma");
        CVPixelBufferUnlockBaseAddress(output, kCVPixelBufferLock_ReadOnly);
        CVPixelBufferRelease(output);
    }
    auto occluded = run(b, cover), gone = run(next, g);
    expect(!occluded && !gone, "don't paste through an occluder or bring a removed line back");
    auto moving = run(patterned, g);
    expect(!moving, "don't repaint a tile where dark and light swap places");
    for (auto frame : {a,b,g,cover,next,occluded,gone,patterned,moving}) if (frame) CVPixelBufferRelease(frame);
}

// With detail on, a soft generated edge gains contrast, flat areas and static
// tiles stay exact, and a fully moving pair still returns a picture.
static void testDetail(SPStaticTileRestorer *restorer, OSType format) {
    const int W = 128, H = 64;
    const bool planar = format != kCVPixelFormatType_32BGRA;
    auto gray = [&](const std::function<uint8_t(int, int)> &shade) {
        CVPixelBufferRef buffer = makeBuffer(W, H, format, shade);
        CVPixelBufferLockBaseAddress(buffer, 0);
        auto *base = (uint8_t *)(planar ? CVPixelBufferGetBaseAddressOfPlane(buffer, 0) : CVPixelBufferGetBaseAddress(buffer));
        const size_t row = planar ? CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) : CVPixelBufferGetBytesPerRow(buffer), step = planar ? 1 : 4;
        for (int y = 0; y < H; ++y) for (int x = 0; x < W; ++x) memset(base + y * row + x * step, shade(x, y), step);
        if (planar) memset(CVPixelBufferGetBaseAddressOfPlane(buffer, 1), 128, CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) * H / 2);
        CVPixelBufferUnlockBaseAddress(buffer, 0);
        return buffer;
    };
    auto softEdge = [](int x, int) { return (uint8_t)(x < 40 ? 60 : x == 40 ? 90 : x == 41 ? 130 : 160); };
    CVPixelBufferRef a = gray([](int x, int) { return (uint8_t)(x < 64 ? 60 : 100); });
    CVPixelBufferRef b = gray([](int x, int) { return (uint8_t)(x < 64 ? 160 : 100); });
    CVPixelBufferRef g = gray(softEdge);
    uint32_t restored = 0, total = 0;
    auto run = [&](CVPixelBufferRef current) {
        return planar ? [restorer copyRestoringNV12Generated:g previous:a current:current staticTiles:&restored totalTiles:&total]
                      : [restorer copyRestoringGenerated:g previous:a current:current staticTiles:&restored totalTiles:&total];
    };
    auto value = [&](CVPixelBufferRef buffer, int x, int y) {
        CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
        const auto *base = (const uint8_t *)(planar ? CVPixelBufferGetBaseAddressOfPlane(buffer, 0) : CVPixelBufferGetBaseAddress(buffer));
        const size_t row = planar ? CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) : CVPixelBufferGetBytesPerRow(buffer);
        const int result = base[y * row + x * (planar ? 1 : 4) + (planar ? 0 : 1)];
        CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
        return result;
    };
    restorer.detail = 0.4f;
    CVPixelBufferRef sharp = run(b);
    expect(sharp != NULL && restored == 16, "detail keeps static tiles");
    if (sharp) {
        expect(value(sharp, 10, 30) == 60 && value(sharp, 55, 30) == 160, "flat areas do not change");
        expect(value(sharp, 40, 30) == 89 && value(sharp, 41, 30) == 131 && value(sharp, 39, 30) == 57 && value(sharp, 42, 30) == 163,
               "a softened edge regains contrast");
        expect(value(sharp, 90, 30) == 100, "static tiles are the source");
        CVPixelBufferRelease(sharp);
    }
    CVPixelBufferRef gone = gray([](int, int) { return (uint8_t)30; });
    CVPixelBufferRef all = run(gone);
    expect(all != NULL && restored == 0, "a fully moving picture also regains detail");
    if (all) CVPixelBufferRelease(all);
    restorer.detail = 0;
    for (auto buffer : {a, b, g, gone}) if (buffer) CVPixelBufferRelease(buffer);
}

int main(int argc, const char **argv) { @autoreleasepool {
    if (argc != 2 || !dlopen(argv[1], RTLD_NOW | RTLD_LOCAL)) { fprintf(stderr, "dlopen: %s\n", dlerror()); return 2; }
    Class restorerClass = NSClassFromString(@"SPStaticTileRestorer");
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    if (!restorerClass || !device) { fprintf(stderr, "restorer class or Metal device unavailable\n"); return 2; }
    NSError *error = nil;
    SPStaticTileRestorer *restorer = [[restorerClass alloc] initWithDevice:device error:&error];
    expect(restorer != nil, "restorer loads its kernel from the app library");
    if (!restorer) { fprintf(stderr, "%s\n", error.localizedDescription.UTF8String); return 1; }
    testVerifiedMask(restorer);
    testLargeMask(restorer);
    testGameDetail(restorer,96,35);
    testGameDetail(restorer,1280,721);
    const int tile = [restorerClass tileSize];

    // Width/height are not tile multiples, so edge tiles are partial.
    const int W = 1001, H = 603;
    auto texture = [](int x, int y) { return (uint8_t)((x * 7 + y * 13) & 0xff); };
    // A moving block (the "video") changes only inside [300,420)x[200,290).
    auto inBlock = [](int x, int y) { return x >= 300 && x < 420 && y >= 200 && y < 290; };
    CVPixelBufferRef a = makeBuffer(W, H, kCVPixelFormatType_32BGRA, [&](int x, int y) { return inBlock(x, y) ? (uint8_t)40 : texture(x, y); });
    CVPixelBufferRef b = makeBuffer(W, H, kCVPixelFormatType_32BGRA, [&](int x, int y) { return inBlock(x, y) ? (uint8_t)200 : texture(x, y); });
    // A softened generated frame: every pixel differs from both sources.
    CVPixelBufferRef g = makeBuffer(W, H, kCVPixelFormatType_32BGRA, [&](int x, int y) { return (uint8_t)(texture(x, y) + 3); });

    uint32_t restored = 0, total = 0;
    CVPixelBufferRef out = [restorer copyRestoringGenerated:g previous:a current:b staticTiles:&restored totalTiles:&total];
    const uint32_t tilesX = (W + tile - 1) / tile, tilesY = (H + tile - 1) / tile;
    uint32_t changedTiles = 0;
    for (uint32_t ty = 0; ty < tilesY; ++ty) for (uint32_t tx = 0; tx < tilesX; ++tx) {
        bool changed = false;
        for (int y = ty * tile; y < (int)MIN((ty + 1) * tile, (uint32_t)H) && !changed; ++y)
            for (int x = tx * tile; x < (int)MIN((tx + 1) * tile, (uint32_t)W) && !changed; ++x) changed = inBlock(x, y);
        changedTiles += changed;
    }
    expect(out != NULL, "mixed frame returns a restored buffer");
    expect(total == tilesX * tilesY, "tile total covers partial edge tiles");
    expect(restored == total - changedTiles, "only tiles touched by the change keep generated pixels");
    if (out) {
        expect(CVPixelBufferGetWidth(out) == (size_t)W && CVPixelBufferGetHeight(out) == (size_t)H &&
               CVPixelBufferGetPixelFormatType(out) == kCVPixelFormatType_32BGRA, "output keeps source geometry and format");
        CVPixelBufferLockBaseAddress(out, kCVPixelBufferLock_ReadOnly);
        CVPixelBufferLockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
        CVPixelBufferLockBaseAddress(g, kCVPixelBufferLock_ReadOnly);
        bool staticExact = true, changedGenerated = true;
        for (int y = 0; y < H; ++y) for (int x = 0; x < W; ++x) {
            const int tx = x / tile, ty = y / tile;
            bool tileChanged = false;
            for (int yy = ty * tile; yy < MIN((ty + 1) * tile, H) && !tileChanged; ++yy)
                for (int xx = tx * tile; xx < MIN((tx + 1) * tile, W) && !tileChanged; ++xx) tileChanged = inBlock(xx, yy);
            if (tileChanged) changedGenerated = changedGenerated && samePixel(out, g, x, y);
            else staticExact = staticExact && samePixel(out, b, x, y);
        }
        expect(staticExact, "static tiles are the current source, byte for byte (edge tiles included)");
        expect(changedGenerated, "changed tiles are the generated pixels, untouched");
        CVPixelBufferUnlockBaseAddress(g, kCVPixelBufferLock_ReadOnly);
        CVPixelBufferUnlockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
        CVPixelBufferUnlockBaseAddress(out, kCVPixelBufferLock_ReadOnly);
        CVPixelBufferRelease(out);
    }

    // Everything moved: nothing to restore, the generated frame stays.
    CVPixelBufferRef moved = makeBuffer(W, H, kCVPixelFormatType_32BGRA, [&](int x, int y) { return (uint8_t)(texture(x, y) + 1); });
    restored = 7; total = 0;
    CVPixelBufferRef none = [restorer copyRestoringGenerated:g previous:a current:moved staticTiles:&restored totalTiles:&total];
    expect(none == NULL && restored == 0 && total == tilesX * tilesY, "fully changed pair keeps the generated frame");
    if (none) CVPixelBufferRelease(none);

    // A size or format mismatch (reduced-size presentation paths) is not touched.
    CVPixelBufferRef small = makeBuffer(W / 2, H / 2, kCVPixelFormatType_32BGRA, texture);
    restored = 9; total = 9;
    CVPixelBufferRef mismatch = [restorer copyRestoringGenerated:small previous:a current:b staticTiles:&restored totalTiles:&total];
    expect(mismatch == NULL && restored == 9 && total == 9, "size mismatch is skipped without GPU work");
    CVPixelBufferRef nv12 = makeBuffer(W - 1, H - 1, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, texture);
    CVPixelBufferRef nonBGRA = [restorer copyRestoringGenerated:g previous:nv12 current:b staticTiles:NULL totalTiles:NULL];
    expect(nonBGRA == NULL, "non-BGRA input is skipped");

    for (CVPixelBufferRef buffer : {a, b, g, moved, small, nv12}) if (buffer) CVPixelBufferRelease(buffer);
    testDetail(restorer, kCVPixelFormatType_32BGRA);
    testDetail(restorer, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
    testNV12(restorer, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
    testNV12(restorer, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange);
    testOutlinedStroke(restorer, kCVPixelFormatType_32BGRA);
    testOutlinedStroke(restorer, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
    testOutlinedStroke(restorer, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange);
    printf("%s\n", failures ? "static tile restore: FAILED" : "static tile restore: OK");
    return failures ? 1 : 0;
} }
