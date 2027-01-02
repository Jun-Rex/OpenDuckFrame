#pragma once
#include "SPPictureBars.hpp"
#import "SPPlanarPixelFormat.h"
#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>
#import <IOSurface/IOSurface.h>
#import <VideoToolbox/VideoToolbox.h>
#include <cstring>

namespace sp::picture {
using Buffer = CVPixelBufferRef;

inline BarRect extent(Buffer b) {
    return {0,0,int(CVPixelBufferGetWidth(b)),int(CVPixelBufferGetHeight(b))};
}

struct Pixels {
    Buffer buffer;
    CVPixelBufferLockFlags flags;
    bool bgra;
    explicit Pixels(Buffer b, CVPixelBufferLockFlags f=kCVPixelBufferLock_ReadOnly)
        : buffer(b), flags(f), bgra(CVPixelBufferGetPixelFormatType(b)==kCVPixelFormatType_32BGRA) {
        if (CVPixelBufferLockBaseAddress(b,f)) buffer=nullptr;
    }
    ~Pixels() { if (buffer) CVPixelBufferUnlockBaseAddress(buffer,flags); }
    Pixels(const Pixels &)=delete;
    uint8_t *base(int p) const {
        return static_cast<uint8_t *>(bgra ? CVPixelBufferGetBaseAddress(buffer)
                                           : CVPixelBufferGetBaseAddressOfPlane(buffer,p));
    }
    size_t pitch(int p) const {
        return bgra ? CVPixelBufferGetBytesPerRow(buffer) : CVPixelBufferGetBytesPerRowOfPlane(buffer,p);
    }
};

inline bool tenBit(OSType fmt) {
    return spPixelFormatIsTenBit(fmt);
}

inline std::optional<BarDetection> detectBars(Buffer b) {
    auto f=CVPixelBufferGetPixelFormatType(b);
    auto r=extent(b);
    if ((r.right|r.bottom)&1) return {};
    const bool planar=spPixelFormatIsPlanar3(f);
    if (!planar && !tenBit(f) && f!=kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange &&
        f!=kCVPixelFormatType_420YpCbCr8BiPlanarFullRange && f!=kCVPixelFormatType_32BGRA) return {};
    Pixels p(b);
    if (!p.buffer) return {};
    if (p.bgra) return detectBars(p.base(0),p.pitch(0),r.right,r.bottom);
    if (tenBit(f))
        return detectBars((uint16_t *)p.base(0),p.pitch(0)/2,(uint16_t *)p.base(1),p.pitch(1)/2,
                          0,0,r.right,r.bottom,spPixelFormatIsFullRange(f),
                          planar ? (uint16_t *)p.base(2) : nullptr,planar ? p.pitch(2)/2 : 0);
    return detectBars(p.base(0),p.pitch(0),p.base(1),p.pitch(1),0,0,r.right,r.bottom,
                      spPixelFormatIsFullRange(f),planar ? p.base(2) : nullptr,planar ? p.pitch(2) : 0);
}

// A progress line or pointer covers little of the strip. Require motion over
// a quarter of one strip on two successive pairs, using the detector's edge level.
inline unsigned movingOutside(Buffer a, Buffer b, BarRect r) {
    if (a==b || CVPixelBufferGetPixelFormatType(a)!=CVPixelBufferGetPixelFormatType(b)) return 0;
    Pixels x(a), y(b);
    if (!x.buffer || !y.buffer) return 0;
    const auto format=CVPixelBufferGetPixelFormatType(a);
    const int shift=spPixelFormatIsPlanar3(format) ? 0 : 6;
    auto changed=[&](BarRect strip) {
        if (strip.width()<=0 || strip.height()<=0) return false;
        int moved=0;
        for (int j=0;j<16;++j) {
            int row=strip.top+(2*j+1)*strip.height()/32;
            auto p=x.base(0)+row*x.pitch(0), q=y.base(0)+row*y.pitch(0);
            for (int i=0;i<32;++i) {
                int u=strip.left+(2*i+1)*strip.width()/64;
                if (x.bgra) {
                    int k=4*u;
                    moved+=std::max({std::abs(p[k]-q[k]),std::abs(p[k+1]-q[k+1]),std::abs(p[k+2]-q[k+2])})>6;
                } else if (tenBit(format)) moved+=std::abs((((uint16_t *)p)[u]>>shift)-(((uint16_t *)q)[u]>>shift))>24;
                else moved+=std::abs(p[u]-q[u])>6;
            }
        }
        return moved>=128;
    };
    auto f=extent(a);
    return changed({0,0,f.right,r.top}) | (changed({0,r.bottom,f.right,f.bottom})<<1) |
           (changed({0,r.top,r.left,r.bottom})<<2) | (changed({r.right,r.top,f.right,r.bottom})<<3);
}

struct PicturePair {
    BarRect session, a, b;
    BarRect visible(double phase) const { return phase<=.5 ? a : b; }
};

struct FrameKey {
    uintptr_t address;
    uint32_t surface, seed;
    CMTime pts;
    FrameKey(Buffer b=nullptr, CMTime time=kCMTimeInvalid) : address(uintptr_t(b)), pts(time) {
        auto s=b ? CVPixelBufferGetIOSurface(b) : nullptr;
        surface=s ? IOSurfaceGetID(s) : 0;
        seed=s ? IOSurfaceGetSeed(s) : 0;
    }
    bool operator==(const FrameKey &k) const {
        return address==k.address && surface==k.surface && seed==k.seed && CMTimeCompare(pts,k.pts)==0;
    }
};

class PlaybackBars {
    std::optional<BarTracker> tracker;
    BarRect full{}, current{};
    FrameKey left, right;
    std::optional<BarDetection> first, last;
    unsigned moving=0;
    PicturePair result{};
public:
    // A discontinuity invalidates frame identities and evidence, not the confirmed bounds.
    void resetPictureTracking() {
        left={}; right={};
        first.reset(); last.reset();
        result={};
        moving=0;
        if (tracker) tracker->cancelPending();
    }

    BarRect sample(Buffer image) {
        left={};
        full=extent(image);
        tracker.emplace(full);
        last=detectBars(image);
        right=FrameKey(image);
        moving=0;
        return current=tracker->pair(last,last,0);
    }

    PicturePair pair(Buffer a, Buffer b, CMTime ta, CMTime tb) {
        FrameKey x(a,ta), y(b,tb);
        if (x==left && y==right && full==extent(a)) return result;
        if (!tracker || full!=extent(a)) {
            left={}; right={};
            full=extent(a);
            current=full;
            tracker.emplace(full);
            moving=0;
        }
        auto visible=[&](auto d) { return d && d->trusted ? current.intersect(d->rect) : current; };
        // A late phase group must not advance or rewind the current evidence.
        if (CMTIME_IS_VALID(left.pts) && CMTimeCompare(ta,left.pts)<0)
            return {current,visible(detectBars(a)),visible(detectBars(b))};
        if (!CMTIME_IS_VALID(right.pts)) right.pts=ta; // preflight sample
        first=x==right ? last : (x==left ? first : detectBars(a));
        last=a==b ? first : (y==right ? last : detectBars(b));
        if (CMTimeCompare(ta,right.pts)!=0) moving=0;
        left=x; right=y;
        bool extending=last && !current.holds(last->rect);
        bool expands=extending || (first && !current.holds(first->rect));
        // An overlay appearing and disappearing yields two differences,
        // but the latest frame has already returned to the old bounds.
        unsigned motion=extending ? movingOutside(a,b,current) : 0;
        current=tracker->pair(first,last,CMTimeGetSeconds(ta),expands && !(motion & moving));
        moving=motion;
        // Mask a newly arrived bar immediately, independently of the one-second
        // session hysteresis. Do not crop dark, untrusted picture detail.
        return result={current,visible(first),visible(last)};
    }
};

inline BarRect supported(BarRect requested, BarRect full, Class configuration) {
    if ([configuration respondsToSelector:@selector(minimumDimensions)]) {
        CMVideoDimensions minimum=[configuration minimumDimensions];
        if (requested.width()<minimum.width || requested.height()<minimum.height) return full;
    }
    return requested;
}

// Copy only the active bytes. For a cropped Apple result, insert it and
// restore the outside in one pass. For VFI the interior is never written.
inline bool compose(Buffer dst, Buffer original, BarRect visible, Buffer middle=nullptr, BarRect active={}) {
    if (!middle && visible==extent(dst)) return true;
    if (middle && (CVPixelBufferGetWidth(middle)!=size_t(active.width()) ||
                   CVPixelBufferGetHeight(middle)!=size_t(active.height()))) return false;
    if (CVPixelBufferGetPixelFormatType(dst)!=CVPixelBufferGetPixelFormatType(original) ||
        extent(dst)!=extent(original)) return false;
    Pixels src(original), out(dst,0);
    std::optional<Pixels> in;
    if (middle) in.emplace(middle);
    if (!src.buffer || !out.buffer || (middle && !in->buffer)) return false;
    int bytes=out.bgra ? 4 : tenBit(CVPixelBufferGetPixelFormatType(dst)) ? 2 : 1;
    for (int p=0;p<(out.bgra ? 1:2);++p) {
        int width=extent(dst).right*bytes, height=extent(dst).bottom>>p;
        // Keep only complete 2x2 chroma cells inside a scaled picture.
        int l=(p ? (visible.left+1)&~1 : visible.left)*bytes;
        int r=(p ? visible.right&~1 : visible.right)*bytes;
        int top=(visible.top+p)>>p, bottom=visible.bottom>>p;
        auto from=src.base(p), to=out.base(p);
        auto s=src.pitch(p), t=out.pitch(p);
        auto center=middle ? in->base(p)+(l-active.left*bytes) : nullptr;
        auto stride=middle ? in->pitch(p) : 0;
        for (int row=0;row<height;++row) {
            if (row<top || row>=bottom) memcpy(to,from,width);
            else {
                if (l) memcpy(to,from,l);
                if (middle) memcpy(to+l,center+(row-(active.top>>p))*stride,r-l);
                if (r<width) memcpy(to+r,from+r,width-r);
            }
            from+=s; to+=t;
        }
    }
    return true;
}
}
