// Metal implementation of AMD FidelityFX Super Resolution 1 (EASU + RCAS).
// AMD GPUOpen, Copyright (c) 2021 Advanced Micro Devices, Inc.
// See ThirdParty/Licenses/FidelityFX-FSR-MIT.txt for the MIT license.
#include <metal_stdlib>
using namespace metal;

namespace ODFSR {

inline half luma(half3 c) {
    return c.g + .5h * (c.r + c.b);
}

// Estimate the edge normal and how well the directional gradients agree.
inline half3 gradient(half top, half left, half center, half right, half bottom) {
    half2 low(left, top), high(right, bottom);
    half2 span = high - low;
    half2 rise = max(abs(high - center), abs(center - low));
    half2 agreement = saturate(abs(span) / max(rise, 0.00024h));
    return half3(span, dot(agreement, agreement));
}

inline half4 reconstruct(texture2d<half> image, float2 corner, half2 delta) {
    constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::nearest);
    // Twelve taps around the nearest 2 x 2 square, in row order.
    constexpr half2 offset[12] = {
                       {0,-1}, {1,-1},
               {-1,0}, {0, 0}, {1, 0}, {2,0},
               {-1,1}, {0, 1}, {1, 1}, {2,1},
                       {0, 2}, {1, 2}
    };
    half4 taps[12];
    half y[12];
    #pragma clang loop unroll(full)
    for (uint i = 0; i < 12; ++i) {
        taps[i] = image.sample(s, corner + float2(offset[i]));
        y[i] = luma(taps[i].rgb);
    }
    half3 upper = mix(gradient(y[0], y[2], y[3], y[4], y[7]),
                       gradient(y[1], y[3], y[4], y[5], y[8]), delta.x);
    half3 lower = mix(gradient(y[3], y[6], y[7], y[8], y[10]),
                       gradient(y[4], y[7], y[8], y[9], y[11]), delta.x);
    half3 edge = mix(upper, lower, delta.y);
    float2 direction = float2(edge.xy);
    half2 normal = dot(direction, direction) < 1.f / 32768.f ? half2(1, 0) : half2(normalize(direction));
    half2 tangent(-normal.y, normal.x);
    half confidence = .25h * edge.z * edge.z;
    half stretch = 1.h / max(abs(normal.x), abs(normal.y));
    half2 aspect = mix(half2(1), half2(stretch, .5h), confidence);
    half lobe = mix(.5h, .21h, confidence);
    half4 color = 0;
    half total = 0;
    #pragma clang loop unroll(full)
    for (uint i = 0; i < 12; ++i) {
        half2 d = offset[i] - delta;
        half2 aligned = aspect * half2(dot(d, normal), dot(d, tangent));
        half radius = min(dot(aligned, aligned), 1.h / lobe);
        half p = 1.h - .4h * radius;
        half q = 1.h - lobe * radius;
        half weight = q * q * ((25.h * p * p - 9.h) / 16.h);
        color += taps[i] * weight;
        total += weight;
    }
    half4 lo = min(min(taps[3], taps[4]), min(taps[7], taps[8]));
    half4 hi = max(max(taps[3], taps[4]), max(taps[7], taps[8]));
    return clamp(color / total, lo, hi);
}

inline half4 sharpen(half4 c, half3 up, half3 left, half3 right, half3 down, half gain) {
    half3 lo = min(min(up, down), min(left, right));
    half3 hi = max(max(up, down), max(left, right));
    half3 floorLimit = min(lo, c.rgb) / max(hi, 0.00024h);
    half3 ceilingLimit = (1.h - max(hi, c.rgb)) / max(1.h - lo, 0.00024h);
    half3 limit = min(floorLimit, ceilingLimit);
    half lobe = -.25h * gain * min(.75h, min(limit.x, min(limit.y, limit.z)));

    // RCAS noise attenuation reduces sharpening of isolated specks.
    half center = luma(c.rgb);
    half4 y(luma(up), luma(left), luma(right), luma(down));
    half range = max(center, max(max(y.x, y.y), max(y.z, y.w))) -
                  min(center, min(min(y.x, y.y), min(y.z, y.w)));
    half noise = abs(dot(y, half4(.25h)) - center) / max(range, 0.00024h);
    lobe *= 1.h - .5h * saturate(noise);
    return half4((c.rgb + lobe * (up + down + left + right)) / (1.h + 4.h * lobe), c.a);
}

} // namespace ODFSR

// 16 x 16 tiles, with a one-pixel halo. Keep the EASU result on-chip
// so RCAS needs no second full-resolution texture or extra GPU pass.
kernel void spScaleFSR1(texture2d<half> source [[texture(0)]],
                        texture2d<half, access::write> out [[texture(1)]],
                        uint2 pixel [[thread_position_in_grid]],
                        uint2 local [[thread_position_in_threadgroup]]) {
    threadgroup half4 tile[18 * 18];
    uint2 size(out.get_width(), out.get_height());
    float2 ratio = float2(source.get_width(), source.get_height()) / float2(size);
    int2 origin = int2(pixel - local) - 1;
    for (uint i = local.y * 16 + local.x; i < 18 * 18; i += 16 * 16) {
        int2 p = clamp(origin + int2(i % 18, i / 18), int2(0), int2(size) - 1);
        float2 position = (float2(p) + .5f) * ratio - .5f;
        tile[i] = ODFSR::reconstruct(source, floor(position) + .5f, half2(fract(position)));
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (any(pixel >= size)) return;
    uint center = (local.y + 1) * 18 + local.x + 1;
    // Fixed, moderate gain leaves room for the user's picture effects.
    out.write(ODFSR::sharpen(tile[center], tile[center - 18].rgb,
              tile[center - 1].rgb, tile[center + 1].rgb,
              tile[center + 18].rgb, .75h), pixel);
}
