#include "SPPictureSession.hpp"
#import "SPPlanarPixelFormat.h"
#include <cassert>
#include <chrono>
#include <cstdio>

using namespace sp::picture;
constexpr int w=1920, h=1080;
constexpr BarRect full{0,0,w,h}, letterbox{0,140,w,940};

static CVPixelBufferRef frame(OSType format, BarRect picture, int value, int w=::w, int h=::h) {
    CVPixelBufferRef b=nullptr;
    assert(!CVPixelBufferCreate(nullptr,w,h,format,nullptr,&b));
    assert(!CVPixelBufferLockBaseAddress(b,0));
    if (format==kCVPixelFormatType_32BGRA) {
        for (int y=0;y<h;y++) {
            auto row=(uint32_t *)((uint8_t *)CVPixelBufferGetBaseAddress(b)+y*CVPixelBufferGetBytesPerRow(b));
            std::fill_n(row,w,0xff000000u);
            if (y>=picture.top && y<picture.bottom)
                std::fill(row+picture.left,row+picture.right,0xff000000u+0x10101u*value);
        }
    } else {
        bool planar=spPixelFormatIsPlanar3(format);
        int black=spPixelFormatIsFullRange(format) ? 0 : 16;
        for (int p=0;p<(planar?3:2);p++) for (int y=0;y<(p?h/2:h);y++) {
            auto row=(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(b,p)+y*CVPixelBufferGetBytesPerRowOfPlane(b,p);
            auto fill=[&](int x,int length,int code) {
                if (spPixelFormatIsTenBit(format)) std::fill_n((uint16_t *)row+x,length,code<<(planar?2:8));
                else memset(row+x,code,length);
            };
            fill(0,planar && p ? w/2:w,p ? 128 : black);
            if (!p && y>=picture.top && y<picture.bottom) fill(picture.left,picture.width(),value);
        }
    }
    CVPixelBufferUnlockBaseAddress(b,0);
    return b;
}

// Verify every byte of both planes, including chroma and the two sides of
// the phase tie. No IOSurface or VT processing is needed for compositing.
static void composition(OSType format) {
    BarRect r{64,140,w-64,h-140};
    auto left=frame(format,full,70), right=frame(format,full,180);
    auto out=frame(format,full,90);
    auto middle=frame(format,{0,0,r.width(),r.height()},90,r.width(),r.height());
    int bytes=format==kCVPixelFormatType_32BGRA ? 4 : tenBit(format) ? 2 : 1;
    if (bytes!=4) {
        for (auto image : {left,right,out,middle}) {
            Pixels p(image,0);
            memset(p.base(1),image==left ? 3 : image==right ? 9 : 17,
                   p.pitch(1)*CVPixelBufferGetHeightOfPlane(image,1));
        }
    }
    // A fitted result cannot be read at an unrelated crop's offsets.
    assert(!compose(out,left,r,right,r));
    for (double phase : {.25,.5,.75}) {
        auto source=phase<=.5 ? left : right;
        assert(compose(out,source,r));
        for (bool insert : {false,true}) {
            if (insert) {
                // Fill the whole destination from the other endpoint first.
                assert(compose(out,source==left ? right:left,{0,0,0,0}));
                assert(compose(out,source,r,middle,r));
            }
            Pixels actual(out), edge(source), center(middle);
            for (int p=0;p<(bytes==4 ? 1:2);++p) {
                for (int y=0;y<(h>>p);++y) {
                    auto dst=actual.base(p)+y*actual.pitch(p);
                    auto src=edge.base(p)+y*edge.pitch(p);
                    if (y<(r.top>>p) || y>=(r.bottom>>p)) assert(!memcmp(dst,src,w*bytes));
                    else {
                        auto row=center.base(p)+(y-(r.top>>p))*center.pitch(p);
                        assert(!memcmp(dst,src,r.left*bytes));
                        assert(!memcmp(dst+r.left*bytes,row,r.width()*bytes));
                        assert(!memcmp(dst+r.right*bytes,src+r.right*bytes,(w-r.right)*bytes));
                    }
                }
            }
        }
    }
    if (bytes!=4) {
        // Scaling may land on odd edges. A 4:2:0 chroma pair straddling
        // the edge belongs entirely to the original.
        assert(compose(out,left,{65,141,w-65,h-141}));
        Pixels check(out);
        assert(check.base(1)[70*check.pitch(1)+100*bytes]==3);
        assert(check.base(1)[71*check.pitch(1)+65*bytes]==3);
        assert(check.base(1)[71*check.pitch(1)+66*bytes]==17);
    }
    for (auto b : {left,right,out,middle}) CVPixelBufferRelease(b);
}

@interface MinimumSize : NSObject
@end
@implementation MinimumSize
+ (CMVideoDimensions)minimumDimensions { return {320,180}; }
@end

int main() {
    @autoreleasepool {
        auto size=fullInferenceSize(full,{420,0,1500,h},CGSizeMake(1080,1080));
        assert(size.width==1920 && size.height==1080);
        size=fullInferenceSize(full,letterbox,CGSizeMake(1280,534));
        assert(size.width==1280 && size.height==721);
        spRegisterPlanarPixelFormats();
        for (bool ten : {false,true}) for (bool wide : {false,true}) {
            auto format=spPlanarPixelFormat(ten,wide);
            auto a=frame(format,letterbox,120), b=frame(format,full,160);
            auto detected=detectBars(a);
            assert(detected && detected->trusted && detected->rect==letterbox);
            assert(movingOutside(a,b,letterbox));
            CVPixelBufferRelease(a);
            CVPixelBufferRelease(b);
        }
        assert(supported({0,0,318,180},full,MinimumSize.class)==full);
        assert(supported({0,0,320,178},full,MinimumSize.class)==full);
        assert(supported(letterbox,full,MinimumSize.class)==letterbox);
        assert((letterbox.scaled(w,h,1280,720)==BarRect{0,94,1280,626}));
        assert((BarRect{140,0,1780,h}.scaled(w,h,1280,720)==BarRect{94,0,1186,720}));
        for (OSType format : {kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                              kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                              kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,kCVPixelFormatType_32BGRA}) {
            composition(format);
            auto a=frame(format,letterbox,120), b=frame(format,letterbox,160);
            auto c=frame(format,full,100), d=frame(format,full,200);
            auto subtitle=frame(format,{480,960,1440,1000},200);
            auto start=std::chrono::steady_clock::now();
            for (int i=0;i<200;++i) {
                auto detection=detectBars(a);
                assert(detection && detection->trusted && detection->rect==letterbox);
            }
            double ms=std::chrono::duration<double,std::milli>(std::chrono::steady_clock::now()-start).count()/200;
            printf("format=%08x detect %.3f ms (mean of 200)\n",format,ms);
            if (!tenBit(format)) assert(ms<=.3);
            PlaybackBars prepared;
            assert(prepared.sample(a)==letterbox);
            assert(prepared.pair(a,b,kCMTimeZero,CMTimeMake(1,24)).session==letterbox);
            // Seeking preserves the confirmed picture, but interrupts motion and pending shrink.
            assert(prepared.pair(b,c,CMTimeMake(1,24),CMTimeMake(2,24)).session==letterbox);
            prepared.resetPictureTracking();
            assert(prepared.pair(c,d,CMTimeMake(2,24),CMTimeMake(3,24)).session==letterbox);
            assert(prepared.pair(d,c,CMTimeMake(3,24),CMTimeMake(4,24)).session==full);
            assert(prepared.pair(a,b,CMTimeMake(5,24),CMTimeMake(6,24)).session==full);
            prepared.resetPictureTracking();
            assert(prepared.pair(a,b,CMTimeMake(48,24),CMTimeMake(49,24)).session==full);
            // Same-size source replacement, no motion outside the old bounds.
            PlaybackBars stationary;
            stationary.sample(a);
            stationary.resetPictureTracking();
            auto still=[&](auto image,int i) {
                return stationary.pair(image,image,CMTimeMake(i,24),CMTimeMake(i+1,24)).session;
            };
            for (int i=0;i<24;++i) assert(still(c,i)==letterbox);
            assert(still(c,24)==full);
            // Static expansion within the same source can also end at a smaller bar.
            BarRect larger{0,80,w,h-80};
            auto wide=frame(format,larger,120);
            stationary.sample(a);
            for (int i=0;i<24;++i) assert(still(wide,i)==letterbox);
            assert(still(wide,24)==larger);
            CVPixelBufferRelease(wide);
            auto controls=frame(format,letterbox,120);
            {
                Pixels pixels(controls,0);
                int bytes=pixels.bgra ? 4 : tenBit(format) ? 2:1;
                for (int y=h-40;y<h-32;++y)
                    memset(pixels.base(0)+y*pixels.pitch(0)+80*bytes,0xff,(w-160)*bytes);
            }
            auto controlBounds=detectBars(controls);
            assert(controlBounds && !controlBounds->trusted);
            stationary.sample(a);
            assert(stationary.pair(a,controls,kCMTimeZero,CMTimeMake(1,24)).session==letterbox);
            for (int i=1;i<=73;++i) assert(still(controls,i)==letterbox);
            CVPixelBufferRelease(controls);
            // An older batch masks its own bars without interrupting the newer shrink.
            stationary.sample(c);
            assert(still(a,30)==full);
            auto tail=stationary.pair(a,c,CMTimeMake(2,24),CMTimeMake(3,24));
            assert(tail.session==full && tail.a==letterbox && tail.b==full);
            assert(still(a,54)==letterbox);
            auto portrait=frame(format,{620,0,1300,h},120);
            assert((detectBars(portrait)->rect==BarRect{620,0,1300,h}));
            CVPixelBufferRelease(portrait);
            PlaybackBars unbarred;
            assert(unbarred.pair(c,d,kCMTimeZero,CMTimeMake(1,24)).visible(.5)==full);
            assert(!movingOutside(a,b,letterbox));
            assert(!movingOutside(a,subtitle,letterbox));
            assert(movingOutside(c,d,letterbox));
            PlaybackBars flash;
            flash.sample(a);
            assert(flash.pair(a,c,kCMTimeZero,CMTimeMake(1,24)).session==letterbox);
            assert(flash.pair(c,b,CMTimeMake(1,24),CMTimeMake(2,24)).session==letterbox);
            PlaybackBars bars;
            auto pair=[&](auto x,auto y,int i) {
                return bars.pair(x,y,CMTimeMake(i,24),CMTimeMake(i+1,24));
            };
            assert(pair(a,b,0).session==letterbox);
            assert(pair(b,c,1).session==letterbox);
            assert(pair(b,c,1).session==letterbox); // split phase group
            assert(pair(c,c,2).session==letterbox); // overlay is stationary
            assert(pair(c,d,3).session==letterbox);
            assert(pair(d,c,4).session==full);
            assert(pair(c,a,5).visible(.5)==full);
            assert(pair(c,a,5).visible(.75)==letterbox);
            int changes=0;
            BarRect last=full;
            for (int i=6;i<36;++i) {
                auto r=pair(i%2 ? b:a,i%2 ? a:b,i);
                assert(r.visible(.5)==letterbox);
                changes+=last!=r.session;
                last=r.session;
            }
            assert(changes==1 && last==letterbox);
            for (auto image : {a,b,c,d,subtitle}) CVPixelBufferRelease(image);
        }
        puts("Playback bars CPU passed");
    }
}
