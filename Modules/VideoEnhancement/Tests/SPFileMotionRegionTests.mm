#include "SPFileMotionRegion.hpp"
#include <cassert>
#include <cstdio>

using namespace SPFileRegion;
static constexpr int W = 1918, H = 1078; // Odd count of UV pairs, padded rows.
static void paint(CVPixelBufferRef frame, int l, int t, int w, int h, int c) {
    Lock dst(frame,0);
    assert(dst.valid());
    for (int p=0;p<2;p++)
        for (int y=t>>p;y<((t+h)>>p);y++)
            memset(dst.data[p]+y*dst.stride[p]+l, c+p, w);
}

static SPFileRegion::Rect area(CVPixelBufferRef a, CVPixelBufferRef b) {
    Lock x(a,kCVPixelBufferLock_ReadOnly), y(b,kCVPixelBufferLock_ReadOnly);
    assert(x.valid() && y.valid());
    return bounds(x,y,W,H);
}

static void check(OSType type) {
    SPFileOutputPool buffers, patches, expanded;
    auto a=buffers.createRaw(type,W,H), b=buffers.createRaw(type,W,H);
    assert(a && b);
    paint(a,0,0,W,H,33); paint(b,0,0,W,H,33);
    assert(!fit(area(a,b),W,H,0,0).width());
    // The region includes the space between the two positions, not
    // just two disjoint patches. No halo can run past a source edge.
    paint(a,342,210,92,94,92);
    paint(b,802,288,92,94,92);
    auto r = fit(area(a,b),W,H,0,0);
    assert(r.left<=342-32 && r.top<=210-32 && r.right>=894+32 && r.bottom>=382+32);
    assert(!((r.left|r.top|r.width()|r.height()) & 1));
    const auto edge = fit({W-80,H-100,W,H},W,H,r.width(),r.height());
    assert(edge.right==W && edge.bottom==H);
    assert(!fit({0,0,W,H},W,H,0,0).width());
    assert(!fit({0,0,r.width()+2,12},W,H,r.width(),r.height()).width());
    auto patch=extract(a,r,patches);
    assert(patch && CVPixelBufferGetWidth(patch)==size_t(r.width()));
    auto full=expand(b,patch,r,expanded);
    assert(full && area(a,full).width()<=0);
    assert(!expand(b,b,r,expanded));
    // UV-only motion outside the luma bounds must disqualify a narrow window.
    {
        Lock pixels(b,0);
        pixels.data[1][(H/2-1)*pixels.stride[1]+W-1]^=1;
    }
    auto far=area(a,b);
    assert(far.right==W && far.bottom==H && !fit(far,W,H,r.width(),r.height()).width());
    CVPixelBufferRelease(patch); CVPixelBufferRelease(full);
    CVPixelBufferRelease(a); CVPixelBufferRelease(b);
}
int main() { @autoreleasepool {
    check(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
    check(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange);
    puts("Native motion bounds: Y and UV, full edges, padded surfaces and lossless restoration passed");
} }
