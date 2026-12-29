#include <metal_stdlib>
using namespace metal;

// Three samples of one pair, packed as previous Y, VT midpoint Y, current Y.
// Coordinates are in pixels at the current level, including the half-pixel
// offset to texel centers. Clamping also handles odd pyramid dimensions.
namespace SPFileGuide {
constexpr sampler linear(coord::pixel, filter::linear, address::clamp_to_edge);
constexpr sampler nearest(coord::pixel, filter::nearest, address::clamp_to_edge);

struct Match {
    float2 displacement;
    float cost;
};

inline half4 patch(texture2d<half> image, float2 center, float radius, int channel) {
    float2 a(radius, radius), b(radius, -radius);
    return half4(image.sample(linear, center+a)[channel], image.sample(linear, center-a)[channel],
                 image.sample(linear, center+b)[channel], image.sample(linear, center-b)[channel]);
}

// Displacements map a point in the middle picture to either real endpoint.
// Truncate large residuals so a single newly exposed pixel cannot steer a block.
inline float cost(texture2d<half> image, float2 center, float2 motion, half4 middle, float radius) {
    half4 first = patch(image, center-motion, radius, 0);
    half4 second = patch(image, center+motion, radius, 2);
    // A displacement can match two similar edges yet miss the middle
    // picture. Score the common trajectory against the VT observation.
    half4 error = min(abs(first-middle), .15h) + min(abs(second-middle), .15h)
                + min(abs(first-second), .15h) * .22h
                + min(abs(.5h*(first+second)-middle), .15h) * 1.4h;
    return dot(error, half4(1.h / (4.h * 3.62h)));
}

inline void consider(thread Match &best, float2 motion, float error) {
    if (error < best.cost) best = Match{motion, error};
}

inline float2 field(texture2d<half> vectors, float2 p) {
    return float2(vectors.sample(linear, p * .25f).xy);
}

// Approximate the separable cubic using the two center weights in one
// linear lookup. Omit the four small corner products and renormalize.
// In one NV12 chroma cell all four luma samples have the same
// fractional offset. Compute their weights once per trajectory.
struct Cubic {
    float2 origin,center;
    half sideLeft, sideRight, sideUp, sideDown, middleWeight, normalization;
};
inline Cubic makeCubic(float2 p) {
    float2 origin = floor(p-.5f)+.5f;
    float2 t = p-origin, s = 1.f-t;
    float2 left = -.5f*t*s*s, right = -.5f*t*t*s;
    float2 weight = 1.f-left-right;
    float2 center = origin + t*(.5f+t*(2.f-1.5f*t))/weight;
    return Cubic{origin,center,
                 half(left.x*weight.y),half(right.x*weight.y),
                 half(left.y*weight.x),half(right.y*weight.x),
                 half(weight.x*weight.y),half(1.f-(left.x+right.x)*(left.y+right.y))};
}
inline half3 reconstruct(texture2d<half> image, Cubic weights, float2 delta) {
    float2 origin=weights.origin+delta;
    float2 center=weights.center+delta;
    half3 base=image.sample(linear,center).rgb;
    half3 color=base*weights.middleWeight;
    color+=weights.sideLeft*image.sample(linear,float2(origin.x-1,center.y)).rgb;
    color+=weights.sideRight*image.sample(linear,float2(origin.x+2,center.y)).rgb;
    color+=weights.sideUp*image.sample(linear,float2(center.x,origin.y-1)).rgb;
    color+=weights.sideDown*image.sample(linear,float2(center.x,origin.y+2)).rgb;
    return clamp(color/weights.normalization,base-.025h,base+.025h);
}

inline float conflictCost(texture2d<half> image, texture2d<half> vectors, float2 p, float t, float2 m) {
    float2 c = p-t*m;
    return cost(image,c,m,patch(image,c,1.f,1),1.f) + min(distance(field(vectors,c),m)*.002f,.02f);
}

// Invert the midpoint field at the desired instant. Test competing
// trajectories only where motion disagrees, notably at an occlusion.
inline float2 atPhase(texture2d<half> image, texture2d<half> vectors, float2 p, float t) {
    float2 a = field(vectors,p);
    float2 b = field(vectors,p-t*a);
    float2 m = field(vectors,p-t*b);
    if (distance(a,b)<1.5f && distance(b,m)<=.5f) return m;
    // At a boundary the first step can be large. Check convergence
    // again before spending more samples on competing trajectories.
    float2 refine=field(vectors,p-t*m);
    if (distance(b,m)<=.35f && distance(refine,m)<=.25f) return m;
    Match best{m,conflictCost(image,vectors,p,t,m)};
    if (best.cost<=.008f) return m;
    float2 options[4] = {b,a,float2(0),refine};
    for (int i=0;i<4;++i)
        consider(best,options[i],conflictCost(image,vectors,p,t,options[i])+.002f);
    return best.displacement;
}
} // namespace SPFileGuide

kernel void spGuideLuma(texture2d<half> previous [[texture(0)]],
                        texture2d<half> midpoint [[texture(1)]],
                        texture2d<half> current [[texture(2)]],
                        texture2d<half> finer [[texture(3)]],
                        texture2d<half,access::write> output [[texture(4)]],
                        constant uint &level [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {
    if (!level) {
        half y0=previous.read(p).r, y1=current.read(p).r;
        half m;
        if (midpoint.get_width()*2==previous.get_width() &&
            midpoint.get_height()*2==previous.get_height()) {
            // Exactly 2x. Fold a separable [1,2,1]/4 blur on the enlarged
            // grid into four linear lookups on the original VT grid.
            // Each axis has weights 15/16 and 1/16. Bound the detail
            // correction to protect high-contrast edges.
            float2 s=float2(p/2)+.5f;
            float2 dir=float2(p&1u)*2.f-1.f;
            float2 q=s+dir*.25f;
            float2 u=s+dir*(1.f/3.f);
            float2 v=s-dir;
            half b=midpoint.sample(SPFileGuide::linear,q).r;
            half blur=midpoint.sample(SPFileGuide::linear,u).r*(225.h/256.h)
                + (midpoint.sample(SPFileGuide::linear,float2(u.x,v.y)).r
                   + midpoint.sample(SPFileGuide::linear,float2(v.x,u.y)).r)*(15.h/256.h)
                + midpoint.sample(SPFileGuide::linear,v).r*(1.h/256.h);
            m=saturate(b+clamp(2.2h*(b-blur),-.06h,.06h));
        } else if (midpoint.get_width()!=previous.get_width() ||
                   midpoint.get_height()!=previous.get_height()) {
            // A live session fits each axis to even dimensions. Sample
            // at the true texel center on both axes, including odd ratios.
            float2 scale=float2(midpoint.get_width(),midpoint.get_height())/
                         float2(previous.get_width(),previous.get_height());
            auto weights=SPFileGuide::makeCubic((float2(p)+.5f)*scale);
            m=SPFileGuide::reconstruct(midpoint,weights,0).r;
        } else m=midpoint.read(p).r;
        output.write(half4(y0,m,y1,half(y0==y1)),p);
    } else {
        half4 reduced=finer.sample(SPFileGuide::linear, float2(p)*2.f+1.f);
        // At each level a flag survives only if all four children
        // agree. Check the midpoint at 4x4 and coarser resolution:
        // a moving foreground may cross otherwise identical endpoints.
        bool fixed=reduced.a==1.h && (level<2 || abs(reduced.r-reduced.g)<.024h);
        output.write(half4(reduced.rgb,half(fixed)),p);
    }
}

kernel void spGuideSearch(texture2d<half> image [[texture(0)]],
                          texture2d<half> parent [[texture(1)]],
                          texture2d<half,access::write> vectors [[texture(2)]],
                          constant uint &level [[buffer(0)]], uint2 g [[thread_position_in_grid]]) {
    using namespace SPFileGuide;
    // Start at half the width and height of each pyramid level.
    // At source size, refine the existing field on its 4 x 4 grid.
    float2 p = (float2(g)+.5f)*(level ? 2.f : 4.f);
    float radius = level==0 ? 1.5f : 1.15f;
    half4 mid = patch(image,p,radius,1);
    Match best{float2(0),cost(image,p,0,mid,radius)};
    if (best.cost < .0015f) {
        vectors.write(half4(0),g);
        return;
    }
    if (level==4) {
        // Search up to 64 full-size pixels from the middle picture.
        for (int y=-4;y<=4;++y) for (int x=-4;x<=4;++x) {
            float2 m(x,y);
            consider(best,m,cost(image,p,m,mid,radius)+length(m)*.0015f);
        }
    } else {
        float2 u = p*.25f;
        float2 prior = float2(parent.sample(linear,u).xy)*2.f;
        float initial = cost(image,p,prior,mid,radius);
        if (initial<.002f && initial<best.cost*.5f) {
            vectors.write(half4(half2(prior),0,0),g);
            return;
        }
        // At level zero all four lookups would name the same parent.
        if (level>0) {
            for (int y=-1;y<=1;y+=2) for (int x=-1;x<=1;x+=2) {
                float2 m = float2(parent.sample(nearest,u+float2(x,y)*.49f).xy)*2.f;
                consider(best,m,cost(image,p,m,mid,radius)+min(distance(m,prior),4.f)*.002f);
            }
        }
        consider(best,prior,initial);
        for (float step=1.f; step>=.5f; step*=.5f) {
            if (step<1.f && (level>0 || best.cost<=.004f)) break;
            float2 center=best.displacement;
            for (int y=-1;y<=1;++y) for (int x=-1;x<=1;++x) {
                if (!x && !y) continue;
                float2 m = center+float2(x,y)*step;
                consider(best,m,cost(image,p,m,mid,radius)+min(distance(m,prior),4.f)*.002f);
            }
        }
        // At a layer boundary the surrounding blocks can be better
        // candidates than a subpixel refinement of the dominant motion.
        if (level<=1 && best.cost>.004f) {
            constexpr float2 axis[4] = {{-1,0},{1,0},{0,-1},{0,1}};
            float2 initial = best.displacement;
            for (int i=0;i<4;++i) {
                float2 m = float2(parent.sample(nearest,u+axis[i]).xy)*2.f;
                consider(best,m,cost(image,p,m,mid,radius)+.0007f);
            }
            if (distance(initial,best.displacement)>.5f) {
                float2 center = best.displacement;
                for (int i=0;i<4;++i) {
                    float2 m = center+axis[i]*.5f;
                    consider(best,m,cost(image,p,m,mid,radius));
                }
            }
        }
    }
    vectors.write(half4(half2(best.displacement),0,0),g);
}

kernel void spGuidePhase(texture2d<half> image [[texture(0)]],
                         texture2d<half> firstUV [[texture(1)]],
                         texture2d<half> middleUV [[texture(2)]],
                         texture2d<half> lastUV [[texture(3)]],
                         texture2d<half> vectors [[texture(4)]],
                         texture2d<half,access::write> output [[texture(5)]],
                         texture2d<half,access::write> chroma [[texture(6)]],
                         texture2d<half> stability [[texture(7)]],
                         constant float &phase [[buffer(0)]], uint2 g [[thread_position_in_grid]]) {
    using namespace SPFileGuide;
    float2 p = float2(g)*2.f+1.f;
    float2 midScale=.5f*float2(middleUV.get_width(),middleUV.get_height())/
                    float2(firstUV.get_width(),firstUV.get_height());
    float t = 2.f*phase-1.f;
    // The alpha channel of the existing 8x8 level records exactly
    // matching luma. Reuse that texture instead of fading small marks
    // into a fitted midpoint. Chroma has its own midpoint and timing.
    bool fixed=stability.read(g/4).a==1.h;
    float2 motion = fixed ? float2(0) : atPhase(image,vectors,p,t);
    if (all(motion==float2(0))) {
        for (uint y=0;y<2;++y) for (uint x=0;x<2;++x) {
            uint2 at=g*2+uint2(x,y);
            half3 same=image.read(at).rgb;
            half value=fixed ? same.r : mix(same.g,t<0?same.r:same.b,half(abs(t)));
            output.write(half4(value),at);
        }
        half4 end=t<0 ? firstUV.read(g):lastUV.read(g);
        chroma.write(mix(middleUV.sample(linear,p*midScale),end,half(abs(t))),g);
        return;
    }
    float2 center = p-t*motion;
    float2 endpoint = center+copysign(1.f,t)*motion;
    Cubic midWeights=makeCubic(center-.5f),endWeights=makeCubic(endpoint-.5f);
    half weight = half(abs(t));
    // Use real texture only when both endpoints agree after projection.
    // A change in nearby motion is evidence of an edge or disocclusion.
    float2 opposite=center-copysign(1.f,t)*motion;
    float spread=max(distance(motion,field(vectors,center-7.f)),
                     distance(motion,field(vectors,center+7.f)));
    half coherence=half(saturate(1.45f-.78f*spread));
    for (uint y=0;y<2;++y) for (uint x=0;x<2;++x) {
        uint2 at = g*2+uint2(x,y);
        float2 offset = float2(x,y);
        half3 same = image.read(at).rgb;
        half value = same.r;
        if (same.r!=same.b || abs(same.r-same.g)>=.002h) {
            half middle = reconstruct(image,midWeights,offset).g;
            half3 end = reconstruct(image,endWeights,offset);
            half source=t<0 ? end.r : end.b;
            half3 witness=image.sample(linear,opposite-.5f+offset).rgb;
            half other=t<0 ? witness.b : witness.r;
            half residual=abs(source-other);
            half confidence=coherence*saturate(1.h-28.h*residual)*
                            saturate(54.h*(abs(source-middle)-residual));
            if (t==0) source=(source+other)*.5h;
            value=mix(middle,source,weight+.9h*confidence*(1.h-weight));
        }
        output.write(half4(value),at);
    }
    half4 end = t<0 ? firstUV.sample(linear,endpoint*.5f) : lastUV.sample(linear,endpoint*.5f);
    chroma.write(mix(middleUV.sample(linear,center*midScale),end,weight),g);
}
