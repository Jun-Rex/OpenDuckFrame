#pragma once
#import "SPFRCEngine.h"
#include "SPFileMotionRegion.hpp"
#include "SPInterpolationDetail.hpp"
#include "SPVerifiedPan.hpp"

namespace sp::pan {
class LockedPixels {
    CVPixelBufferRef buffer;
    CVPixelBufferLockFlags flags;
public:
    LockedPixels(CVPixelBufferRef b, CVPixelBufferLockFlags access) : buffer(nullptr), flags(access) {
        if (CVPixelBufferLockBaseAddress(b,access)==kCVReturnSuccess) buffer=CVPixelBufferRetain(b);
    }
    ~LockedPixels() {
        if (buffer) {
            CVPixelBufferUnlockBaseAddress(buffer,flags);
            CVPixelBufferRelease(buffer);
        }
    }
    LockedPixels(const LockedPixels &)=delete;
    LockedPixels &operator=(const LockedPixels &)=delete;
    Plane plane(int i) const {
        if (!buffer) return {};
        if (!CVPixelBufferIsPlanar(buffer))
            return {(uint8_t *)CVPixelBufferGetBaseAddress(buffer),CVPixelBufferGetBytesPerRow(buffer),4};
        return {(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(buffer,i),
                CVPixelBufferGetBytesPerRowOfPlane(buffer,i),i+1};
    }
};

inline bool matchingColor(CVPixelBufferRef a, CVPixelBufferRef b) {
    for (auto key : {kCVImageBufferColorPrimariesKey,kCVImageBufferTransferFunctionKey,kCVImageBufferYCbCrMatrixKey}) {
        CFTypeRef x=CVBufferCopyAttachment(a,key,nullptr), y=CVBufferCopyAttachment(b,key,nullptr);
        const bool same=x==y || (x && y && CFEqual(x,y));
        if (x) CFRelease(x);
        if (y) CFRelease(y);
        if (!same) return false;
    }
    return true;
}

// A single native-resolution session can follow a small region of
// independent motion. Leave context for its motion search on all sides.
struct Window {
    int preparedW=0, preparedH=0;
    SPFileMotion::Rect box{}, active{};
    bool fit(Region r, int w, int h) {
        active={r.left&~1, r.top&~1, (r.right+1)&~1, (r.bottom+1)&~1};
        constexpr int halo=32;
        auto area=SPFileMotion::Rect{std::max(0,active.left-halo),std::max(0,active.top-halo),
            std::min(w,active.right+halo),std::min(h,active.bottom+halo)};
        box=SPFileRegion::fit(area,w,h,preparedW,preparedH);
        return preparedW && preparedH && box.width() && box.height();
    }
};

// For small regions, a GPU round trip per phase can cost more than the
// interpolation. Compute the static mask once per pair and use the same
// native NV12 detail kernel as file playback. If a mixed tile could contain
// outlined text, leave the whole repair to the regular Metal classifier.
class LocalDetail {
    std::vector<Point> still;
    std::vector<uint8_t> scratch;
    static constexpr int n=16;
public:
    bool prepare(CVPixelBufferRef a, CVPixelBufferRef b) {
        const int w=int(CVPixelBufferGetWidth(a)), h=int(CVPixelBufferGetHeight(a));
        if ((w%n) || (h%n) || int64_t(w)*h>1024*1024) return false;
        SPFileRegion::Lock u(a,kCVPixelBufferLock_ReadOnly), v(b,kCVPixelBufferLock_ReadOnly);
        if (!u.valid() || !v.valid()) return false;
        for (int y=0;y<h;y+=n) for (int x=0;x<w;x+=n) {
            auto changed=vdupq_n_u8(0), low=vdupq_n_u8(255), high=vdupq_n_u8(0);
            for (int p=0;p<2;p++) for (int r=y>>p;r<((y+n)>>p);r++) {
                auto prev=vld1q_u8(u.data[p]+r*u.stride[p]+x);
                auto next=vld1q_u8(v.data[p]+r*v.stride[p]+x);
                changed=vorrq_u8(changed,veorq_u8(prev,next));
                if (!p) {
                    low=vminq_u8(low,vmaxq_u8(prev,next));
                    high=vmaxq_u8(high,vminq_u8(prev,next));
                }
            }
            if (!vmaxvq_u8(changed)) still.push_back({x,y});
            else if (vminvq_u8(low)<=25 && vmaxvq_u8(high)>=230) return false;
        }
        return true;
    }
    bool apply(CVPixelBufferRef generated, CVPixelBufferRef current) {
        if (!sp::restoreLumaDetail(generated,int(CVPixelBufferGetWidth(generated)),scratch)) return false;
        if (still.empty()) return true;
        SPFileRegion::Lock src(current,kCVPixelBufferLock_ReadOnly), dst(generated,0);
        if (!src.valid() || !dst.valid()) return false;
        for (auto [x,y]:still) for (int p=0;p<2;p++) for (int i=y>>p;i<((y+n)>>p);i++)
            std::memcpy(dst.data[p]+i*dst.stride[p]+x,src.data[p]+i*src.stride[p]+x,n);
        return true;
    }
};

// Only blend inside the verified background margin. The changing region
// gets the full native interpolation, never a mix with a held picture.
inline bool composite(CVPixelBufferRef full, CVPixelBufferRef tile, Window window) {
    const auto &box=window.box;
    if (!full || !tile || CVPixelBufferGetPixelFormatType(tile)!=CVPixelBufferGetPixelFormatType(full) ||
        CVPixelBufferGetWidth(tile)!=size_t(box.width()) || CVPixelBufferGetHeight(tile)!=size_t(box.height()) ||
        box.left<0 || box.top<0 || size_t(box.right)>CVPixelBufferGetWidth(full) ||
        size_t(box.bottom)>CVPixelBufferGetHeight(full)) return false;
    SPFileRegion::Lock src(tile,kCVPixelBufferLock_ReadOnly), out(full,0);
    if (!src.valid() || !out.valid()) return false;
    const auto &active=window.active;
    const int l=std::max(box.left,active.left-24), r=std::min(box.right,active.right+24);
    for (int p=0;p<2;p++) {
        const int step=1<<p;
        for (int y=std::max(box.top,active.top-24); y<std::min(box.bottom,active.bottom+24); y+=step) {
            auto dst=out.data[p]+(y>>p)*out.stride[p];
            const auto input=src.data[p]+((y-box.top)>>p)*src.stride[p];
            const int dy=std::max(active.top-y,y-active.bottom+step);
            const int innerL=std::max(l,active.left-8), innerR=std::min(r,active.right+8);
            const int alpha=std::clamp(24-dy,0,16);
            if (alpha==16) {
                std::memcpy(dst+innerL,input+innerL-box.left,innerR-innerL);
            } else {
                for (int x=innerL;x<innerR;++x)
                    dst[x]=uint8_t((alpha*input[x-box.left]+(16-alpha)*dst[x]+8)/16);
            }
            auto blend=[&](int x, int d) {
                const int weight=std::clamp(24-std::max(d,dy),0,16);
                for (int c=0;c<step;++c)
                    dst[x+c]=uint8_t((weight*input[x-box.left+c]+(16-weight)*dst[x+c]+8)/16);
            };
            for (int x=l;x<innerL;x+=step) blend(x,active.left-x);
            for (int x=innerR;x<r;x+=step) blend(x,x-active.right+step);
        }
    }
    return true;
}

// Called only for a known integer 3x plan. A changing refresh-rate grid
// can share the same rounded VT positions without representing thirds.
inline NSArray<NSNumber *> *thirds(NSArray<NSNumber *> *native) {
    if (native.count==2 && [native[0] isEqual:@.375] && [native[1] isEqual:@.625])
        return @[@(1./3),@(2./3)];
    if (native.count==1) {
        if ([native[0] isEqual:@.625]) return @[@(2./3)];
        if ([native[0] isEqual:@.375]) return @[@(1./3)];
    }
    return native;
}

// Keep the entire batch transactional. An unsupported subpixel step,
// an occlusion we cannot reconstruct, or a pool miss returns the
// *original* pair to the existing engine with its deadlines intact.
class Pair {
    CVPixelBufferRef a,b;
    LockedPixels x,y;
    Plan luma,chroma;
    struct Shift { Point luma, chroma; int units; };
    Shift shifts[4]{};
    int count=0;
    const OSType format;
    const int w,h;
    const bool planar;
public:
    Pair(CVPixelBufferRef previous, CVPixelBufferRef current)
      : a(previous), b(current), x(a,kCVPixelBufferLock_ReadOnly), y(b,kCVPixelBufferLock_ReadOnly),
        format(CVPixelBufferGetPixelFormatType(a)), w(int(CVPixelBufferGetWidth(a))), h(int(CVPixelBufferGetHeight(a))),
        planar(format==kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
               format==kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) {}

    bool inspect(NSArray<NSNumber *> *phases, Window *window=nullptr, double clockError=0) {
        count=0;
        if ((!planar && format!=kCVPixelFormatType_32BGRA) || (planar && ((w|h)&1)) ||
            CVPixelBufferGetPixelFormatType(b)!=format || CVPixelBufferGetWidth(b)!=size_t(w) ||
            CVPixelBufferGetHeight(b)!=size_t(h) || !phases.count || phases.count>4) return false;
        Point delta;
        auto u=x.plane(0), v=y.plane(0);
        if (!u.data || !v.data || !propose(u,v,w,h,delta) ||
            (planar && ((delta.x|delta.y)&1)) || !matchingColor(a,b)) return false;
        int index=0;
        for (NSNumber *value in phases) {
            const double phase=value.doubleValue;
            if (!(phase>0 && phase<1)) return false;
            // Recognize the scheduler's rational instants after their
            // conversion to float. Never round a free-running phase to
            // one of these positions or mix two clocks in the same tile.
            Shift offset{};
            for (int units:{3,5}) {
                int k=int(phase*units+.5);
                if (k<1 || k>=units) continue;
                if (float(k)/units!=float(phase) && std::abs(phase-double(k)/units)>clockError) continue;
                Point y{delta.x*k,delta.y*k};
                offset={y,{y.x/2,y.y/2},units};
                break;
            }
            if (!offset.units) {
                // A VT eighth can land on a quarter of a luma pixel.
                // The same displacement is an eighth on the UV plane.
                Point k{int(4*delta.x*phase),int(4*delta.y*phase)};
                if (4*delta.x*phase!=k.x || 4*delta.y*phase!=k.y) return false;
                offset={k,k,4};
            }
            shifts[index++]=offset;
        }
        Region active{}, uvDamage{};
        const bool local=window && format==kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
        if (!luma.verify(u,v,w,h,delta,local ? &active : nullptr)) return false;
        if (planar) {
            auto c=x.plane(1), d=y.plane(1);
            if (!c.data || !d.data || !chroma.verify(c,d,w/2,h/2,{delta.x/2,delta.y/2},
                                                    local ? &uvDamage : nullptr)) return false;
            active.includeChroma(uvDamage);
        }
        if (active.width() && (!window || !window->fit(active,w,h))) return false;
        count=index;
        return true;
    }

    CVPixelBufferRef crop(bool current, SPFileMotion::Rect box, SPFileOutputPool &pool) const {
        if (!count || !planar || !box.width()) return nullptr;
        auto out=pool.create(current ? b : a,box.width(),box.height());
        if (!out) return nullptr;
        {
            SPFileRegion::Lock dst(out,0);
            if (dst.valid()) {
                for (int p=0;p<2;p++) {
                    auto plane=(current ? y : x).plane(p);
                    for (int r=0;r<(box.height()>>p);r++) {
                        auto row=plane.data+(r+(box.top>>p))*plane.stride;
                        std::memcpy(dst.data[p]+r*dst.stride[p],row+box.left,box.width());
                    }
                }
                return out;
            }
        }
        CVPixelBufferRelease(out);
        return nullptr;
    }

    NSArray<SPOwnedPixelBuffer *> *render(SPFileOutputPool &pool) const {
        if (!count) return nil;
        NSMutableArray<SPOwnedPixelBuffer *> *frames=[NSMutableArray arrayWithCapacity:count];
        for (int i=0; i<count; ++i) {
            auto out=pool.createRaw(format,w,h);
            if (!out) return nil;
            [frames addObject:[[SPOwnedPixelBuffer alloc] initWithBufferNoCopy:out]];
            SPFileOutputPool::copyImageTags(b,out);
        }
        // Outputs are disjoint. Only immutable endpoints and the verified
        // motion plan are shared while rendering each phase.
        auto paint=[&](int i, std::vector<uint8_t> &scratch) {
            auto out=frames[i].buffer;
            LockedPixels locked(out,0);
            auto dst=locked.plane(0);
            auto shift=shifts[i];
            if (!dst.data || !luma.render((uint8_t *)dst.data,dst.stride,shift.luma,scratch,shift.units)) return false;
            if (planar) {
                auto uv=locked.plane(1);
                const int units=shift.units==4 ? 8 : shift.units;
                if (!uv.data || !chroma.render((uint8_t *)uv.data,uv.stride,shift.chroma,scratch,units)) return false;
                // A moving background can momentarily have the same Y
                // code as a colored overlay. Its chroma boundary still
                // identifies the fixed edge. Restore only identical Y.
                for (const auto &e:chroma.edges) {
                    Point p=e.p+e.p, step=chroma.move+chroma.move;
                    for (int r=0;r<2;++r) for (int c=0;c<2;++c) {
                        const auto a=p+Point{c,r}, b=a+step;
                        const bool left=chroma.fixed(e.p) && luma.fixed(a);
                        const bool right=chroma.fixed(e.p+chroma.move) && luma.fixed(b);
                        if (!left && !right) continue;
                        const int la=left ? luma.support(a) : -1;
                        const int lb=right ? luma.support(b) : -1;
                        if (la==lb) continue;
                        const auto q=la>lb ? a : b;
                        ((uint8_t *)dst.data)[q.y*dst.stride+q.x]=*luma.b.at(q);
                    }
                }
            }
            return true;
        };
        // Bound scratch per batch. Fractional steps can require two
        // additional luma planes for each concurrently painted picture.
        const size_t pixels=size_t(w)*h;
        if (planar && count>1 && pixels>=(1u<<19) && pixels*count<=(8u<<20)) {
            bool ok[4]={};
            auto done=ok;
            dispatch_apply(count,DISPATCH_APPLY_AUTO,^(size_t i) {
                std::vector<uint8_t> scratch;
                done[i]=paint(int(i),scratch);
            });
            for (int i=0; i<count; ++i) if (!ok[i]) return nil;
        } else {
            std::vector<uint8_t> scratch;
            for (int i=0; i<count; ++i) if (!paint(i,scratch)) return nil;
        }
        return frames;
    }
};
}
