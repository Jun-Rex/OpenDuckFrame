#include <metal_stdlib>
using namespace metal;
#include "../../../Modules/VideoEnhancement/SPGamePredictionWeights.h"

namespace sp_game {
struct GameMatch {
    float2 back;
    float best, second, still, texture;
};
static_assert(sizeof(GameMatch)==6*sizeof(float), "Motion field storage");
constexpr sampler linearPixels(coord::pixel, address::clamp_to_edge, filter::linear);

inline float luma(texture2d<float> t, float2 p, uint format) {
    float3 v = t.sample(linearPixels, p).rgb;
    if (format == 0) return dot(v, float3(0.2126f, 0.7152f, 0.0722f));
    return format == 1 ? saturate((v.x * 255 - 16) / 219) : v.x;
}

// Each lane evaluates one possible displacement against a shared 4x4
// descriptor. The half-pixel sample locations average 2x2 source pixels.
inline float2 position(uint i) { return float2(2 + (i % 4) * 4, 2 + (i / 4) * 4); }
inline float cost(texture2d<float> prev, float2 origin, float ref, uint format) {
    float e = 0;
    #pragma unroll
    for (ushort i = 0; i < 16; ++i)
        e += abs(luma(prev, origin + position(i), format) - simd_shuffle(ref, i));
    return e / 16;
}
inline int2 offset(uint i, int width) {
    return int2(int(i) % width, int(i) / width) - width / 2;
}
// Minimize distance on ties, especially for horizontal or vertical edges.
inline uint tie(uint index, int2 d) {
    return uint(d.x*d.x + d.y*d.y) * 64 + index;
}

inline bool reliable(GameMatch m) {
    return m.still > 1.0f / 255 && m.best < min(0.16f, 0.95f * m.still);
}

// Rescue an isolated mismatch from coherent motion without inventing a
// direction across an occlusion. Only real, independently matched neighbors
// may vote. No repeated edge samples and no recursive propagation.
inline float2 consensus(device const GameMatch *matches, uint2 p, uint w, uint h,
                        GameMatch own, float gain) {
    float2 motion[8];
    bool valid[8];
    #pragma unroll
    for (int j = 0; j < 8; ++j) {
        int2 q = int2(p) + offset(j < 4 ? j : j + 1, 3);
        bool inside = all(q >= 0) && all(q < int2(w, h));
        GameMatch n = inside ? matches[uint(q.y)*w + uint(q.x)] : GameMatch{};
        valid[j] = inside && reliable(n);
        motion[j] = n.back;
    }

    uint most = 0;
    float2 winner = 0;
    bool split = false;
    #pragma unroll
    for (int j = 0; j < 8; ++j) {
        uint votes = 0;
        #pragma unroll
        for (int k = 0; k < 8; ++k)
            votes += uint(valid[k] && all(abs(motion[j]-motion[k]) <= 1.0f));
        if (valid[j] && votes > most) {
            most = votes;
            winner = motion[j];
            split = false;
        } else if (valid[j] && votes == most && any(abs(motion[j]-winner) > 2.0f)) {
            split = true;
        }
    }
    float2 local = own.back * gain;
    if (most < 3 || split) return local;
    float2 sum = 0;
    #pragma unroll
    for (int k = 0; k < 8; ++k)
        if (valid[k] && all(abs(motion[k]-winner) <= 1.0f)) sum += motion[k];
    float2 average = sum / float(most);
    // A small foreground object can have a stronger match than its background.
    if (gain >= 0.90f && own.best < 0.20f * own.still && any(abs(own.back-average) > 1.0f))
        return local;
    return average;
}
} // namespace sp_game
using namespace sp_game;

// One SIMD group per 16x16 tile. Find the current-to-previous displacement,
// first on a 4-pixel lattice and then at single-pixel precision.
kernel void spGameMatch(texture2d<float> previous [[texture(0)]],
                        texture2d<float> current [[texture(1)]],
                        device GameMatch *matches [[buffer(0)]],
                        constant uint &format [[buffer(1)]],
                        uint2 tile [[threadgroup_position_in_grid]],
                        uint2 count [[threadgroups_per_grid]],
                        ushort lane [[thread_index_in_simdgroup]]) {
    uint index = tile.y * count.x + tile.x;
    float2 origin = float2(tile * 16);
    float2 p = origin + position(lane % 16);
    float ref = luma(current, p, format);
    float still = simd_sum(abs(luma(previous, p, format) - ref)) / 32;
    if (still <= 1.0f / 255) {
        if (!lane) matches[index] = {};
        return;
    }
    float mean = simd_sum(ref) / 32;
    float texture = simd_sum(abs(ref - mean)) / 32;
    uint i = lane, j = min(i + 32, 48u);
    int2 a = offset(i,7) * 4, b = offset(j,7) * 4;
    float ea = cost(previous, origin + float2(a), ref, format);
    float eb = cost(previous, origin + float2(b), ref, format);
    float e = simd_min(min(ea,eb));
    uint coarse = simd_min(min(ea == e ? tie(i,a) : ~0u, eb == e ? tie(j,b) : ~0u)) % 64;
    int2 center = offset(coarse,7) * 4;
    i = min(i,24u);
    int2 d = center + offset(i,5);
    float candidate = cost(previous, origin + float2(d), ref, format);
    float best = simd_min(candidate);
    uint fine = simd_min(candidate == best ? tie(i,d) : ~0u) % 64;
    int2 back = center + offset(fine,5);
    float second = simd_min(any(abs(d-back) >= 2u) ? candidate : 1.0f);
    if (!lane) matches[index] = {float2(back), best, second, still, texture};
}

kernel void spGameForecast(device const GameMatch *matches [[buffer(0)]],
                           device atomic_uint *counts [[buffer(1)]],
                           texture2d<half, access::write> flow [[texture(0)]],
                           uint2 p [[thread_position_in_grid]]) {
    uint w = flow.get_width(), h = flow.get_height(), i = p.y * w + p.x;
    GameMatch m = matches[i];
    float gain = 0;
    if (m.still > 1.0f/255) {
        atomic_fetch_add_explicit(counts, 1u, memory_order_relaxed);
        // Measure frame confidence before filling any unreliable tiles.
        // A spatial consensus can never override a cut or frame rejection.
        if (reliable(m)) {
            float disagreement = (distance(m.back,matches[p.x ? i-1 : i].back)
                                + distance(m.back,matches[p.x+1 < w ? i+1 : i].back)
                                + distance(m.back,matches[p.y ? i-w : i].back)
                                + distance(m.back,matches[p.y+1 < h ? i+w : i].back)) * 0.25f;
            gain = spGamePredictionGain(m.best, m.second, m.still, m.texture,
                                        saturate(length(m.back)/14), saturate(disagreement/14));
            atomic_fetch_add_explicit(counts + 1, uint(gain*1024 + 0.5f), memory_order_relaxed);
        }
    }
    float2 back = m.still > 1.0f/255 ? consensus(matches, p, w, h, m, gain) : float2(0);
    flow.write(half4(half2(back * 0.5f), 0, 0), p);
}

kernel void spGameWarp(texture2d<float> previous [[texture(0)]],
                       texture2d<float> current [[texture(1)]],
                       texture2d<float> uv [[texture(2)]],
                       texture2d<half> flow [[texture(3)]],
                       texture2d<float,access::write> output [[texture(4)]],
                       constant uint4 &settings [[buffer(0)]],
                       uint2 pixel [[thread_position_in_grid]]) {
    float2 p = float2(pixel) + 0.5f;
    float2 shift = float2(flow.sample(linearPixels, p/16).xy);
    float2 q = p + shift;
    float4 here = current.read(pixel);
    float4 result = here;
    // Keep fixed HUD pixels in place. Also avoid copying them into nearby
    // moving scenery. Reject off-image lookups instead of stretching edges.
    if (any(previous.read(pixel).rgb != here.rgb) &&
        all(q >= 0.5f) && all(q <= float2(current.get_width(), current.get_height())-0.5f)) {
        float4 moved = current.sample(linearPixels, q);
        if (any(moved.rgb != previous.sample(linearPixels, q).rgb)) {
            result = moved;
            p = q;
        }
    }
    if (settings.x != 0) {
        bool video = settings.x == 1;
        float y = video ? (result.x * 255 - 16) / 219 : result.x;
        float2 chroma = uv.sample(linearPixels, (p + float2(settings.z * 0.5f,0)) * 0.5f).rg;
        float2 c = (chroma * 255 - 128) / (video ? 224.0f : 255.0f);
        float3 rgb = settings.y ? float3(1.402f*c.y, -0.344136f*c.x - 0.714136f*c.y, 1.772f*c.x)
                                : float3(1.5748f*c.y, -0.187324f*c.x - 0.468124f*c.y, 1.8556f*c.x);
        result = float4(y + rgb, 1);
    }
    output.write(result,pixel);
}
