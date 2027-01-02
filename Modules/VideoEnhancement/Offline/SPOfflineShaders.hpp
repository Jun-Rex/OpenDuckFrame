#pragma once

static NSString *const offlineShaders = @R"metal(
#include <metal_stdlib>
using namespace metal;

struct Tap { uint index; float weight; };

// Video range as BT.709 and BT.2020 define it, matching VideoToolbox within rounding.
// Chroma covers its 2x2 block both ways, so an unscaled round trip is exact.
// Keep headroom through RGB processing and clamp only the final codes.
struct Conversion { float3 weights, chroma, limits; };

kernel void decode420(texture2d<half, access::write> dst [[texture(0)]],
                      texture2d<float, access::read> y [[texture(1)]],
                      texture2d<float, access::read> uv [[texture(2)]],
                      constant Conversion &m [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {
    float2 c = (round(uv.read(p).rg * (65535.0f / 64)) - 512) / 896;
    float2 rb = 2 * (1 - m.weights.rb) * c.yx;
    float3 delta = float3(rb.x, -dot(rb, m.weights.rb) / m.weights.g, rb.y);
    for (uint j = 0; j < 2; ++j) for (uint i = 0; i < 2; ++i) {
        uint2 q = p * 2 + uint2(i, j);
        float l = (round(y.read(q).r * (65535.0f / 64)) - 64) / 876;
        dst.write(half4(half3(l + delta), 1.0h), q);
    }
}

// What sharpening adds to the luma of one pixel. The result stays within the range of the pixel and its four
// neighbours, so edges get no bright or dark outline.
inline float sharper(texture2d<half, access::read> src, float3 rgb, float amount, uint2 p) {
    const int2 last = int2(src.get_width(), src.get_height()) - 1;
    auto luma = [&](int2 d) { return dot(float3(src.read(uint2(clamp(int2(p) + d, int2(0), last))).rgb), rgb); };
    const float c = luma(int2(0)), n = luma(int2(0, -1)), s = luma(int2(0, 1)), w = luma(int2(-1, 0)), e = luma(int2(1, 0));
    return clamp(c + amount * (c - 0.25f * (n + s + w + e)), min(c, min(min(n, s), min(w, e))), max(c, max(max(n, s), max(w, e)))) - c;
}

kernel void sharpenPicture(texture2d<half, access::read> src [[texture(0)]],
                           texture2d<half, access::write> dst [[texture(1)]],
                           constant float3 &rgb [[buffer(3)]], constant float &amount [[buffer(4)]],
                           uint2 p [[thread_position_in_grid]]) {
    half4 color = src.read(p);
    dst.write(half4(half3(float3(color.rgb) + sharper(src, rgb, amount, p)), color.a), p);
}

kernel void encode420(texture2d<half, access::read> src [[texture(0)]],
                      texture2d<float, access::write> y [[texture(1)]],
                      texture2d<float, access::write> uv [[texture(2)]],
                      constant Conversion &m [[buffer(0)]], constant float &amount [[buffer(1)]],
                      uint2 p [[thread_position_in_grid]]) {
    float3 sum = 0;
    for (uint j = 0; j < 2; ++j) for (uint i = 0; i < 2; ++i) {
        uint2 q = p * 2 + uint2(i, j);
        float3 rgb = float3(src.read(q).rgb);
        sum += rgb;
        float luma = dot(rgb, m.weights * 876) + 64;
        if (amount > 0) luma += 876 * sharper(src, m.weights, amount, q);
        float l = clamp(round(luma), m.limits.x, m.limits.y);
        y.write(float4(l * (64.0f / 65535)), q);
    }
    // Average before quantization. Keep the multiply-add order at half-code ties.
    float3 a = sum * 0.25f;
    float cb = 512 + (a.b - a.g) * 448.0f + (a.g - a.r) * m.chroma.x;
    float cr = fma(a.b, m.chroma.z, fma(a.g, m.chroma.y, fma(a.r, 448.0f, 512.0f)));
    float2 codes = clamp(round(float2(cb, cr)), m.limits.x, m.limits.z);
    uv.write(float4(codes * (64.0f / 65535), 0, 0), p);
}

// A turned picture has x and y swapped in the model's textures, and is upright everywhere else.
kernel void extractLuma(texture2d<half, access::read> src [[texture(0)]],
                        texture2d<half, access::write> dst [[texture(1)]],
                        constant float3 &rgb [[buffer(3)]], constant bool &turned [[buffer(4)]],
                        uint2 p [[thread_position_in_grid]]) {
    half y = half(dot(float3(src.read(p).rgb), rgb));
    dst.write(half4(saturate(y)), turned ? p.yx : p);
}

// The picture plus a quarter of what a 1-2-1 blur of its luma removes.
inline half4 sharpened(texture2d<half, access::read> src, float3 rgb, float amount, uint2 p) {
    int2 last = int2(src.get_width(), src.get_height()) - 1;
    float lost = 0;
    for (int y = -1; y <= 1; ++y) for (int x = -1; x <= 1; ++x)
        lost += (x == 0 && y == 0 ? 0.75f : x == 0 || y == 0 ? -0.125f : -0.0625f) *
            dot(float3(src.read(uint2(clamp(int2(p) + int2(x, y), int2(0), last))).rgb), rgb);
    half4 color = src.read(p);
    return half4(half3(float3(color.rgb) + amount * lost), color.a);
}

kernel void sharpen(texture2d<half, access::read> src [[texture(0)]],
                    texture2d<half, access::write> dst [[texture(1)]],
                    constant float3 &rgb [[buffer(3)]], constant float &amount [[buffer(4)]],
                    uint2 p [[thread_position_in_grid]]) {
    dst.write(sharpened(src, rgb, amount, p), p);
}

kernel void sharpenInset(texture2d<half, access::read> src [[texture(0)]],
                         texture2d<half, access::write> dst [[texture(1)]],
                         texture2d<half, access::read> original [[texture(2)]],
                         constant float3 &rgb [[buffer(3)]], constant float &amount [[buffer(4)]],
                         constant uint2 &origin [[buffer(5)]], uint2 p [[thread_position_in_grid]]) {
    uint2 q = p - origin;
    if (q.x < src.get_width() && q.y < src.get_height())
        dst.write(sharpened(src, rgb, amount, q), p);
    else
        dst.write(original.read(p), p);
}

kernel void clampLuma(texture2d<half, access::read_write> y [[texture(0)]],
                      uint2 p [[thread_position_in_grid]]) {
    y.write(saturate(y.read(p)), p);
}

kernel void lumaRows(texture2d<half, access::read> src [[texture(0)]],
                     device float *rows [[buffer(0)]], const device Tap *axis [[buffer(1)]],
                     constant uint2 &shape [[buffer(2)]], constant bool &turned [[buffer(4)]],
                     uint2 p [[thread_position_in_grid]]) {
    const device Tap *t = axis + p.x * shape.y;
    float sum = 0;
    for (uint k = 0; k < shape.y; ++k)
        sum += t[k].weight * float(src.read(turned ? uint2(p.y, t[k].index) : uint2(t[k].index, p.y)).r);
    rows[p.y * shape.x + p.x] = sum;
}

kernel void compose(texture2d<half, access::read_write> dst [[texture(0)]],
                    const device float *rows [[buffer(0)]], const device Tap *axis [[buffer(1)]],
                    constant uint2 &shape [[buffer(2)]], constant float3 &rgb [[buffer(3)]],
                    uint2 p [[thread_position_in_grid]]) {
    const device Tap *t = axis + p.y * shape.y;
    float sum = 0;
    for (uint k = 0; k < shape.y; ++k) sum += t[k].weight * rows[t[k].index * shape.x + p.x];
    half4 color = dst.read(p);
    float3 c = float3(color.rgb);
    float lift = float(half(sum)) - dot(c, rgb);
    dst.write(half4(half3(c + lift), color.a), p);
}

kernel void colorRows(texture2d<half, access::read> src [[texture(0)]],
                      device float4 *rows [[buffer(0)]], const device Tap *axis [[buffer(1)]],
                      constant uint2 &shape [[buffer(2)]], uint2 p [[thread_position_in_grid]]) {
    const device Tap *t = axis + p.x * shape.y;
    float4 sum = 0;
    for (uint k = 0; k < shape.y; ++k) sum += t[k].weight * float4(src.read(uint2(t[k].index, p.y)));
    rows[p.y * shape.x + p.x] = sum;
}

inline half4 column(const device float4 *rows, const device Tap *axis, uint2 shape, uint2 p) {
    const device Tap *t = axis + p.y * shape.y;
    float4 sum = 0;
    for (uint k = 0; k < shape.y; ++k) sum += t[k].weight * rows[t[k].index * shape.x + p.x];
    return half4(sum);
}

kernel void resizeColor(texture2d<half, access::write> dst [[texture(0)]],
                        const device float4 *rows [[buffer(0)]], const device Tap *axis [[buffer(1)]],
                        constant uint2 &shape [[buffer(2)]], constant uint &first [[buffer(4)]],
                        uint2 p [[thread_position_in_grid]]) {
    dst.write(column(rows, axis, shape, p), p + uint2(first, 0));
}

kernel void residual(texture2d<half, access::write> small [[texture(0)]],
                     texture2d<half, access::read> src [[texture(1)]],
                     const device float4 *rows [[buffer(0)]], const device Tap *axis [[buffer(1)]],
                     constant uint2 &shape [[buffer(2)]], uint2 p [[thread_position_in_grid]]) {
    float4 d = float4(src.read(p) - column(rows, axis, shape, p));
    float4 clean = copysign(max(abs(d) - 2.0f/255.0f, float4(0)), d);
    small.write(half4(clean), p);
}

kernel void restore(texture2d<half, access::read_write> dst [[texture(0)]],
                    const device float4 *rows [[buffer(0)]], const device Tap *axis [[buffer(1)]],
                    constant uint2 &shape [[buffer(2)]], uint2 p [[thread_position_in_grid]]) {
    dst.write(dst.read(p) + column(rows, axis, shape, p), p);
}
)metal";
