#pragma once

#include "SPFileMotionRefinement.hpp"
#include "SPFileOutputPool.hpp"

// The source pixel pitch is unchanged. Only the strictly identical outer
// strips are omitted. Never interpolate independent tiles or crop out the
// space a moving object crosses between the two observations.
namespace SPFileRegion {
using SPFileMotion::Rect;

struct Lock {
    CVPixelBufferRef buffer;
    CVPixelBufferLockFlags flags;
    uint8_t *data[2];
    size_t stride[2];
    Lock(CVPixelBufferRef b, CVPixelBufferLockFlags f) : buffer(b), flags(f) {
        if (CVPixelBufferLockBaseAddress(b,f)!=kCVReturnSuccess) { buffer=NULL; return; }
        for (int p=0;p<2;p++) {
            data[p]=(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(b,p);
            stride[p]=CVPixelBufferGetBytesPerRowOfPlane(b,p);
        }
    }
    ~Lock() { if (buffer) CVPixelBufferUnlockBaseAddress(buffer,flags); }
    Lock(const Lock &) = delete;
    bool valid() const { return buffer && data[0] && data[1]; }
    SPFileMotion::Frame frame() const {
        return {{data[0],stride[0]}, {data[1],stride[1]}};
    }
};

// Include the same one-tile halo used to restore the unchanged perimeter.
inline Rect bounds(const Lock &a, const Lock &b, int width, int height) {
    constexpr int tile=32;
    int left=width, right=0, top=height, bottom=0;
    auto differs=[&](int x,int y){
        int bytes=std::min(tile,width-x), end=std::min(y+tile,height);
        for (int p=0;p<2;p++) {
            for (int r=y>>p;r<(end>>p);r++) {
                if (memcmp(a.data[p]+r*a.stride[p]+x,b.data[p]+r*b.stride[p]+x,bytes)) return true;
            }
        }
        return false;
    };
    for (int y=0;y<height;y+=tile) for (int x=0;x<width;x+=tile) {
        // A tile whose entire halo is already covered can't grow the box.
        if (x-tile>=left && x+2*tile<=right && y+2*tile<=bottom && y-tile>=top) continue;
        if (!differs(x,y)) continue;
        left=std::min(left,std::max(0,x-tile));
        right=std::max(right,std::min(width,x+2*tile));
        top=std::min(top,std::max(0,y-tile));
        bottom=std::max(bottom,std::min(height,y+2*tile));
        if (!left && !top && right==width && bottom==height) return {0,0,width,height};
    }
    return {left,top,right,bottom};
}

// The motion bounds already include at least one tile of context. Fit
// inside the one cached session. Origin changes never cause a model load.
inline Rect fit(Rect active, int w, int h, int windowW, int windowH) {
    if (active.left >= active.right || active.top >= active.bottom) return {};
    auto dimension=[](int n, int cap) { return std::min(cap,std::max(320, (n+63)&~63)); };
    const auto [l,t,r,b]=active;
    const int width=windowW ? windowW : dimension(r-l,w);
    const int height=windowH ? windowH : dimension(b-t,h);
    if (width < r-l || height < b-t || width > w || height > h ||
        2LL*width*height > int64_t(w)*h) return {};
    const int x=std::clamp((l+r-width)/2,0,w-width)&~1;
    const int y=std::clamp((t+b-height)/2,0,h-height)&~1;
    return {x,y,x+width,y+height};
}

inline CVPixelBufferRef extract(CVPixelBufferRef source, Rect box, SPFileOutputPool &pool) {
    auto result=pool.create(source,box.width(),box.height());
    if (!result) return nullptr;
    {
        Lock src(source,kCVPixelBufferLock_ReadOnly), dst(result,0);
        if (src.valid() && dst.valid()) {
            for (int p=0;p<2;p++) for (int y=0;y<(box.height()>>p);y++) {
                memcpy(dst.data[p]+y*dst.stride[p],
                       src.data[p]+(y+(box.top>>p))*src.stride[p]+box.left,box.width());
            }
            return result;
        }
    }
    CVPixelBufferRelease(result);
    return nullptr;
}

inline CVPixelBufferRef expand(CVPixelBufferRef source, CVPixelBufferRef inferred,
                               Rect box, SPFileOutputPool &pool) {
    if (!inferred || CVPixelBufferGetPixelFormatType(source)!=CVPixelBufferGetPixelFormatType(inferred) ||
        CVPixelBufferGetWidth(inferred)!=size_t(box.width()) || CVPixelBufferGetHeight(inferred)!=size_t(box.height()))
        return nullptr;
    const int w=int(CVPixelBufferGetWidth(source)), h=int(CVPixelBufferGetHeight(source));
    auto result=pool.create(source,w,h);
    if (!result) return nullptr;
    {
        Lock src(source,kCVPixelBufferLock_ReadOnly), roi(inferred,kCVPixelBufferLock_ReadOnly), dst(result,0);
        if (src.valid() && roi.valid() && dst.valid()) {
            for (int p=0;p<2;p++) for (int y=0;y<(h>>p);y++) {
                auto *out = dst.data[p]+y*dst.stride[p];
                auto *in = src.data[p]+y*src.stride[p];
                if (y < (box.top>>p) || y >= (box.bottom>>p)) memcpy(out,in,w);
                else {
                    memcpy(out,in,box.left);
                    memcpy(out+box.left,roi.data[p]+(y-(box.top>>p))*roi.stride[p],box.width());
                    memcpy(out+box.right,in+box.right,w-box.right);
                }
            }
            SPFileOutputPool::copyImageTags(source,result);
            return result;
        }
    }
    CVPixelBufferRelease(result);
    return nullptr;
}
}
