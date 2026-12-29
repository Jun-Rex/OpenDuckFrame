#import "SPFileMotionGuide.hpp"
#include <cassert>
#include <cstdio>

namespace {
constexpr int w=422, h=258; // partial tiles throughout the pyramid
constexpr OSType video=kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
constexpr OSType full=kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;

int pattern(int x, int y) {
    unsigned cell=(x/6)*39989u+(y/5)*593u;
    cell=(cell^(cell>>7))*0x6c8e9cf5u;
    return 32+int(cell%184);
}

SPOwnedPixelBuffer *picture(SPFileOutputPool &pool, OSType format, int offset, int scale=1) {
    auto b=pool.createRaw(format,w*scale,h*scale);
    assert(b && !CVPixelBufferLockBaseAddress(b,0));
    for (int i=0;i<2;++i) {
        auto base=(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(b,i);
        auto stride=CVPixelBufferGetBytesPerRowOfPlane(b,i);
        for (int y=0;y<((h*scale)>>i);++y) for (int x=0;x<w*scale;++x) {
            base[y*stride+x]=i ? ((x&1) ? 161 : 101) : (offset<0 ? 90 : pattern(x+offset,y));
        }
    }
    CVPixelBufferUnlockBaseAddress(b,0);
    CVBufferSetAttachment(b,kCVImageBufferColorPrimariesKey,kCVImageBufferColorPrimaries_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    return [[SPOwnedPixelBuffer alloc] initWithBufferNoCopy:b];
}

void earlyGame(SPFileMotionGuide &ordinary, SPFileMotionGuide &game, OSType fmt) {
    SPFileOutputPool inputs,outputs;
    auto a=picture(inputs,fmt,0), b=picture(inputs,fmt,16);
    auto wrong=picture(inputs,fmt==video ? full : video,16);
    assert(!ordinary.firstQuarter(a.buffer,b.buffer,outputs));
    assert(!game.firstQuarter(a.buffer,wrong.buffer,outputs));
    auto first=game.firstQuarter(a.buffer,b.buffer,outputs);
    auto mid=picture(inputs,fmt,8);
    auto group=game.render(a.buffer,mid,b.buffer,@[@.5,@.75],outputs);
    assert(first && group.count==2 && group.firstObject==mid);
    auto buffer=first.buffer;
    assert(buffer!=a.buffer && buffer!=b.buffer && CVPixelBufferGetPixelFormatType(buffer)==fmt);
    assert(!CVPixelBufferLockBaseAddress(buffer,kCVPixelBufferLock_ReadOnly));
    auto base=(const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(buffer,0);
    const auto stride=CVPixelBufferGetBytesPerRowOfPlane(buffer,0);
    int total=0,repeat=0;
    for(int y=16;y<h-16;++y) for(int x=20;x<w-20;++x) {
        const int target=pattern(x+4,y);
        total+=abs(base[y*stride+x]-target);
        repeat+=abs(pattern(x,y)-target);
    }
    CVPixelBufferUnlockBaseAddress(buffer,kCVPixelBufferLock_ReadOnly);
    printf("Game first quarter %08x absolute error %d vs hold %d\n",fmt,total,repeat);
    assert(total<repeat/2);
    auto still=game.firstQuarter(a.buffer,a.buffer,outputs);
    assert(still && !CVPixelBufferLockBaseAddress(still.buffer,kCVPixelBufferLock_ReadOnly));
    for(int p=0;p<2;++p) {
        auto row=(const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(still.buffer,p);
        for(int y=0;y<(h>>p);++y) {
            for(int x=0;x<w;++x) assert(row[x]==(p ? ((x&1) ? 161 : 101) : pattern(x,y)));
            row+=CVPixelBufferGetBytesPerRowOfPlane(still.buffer,p);
        }
    }
    CVPixelBufferUnlockBaseAddress(still.buffer,kCVPixelBufferLock_ReadOnly);
}

void fitted(SPFileMotionGuide &guide, OSType format) {
    SPFileOutputPool inputs,outputs;
    auto a=picture(inputs,format,-1,2), b=picture(inputs,format,-1,2);
    auto mid=picture(inputs,format,-1);
    assert(!CVPixelBufferLockBaseAddress(mid.buffer,0));
    auto uv=(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(mid.buffer,1);
    for (int y=0; y<h/2; ++y) {
        for (int x=0; x<w; x+=2) { uv[x]=61; uv[x+1]=201; }
        uv+=CVPixelBufferGetBytesPerRowOfPlane(mid.buffer,1);
    }
    CVPixelBufferUnlockBaseAddress(mid.buffer,0);
    assert(!guide.render(a.buffer,mid,b.buffer,@[@0.5],outputs,SPFileMotionGuide::Midpoint::halfGuide));
    assert(!guide.render(a.buffer,mid,b.buffer,@[@0.25],outputs));
    auto frames=guide.render(a.buffer,mid,b.buffer,@[@0.25,@0.75],outputs,SPFileMotionGuide::Midpoint::halfGuide);
    assert(frames.count==2);
    for (SPOwnedPixelBuffer *frame in frames) {
        auto buffer=frame.buffer;
        assert(CVPixelBufferGetWidth(buffer)==2*w && CVPixelBufferGetHeight(buffer)==2*h);
        assert(CVPixelBufferGetPixelFormatType(buffer)==format);
        assert(!CVPixelBufferLockBaseAddress(buffer,kCVPixelBufferLock_ReadOnly));
        for (int p=0; p<2; ++p) {
            auto line=(const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(buffer,p);
            for (int y=0; y<((2*h)>>p); ++y) {
                for (int x=0; x<2*w; ++x) assert(line[x]==(p ? (x&1 ? 181 : 81) : 90));
                line+=CVPixelBufferGetBytesPerRowOfPlane(buffer,p);
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer,kCVPixelBufferLock_ReadOnly);
    }
}

// Moving edges on both sides of a fixed, fine mid-tone graphic. The
// half-size midpoint loses its one-pixel stripes entirely. A second patch
// is actually crossed by a moving foreground at the middle instant.
void stillDetail(SPFileMotionGuide &guide, OSType format) {
    SPFileOutputPool inputs,outputs;
    auto a=picture(inputs,format,0,2), b=picture(inputs,format,18,2), mid=picture(inputs,format,9);
    auto stripe=[](int x) { return (x&1) ? 156 : 100; };
    for (auto image : {a.buffer,b.buffer,mid.buffer}) {
        const int step=image==mid.buffer ? 2 : 1;
        assert(!CVPixelBufferLockBaseAddress(image,0));
        auto y=(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(image,0);
        const auto pitch=CVPixelBufferGetBytesPerRowOfPlane(image,0);
        for (int j=64;j<384;j+=step) for (int i=160;i<672;i+=step) {
            const bool crossed=i>=432 && i<608 && j>=120 && j<320;
            y[(j/step)*pitch+i/step]=step==2 ? (crossed ? 188 : 128) : stripe(i);
        }
        CVPixelBufferUnlockBaseAddress(image,0);
    }
    auto frames=guide.render(a.buffer,mid,b.buffer,@[@0.4,@0.8],outputs,SPFileMotionGuide::Midpoint::halfGuide);
    assert(frames.count==2);
    for (auto frame : {frames[0].buffer,frames[1].buffer}) {
        assert(!CVPixelBufferLockBaseAddress(frame,kCVPixelBufferLock_ReadOnly));
        auto y=(const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(frame,0);
        const auto pitch=CVPixelBufferGetBytesPerRowOfPlane(frame,0);
        unsigned errors=0;
        for (int j=96;j<352;++j) for (int i=192;i<384;++i) errors+=y[j*pitch+i]!=stripe(i);
        int extra=0;
        for (int j=160;j<288;++j) for (int i=480;i<576;++i) extra+=int(y[j*pitch+i])-stripe(i);
        CVPixelBufferUnlockBaseAddress(frame,kCVPixelBufferLock_ReadOnly);
        fprintf(stderr,"fixed luma mismatches %u of 49152, crossing contrast %d\n",errors,extra/(128*96));
        assert(extra>128*96*12);
        assert(errors==0);
    }
}

void fittedGame(SPFileMotionGuide &guide, OSType format) {
    // 3:2 with horizontal even rounding. A foreground column at the
    // middle instant crosses a background visible at both endpoints.
    using Midpoint=SPFileMotionGuide::Midpoint;
    SPFileOutputPool inputs,outputs;
    auto a=picture(inputs,format,-1), b=picture(inputs,format,-1);
    auto midpoint=[&](int width,int height) {
        auto frame=inputs.createRaw(format,width,height);
        assert(frame && !CVPixelBufferLockBaseAddress(frame,0));
        for (int p=0;p<2;++p) {
            auto row=(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(frame,p);
            for (int y=0;y<(height>>p);++y) {
                for (int x=0;x<width;++x) {
                    bool moving=x>=width/2 && x<width*3/4 && y>=(height>>p)/3 && y<(height>>p)*2/3;
                    row[x]=p ? (x&1 ? 161 : moving ? 141 : 101) : moving ? 170 : 90;
                }
                row+=CVPixelBufferGetBytesPerRowOfPlane(frame,p);
            }
        }
        CVPixelBufferUnlockBaseAddress(frame,0);
        return [[SPOwnedPixelBuffer alloc] initWithBufferNoCopy:frame];
    };
    auto mid=midpoint(282,172);
    assert(!guide.render(a.buffer,mid,b.buffer,@[@.5],outputs));
    assert(!guide.render(a.buffer,midpoint(208,128),b.buffer,@[@.5],outputs,Midpoint::fittedGame));
    auto group=guide.render(a.buffer,mid,b.buffer,@[@.25,@.5,@.75],outputs,Midpoint::fittedGame);
    assert(group.count==3 && group[1]!=mid);
    for (int i=0;i<3;++i) {
        auto output=group[i].buffer;
        assert(CVPixelBufferGetWidth(output)==w && CVPixelBufferGetHeight(output)==h);
        assert(!CVPixelBufferLockBaseAddress(output,kCVPixelBufferLock_ReadOnly));
        for (int p=0;p<2;++p) {
            auto pixel=[&](size_t x,size_t y){
                return int(((const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(output,p))[
                    (y>>p)*CVPixelBufferGetBytesPerRowOfPlane(output,p)+x]);
            };
            const int floor=p ? 101 : 90;
            int center=pixel(260,132);
            fprintf(stderr,"game phase %d plane %d center %d outside %d\n",i,p,center,pixel(352,132));
            assert(abs(center-(floor+(i==1 ? 80 : 40)/(p+1)))<=1);
            assert(pixel(352,132)==floor && pixel(260,194)==floor && pixel(260,62)==floor);
            if (p) assert(pixel(261,132)==161);
        }
        CVPixelBufferUnlockBaseAddress(output,kCVPixelBufferLock_ReadOnly);
    }
}

void run(SPFileMotionGuide &guide, OSType format) {
    SPFileOutputPool inputs,outputs;
    auto a=picture(inputs,format,0), b=picture(inputs,format,16), mid=picture(inputs,format,8);
    auto render=guide.render(a.buffer,mid,b.buffer,@[@0.375,@0.5,@0.75],outputs);
    assert(render.count==3 && render[1]==mid);
    // Reusing the same guide for a new pair must not replace old outputs.
    auto flat=picture(inputs,format,-1);
    auto next=guide.render(flat.buffer,flat,flat.buffer,@[@0.25,@0.625],outputs);
    assert(next.count==2);
    for (int n=0;n<4;++n) {
        auto buffer=n<2 ? render[n*2].buffer : next[n-2].buffer;
        assert(buffer && CVPixelBufferGetWidth(buffer)==w && CVPixelBufferGetHeight(buffer)==h &&
               CVPixelBufferGetPixelFormatType(buffer)==format);
        auto tag=CVBufferCopyAttachment(buffer,kCVImageBufferColorPrimariesKey,nullptr);
        assert(tag && CFEqual(tag,kCVImageBufferColorPrimaries_ITU_R_709_2));
        CFRelease(tag);
        assert(!CVPixelBufferLockBaseAddress(buffer,kCVPixelBufferLock_ReadOnly));
        auto luma=(const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(buffer,0);
        auto stride=CVPixelBufferGetBytesPerRowOfPlane(buffer,0);
        int total=0, repeat=0;
        const int shift=n==0 ? 6 : 12;
        for (int y=0;y<h;++y) for (int x=0;x<w;++x) {
            int value=luma[y*stride+x];
            if (n>=2) assert(value==90);
            if (x<24 || x>=w-24 || y<16 || y>=h-16) continue;
            int expected=pattern(x+shift,y);
            total+=abs(value-expected);
            repeat+=abs(pattern(x+8,y)-expected);
        }
        if (n<2) {
            printf("format %08x shift %d absolute error %d, repeated midpoint %d\n",format,shift,total,repeat);
            assert(total<repeat/2);
        }
        auto uv=(const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(buffer,1);
        auto uvStride=CVPixelBufferGetBytesPerRowOfPlane(buffer,1);
        for (int row=0;row<h/2;++row) for (int x=0;x<w;x+=2)
            assert(uv[row*uvStride+x]==101 && uv[row*uvStride+x+1]==161);
        CVPixelBufferUnlockBaseAddress(buffer,kCVPixelBufferLock_ReadOnly);
    }
    // At 24 -> 120 all four intermediate pictures can share one motion
    // field. None of these timestamps coincides with the midpoint.
    auto dense=guide.render(a.buffer,mid,b.buffer,@[@0.25,@0.375,@0.625,@0.75],outputs);
    assert(dense.count==4);
    const int shifts[]={4,6,10,12};
    for (int i=0;i<4;++i) {
        auto buffer=dense[i].buffer;
        assert(buffer && buffer!=mid.buffer && !CVPixelBufferLockBaseAddress(buffer,kCVPixelBufferLock_ReadOnly));
        auto base=(const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(buffer,0);
        auto stride=CVPixelBufferGetBytesPerRowOfPlane(buffer,0);
        int total=0, repeat=0;
        for (int y=16;y<h-16;++y) for(int x=24;x<w-24;++x) {
            const int expected=pattern(x+shifts[i],y);
            total+=abs(int(base[y*stride+x])-expected);
            repeat+=abs(pattern(x+8,y)-expected);
        }
        CVPixelBufferUnlockBaseAddress(buffer,kCVPixelBufferLock_ReadOnly);
        assert(total<repeat/2);
    }
    // A 24 FPS pair at 60 Hz has display samples at 40% and 80%.
    // VT only accepts eighths, but Metal can render the exact location.
    auto exact=@[@0.4,@0.8];
    auto direct=SPFileMotionGuide::nativePhases(exact,true);
    assert(([direct isEqualToArray:@[@0.375,@0.75]]));
    assert(!SPFileMotionGuide::nativePhases(exact,false));
    assert(SPFileMotionGuide::nativePhases(direct,false)==direct);
    assert(!SPFileMotionGuide::nativePhases(@[@.36,@.37],true));
    assert(!SPFileMotionGuide::nativePhases(@[@.045],true));
    assert(!SPFileMotionGuide::nativePhases(@[@.95],true));
    assert(!SPFileMotionGuide::nativePhases(@[@(NAN)],true));
    auto fast=picture(inputs,format,20);
    auto halfway=picture(inputs,format,10);
    auto precise=guide.render(a.buffer,halfway,fast.buffer,exact,outputs);
    assert(precise.count==2);
    for (int i=0;i<2;++i) {
        auto buffer=precise[i].buffer;
        assert(!CVPixelBufferLockBaseAddress(buffer,kCVPixelBufferLock_ReadOnly));
        auto luma=(const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(buffer,0);
        auto pitch=CVPixelBufferGetBytesPerRowOfPlane(buffer,0);
        int error=0, rounded=0;
        for (int y=18;y<h-18;++y) for(int x=24;x<w-24;++x) {
            const int target=pattern(x+(i?16:8),y);
            error+=abs(int(luma[y*pitch+x])-target);
            rounded+=abs(pattern(x+(i?15:7),y)-target);
        }
        CVPixelBufferUnlockBaseAddress(buffer,kCVPixelBufferLock_ReadOnly);
        assert(error*2<rounded);
    }
    auto other=picture(inputs,format==video ? full : video,8);
    assert(!guide.render(a.buffer,other,b.buffer,@[@0.25],outputs));
}
}

int main(int argc, char **argv) { @autoreleasepool {
    assert(argc==2);
    auto device=MTLCreateSystemDefaultDevice();
    NSError *error=nil;
    NSString *source=[NSString stringWithContentsOfFile:@(argv[1]) encoding:NSUTF8StringEncoding error:&error];
    assert(source);
    auto library=[device newLibraryWithSource:source options:nil error:&error];
    if (!library) { NSLog(@"%@",error); return 1; }
    assert(!SPFileMotionGuide::make(device,nil,w,h) && !SPFileMotionGuide::make(device,library,w-1,h));
    auto guide=SPFileMotionGuide::make(device,library,w,h);
    assert(guide && guide->allocatedBytes()>0);
    run(*guide,video);
    run(*guide,full);
    fittedGame(*guide,video);
    fittedGame(*guide,full);
    auto game=SPFileMotionGuide::make(device,library,w,h,true);
    assert(game);
    for (auto fmt:{video,full}) earlyGame(*guide,*game,fmt);
    auto large=SPFileMotionGuide::make(device,library,2*w,2*h);
    assert(large);
    fitted(*large,video);
    fitted(*large,full);
    stillDetail(*large,video);
    stillDetail(*large,full);
    puts("Motion-guided file interpolation passed");
} }
