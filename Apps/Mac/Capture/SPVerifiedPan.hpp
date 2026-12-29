#pragma once

#include <algorithm>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <vector>
#if defined(__ARM_NEON)
#include <arm_neon.h>
#endif

// A scrolling surface with a fixed overlay has two correspondences:
// the screen coordinate and a single translated coordinate. A few
// matching patches propose the displacement, never authorize a frame.
// Verify every overlapping sample, including chroma, before rendering.
namespace sp::pan {
struct Point {
    int x = 0, y = 0;
    Point operator+(Point p) const { return {x+p.x,y+p.y}; }
    Point operator-(Point p) const { return {x-p.x,y-p.y}; }
    bool operator==(Point p) const { return x==p.x && y==p.y; }
};

struct Plane {
    const uint8_t *data;
    size_t stride;
    int bytes;
    const uint8_t *at(Point p) const { return data + p.y*stride + p.x*bytes; }
};

inline bool propose(Plane a, Plane b, int w, int h, Point &move) {
    if (w < 128 || h < 128) return false;
    const int radius = std::min(128, std::min(w,h)/5);
    Point votes[12]{};
    int count=0;
    // Only axial pans have no unseen corners between A and B. Reject
    // ambiguous repeats and let the normal interpolator handle them.
    for (int row=1; row<=3; ++row) for (int col=1; col<=4; ++col) {
        Point p{radius + (w-2*radius-16)*col/5, radius + (h-2*radius-6)*row/4};
        auto match = [&](Point q) {
            for (int y : {0,2,5})
                if (std::memcmp(a.at(p+Point{0,y}), b.at(q+Point{0,y}), 16*a.bytes)) return false;
            return true;
        };
        if (match(p)) continue;
        int matches = 0;
        Point found;
        for (int d=-radius; d<=radius && matches<2; ++d) {
            if (!d) continue;
            for (Point delta : {Point{d,0}, Point{0,d}}) {
                if (match(p+delta)) { ++matches; found=delta; }
            }
        }
        if (matches != 1) continue;
        votes[count++]=found;
    }
    for (int i=0; i<count; ++i) {
        const int agreeing=int(std::count(votes,votes+count,votes[i]));
        if (agreeing>=4 && agreeing*3>=count*2) { move=votes[i]; return true; }
    }
    return false;
}

// Unexplained motion must fit in one contiguous inference window,
// including the path between the two endpoints. No independent tiles.
struct Region {
    int left=0, top=0, right=0, bottom=0;
    int width() const { return right-left; }
    int height() const { return bottom-top; }
    bool add(Point a, Point b, int last, int w, int h) {
        const int l=std::min(a.x,b.x), r=std::max(a.x,b.x)+last+1;
        const int t=std::min(a.y,b.y), bot=std::max(a.y,b.y)+1;
        if (!width()) *this={l,t,r,bot};
        else {
            left=std::min(left,l); right=std::max(right,r);
            top=std::min(top,t); bottom=std::max(bottom,bot);
        }
        return int64_t(width())*height()*3 <= int64_t(w)*h;
    }
    void includeChroma(Region uv) {
        if (uv.width()) {
            if (!width()) *this={uv.left*2,uv.top*2,uv.right*2,uv.bottom*2};
            else {
                left=std::min(left,uv.left*2); top=std::min(top,uv.top*2);
                right=std::max(right,uv.right*2); bottom=std::max(bottom,uv.bottom*2);
            }
        }
    }
};

// The inputs remain read-locked for the lifetime of this plan. The repair
// list contains only the outline of stationary overlays, never image data.
struct Plan {
    Plane a{}, b{};
    Point move{};
    int width=0, height=0;
    struct Edge { Point p; bool fixedA, fixedB; };
    std::vector<Edge> edges;
    bool fixed(Point p) const { return !std::memcmp(a.at(p), b.at(p), a.bytes); }

    // A single equal luma code can occur by chance in the moving world.
    // Only use nearby stationary pixels to break ties between endpoints.
    int support(Point p) const {
        int score=0;
        for (Point d : {Point{-1,0},Point{1,0},Point{0,-1},Point{0,1}}) {
            auto q=p+d;
            for (int i=0; i<12; ++i,q=q+d) {
                if (q.x<0 || q.x>=width || q.y<0 || q.y>=height ||
                    std::memcmp(a.at(p),a.at(q),a.bytes) || !fixed(q)) break;
                ++score;
            }
        }
        return score;
    }

    bool verify(Plane first, Plane second, int w, int h, Point delta, Region *region=nullptr) {
        edges.clear();
        a=first; b=second; width=w; height=h; move=delta;
        if ((move.x==0)==(move.y==0) || std::abs(move.x)>=w || std::abs(move.y)>=h) return false;
        const int left=std::max(0,-move.x), right=w-std::max(0,move.x);
        const size_t limit = std::min(size_t(w)*h/12, size_t(w+h)*8);
        for (int y=std::max(0,-move.y); y<h-std::max(0,move.y); ++y) {
            Point start{left,y};
            if (!std::memcmp(a.at(start),b.at(start+move),(right-left)*a.bytes)) continue;
            for (int x=left; x<right; ++x) {
                Point p{x,y}, q=p+move;
                if (x+16<=right && !std::memcmp(a.at(p),b.at(q),16*a.bytes)) { x+=15; continue; }
                if (!std::memcmp(a.at(p),b.at(q),a.bytes)) continue;
                bool overA=fixed(p), overB=fixed(q);
                if (region && !overA && !overB) {
                    const int extra=std::min(15,right-x-1);
                    if (!region->add(p,q,extra,w,h)) return false;
                    x+=extra;
                    continue;
                }
                if (overA && overB) {
                    int left=support(p), right=support(q);
                    if (std::max(left,right)<3) {
                        if (!region || !region->add(p,q,0,w,h)) return false;
                        continue;
                    }
                    overA=left>=right;
                    overB=right>=left;
                }
                if ((!overA && !overB) || edges.size() >= limit) return false;
                edges.push_back({p,overA,overB});
            }
        }
        return true;
    }

    // k is the signed integral shift from A. Copy disoccluded margins
    // from B, and use the unobscured endpoint underneath a fixed overlay.
    bool motion(uint8_t *dst, size_t stride, Point k) const {
        const Point fromB = move-k;
        const int left=std::max(0,k.x), right=width+std::min(0,k.x), n=a.bytes;
        for (int y=0; y<height; ++y) {
            auto row=dst+y*stride;
            if (y-k.y<0 || y-k.y>=height) {
                std::memcpy(row,b.at(Point{0,y}+fromB),width*n);
                continue;
            }
            if (left) std::memcpy(row,b.at(Point{0,y}+fromB),left*n);
            std::memcpy(row+left*n,a.at(Point{left,y}-k),(right-left)*n);
            if (right<width) std::memcpy(row+right*n,b.at(Point{right,y}+fromB),(width-right)*n);
        }
        for (const auto &e : edges) {
            const auto z=e.p+k;
            if (e.fixedA && e.fixedB && !fixed(z)) return false;
            if (e.fixedA) std::memcpy(dst+z.y*stride+z.x*n,b.at(e.p+move),n);
        }
        return true;
    }

    // Signed displacement in thirds (3x), fifths (24 to 60/120), or the
    // existing quarter samples for VT eighths. Bound the cubic by its
    // center pair so a hard edge cannot gain a halo.
    bool render(uint8_t *dst, size_t stride, Point step, std::vector<uint8_t> &scratch, int units=4) const {
        if (units!=3 && units!=4 && units!=5 && !(units==8 && a.bytes==2)) return false;
        auto inside = [units](int v,int d) { return v>=std::min(0,units*d) && v<=std::max(0,units*d); };
        const size_t bytes=size_t(width)*a.bytes;
        if (!inside(step.x,move.x) || !inside(step.y,move.y) || stride<bytes) return false;
        const Point k{step.x/units, step.y/units};
        const int part=std::abs(step.x%units)+std::abs(step.y%units);
        if (!part) {
            if (!motion(dst,stride,k)) return false;
        } else {
            auto sign=[](int d) { return (d>0)-(d<0); };
            Point unit{sign(step.x),sign(step.y)};
            const size_t plane=bytes*height;
            const bool chroma=a.bytes==2;
            // Catmull-Rom coefficients for t = 1/2, 1/4, 1/3, 1/5 and 2/5.
            // Mirror the taps about the midpoint for the other phases.
            struct Taps { int left, first, second, right; };
            const bool half=2*part==units;
            Taps taps = half ? Taps{1,9,9,1} : units==4 ? Taps{9,111,29,3} : units==3 ? Taps{2,21,9,1}
                : std::min(part,units-part)==1 ? Taps{8,114,21,2} : Taps{9,87,53,6};
            if (2*part>units) taps={taps.right,taps.second,taps.first,taps.left};
            // Color uses a linear tap between the two neighboring samples.
            scratch.resize(chroma ? plane : plane*2);
            auto p=chroma ? dst : scratch.data();
            auto q=chroma ? scratch.data() : p+plane;
            const size_t pitch=chroma ? stride : bytes;
            if (!motion(p,pitch,k) || !motion(q,bytes,k+unit)) return false;
            for (int y=0; y<height; ++y) {
                auto row=dst+y*stride;
                const auto first=p+y*pitch, second=q+y*bytes;
                if (chroma) {
                    // In a chroma plane first and row always alias. A half
                    // step can use the hardware's rounded byte average.
                    if (half) {
                        for (size_t x=0;x<bytes;++x)
                            row[x]=uint8_t((int(row[x])+second[x]+1)/2);
                    } else {
                        for (size_t x=0;x<bytes;++x) {
                            int sum=(units-part)*row[x]+part*second[x]+units/2;
                            row[x]=uint8_t(units==3 ? sum/3 : units==5 ? sum/5 : units==8 ? sum/8 : sum/4);
                        }
                    }
                    continue;
                }
                const auto prev=p+std::clamp(y+unit.y,0,height-1)*pitch;
                const auto next=q+std::clamp(y-unit.y,0,height-1)*bytes;
                const int dx=unit.x*a.bytes;
                const size_t edge=std::abs(dx);
                auto blend=[&](size_t x,int l,int r) {
                    int a=first[x], b=second[x];
                    const int sum=taps.first*a+taps.second*b-taps.left*l-taps.right*r;
                    const int v=units==3 ? (sum+13)/27 : units==5 ? (sum+62)/125 : half ? (sum+8)/16 : (sum+64)/128;
                    row[x]=uint8_t(std::clamp(v,std::min(a,b),std::max(a,b)));
                };
                for (size_t x=0;x<edge;++x) blend(x,first[x],second[x]);
                size_t x=edge;
#if defined(__ARM_NEON)
                // Clipping to the center pair also clips to [0,255].
                // Saturating subtraction before rounding is exact even
                // for an undershoot against a black edge.
                for (; x+8<=bytes-edge; x+=8) {
                    auto a=vld1_u8(first+x), b=vld1_u8(second+x);
                    auto l=vld1_u8(prev+x+dx), r=vld1_u8(next+x-dx);
                    uint8x8_t v;
                    if (half) {
                        auto centers=vmulq_n_u16(vaddl_u8(a,b),9);
                        v=vqrshrn_n_u16(vqsubq_u16(centers,vaddl_u8(l,r)),4);
                    } else {
                        auto centers=vmlal_u8(vmull_u8(a,vdup_n_u8(taps.first)),b,vdup_n_u8(taps.second));
                        auto sides=vmlal_u8(vmull_u8(l,vdup_n_u8(taps.left)),r,vdup_n_u8(taps.right));
                        auto sum=vqsubq_u16(centers,sides);
                        if (units==4) {
                            v=vqrshrn_n_u16(sum,7);
                        } else {
                            sum=vaddq_u16(sum,vdupq_n_u16(units==3 ? 13 : 62));
                            // Divide by 27 or 125 using a rounded-up reciprocal.
                            // The largest biased sums are 7663 and 35762. In
                            // both cases sum * (multiplier*d - 2^n) < 2^n,
                            // so truncation is identical to integer division.
                            const uint16_t multiplier=units==3 ? ((1<<19)+26)/27 : ((1<<22)+124)/125;
                            auto hi=vcombine_u16(vshrn_n_u32(vmull_n_u16(vget_low_u16(sum),multiplier),16),
                                                 vshrn_n_u32(vmull_n_u16(vget_high_u16(sum),multiplier),16));
                            v=units==3 ? vqshrn_n_u16(hi,3) : vqshrn_n_u16(hi,6);
                        }
                    }
                    vst1_u8(row+x,vmax_u8(vmin_u8(a,b),vmin_u8(v,vmax_u8(a,b))));
                }
#endif
                for (;x<bytes-edge;++x) blend(x,prev[x+dx],next[x-dx]);
                for (size_t x=bytes-edge;x<bytes;++x) blend(x,first[x],second[x]);
            }
        }
        auto restore = [&](Point p) {
            std::memcpy(dst+p.y*stride+p.x*a.bytes,a.at(p),a.bytes);
        };
        for (auto &e : edges) {
            if (e.fixedA) restore(e.p);
            if (e.fixedB) restore(e.p+move);
        }
        return true;
    }
};
}
