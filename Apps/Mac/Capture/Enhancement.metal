#include <metal_stdlib>
using namespace metal;

static float spLanczos(float x) {
    const float radius = 3.0;
    if (x == 0.0) return 1.0;
    if (x <= -radius || x >= radius) return 0.0;
    float pix = x * M_PI_F;
    return radius * sin(pix) * sin(pix / radius) / (pix * pix);
}

kernel void spLanczosHorizontal(texture2d<float, access::read> src [[texture(0)]],
                                texture2d<float, access::write> dst [[texture(1)]],
                                uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    float center = ((float)gid.x + 0.5) * (float)src.get_width() / (float)dst.get_width() - 0.5;
    int base = (int)floor(center) - 2;
    float4 acc = float4(0);
    float weight = 0;
    for (int i = 0; i < 6; ++i) {
        int x = clamp(base + i, 0, (int)src.get_width() - 1);
        float w = spLanczos(center - float(base + i));
        acc += src.read(uint2((uint)x, gid.y)) * w;
        weight += w;
    }
    dst.write(weight != 0.0 ? acc / weight : float4(0), gid);
}

kernel void spLanczosVertical(texture2d<float, access::read> src [[texture(0)]],
                              texture2d<float, access::write> dst [[texture(1)]],
                              uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    float center = ((float)gid.y + 0.5) * (float)src.get_height() / (float)dst.get_height() - 0.5;
    int base = (int)floor(center) - 2;
    float4 acc = float4(0);
    float weight = 0;
    for (int i = 0; i < 6; ++i) {
        int y = clamp(base + i, 0, (int)src.get_height() - 1);
        float w = spLanczos(center - float(base + i));
        acc += src.read(uint2(gid.x, (uint)y)) * w;
        weight += w;
    }
    float4 color = weight != 0.0 ? acc / weight : float4(0);
    color.a = 1.0;
    dst.write(clamp(color, 0.0, 1.0), gid);
}

static float3 spAir709Pixel(texture2d<float, access::read> luma,
                          texture2d<float> chroma,
                          uint2 pixel, float2 chromaOffset) {
    constexpr sampler chromaLinear(filter::linear, address::clamp_to_edge);
    float y = (luma.read(pixel).r * 255.0 - 16.0) / 219.0;
    float2 uv = (float2(pixel) + chromaOffset) / float2(luma.get_width(), luma.get_height());
    float2 cbcr = (chroma.sample(chromaLinear, uv).rg * 255.0 - 128.0) / 224.0;
    float3 rgb = float3(y + 1.5748 * cbcr.y,
                       y - 0.1873242729 * cbcr.x - 0.4681242729 * cbcr.y,
                       y + 1.8556 * cbcr.x);
    // The reference first stores a full-resolution BGRA8 conversion. Preserve
    // that saturation and quantization before the six-tap reconstruction.
    return rint(clamp(rgb, 0.0, 1.0) * 255.0) / 255.0;
}

kernel void spAirNV12Lanczos(texture2d<float, access::read> luma [[texture(0)]],
                            texture2d<float> chroma [[texture(1)]],
                            texture2d<float, access::write> dst [[texture(2)]],
                            constant float2 &chromaOffset [[buffer(0)]],
                            uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    float2 center = (float2(gid) + 0.5) * float2(luma.get_width(), luma.get_height()) /
                    float2(dst.get_width(), dst.get_height()) - 0.5;
    int2 base = int2(floor(center)) - 2;
    float xWeights[6], yWeights[6];
    float sumX = 0.0, sumY = 0.0;
    for (int i = 0; i < 6; ++i) {
        xWeights[i] = spLanczos(center.x - float(base.x + i));
        yWeights[i] = spLanczos(center.y - float(base.y + i));
        sumX += xWeights[i]; sumY += yWeights[i];
    }
    float3 vertical = float3(0);
    for (int j = 0; j < 6; ++j) {
        int y = clamp(base.y + j, 0, int(luma.get_height()) - 1);
        float3 horizontal = float3(0);
        for (int i = 0; i < 6; ++i) {
            int x = clamp(base.x + i, 0, int(luma.get_width()) - 1);
            horizontal += spAir709Pixel(luma, chroma, uint2(x, y), chromaOffset) * xWeights[i];
        }
        // Match the existing horizontal pass's RGBA16Float intermediate.
        horizontal = float3(half3(sumX != 0.0 ? horizontal / sumX : float3(0)));
        vertical += horizontal * yWeights[j];
    }
    float3 rgb = sumY != 0.0 ? vertical / sumY : float3(0);
    dst.write(float4(clamp(rgb, 0.0, 1.0), 1.0), gid);
}

struct SPPresentVertex {
    float4 position [[position]];
    float2 uv;
};

vertex SPPresentVertex spPresentVertex(uint vid [[vertex_id]],
                                       constant float4 *quad [[buffer(0)]]) {
    SPPresentVertex out;
    out.position = float4(quad[vid].xy, 0.0, 1.0);
    out.uv = quad[vid].zw;
    return out;
}

// Matching 8-byte value in SPLiveProcessor.mm. Effects are applied to the
// final image in a single pass, never to capture buffers or motion inputs.
struct SPLiveLook {
    ushort mask;       // 1 phosphor, 2 scanlines, 4 grid, 8 nearest
    ushort sharpness;  // 0…1000
    float white;       // max channel value in the layer's extended BT.709 space
};

inline float4 spLiveColor(SPPresentVertex in, texture2d<float> image, float3 rgb,
                          constant SPLiveLook &look) {
    if (look.sharpness) {
        constexpr sampler nearest(filter::nearest, address::clamp_to_edge);
        const float2 step = 1.f / float2(image.get_width(), image.get_height());
        const float3 n = image.sample(nearest, in.uv - float2(0, step.y)).rgb;
        const float3 s = image.sample(nearest, in.uv + float2(0, step.y)).rgb;
        const float3 w = image.sample(nearest, in.uv - float2(step.x, 0)).rgb;
        const float3 e = image.sample(nearest, in.uv + float2(step.x, 0)).rgb;
        const float3 lo = min(rgb, min(min(n, s), min(w, e)));
        const float3 hi = max(rgb, max(max(n, s), max(w, e)));
        // Limit unsharp masking to the local range to avoid bright outlines.
        rgb = clamp(rgb + (rgb - (n+s+w+e)*0.25f) * (look.sharpness * 0.001f), lo, hi);
    }
    if (look.white > 1.f) {
        // A smooth shoulder above diffuse midtones preserves dark detail.
        // Multiplying by one common gain keeps highlight chroma intact.
        float luma = dot(rgb, float3(0.2126f, 0.7152f, 0.0722f));
        rgb *= 1.f + (look.white - 1.f) * smoothstep(0.62f, 1.f, luma);
    }
    // Anchor the mask to display pixels, so camera motion cannot drag it.
    const uint2 p = uint2(in.position.xy);
    if (look.mask & 1) {
        const float2 xy = 2.f * in.uv - 1.f;
        float3 mask = float3(0.89f);
        mask[p.x % 3] = 1.f;
        rgb *= mask * (1.f - 0.12f * dot(xy, xy));
    }
    if ((look.mask & 2) && (p.y & 1)) rgb *= 0.79f;
    if ((look.mask & 4) && ((p.x & 3) == 3 || (p.y & 3) == 3)) rgb *= 0.84f;
    return float4(rgb, 1.f);
}

fragment float4 spPresentFragment(SPPresentVertex in [[stage_in]],
                                  texture2d<float> image [[texture(0)]],
                                  constant SPLiveLook &look [[buffer(0)]]) {
    constexpr sampler linear(filter::linear, address::clamp_to_edge);
    constexpr sampler nearest(filter::nearest, address::clamp_to_edge);
    float3 rgb = (look.mask & 8) ? image.sample(nearest, in.uv).rgb : image.sample(linear, in.uv).rgb;
    return spLiveColor(in, image, rgb, look);
}

fragment float4 spAirPresentLanczos(SPPresentVertex in [[stage_in]],
                                   texture2d<float> image [[texture(0)]],
                                   constant SPLiveLook &look [[buffer(0)]]) {
    float2 center = in.uv * float2(image.get_width(), image.get_height()) - 0.5;
    int2 base = int2(floor(center)) - 2;
    float xWeights[6], yWeights[6];
    float sumX = 0.0, sumY = 0.0;
    for (int i = 0; i < 6; ++i) {
        xWeights[i] = spLanczos(center.x - float(base.x + i));
        yWeights[i] = spLanczos(center.y - float(base.y + i));
        sumX += xWeights[i]; sumY += yWeights[i];
    }
    float3 vertical = float3(0);
    for (int j = 0; j < 6; ++j) {
        int y = clamp(base.y + j, 0, int(image.get_height()) - 1);
        float3 horizontal = float3(0);
        for (int i = 0; i < 6; ++i) {
            int x = clamp(base.x + i, 0, int(image.get_width()) - 1);
            horizontal += image.read(uint2(x, y)).rgb * xWeights[i];
        }
        horizontal = float3(half3(sumX != 0.0 ? horizontal / sumX : float3(0)));
        vertical += horizontal * yWeights[j];
    }
    float3 rgb = sumY != 0.0 ? vertical / sumY : float3(0);
    return spLiveColor(in, image, clamp(rgb, 0.f, 1.f), look);
}

// One 16x16 group. Preserve whole static tiles as before. A stationary
// outlined subtitle can also share a tile with moving scenery. Only
// restore matching strokes, never the whole rectangle behind them.
struct SPTileVote {
    uint4 counts; // changed, stable dark, stable light, changing ink
    float low, high;
    bool reversal;
};

static bool spKeepSource(bool inside, bool changed, bool stable, float a, float b, float middle,
                         uint2 tid, uint simdIndex, uint simdCount, threadgroup SPTileVote *votes,
                         threadgroup uchar *ink, device atomic_uint *counts, thread bool &still) {
    const float dark = 0.10f, light = 0.90f;
    bool black = inside && stable && max(a, b) <= dark;
    bool white = inside && stable && min(a, b) >= light;
    bool unstable = inside && !stable && (min(a, b) <= dark || max(a, b) >= light);
    const uint index = tid.y * 16 + tid.x;
    ink[index] = black ? 1 : white ? 2 : 0;
    uint4 sums = simd_sum(uint4(changed, black, white, unstable));
    float low = simd_min(inside ? middle : 1.0f), high = simd_max(inside ? middle : 0.0f);
    // An edge crossing from dark to light or back can be a moving
    // high-contrast pattern. Matching endpoints alone are ambiguous.
    bool reversal = simd_any(inside && abs(a - b) >= light - dark);
    if (simd_is_first()) votes[simdIndex] = {sums, low, high, reversal};
    threadgroup_barrier(mem_flags::mem_threadgroup);
    uint4 total = 0;
    for (uint i = 0; i < simdCount; ++i) {
        total += votes[i].counts;
        low = min(low, votes[i].low);
        high = max(high, votes[i].high);
        reversal = reversal || votes[i].reversal;
    }
    // Require both ends of a high-contrast outline, reject changing
    // titles, and don't paint through a flat occluder in the midpoint.
    still = total.x == 0;
    bool text = total.x >= 4 && min(total.y, total.z) >= 3 && total.y + total.z > total.w && high - low >= 0.18f;
    if (still) {
        if (all(tid == 0)) atomic_fetch_add_explicit(counts, 1u, memory_order_relaxed);
        return true;
    }
    if (!text || reversal || (!black && !white)) return false;
    // Keep the generated pixel when its polarity has clearly reversed,
    // even when the moving edge falls outside this tile.
    if ((black && middle > 0.75f) || (white && middle < 0.25f)) return false;
    // Both stroke colours must also occur locally. This leaves flat
    // background between characters and the rest of the tile alone.
    uchar nearby = ink[index];
    for (int dy = -3; dy <= 3 && nearby != 3; ++dy) {
        int y = int(tid.y) + dy;
        if (y < 0 || y >= 16) continue;
        int left = max(0, int(tid.x) - 3), right = min(15, int(tid.x) + 3);
        for (int x = left; x <= right; ++x) nearby |= ink[16 * y + x];
    }
    if (nearby != 3) return false;
    if (simd_is_first()) atomic_store_explicit(counts + 1, 1u, memory_order_relaxed);
    return true;
}

// Interpolation softens moving detail, so generated pictures would alternate
// with sharper originals. Return what one small blur removes, in proportion.
static float spLostDetail(texture2d<float, access::read> image, uint2 gid, float amount, bool planar) {
    if (amount <= 0.0f) return 0.0f;
    const int2 last = int2(image.get_width(), image.get_height()) - 1;
    float sum = 0.0f;
    for (int y = -1; y <= 1; ++y) for (int x = -1; x <= 1; ++x) {
        const float4 pixel = image.read(uint2(clamp(int2(gid) + int2(x, y), int2(0), last)));
        const float luma = planar ? pixel.r : dot(pixel.rgb, float3(0.2126f, 0.7152f, 0.0722f));
        // The pixel itself minus a 1-2-1 blur of its neighbourhood.
        sum += luma * (x == 0 && y == 0 ? 0.75f : x == 0 || y == 0 ? -0.125f : -0.0625f);
    }
    return amount * sum;
}

kernel void spRestoreStaticTiles(texture2d<float, access::read> previous [[texture(0)]],
                                 texture2d<float, access::read> current [[texture(1)]],
                                 texture2d<float, access::read> generated [[texture(2)]],
                                 texture2d<float, access::write> output [[texture(3)]],
                                 device atomic_uint *staticTiles [[buffer(0)]],
                                 constant float &detail [[buffer(1)]],
                                 uint2 gid [[thread_position_in_grid]],
                                 uint2 tid [[thread_position_in_threadgroup]],
                                 uint simdIndex [[simdgroup_index_in_threadgroup]],
                                 uint simdCount [[simdgroups_per_threadgroup]]) {
    threadgroup SPTileVote votes[32];
    threadgroup uchar ink[16 * 16];
    bool still;
    const bool inside = gid.x < output.get_width() && gid.y < output.get_height();
    float4 a = inside ? previous.read(gid) : 0.0f;
    float4 b = inside ? current.read(gid) : 0.0f;
    float4 g = inside ? generated.read(gid) : 0.0f;
    bool stable = all(abs(a - b) <= 3.0f / 255.0f) &&
                  max(b.r, max(b.g, b.b)) - min(b.r, min(b.g, b.b)) <= 0.08f;
    bool keep = spKeepSource(inside, any(a != b), stable, a.g, b.g, g.g,
                             tid, simdIndex, simdCount, votes, ink, staticTiles, still);
    if (!inside) return;
    if (!keep) g.rgb += spLostDetail(generated, gid, detail, false);
    output.write(keep ? b : g, gid);
}

// One vote per 16x16 tile across both planes. Each 2x2 luma group owns
// exactly one UV read/write; a changed chroma byte preserves the whole tile.
kernel void spRestoreStaticNV12(texture2d<float, access::read> previousY [[texture(0)]],
                               texture2d<float, access::read> currentY [[texture(1)]],
                               texture2d<float, access::read> generatedY [[texture(2)]],
                               texture2d<float, access::write> outputY [[texture(3)]],
                               texture2d<float, access::read> previousUV [[texture(4)]],
                               texture2d<float, access::read> currentUV [[texture(5)]],
                               texture2d<float, access::read> generatedUV [[texture(6)]],
                               texture2d<float, access::write> outputUV [[texture(7)]],
                               device atomic_uint *staticTiles [[buffer(0)]],
                               constant float &detail [[buffer(1)]],
                               uint2 gid [[thread_position_in_grid]],
                               uint2 tid [[thread_position_in_threadgroup]],
                               uint simdIndex [[simdgroup_index_in_threadgroup]],
                               uint simdCount [[simdgroups_per_threadgroup]]) {
    threadgroup SPTileVote votes[32];
    threadgroup uchar ink[16 * 16];
    bool still;
    const bool inside = gid.x < outputY.get_width() && gid.y < outputY.get_height();
    const bool chroma = inside && ((gid.x | gid.y) & 1u) == 0;
    const uint2 uv = gid >> 1;
    const float4 yNow = inside ? currentY.read(gid) : float4(0);
    const float4 uvNow = inside ? currentUV.read(uv) : float4(0);
    const float2 uvBefore = inside ? previousUV.read(uv).rg : float2(0);
    const float a = inside ? previousY.read(gid).r : 0.0f;
    const float g = inside ? generatedY.read(gid).r : 0.0f;
    const bool differs = a != yNow.r || (chroma && any(uvBefore != uvNow.rg));
    bool stable = abs(a - yNow.r) <= 3.0f / 255.0f && all(abs(uvNow.rg - uvBefore) <= 3.0f / 255.0f) &&
                  all(abs(uvNow.rg - 0.5f) <= 0.05f);
    bool keep = spKeepSource(inside, differs, stable, a, yNow.r, g,
                             tid, simdIndex, simdCount, votes, ink, staticTiles, still);
    if (inside) outputY.write(keep ? yNow : float4(g + spLostDetail(generatedY, gid, detail, true)), gid);
    // Preserve generated chroma in mixed tiles. One chroma sample spans
    // four luma pixels, which may belong to different objects.
    if (chroma) outputUV.write(still ? uvNow : generatedUV.read(uv), uv);
}
