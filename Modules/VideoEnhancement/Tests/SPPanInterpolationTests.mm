#import "SPPanInterpolation.hpp"
#include <cassert>
#include <cstdio>

namespace {
using namespace sp::pan;
using SPFileMotion::Rect;
constexpr int width=960, height=544;
constexpr Rect canvas{0,0,width,height};
enum Motion { background, actor, chromaOnly, separated };

uint8_t sample(int x, int y, int plane, int step, Motion scene) {
    // X is a byte coordinate on both planes. Keep both colors together.
    const int px=plane ? x&~1 : x;
    if (px>=32 && px<224 && y>=32 && y<48) return plane ? (x&1 ? 228 : 22) : 32;
    if (scene!=background && (scene!=chromaOnly || plane)) {
        const int sx=px+step*4;
        const bool foreground=sx>=448 && sx<608 && y>=180 && y<312;
        const bool extra=scene==separated && ((sx<112 && y<140) || (sx>832 && y>392));
        if (foreground || extra) return uint8_t(200+((sx/6+y/8+x%2)&15));
    }
    uint32_t h=uint32_t(x-2*step)*0x9e3779b9u+uint32_t(y)*0x85ebca6bu;
    h=(h^(h>>16))*0xc2b2ae35u;
    return uint8_t(44+((h^(h>>13))%144));
}

// Generate each expected sample from world coordinates, independently
// of the renderer, crop origin, or the previous and current pictures.
CVPixelBufferRef picture(SPFileOutputPool &pool, int step, Motion scene, Rect box=canvas) {
    auto out=pool.createRaw(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,box.width(),box.height());
    assert(out);
    CVBufferSetAttachment(out,kCVImageBufferYCbCrMatrixKey,kCVImageBufferYCbCrMatrix_ITU_R_709_2,
                          kCVAttachmentMode_ShouldNotPropagate);
    SPFileRegion::Lock dst(out,0);
    assert(dst.valid());
    for (int p=0;p<2;++p) for (int y=box.top;y<box.bottom;y+=1<<p) {
        auto row=dst.data[p]+((y-box.top)>>p)*dst.stride[p];
        for (int x=box.left;x<box.right;++x) row[x-box.left]=sample(x,y,p,step,scene);
    }
    return out;
}

void expectPicture(CVPixelBufferRef p, int step, Motion scene, Rect box=canvas) {
    assert(p && CVPixelBufferGetWidth(p)==size_t(box.width()) && CVPixelBufferGetHeight(p)==size_t(box.height()));
    CVAttachmentMode mode;
    CFTypeRef tag=CVBufferCopyAttachment(p,kCVImageBufferYCbCrMatrixKey,&mode);
    assert(tag && CFEqual(tag,kCVImageBufferYCbCrMatrix_ITU_R_709_2) && mode==kCVAttachmentMode_ShouldNotPropagate);
    CFRelease(tag);
    SPFileRegion::Lock src(p,kCVPixelBufferLock_ReadOnly);
    assert(src.valid());
    for (int q=0;q<2;++q) for (int y=box.top;y<box.bottom;y+=1<<q) {
        auto row=src.data[q]+((y-box.top)>>q)*src.stride[q];
        for (int x=box.left;x<box.right;++x) {
            if (row[x-box.left]!=sample(x,y,q,step,scene)) {
                std::fprintf(stderr,"plane %d step %d scene %d x %d y %d expected %d got %d\n",
                             q,step,scene,x,y,sample(x,y,q,step,scene),row[x-box.left]);
                std::abort();
            }
        }
    }
}

void run(Motion scene) {
    SPFileOutputPool inputs,outputs,tiles;
    auto a=picture(inputs,0,scene), b=picture(inputs,4,scene);
    auto phases=@[@0.25,@0.5,@0.75];
    {
        Pair pair(a,b);
        assert(!pair.inspect(@[@0.0]) && !pair.inspect(@[@1.0]) && !pair.inspect(@[@0.3]));
        assert(!pair.render(outputs));
        Window plan{};
        bool exact=pair.inspect(phases,&plan);
        assert(exact==(scene==background));
        if (scene==separated) {
            assert(!plan.box.width() && !pair.render(outputs));
        } else {
            if (!exact) {
                // Until an engine has prepared this exact size the whole
                // batch belongs to the normal interpolator.
                assert(plan.box.width() && !pair.render(outputs));
                Window small{64,64};
                assert(!pair.inspect(phases,&small));
                assert(!pair.inspect(phases));
                plan=Window{plan.box.width(),plan.box.height()};
                assert(pair.inspect(phases,&plan));
                for(int i=0;i<2;++i) {
                    auto crop=pair.crop(i,plan.box,tiles);
                    expectPicture(crop,4*i,scene,plan.box);
                    CVPixelBufferRelease(crop);
                }
            }
            auto batch=pair.render(outputs);
            assert(batch.count==3);
            outputs.clear();
            for (int i=0;i<3;++i) {
                auto frame=batch[i].buffer;
                if (!exact) {
                    auto tile=picture(tiles,i+1,scene,plan.box);
                    assert(!composite(frame,b,plan));
                    assert(composite(frame,tile,plan));
                    CVPixelBufferRelease(tile);
                }
                expectPicture(frame,i+1,scene);
            }
        }
        // The plan owns read locks through its destructor even after
        // both input references are returned to their pool.
        expectPicture(a,0,scene);
        expectPicture(b,4,scene);
        CVPixelBufferRelease(a);
        CVPixelBufferRelease(b);
        inputs.clear();
    }
}
}

// Exercise an unaligned row end, padded destination and every physical
// edge. The fitted interpolation path must preserve the vImage kernel.
static void compareFittedLuma() {
    constexpr size_t w=2050, h=1086;
    SPFileOutputPool pool;
    auto b=pool.createRaw(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,w,h);
    std::vector<uint8_t> pixels(w*h), expected(w*h), scratch;
    assert(b && CVPixelBufferLockBaseAddress(b,0)==kCVReturnSuccess);
    const size_t pitch=CVPixelBufferGetBytesPerRowOfPlane(b,0);
    auto *p=static_cast<uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(b,0));
    uint32_t state=111;
    for (auto &x:pixels) { state=1664525u*state+1013904223u; x=uint8_t(state>>24); }
    for (size_t y=0;y<h;++y) memcpy(p+y*pitch,pixels.data()+y*w,w);
    CVPixelBufferUnlockBaseAddress(b,0);
    vImage_Buffer src{pixels.data(),h,w,w}, dst{expected.data(),h,w,w};
    const int16_t kernel[]={-1,-2,-1,-2,28,-2,-1,-2,-1};
    assert(vImageConvolve_Planar8(&src,&dst,nullptr,0,0,kernel,3,3,16,0,kvImageEdgeExtend)==kvImageNoError);
    assert(sp::restoreLumaDetail(b,w/2,scratch));
    assert(CVPixelBufferLockBaseAddress(b,kCVPixelBufferLock_ReadOnly)==kCVReturnSuccess);
    p=static_cast<uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(b,0));
    for (size_t y=0;y<h;++y) assert(!memcmp(p+y*pitch,expected.data()+y*w,w));
    CVPixelBufferUnlockBaseAddress(b,kCVPixelBufferLock_ReadOnly);
    CVPixelBufferRelease(b);
}

int main() { @autoreleasepool {
    compareFittedLuma();
    auto native=@[@.375,@.625];
    auto exact=thirds(native);
    assert(exact.count==2 && exact[0].doubleValue==1./3 && exact[1].doubleValue==2./3);
    assert(thirds(@[@.625]).firstObject.doubleValue==2./3);
    assert(thirds(@[@.375]).firstObject.doubleValue==1./3);
    auto other=@[@.25,@.625];
    assert(thirds(other)==other);
    {
        SPFileOutputPool input,output;
        auto a=picture(input,0,background), b=picture(input,5,background);
        Pair pair(a,b);
        auto rounded=@[@(16667./41667),@(33333./41667)];
        assert(!pair.inspect(rounded));
        assert(pair.inspect(rounded,nullptr,1./41667));
        auto group=pair.render(output);
        assert(group.count==2);
        expectPicture(group[0].buffer,2,background);
        expectPicture(group[1].buffer,4,background);
        assert(!pair.inspect(@[@(16670./41667)],nullptr,1./41667));
        CVPixelBufferRelease(a);
        CVPixelBufferRelease(b);
    }
    // A six-pixel pan at VT's 3/8 and 5/8 positions travels 2.25
    // and 3.75 pixels. Preserve the HUD and resolve the two UV bytes
    // at 1.125 and 1.875 chroma samples without shifting the clock.
    {
        SPFileOutputPool src, dst;
        auto a=picture(src,0,background), b=picture(src,3,background);
        Pair pair(a,b);
        assert(!pair.inspect(@[@.376,@.625]));
        assert(pair.inspect(native));
        auto frames=pair.render(dst);
        assert(frames.count==2);
        for (int i=0; i<2; ++i) {
            SPFileRegion::Lock p(frames[i].buffer,kCVPixelBufferLock_ReadOnly);
            assert(p.valid());
            for (int c=0;c<2;++c) {
                for (int x=32+c;x<224;x+=2)
                    assert(p.data[1][18*p.stride[1]+x]==sample(x,36,1,0,background));
                for (int x=8+c;x<width-6;x+=2) {
                    const int first=sample(x,120,1,1,background), last=sample(x,120,1,2,background);
                    const int expected=((i?1:7)*first+(i?7:1)*last+4)/8;
                    assert(p.data[1][60*p.stride[1]+x]==expected);
                }
            }
        }
        CVPixelBufferRelease(a);
        CVPixelBufferRelease(b);
    }
    for (auto scene : {background, actor, chromaOnly, separated}) run(scene);
    // A float submitted by the display scheduler must land at precisely
    // the same position as its rational counterpart, including UV and HUD.
    for (int rate:{3,5}) {
        SPFileOutputPool src, dst;
        auto a=picture(src,0,background), b=picture(src,rate*2,background);
        Pair pair(a,b);
        NSMutableArray<NSNumber *> *phases=[NSMutableArray array];
        for (int i=1;i<rate;i++) [phases addObject:@(float(i)/rate)];
        assert(pair.inspect(phases));
        auto frames=pair.render(dst);
        assert(frames.count==phases.count);
        for (int i=1;i<rate;i++) expectPicture(frames[i-1].buffer,2*i,background);
        CVPixelBufferRelease(a);
        CVPixelBufferRelease(b);
    }
    // Full rows and planes of all three outputs must stay independently
    // owned while the renderer processes several phases in parallel.
    {
        constexpr SPFileMotion::Rect wide{0,0,1280,720};
        SPFileOutputPool input, output;
        auto left=picture(input,0,background,wide), right=picture(input,4,background,wide);
        Pair pair(left,right);
        assert(pair.inspect(@[@0.25,@0.5,@0.75]));
        auto frames=pair.render(output);
        assert(frames.count==3);
        CVPixelBufferRelease(left);
        CVPixelBufferRelease(right);
        output.clear();
        for (int i=0;i<3;++i) expectPicture(frames[i].buffer,i+1,background,wide);
    }
    SPFileOutputPool pool;
    auto a=picture(pool,0,background),b=picture(pool,4,background);
    CVBufferSetAttachment(b,kCVImageBufferYCbCrMatrixKey,kCVImageBufferYCbCrMatrix_ITU_R_601_4,kCVAttachmentMode_ShouldPropagate);
    assert(!Pair(a,b).inspect(@[@0.5]));
    CVPixelBufferRelease(a); CVPixelBufferRelease(b);
    std::puts("PASS native pan surfaces, fixed HUD, crop, luma and chroma occlusions, fallback and lifetime");
}}
