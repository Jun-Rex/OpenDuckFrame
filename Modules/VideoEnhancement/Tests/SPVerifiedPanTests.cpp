#include "SPVerifiedPan.hpp"
#include <cstdio>
#include <cstdlib>
#include <cassert>
#include <cmath>

using namespace sp::pan;
namespace {
constexpr int W=319,H=214;
struct Image {
    int n, pitch;
    std::vector<uint8_t> pixels;
    Image(int bytes,int pad): n(bytes),pitch(W*n+pad),pixels(size_t(pitch)*H,0xa5) {}
    Plane view() const { return {pixels.data(),size_t(pitch),n}; }
    uint8_t *pixel(int x,int y) { return pixels.data()+y*pitch+x*n; }
    void draw(Point offset, bool overlay) {
        for (int y=0;y<H;y++) for (int x=0;x<W;x++) {
            bool hud=overlay && ((x>=23 && x<74 && y>=20 && y<38) ||
                ((std::abs(x-151)<2 || std::abs(y-103)<2) && std::abs(x-151)<13 && std::abs(y-103)<13));
            uint32_t v=unsigned(x-offset.x)*0x9e3779b9u+unsigned(y-offset.y)*0x85ebca6bu;
            v=(v^(v>>16))*0xc2b2ae35u; v^=v>>13;
            for (int i=0;i<n;i++) pixel(x,y)[i]=hud ? uint8_t(i+1) : uint8_t(20+((v>>(i*8))%188));
        }
    }
    void assertMatches(const Image &expected) const {
        for (int y=0;y<H;y++) {
            if (std::memcmp(view().at({0,y}),expected.view().at({0,y}),W*n)) {
                for(int x=0;x<W;x++) if (std::memcmp(view().at({x,y}),expected.view().at({x,y}),n)) {
                    std::fprintf(stderr,"mismatch at %d,%d: %d vs %d\n",x,y,*view().at({x,y}),*expected.view().at({x,y}));
                    std::abort();
                }
            }
            for (int i=W*n;i<pitch;i++) assert(pixels[y*pitch+i]==0xa5);
        }
    }
};

void run(int n,Point d,bool hud) {
    Image a(n,3),b(n,17),out(n,9),expected(n,7);
    a.draw({},hud);
    b.draw(d,hud);
    Point shift;
    Plan plan;
    std::vector<uint8_t> scratch;
    assert(propose(a.view(),b.view(),W,H,shift) && shift==d);
    assert(plan.verify(a.view(),b.view(),W,H,d));
    for (int i=1;i<=7;i++) {
        Point step{d.x*i/8,d.y*i/8};
        assert(plan.render(out.pixels.data(),out.pitch,step+step+step+step,scratch));
        expected.draw(step,hud);
        out.assertMatches(expected);
    }
    assert(!plan.render(out.pixels.data(),out.pitch,{10*W,0},scratch));
    // One unexplained pixel, even outside the sampled patch, cancels the batch.
    *b.pixel(94,71)=250;
    assert(!plan.verify(a.view(),b.view(),W,H,d));
    b.draw({3,9},hud);
    assert(!propose(a.view(),b.view(),W,H,shift));
    assert(!propose(a.view(),a.view(),W,H,shift));
}

void halfSample(Point d) {
    Image a(1,4),b(1,7),out(1,2);
    a.draw({},false); b.draw(d,false);
    Plan plan; std::vector<uint8_t> scratch;
    assert(plan.verify(a.view(),b.view(),W,H,d));
    Point unit{d.x/4,d.y/4};
    for (int k : {1,2}) {
        int offset=k*4+2;
        assert(plan.render(out.pixels.data(),out.pitch,{unit.x*offset,unit.y*offset},scratch));
        for(int y=8;y<H-8;++y) for(int x=8;x<W-8;++x) {
            auto code=[&](int n) { return int(*a.pixel(x-unit.x*n,y-unit.y*n)); };
            int u=code(k), v=code(k+1);
            const int expected=std::clamp((9*(u+v)-code(k-1)-code(k+2)+8)/16,std::min(u,v),std::max(u,v));
            assert(*out.pixel(x,y)==expected);
        }
    }
}

// Independent Catmull-Rom oracle. The integer renderer must round to
// the nearest code after constraining the sample to the inner pair.
void rational(Point d, int n, int units) {
    Image a(n,3),b(n,7),out(n,13),expected(n,19);
    a.draw({},false); b.draw(d,false);
    Plan plan; std::vector<uint8_t> scratch;
    assert(plan.verify(a.view(),b.view(),W,H,d));
    const int distance=std::abs(d.x)+std::abs(d.y);
    Point unit{d.x/distance,d.y/distance};
    for (int i=1;i<units;++i) {
        assert(plan.render(out.pixels.data(),out.pitch,{d.x*i,d.y*i},scratch,units));
        const int k=(distance*i)/units;
        const double t=(distance*i)%units/double(units), s=1-t;
        Image left(n,1),right(n,11);
        left.draw({unit.x*k,unit.y*k},false);
        right.draw({unit.x*(k+1),unit.y*(k+1)},false);
        for(int y=0;y<H;++y) for(int x=0;x<W;++x) for(int c=0;c<n;++c) {
            auto side=[&](Image &image,int sign) {
                int u=std::clamp(x+sign*unit.x,0,W-1);
                int v=std::clamp(y+sign*unit.y,0,H-1);
                return double(image.pixel(u,v)[c]);
            };
            double u=side(left,0), v=side(right,0);
            double l=side(left,1), r=side(right,-1);
            if (unit.x && (x==0 || x==W-1)) { l=u; r=v; }
            double sample=n==2 ? s*u+t*v :
                s*s*((1+2*t)*u+.5*t*(v-l))+t*t*((1+2*s)*v+.5*s*(u-r));
            expected.pixel(x,y)[c]=uint8_t(std::round(std::clamp(sample,std::min(u,v),std::max(u,v))));
        }
        out.assertMatches(expected);
    }
}

void chroma(Point d) {
    Image a(2,4),b(2,6),out(2,7),expected(2,9),left(2,3),right(2,11);
    a.draw({},false); b.draw(d,false);
    Plan plan; std::vector<uint8_t> scratch;
    assert(plan.verify(a.view(),b.view(),W,H,d));
    left.draw({d.x/4,d.y/4},false); right.draw({d.x/2,d.y/2},false);
    for(int y=0;y<H;y++) for(int x=0;x<W;x++) for(int c=0;c<2;c++)
        expected.pixel(x,y)[c]=uint8_t((left.pixel(x,y)[c]+right.pixel(x,y)[c]+1)/2);
    assert(plan.render(out.pixels.data(),out.pitch,{d.x*3/2,d.y*3/2},scratch));
    out.assertMatches(expected);
}
}

int main() {
    for(int n:{1,2,4}) for(Point d:{Point{8,0},{0,-8},{-16,0},{0,16}})
        for(bool hud:{false,true}) run(n,d,hud);
    for(Point d:{Point{4,0},{-4,0},{0,4},{0,-4}}) {
        chroma(d); halfSample(d);
        for(int n:{1,2,4}) for(int units:{3,5}) rational(d,n,units);
    }
    for (Point d:{Point{3,0},{-3,0},{0,3},{0,-3}}) {
        rational(d,1,4);
        rational(d,4,4);
        rational(d,2,8);
    }
    std::puts("Verified pans preserve translated pixels, fixed overlays, padding and chroma taps");
}
