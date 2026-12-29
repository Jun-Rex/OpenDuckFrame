#include <metal_stdlib>
using namespace metal;

// Inputs are captured BGRA8, with the same transfer function on output.
// Coordinates refer to texel centers, including at fractional enlargement.
inline float2 spScaleUV(texture2d<half, access::write> out, uint2 pixel) {
    return (float2(pixel) + 0.5f) / float2(out.get_width(), out.get_height());
}

kernel void spScaleInteger(texture2d<half, access::read> src [[texture(0)]],
                           texture2d<half, access::write> dst [[texture(1)]],
                           constant uint &factor [[buffer(0)]],
                           uint2 pixel [[thread_position_in_grid]]) {
    // The encoder admits only an exact, uniform integer ratio.
    uint2 point = factor == 2 ? pixel >> 1u : pixel / factor;
    dst.write(src.read(point), pixel);
}

kernel void spScaleBilinear(texture2d<half, access::sample> src [[texture(0)]],
                            texture2d<half, access::write> dst [[texture(1)]],
                            uint2 pixel [[thread_position_in_grid]]) {
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    dst.write(src.sample(s, spScaleUV(dst, pixel)), pixel);
}

inline half spScaleTone(half4 color) {
    return dot(color.rgb, half3(0.2126h, 0.7152h, 0.0722h));
}

kernel void spScaleEdgeAdaptive(texture2d<half, access::sample> src [[texture(0)]],
                                texture2d<half, access::write> dst [[texture(1)]],
                                uint2 pixel [[thread_position_in_grid]]) {
    constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::nearest);
    float2 position = spScaleUV(dst, pixel) * float2(src.get_width(), src.get_height()) - 0.5f;
    float2 corner = floor(position) + 0.5f;
    half2 f = half2(fract(position));
    half4 a = src.sample(s, corner);
    half4 b = src.sample(s, corner, int2(1, 0));
    half4 c = src.sample(s, corner, int2(0, 1));
    half4 d = src.sample(s, corner, int2(1, 1));
    half4 base = mix(mix(a,b,f.x),mix(c,d,f.x),f.y);
    half A = spScaleTone(a), B = spScaleTone(b), C = spScaleTone(c), D = spScaleTone(d);
    // Compare five parallel pairs along each diagonal. The neighboring
    // pairs keep a single noisy texel from choosing the direction alone.
    half down = 2.0h*abs(A-D)
        + abs(B-spScaleTone(src.sample(s,corner,int2(0,-1))))
        + abs(B-spScaleTone(src.sample(s,corner,int2(2,1))))
        + abs(C-spScaleTone(src.sample(s,corner,int2(-1,0))))
        + abs(C-spScaleTone(src.sample(s,corner,int2(1,2))));
    half up = 2.0h*abs(B-C)
        + abs(A-spScaleTone(src.sample(s,corner,int2(-1,1))))
        + abs(A-spScaleTone(src.sample(s,corner,int2(1,-1))))
        + abs(D-spScaleTone(src.sample(s,corner,int2(0,2))))
        + abs(D-spScaleTone(src.sample(s,corner,int2(2,0))));
    // Shift the bilinear weights toward the smoother diagonal, bounded
    // by the smaller opposite weight. This keeps every coefficient >= 0,
    // preserves gradients, and cannot introduce ringing beyond the inputs.
    half direction = (up-down) / (up+down+0.06h);
    half amount = direction > 0 ? min(f.x*(1-f.y), f.y*(1-f.x)) : min(f.x*f.y, (1-f.x)*(1-f.y));
    dst.write(base + (a+d-b-c)*(amount*direction), pixel);
}

// Separable Catmull-Rom over four samples. Negative outer lobes recover
// detail, but a hard transition can push the result past either plateau.
inline half4 spCubicWeights(half f) {
    half g = 1.0h - f;
    return half4(-0.5h*f*g*g, 1.0h + f*f*(1.5h*f - 2.5h),
                 1.0h + g*g*(1.5h*g - 2.5h), -0.5h*g*f*f);
}

kernel void spScaleCatmullRom(texture2d<half, access::sample> src [[texture(0)]],
                              texture2d<half, access::write> dst [[texture(1)]],
                              uint2 pixel [[thread_position_in_grid]]) {
    constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::nearest);
    float2 position = spScaleUV(dst, pixel) * float2(src.get_width(), src.get_height()) - 0.5f;
    float2 first = floor(position) - 0.5f;
    half4 wx = spCubicWeights(half(fract(position.x)));
    half4 wy = spCubicWeights(half(fract(position.y)));
    half4 color = 0.0h, lo = 1.0h, hi = 0.0h;
    #pragma unroll
    for (int row = 0; row < 4; ++row) {
        float2 at = first + float2(0, row);
        half4 a = src.sample(s, at);
        half4 b = src.sample(s, at, int2(1,0));
        half4 c = src.sample(s, at, int2(2,0));
        half4 d = src.sample(s, at, int2(3,0));
        color += wy[row] * (a*wx.x + b*wx.y + c*wx.z + d*wx.w);
        if (row == 1 || row == 2) {
            lo = min(lo, min(b,c));
            hi = max(hi, max(b,c));
        }
    }
    // Keep each channel inside its immediate 2x2 neighborhood.
    dst.write(clamp(color, lo, hi), pixel);
}
