#import "SPOfflineInternal.hpp"
#include <array>
#include <cassert>
#include <cmath>

using namespace sp::offline;

static int width = 320, height = 192;

// Soft shapes and a hard edge, moving slowly.
static double truth(int x, int y, int n) {
    return 500 + 180 * std::sin((x + 2 * n) / 37.) * std::cos(y / 29.) + ((x + 2 * n + y / 2) % 90 < 40 ? 70 : 0);
}

// Coarse rounding of each 8x8 block's frequencies is what low bit rates do to a picture.
static void compress(double (&block)[8][8]) {
    static const auto wave = [] {
        std::array<std::array<double, 8>, 8> w;
        for (int k = 0; k < 8; ++k) for (int i = 0; i < 8; ++i) w[k][i] = std::cos((2 * i + 1) * k * M_PI / 16) * (k ? 0.5 : std::sqrt(0.125));
        return w;
    }();
    double frequency[8][8] = {};
    for (int u = 0; u < 8; ++u) for (int v = 0; v < 8; ++v) {
        for (int y = 0; y < 8; ++y) for (int x = 0; x < 8; ++x) frequency[u][v] += block[y][x] * wave[u][y] * wave[v][x];
        const double step = 60 + 12 * (u + v);
        frequency[u][v] = std::round(frequency[u][v] / step) * step;
    }
    for (int y = 0; y < 8; ++y) for (int x = 0; x < 8; ++x) {
        block[y][x] = 0;
        for (int u = 0; u < 8; ++u) for (int v = 0; v < 8; ++v) block[y][x] += frequency[u][v] * wave[u][y] * wave[v][x];
    }
}

static Frame picture(int n, bool damaged) {
    CVPixelBufferRef buffer = nullptr;
    assert(!CVPixelBufferCreate(nullptr, width, height, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
        (__bridge CFDictionaryRef)@{(id)kCVPixelBufferIOSurfacePropertiesKey:@{}}, &buffer));
    CVPixelBufferLockBaseAddress(buffer, 0);
    auto row = [&](int plane, int y) {
        return (uint16_t *)((uint8_t *)CVPixelBufferGetBaseAddressOfPlane(buffer, plane) + y * CVPixelBufferGetBytesPerRowOfPlane(buffer, plane));
    };
    for (int top = 0; top < height; top += 8) for (int left = 0; left < width; left += 8) {
        double block[8][8];
        for (int y = 0; y < 8; ++y) for (int x = 0; x < 8; ++x) block[y][x] = truth(left + x, top + y, n);
        if (damaged) compress(block);
        for (int y = 0; y < std::min(8, height - top); ++y) for (int x = 0; x < std::min(8, width - left); ++x)
            row(0, top + y)[left + x] = uint16_t(std::lround(block[y][x])) << 6;
    }
    for (int y = 0; y < height / 2; ++y) for (int x = 0; x < width; ++x) row(1, y)[x] = uint16_t(400 + (x * 3 + y + n * 7) % 200) << 6;
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    return {CFBridgingRelease(buffer), CMTimeMake(n, 24)};
}

static double error(CVPixelBufferRef buffer, int n) {
    double sum = 0;
    CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
    for (int y = 0; y < height; ++y) {
        auto row = (const uint16_t *)((const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(buffer, 0) + y * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0));
        for (int x = 0; x < width; ++x) sum += std::pow((row[x] >> 6) - truth(x, y, n), 2);
    }
    CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
    return std::sqrt(sum / (width * height));
}

static bool sameColor(CVPixelBufferRef a, CVPixelBufferRef b) {
    CVPixelBufferLockBaseAddress(a, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
    bool same = true;
    for (int y = 0; y < height / 2; ++y)
        same = same && !memcmp((char *)CVPixelBufferGetBaseAddressOfPlane(a, 1) + y * CVPixelBufferGetBytesPerRowOfPlane(a, 1),
                               (char *)CVPixelBufferGetBaseAddressOfPlane(b, 1) + y * CVPixelBufferGetBytesPerRowOfPlane(b, 1), width * 2);
    CVPixelBufferUnlockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferUnlockBaseAddress(a, kCVPixelBufferLock_ReadOnly);
    return same;
}

int main() { @autoreleasepool {
    assert([SPOfflineCleaner supports:SPOfflineCleanupCompression]);
    NSError *cause = nil;
    auto cleaner = [SPOfflineCleaner cleanerFor:SPOfflineCleanupCompression size:CGSizeMake(width, height) hdr:NO error:&cause];
    assert(cleaner && cleaner.behind == 1 && cleaner.ahead == 1);
    for (bool alone : {false, true}) {
        const Frame damaged = picture(1, true);
        std::vector<Frame> before, after;
        if (!alone) { before = {picture(0, true)}; after = {picture(2, true)}; }
        const Frame result = [cleaner clean:damaged after:before before:after restart:alone error:&cause];
        assert(result.pixels && CMTimeCompare(result.pts, damaged.pts) == 0);
        const double was = error(damaged.buffer(), 1), now = error(result.buffer(), 1);
        printf("%s: luma error %.2f -> %.2f of 1023\n", alone ? "one picture" : "three pictures", was, now);
        assert(now < was * 0.98);
        assert(sameColor(damaged.buffer(), result.buffer()));
        CFTypeRef matrix = CVBufferCopyAttachment(result.buffer(), kCVImageBufferYCbCrMatrixKey, nullptr);
        assert(matrix && CFEqual(matrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2));
        CFRelease(matrix);
    }
    const Frame clean = picture(1, false);
    const Frame kept = [cleaner clean:clean after:{picture(0, false)} before:{picture(2, false)} restart:NO error:&cause];
    printf("clean picture: luma error %.2f of 1023\n", error(kept.buffer(), 1));
    assert(error(kept.buffer(), 1) < 7);
    // Above 2176 across, a picture is cleaned in parts. The seam must look like the inside of one part.
    auto wide = [&](int across) {
        width = across;
        height = 64;
        auto cleaner = [SPOfflineCleaner cleanerFor:SPOfflineCleanupCompression size:CGSizeMake(width, height) hdr:NO error:&cause];
        return [cleaner clean:picture(1, true) after:{picture(0, true)} before:{picture(2, true)} restart:NO error:&cause];
    };
    const Frame whole = wide(2400), part = wide(1200);
    CVPixelBufferLockBaseAddress(whole.buffer(), kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(part.buffer(), kCVPixelBufferLock_ReadOnly);
    int worst = 0;
    for (int y = 0; y < 64; ++y) {
        auto line = [&](CVPixelBufferRef b) { return (const uint16_t *)((const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(b, 0) + y * CVPixelBufferGetBytesPerRowOfPlane(b, 0)); };
        for (int x = 0; x < 1160; ++x) worst = std::max(worst, std::abs((line(whole.buffer())[x] >> 6) - (line(part.buffer())[x] >> 6)));
    }
    CVPixelBufferUnlockBaseAddress(part.buffer(), kCVPixelBufferLock_ReadOnly);
    CVPixelBufferUnlockBaseAddress(whole.buffer(), kCVPixelBufferLock_ReadOnly);
    printf("seam: %d of 1023\n", worst);
    assert(worst <= 6);  // The model works in half precision and rounds each size differently.
    width = 325;
    height = 191;
    auto odd = [SPOfflineCleaner cleanerFor:SPOfflineCleanupCompression size:CGSizeMake(width, height) hdr:NO error:&cause];
    const Frame uneven = [odd clean:picture(1, true) after:{} before:{} restart:NO error:&cause];
    assert(uneven.pixels && CVPixelBufferGetWidth(uneven.buffer()) == 325 && error(uneven.buffer(), 1) < error(picture(1, true).buffer(), 1));
    // HDR keeps codes outside black and white exactly, across the seam too. SDR ends at black and white.
    width = 2400;
    height = 64;
    for (BOOL hdr : {NO, YES}) {
        auto cleaner = [SPOfflineCleaner cleanerFor:SPOfflineCleanupCompression size:CGSizeMake(width, height) hdr:hdr error:&cause];
        const Frame source = picture(1, true);
        auto luma = [](const Frame &frame, int y) { return (uint16_t *)((uint8_t *)CVPixelBufferGetBaseAddressOfPlane(frame.buffer(), 0) + y * CVPixelBufferGetBytesPerRowOfPlane(frame.buffer(), 0)); };
        CVPixelBufferLockBaseAddress(source.buffer(), 0);
        for (int y = 16; y < 48; ++y) for (int x = 0; x < width; ++x) if (x % 200 < 40) luma(source, y)[x] = uint16_t(x % 400 < 200 ? 20 : 1000) << 6;
        CVPixelBufferUnlockBaseAddress(source.buffer(), 0);
        const Frame result = [cleaner clean:source after:{} before:{} restart:NO error:&cause];
        CVPixelBufferLockBaseAddress(source.buffer(), kCVPixelBufferLock_ReadOnly);
        CVPixelBufferLockBaseAddress(result.buffer(), kCVPixelBufferLock_ReadOnly);
        for (int y = 0; y < height; ++y) for (int x = 0; x < width; ++x) {
            const int was = luma(source, y)[x] >> 6, now = luma(result, y)[x] >> 6;
            if (!hdr) assert(now >= 64 && now <= 940);
            else if (was < 64 || was > 940) assert(now == was);
        }
        CVPixelBufferUnlockBaseAddress(result.buffer(), kCVPixelBufferLock_ReadOnly);
        CVPixelBufferUnlockBaseAddress(source.buffer(), kCVPixelBufferLock_ReadOnly);
    }
    puts("Compression cleanup tests passed");
} }
