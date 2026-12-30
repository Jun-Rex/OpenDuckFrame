#pragma once

#include <CoreVideo/CoreVideo.h>
#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>

namespace sp {

// A turn with parallax can leave no single reliable pan vector. Look up
// the same patches of B in the two *real* neighbors already in memory.
// During a reversal both matches lie on the same side of B. A moving
// object or an ambiguous repeating pattern alone must not veto a frame.
inline bool gameParallaxReversal(CVPixelBufferRef a, CVPixelBufferRef b, CVPixelBufferRef c) {
    if (!a || !b || !c || a==b || b==c || a==c) return false;
    const auto fmt=CVPixelBufferGetPixelFormatType(b);
    const bool rgb=fmt==kCVPixelFormatType_32BGRA;
    if (!rgb && fmt!=kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange &&
        fmt!=kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) return false;
    const int width=(int)CVPixelBufferGetWidth(b), height=(int)CVPixelBufferGetHeight(b);
    if (width<160 || height<160) return false;
    struct Plane {
        CVPixelBufferRef frame=nullptr;
        const uint8_t *pixels=nullptr;
        size_t stride=0;
        ~Plane() { if (frame) CVPixelBufferUnlockBaseAddress(frame,kCVPixelBufferLock_ReadOnly); }
    } planes[3];
    auto read=[&](Plane &plane, CVPixelBufferRef frame) {
        if (CVPixelBufferGetPixelFormatType(frame)!=fmt || (int)CVPixelBufferGetWidth(frame)!=width ||
            (int)CVPixelBufferGetHeight(frame)!=height ||
            CVPixelBufferLockBaseAddress(frame,kCVPixelBufferLock_ReadOnly)!=kCVReturnSuccess) return false;
        plane.frame=frame;
        plane.pixels=(const uint8_t *)(rgb ? CVPixelBufferGetBaseAddress(frame) : CVPixelBufferGetBaseAddressOfPlane(frame,0));
        plane.stride=rgb ? CVPixelBufferGetBytesPerRow(frame) : CVPixelBufferGetBytesPerRowOfPlane(frame,0);
        return plane.pixels!=nullptr;
    };
    if (!read(planes[0],a) || !read(planes[1],b) || !read(planes[2],c)) return false;
    auto luma=[&](const Plane &plane,int x,int y) {
        const auto p=plane.pixels+y*plane.stride+x*(rgb ? 4 : 1);
        return rgb ? (p[0]*19+p[1]*183+p[2]*54)>>8 : int(*p);
    };

    constexpr int count=36, border=36;
    int turns=0;
    for (int q=0; q<4; ++q) {
        const int left=q&1 ? width/2 : border, right=q&1 ? width-border : width/2;
        const int top=q&2 ? height/2 : border, bottom=q&2 ? height-border : height/2;
        struct Site { int x,y,value; } sites[count];
        // One sample per cell, staggered to avoid sampling a single
        // row or column of a fine grid at every location.
        for (int i=0; i<count; ++i) {
            const int x=left+((i%6)*7+(i*5)%7+1)*(right-left)/43;
            const int y=top+((i/6)*7+(i*3)%7+1)*(bottom-top)/43;
            sites[i]={x,y,luma(planes[1],x,y)};
        }
        struct Motion { int x,y; };
        auto find=[&](const Plane &image) -> Motion {
            auto error=[&](int dx,int dy) {
                int sum=0;
                for (const auto &s:sites)
                    sum+=std::min(34,std::abs(luma(image,s.x+dx,s.y+dy)-s.value));
                return sum;
            };
            const int still=error(0,0);
            if (still<4*count) return {};
            Motion best{};
            int score=still, coarse[17][17];
            for (int j=-8;j<=8;++j) for (int i=-8;i<=8;++i) {
                int e=coarse[j+8][i+8]=error(i*4,j*4);
                if (e<score) { score=e; best={i*4,j*4}; }
            }
            for (int step : {2,1}) {
                const Motion center=best;
                for (int y=center.y-step;y<=center.y+step;y+=step)
                    for (int x=center.x-step;x<=center.x+step;x+=step) {
                        int e=error(x,y);
                        if (e<score) { score=e; best={x,y}; }
                    }
            }
            // Demand real motion, a substantial improvement over still,
            // and a unique direction on the coarse search grid.
            if (best.x*best.x+best.y*best.y<16 || score*4>=3*still || score>=11*count) return {};
            for (int j=-8;j<=8;++j) for (int i=-8;i<=8;++i)
                if (i*best.x+j*best.y<=0 && coarse[j+8][i+8]<=score+count) return {};
            return best;
        };
        const auto u=find(planes[0]);
        if (!u.x && !u.y) continue;
        const auto v=find(planes[2]);
        if (!v.x && !v.y) continue;
        const int dot=u.x*v.x+u.y*v.y;
        const double magnitude=std::sqrt(double(u.x*u.x+u.y*u.y)*(v.x*v.x+v.y*v.y));
        if (dot<-.5*magnitude) return false; // A clear continuation contradicts a reversal.
        const int su=std::max(std::abs(u.x),std::abs(u.y)), sv=std::max(std::abs(v.x),std::abs(v.y));
        if (dot>.5*magnitude && 2*std::max(su,sv)<=5*std::min(su,sv)) ++turns;
    }
    return turns>=3;
}

// A forecast from A-B can still be queued when C arrives. Check the scene
// displacement from B to C against the global pan measured from A to B.
// Borrow the two original captures for this call only. Never wait for C.
inline bool gameTurnContradicted(CVPixelBufferRef previous, CVPixelBufferRef current,
                                 double dx, double dy) {
    const double span = std::max(std::abs(dx), std::abs(dy));
    if (!previous || !current || previous == current || !std::isfinite(dx) || !std::isfinite(dy) ||
        span < 3 || span > 64) return false;
    const auto format = CVPixelBufferGetPixelFormatType(previous);
    const bool bgra = format == kCVPixelFormatType_32BGRA;
    if (!bgra && format != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange &&
        format != kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) return false;
    const size_t w = CVPixelBufferGetWidth(previous), h = CVPixelBufferGetHeight(previous);
    // Only extend the search for a fast pan. Preserve the old sampling
    // density and bounded cost on smaller captures and ordinary turns.
    const int radius = span > 32 ? 64 : 32;
    const size_t minimum = size_t(2 * radius + 32);
    if (w < minimum || h < minimum || w != CVPixelBufferGetWidth(current) ||
        h != CVPixelBufferGetHeight(current) || format != CVPixelBufferGetPixelFormatType(current)) return false;

    auto lock = [](CVPixelBufferRef b) { return CVPixelBufferLockBaseAddress(b, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess; };
    auto unlock = [](CVPixelBufferRef b) { CVPixelBufferUnlockBaseAddress(b, kCVPixelBufferLock_ReadOnly); };
    if (!lock(previous)) return false;
    if (!lock(current)) { unlock(previous); return false; }
    auto base = [=](CVPixelBufferRef b) {
        return static_cast<const uint8_t *>(bgra ? CVPixelBufferGetBaseAddress(b) : CVPixelBufferGetBaseAddressOfPlane(b,0));
    };
    auto stride = [=](CVPixelBufferRef b) -> ptrdiff_t {
        return bgra ? CVPixelBufferGetBytesPerRow(b) : CVPixelBufferGetBytesPerRowOfPlane(b,0);
    };
    auto luma = [=](const uint8_t *p) { return bgra ? (19*p[0]+183*p[1]+54*p[2]) >> 8 : int(*p); };
    const auto a = base(previous), b = base(current);
    const auto s = stride(previous), t = stride(current);
    if (!a || !b) { unlock(current); unlock(previous); return false; }

    constexpr int count = 64;
    const int step = bgra ? 4 : 1;
    int reference[count];
    const uint8_t *samples[count];
    for (int i=0; i<count; ++i) {
        const auto x = (radius + (2*(i%8)+1)*(w-2*radius)/16)*step;
        const auto y = radius + (2*(i/8)+1)*(h-2*radius)/16;
        reference[i] = luma(a + y*s + x);
        samples[i] = b + y*t + x;
    }
    auto support = [&](int x, int y) {
        const auto delta = y*t + x*step;
        // A broadly supported offset can be a moderate exposure shift.
        // Require agreement to within two luma codes on either side.
        int votes[49] = {};
        for (int i=0; i<count; ++i) {
            const unsigned index = luma(samples[i] + delta) - reference[i] + 24;
            if (index < 49) ++votes[index];
        }
        int best = 0, sum = votes[0] + votes[1] + votes[2] + votes[3];
        for (int i=4; i<49; ++i) {
            sum += votes[i];
            best = std::max(best,sum);
            sum -= votes[i-4];
        }
        return best;
    };
    auto contradicted = [&] {
        // A strong match at the old velocity ends the common case.
        int same = support(std::lround(dx), std::lround(dy));
        if (same >= 48) return false;
        const int still = support(0,0);
        int other = still;
        // Speed changes along the old direction are not turns. Check the
        // full range of integer speeds before acting on a competing match.
        for (int speed=1; speed<=radius; ++speed) {
            const int x = std::lround(dx*speed/span), y = std::lround(dy*speed/span);
            same = std::max(same,support(x,y));
            if (same > 54) return false;
            other = std::max({other,support(-x,-y),support(-y,x),support(y,-x)});
        }
        // Require five eighths of the grid and a quarter-grid lead over
        // any plausible pan in the original direction.
        // A near-perfect still (at least 58 of 64) may also match the
        // one-pixel shift inside broad surfaces. Keep a ten-vote margin.
        const int needed = std::max(40,same+16);
        if (other >= needed || (still >= 58 && still >= same+10)) return true;
        // Sample either side of the normal. Normalize after rotation so
        // each dominant-axis displacement is checked exactly once per ray.
        for (double tilt : {-.125,.125,-.25,.25}) {
            const double u=dx+tilt*dy, v=dy-tilt*dx;
            const double maxShift=std::max(std::abs(u),std::abs(v));
            for (int speed=3; speed<=radius; ++speed) {
                const int x = std::lround(u*speed/maxShift);
                const int y = std::lround(v*speed/maxShift);
                if (support(-y,x)>=needed || support(y,-x)>=needed) return true;
            }
        }
        return false;
    };
    const bool result = contradicted();
    unlock(current);
    unlock(previous);
    return result;
}

} // namespace sp
