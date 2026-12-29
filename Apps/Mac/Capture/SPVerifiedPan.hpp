#pragma once

#include <algorithm>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <vector>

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

    // Step in quarter samples: 3/8 and 5/8 of a four-pixel move
    // need half-pixel luma and quarter-pixel chroma. Bound the cubic
    // result by the central pair, so a hard edge cannot gain a halo.
    bool render(uint8_t *dst, size_t stride, Point step, std::vector<uint8_t> &scratch) const {
        auto inside = [](int v, int d) { return v>=std::min(0,4*d) && v<=std::max(0,4*d); };
        const size_t bytes=size_t(width)*a.bytes;
        if (!inside(step.x,move.x) || !inside(step.y,move.y) || stride<bytes) return false;
        const Point k{step.x/4, step.y/4};
        const int part=std::abs(step.x%4)+std::abs(step.y%4);
        if (!part) {
            if (!motion(dst,stride,k)) return false;
        } else {
            auto sign=[](int d) { return (d>0)-(d<0); };
            Point unit{sign(step.x),sign(step.y)};
            const size_t plane=bytes*height;
            const bool chroma=a.bytes==2;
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
                    for (size_t x=0;x<bytes;++x)
                        row[x]=uint8_t(((4-part)*first[x]+part*second[x]+2)/4);
                    continue;
                }
                if (part!=2) return false;
                const auto prev=p+std::clamp(y+unit.y,0,height-1)*pitch;
                const auto next=q+std::clamp(y-unit.y,0,height-1)*bytes;
                const int dx=unit.x*a.bytes;
                const size_t edge=std::abs(dx);
                auto blend=[&](size_t x,int l,int r) {
                    int a=first[x], b=second[x];
                    int v=(9*(a+b)-l-r+8)/16;
                    row[x]=uint8_t(std::clamp(v,std::min(a,b),std::max(a,b)));
                };
                for (size_t x=0;x<edge;++x) blend(x,first[x],second[x]);
                for (size_t x=edge;x<bytes-edge;++x) blend(x,prev[x+dx],next[x-dx]);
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
