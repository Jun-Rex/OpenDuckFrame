#import <Foundation/Foundation.h>
#include "SPGameTurnCheck.hpp"
#include "SPGameMotionInput.hpp"
#include <array>
#include <cassert>
#include <chrono>
#include <cstdio>

namespace {
constexpr auto bgra = kCVPixelFormatType_32BGRA;
constexpr auto video = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
constexpr auto full = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;

int noise(unsigned x, unsigned y, unsigned seed) {
    unsigned v = (x*15731u) ^ (y*789221u) ^ (seed*1376312589u);
    v = (v^(v>>15))*0xa24baed5u;
    return (v^(v>>16)) & 63;
}
struct Frame {
    CVPixelBufferRef image = nullptr;
    int width, height;
    OSType format;
    Frame(OSType f, int w=320, int h=192) : width(w), height(h), format(f) {
        assert(!CVPixelBufferCreate(nullptr,w,h,f,(__bridge CFDictionaryRef)@{
            (id)kCVPixelBufferIOSurfacePropertiesKey:@{}
        },&image));
    }
    ~Frame() { CVPixelBufferRelease(image); }
    void paint(int dx, int dy, int seed, int exposure=0, int pattern=0) {
        assert(!CVPixelBufferLockBaseAddress(image,0));
        const bool rgb = format == bgra;
        auto p=static_cast<uint8_t *>(rgb ? CVPixelBufferGetBaseAddress(image) : CVPixelBufferGetBaseAddressOfPlane(image,0));
        const auto stride=rgb ? CVPixelBufferGetBytesPerRow(image) : CVPixelBufferGetBytesPerRowOfPlane(image,0);
        for(int y=0; y<height; ++y) for(int x=0; x<width; ++x) {
            int u=x-dx+64, v=y-dy+64;
            if (pattern==3) {
                // Four depth bands with slightly different velocities.
                u-=x>=width/2 ? dx/2 : 0;
                v-=y>=height/2 ? dx/2 : 0;
            }
            if (pattern==4) u=(u+64)%16;
            if (pattern==5 && (x<width/2 || y<height/2)) { u=x+64; v=y+64; }
            int lum=32 + noise(u/3,v/3,seed) + noise(u/11,v/11,seed) + noise(u/39,v/39,seed);
            if (pattern==1) lum=100;
            if (pattern==2) lum=32+noise(u,v,seed)*3;
            lum += exposure;
            // Stationary status bar, inset map and crosshair.
            if (y < height/6 || (x < width/5 && y < height/3)) lum = 80 + noise(x,y,123);
            if (std::abs(x-width/2)<2 || std::abs(y-height/2)<2) lum=220;
            if (rgb) {
                auto q=p+y*stride+x*4;
                q[0]=32; q[1]=lum; q[2]=120; q[3]=255;
            } else p[y*stride+x]=lum;
        }
        CVPixelBufferUnlockBaseAddress(image,0);
    }
};

void checkParallax(OSType format) {
    Frame a(format, 640, 384), b(format, 640, 384), c(format, 640, 384);
    auto check=[&] { return sp::gameParallaxReversal(a.image,b.image,c.image); };
    for (int d: {-16,-8,8,16}) {
        a.paint(-d,0,9,0,3); b.paint(0,0,9,0,3);
        c.paint(-d,0,9,0,3); assert(check());
        c.paint(d,0,9,0,3); assert(!check());
        c.paint(0,0,9,0,3); assert(!check());
        c.paint(-d,0,91,0,3); assert(!check());
    }
    // Flat picture, equally plausible motion on a repeating pattern,
    // and a turn confined to one quadrant supply no scene-wide evidence.
    for (int pattern : {1,4,5}) {
        a.paint(-8,0,3,0,pattern); b.paint(0,0,3,0,pattern); c.paint(-8,0,3,0,pattern);
        assert(!check());
    }
    Frame small(format,80,80);
    assert(!sp::gameParallaxReversal(nullptr,b.image,c.image));
    assert(!sp::gameParallaxReversal(small.image,b.image,c.image));
    assert(!sp::gameParallaxReversal(c.image,b.image,c.image));
}

struct Pan { int x, y; };
constexpr Pan pans[]={{3,0},{0,4},{-8,0},{12,-4},{0,-16},{24,8},{-32,16},{17,-13}};
void check(OSType f) {
    Frame a(f), b(f);
    int detected=0, stops=0, held=0, falsePositive=0, unknown=0;
    for (int seed=1; seed<=4; ++seed) for (auto pan : pans) {
        const int dx=pan.x,dy=pan.y;
        const int pattern = seed%2 ? 0 : 2;
        a.paint(0,0,seed,0,pattern);
        auto veto=[&](int x, int y) {
            b.paint(x,y,seed,seed%2 ? 10 : -8,pattern);
            return sp::gameTurnContradicted(a.image,b.image,dx,dy);
        };
        for (auto turn : {Pan{-dy,dx}, Pan{dy,-dx}, Pan{-dx,-dy}})
            detected += veto(turn.x,turn.y);
        stops += veto(0,0);
        for (double k : {.25,.5,1.,1.25,1.5,2.}) {
            falsePositive += veto(std::lround(k*dx),std::lround(k*dy));
            ++held;
        }
        b.paint(0,0,seed+100,0,pattern);
        unknown += sp::gameTurnContradicted(a.image,b.image,dx,dy);
    }
    int oblique=0;
    for (int i : {4,8,12,16,20,24,28,32}) {
        a.paint(0,0,i,0,2);
        for (int sign : {-1,1}) for (int tilt : {-1,1}) {
            b.paint(tilt*i/4,sign*i,i,10,2);
            oblique += sp::gameTurnContradicted(a.image,b.image,i,0);
        }
    }
    printf("oblique %d/32\n",oblique);
    assert(oblique==32);
    printf("format %08x turns %d/96 stops %d/32 false positives %d/%d cuts %d/32\n",
           unsigned(f),detected,stops,falsePositive,held,unknown);
    assert(detected==96 && stops==32 && !falsePositive && !unknown);
    a.paint(0,0,7,0,1);
    b.paint(0,0,7,16,1);
    assert(!sp::gameTurnContradicted(a.image,b.image,10,0));
}

#if defined(__aarch64__)
void checkMotionInput(int w, int h, OSType format, CFStringRef location) {
    Frame src(format,3*w/2,3*h/2), out(format,w,h);
    if (location) CVBufferSetAttachment(src.image,kCVImageBufferChromaLocationTopFieldKey,location,
                                       kCVAttachmentMode_ShouldPropagate);
    auto byte=[](int x,int y,int p){ return int((noise(x,y,9+p)*7+x+193*y)&255); };
    assert(!CVPixelBufferLockBaseAddress(src.image,0));
    for (int p : {0,1}) {
        auto row=(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(src.image,p);
        for (int y=0;y<(src.height>>p);++y) {
            for (int x=0;x<src.width;++x) row[x]=byte(x,y,p);
            row+=CVPixelBufferGetBytesPerRowOfPlane(src.image,p);
        }
    }
    CVPixelBufferUnlockBaseAddress(src.image,0);
    assert(sp::gameFit::resize(src.image,out.image));
    auto tag=CVBufferCopyAttachment(out.image,kCVImageBufferChromaLocationTopFieldKey,nullptr);
    assert(location ? tag && CFEqual(tag,location) : !tag);
    if (tag) CFRelease(tag);
    auto filter=[](int v,int limit,int offset,auto value) {
        const int sign=v%2 ? -1 : 1;
        const int center=v/2*3+(v%2)*2;
        const int weights[]={-1,2+offset*sign,10,6-offset*sign,-1};
        int sum=8;
        for(int i=0;i<5;++i) sum+=weights[i]*value(std::clamp(center+(i-2)*sign,0,limit-1));
        return std::clamp(sum>>4,0,255);
    };
    assert(!CVPixelBufferLockBaseAddress(out.image,kCVPixelBufferLock_ReadOnly));
    for (int p : {0,1}) {
        auto row=(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(out.image,p);
        for (int y=0;y<(h>>p);++y) {
            for (int x=0;x<w;++x) {
                const int left=p && location && CFEqual(location,kCVImageBufferChromaLocation_Left);
                const int expected=filter(x>>p,src.width>>p,left,[&](int u) {
                    return filter(y,src.height>>p,0,[&](int v){ return byte((u<<p)+(x&p),v,p); });
                });
                assert(row[x]==expected);
            }
            row+=CVPixelBufferGetBytesPerRowOfPlane(out.image,p);
        }
    }
    CVPixelBufferUnlockBaseAddress(out.image,kCVPixelBufferLock_ReadOnly);
}

void motionInputTests() {
    for (auto format:{full,video}) {
        checkMotionInput(32,12,format,nullptr);
        checkMotionInput(36,20,format,kCVImageBufferChromaLocation_Left);
        checkMotionInput(188,112,format,kCVImageBufferChromaLocation_Center);
        checkMotionInput(412,644,format,kCVImageBufferChromaLocation_Left);
    }
    Frame src(video,96,78),dst(video,64,52),odd(video,60,52),rgb(bgra,96,78),wrong(full,64,52);
    assert(!sp::gameFit::resize(src.image,wrong.image));
    assert(!sp::gameFit::resize(src.image,odd.image));
    assert(!sp::gameFit::resize(rgb.image,dst.image));
    CVBufferSetAttachment(src.image,kCVImageBufferChromaLocationTopFieldKey,
                          kCVImageBufferChromaLocation_TopLeft,kCVAttachmentMode_ShouldPropagate);
    assert(!sp::gameFit::resize(src.image,dst.image));
    CVBufferRemoveAllAttachments(src.image);
    CVBufferSetAttachment(src.image,kCVImageBufferCleanApertureKey,(__bridge CFDictionaryRef)@{
        (id)kCVImageBufferCleanApertureWidthKey:@80,(id)kCVImageBufferCleanApertureHeightKey:@64,
        (id)kCVImageBufferCleanApertureHorizontalOffsetKey:@0,(id)kCVImageBufferCleanApertureVerticalOffsetKey:@0
    },kCVAttachmentMode_ShouldPropagate);
    assert(!sp::gameFit::resize(src.image,dst.image));
    puts("Game motion input matches scalar 3:2 filtering and preserves chroma siting");
}
#endif

void measure(OSType f) {
    Frame a(f,1920,1080), b(f,1920,1080), c(f,1920,1080);
    a.paint(0,0,12); b.paint(12,-4,12); c.paint(4,12,12);
    std::array<double,500> times{};
    for (bool turn : {false,true}) {
        for (auto &us : times) {
            auto start=std::chrono::steady_clock::now();
            bool result=sp::gameTurnContradicted(a.image,turn ? c.image : b.image,12,-4);
            us=std::chrono::duration<double,std::micro>(std::chrono::steady_clock::now()-start).count();
            assert(result == turn);
        }
        std::sort(times.begin(),times.end());
        printf("1080p %08x %s 500 checks median %.2f us P95 %.2f us\n",
               unsigned(f),turn ? "turn" : "steady",times[249],times[474]);
    }
}
}

int main() { @autoreleasepool {
#if defined(__aarch64__)
    motionInputTests();
#endif
    setbuf(stdout,nullptr);
    for (auto f : {bgra,video,full}) { check(f); checkParallax(f); }
    Frame a(bgra), b(bgra), tiny(bgra,64,64), mismatch(bgra,322,192), other(full);
    a.paint(0,0,1); b.paint(-8,0,1);
    assert(!sp::gameTurnContradicted(nullptr,b.image,8,0));
    assert(!sp::gameTurnContradicted(a.image,a.image,8,0));
    assert(!sp::gameTurnContradicted(tiny.image,b.image,8,0));
    assert(!sp::gameTurnContradicted(a.image,mismatch.image,8,0));
    assert(!sp::gameTurnContradicted(a.image,other.image,8,0));
    assert(!sp::gameTurnContradicted(a.image,b.image,1,0));
    assert(!sp::gameTurnContradicted(a.image,b.image,65,0));
    assert(!sp::gameTurnContradicted(a.image,b.image,8,NAN));
    // The extended GPU search must retain the same late-turn veto.
    for (auto format : {bgra, video, full}) {
        Frame wide(format,640,360), otherWide(format,640,360);
        for (auto pan : {Pan{37,-12},Pan{-42,-21},Pan{0,56},Pan{64,32}}) {
            wide.paint(0,0,15);
            otherWide.paint(pan.x,pan.y,15);
            assert(!sp::gameTurnContradicted(wide.image,otherWide.image,pan.x,pan.y));
            for (auto turn : {Pan{-pan.y,pan.x},Pan{-pan.x,-pan.y},Pan{0,0}}) {
                otherWide.paint(turn.x,turn.y,15);
                assert(sp::gameTurnContradicted(wide.image,otherWide.image,pan.x,pan.y));
            }
        }
    }
    measure(bgra); measure(video);
} }
