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

int main() { @autoreleasepool {
    for (auto scene : {background, actor, chromaOnly, separated}) run(scene);
    SPFileOutputPool pool;
    auto a=picture(pool,0,background),b=picture(pool,4,background);
    CVBufferSetAttachment(b,kCVImageBufferYCbCrMatrixKey,kCVImageBufferYCbCrMatrix_ITU_R_601_4,kCVAttachmentMode_ShouldPropagate);
    assert(!Pair(a,b).inspect(@[@0.5]));
    CVPixelBufferRelease(a); CVPixelBufferRelease(b);
    std::puts("PASS native pan surfaces, fixed HUD, crop, luma and chroma occlusions, fallback and lifetime");
}}
