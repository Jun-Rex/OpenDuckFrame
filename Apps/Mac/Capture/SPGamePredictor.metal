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

// Preserve the dense search and its sampling footprint for ordinary pans.
// On larger sources the extra 33×33 grid covers ±64 in four-pixel steps.
constant uint denseCount = 65*65;
inline int2 candidateMotion(uint i) {
    return i < denseCount ? offset(i,65) : 4 * offset(i - denseCount,33);
}
inline float2 panPoint(uint i, uint2 size, uint inset) {
    uint2 point = inset + (uint2(i % 8, i / 8) * 2 + 1) * (size - 2 * inset) / 16u;
    // Break alignment between a sparse search and repeated texture blocks.
    if (inset == 64) {
        uint2 jitter = uint2(i * 7u % 13u, i * 19u % 11u);
        point = clamp(point + jitter - 6u, uint2(inset+1), size-inset-1);
    }
    return float2(point);
}
struct GamePan {
    float4 motion;
    float support;
};
static_assert(sizeof(GamePan)==8*sizeof(float), "Camera motion storage");
} // namespace sp_game
using namespace sp_game;

// Each SIMD group tests one camera displacement on an 8×8 sample grid.
kernel void spGamePan(texture2d<float> previous [[texture(0)]],
                      texture2d<float> current [[texture(1)]],
                      device float2 *scores [[buffer(0)]],
                      constant uint &format [[buffer(1)]],
                      uint index [[threadgroup_position_in_grid]],
                      ushort lane [[thread_index_in_simdgroup]]) {
    uint2 size(previous.get_width(), previous.get_height());
    float2 d = float2(candidateMotion(index));
    if (any(size < 96u) || (index >= denseCount && all(abs(d) <= 32))) {
        if (!lane) scores[index] = float2(2,0);
        return;
    }
    float error = 0, support = 0, aligned = 0, bounded = 0;
    for (uint i = lane; i < 64; i += 32) {
        float2 p = panPoint(i, size, index < denseCount ? 32u : 64u);
        float ref = luma(current, p, format);
        float diff = abs(luma(previous, p + d, format) - ref);
        error += diff;
        bool better = diff + 1.0f/255 < abs(luma(previous,p,format) - ref);
        support += float(better);
        aligned += float(better && diff < 1.0f/255);
        bounded += min(diff, 0.125f);
    }
    float2 score = simd_sum(float2(error,support)) / 64;
    // Bound outliers only when three quarters of the grid independently
    // prefer this vector to rest within one code value.
    float2 robust = simd_sum(float2(aligned, bounded)) / 64;
    if (robust.x >= 0.75f) score.x = robust.y;
    if (!lane) scores[index] = score;
}

kernel void spGameSelectPan(device const float2 *scores [[buffer(0)]],
                            device GamePan &selected [[buffer(1)]],
                            constant float2 &mouse [[buffer(2)]],
                            constant uint2 &options [[buffer(3)]],
                            texture2d<float> previous [[texture(0)]],
                            texture2d<float> current [[texture(1)]],
                            ushort lane [[thread_index_in_simdgroup]]) {
    float best = 2;
    uint key = ~0u;
    for (uint i = lane; i < options.x; i += 32) {
        int2 d = candidateMotion(i);
        uint rank = uint(d.x*d.x + d.y*d.y)*8192 + i;
        float score = scores[i].x;
        if (score < best || (score == best && rank < key)) { best = score; key = rank; }
    }
    float minimum = simd_min(best);
    uint i = simd_min(best == minimum ? key : ~0u) % 8192;
    float2 back = float2(candidateMotion(i));
    float support = scores[i].y;
    if (i >= denseCount || (options.x > denseCount && any(abs(back) == 32) && minimum > 1.0f/255)) {
        // Refine only the winning wide displacement. All candidate lanes
        // look at the same 32 samples; do not read beyond the viewport.
        uint2 size(previous.get_width(), previous.get_height());
        float2 d = clamp(back + float2(offset(min(uint(lane),24u),5)), -64.0f, 64.0f);
        float error = 0, votes = 0;
        for (uint k = 0; k < 32; ++k) {
            float2 p = panPoint(2*k + ((k / 4) & 1u), size, 64u);
            float ref = luma(current, p, options.y);
            float diff = abs(luma(previous, p + d, options.y) - ref);
            error += min(diff, 0.125f);
            votes += float(diff + 1.0f/255 < abs(luma(previous,p,options.y) - ref));
        }
        float value = votes >= 20 ? error / 32 : 2;
        float refined = simd_min(value);
        // Keep the original dense match unless the larger grid improves it.
        if (i >= denseCount || refined < minimum) {
            uint winner = simd_min(value == refined ? tie(lane,int2(d)) : ~0u) % 64;
            minimum = refined;
            back = simd_shuffle(d, winner);
            support = simd_shuffle(votes, winner) / 32;
        }
    }
    if (lane) return;
    selected.motion = 0;
    selected.support = 0;
    if (minimum + 1.0f/255 >= 0.65f * scores[denseCount/2].x) return;
    float2 correction = 0;
    float2 estimate = -0.5f * back;
    float speed = length(estimate), requested = length(mouse);
    if (support >= 0.625f && speed >= 1 && requested >= 0.5f*speed &&
        requested <= 2*speed && dot(estimate,mouse) >= 0.85f*speed*requested) {
        float2 delta = estimate - mouse;
        correction = delta * min(0.75f, min(4.0f,0.5f*speed) / max(0.001f,length(delta)));
    }
    selected.motion = float4(back,correction);
    selected.support = support;
}

// Pack the same half-pixel luma samples used by cost(). The three-sample
// border supplies ±12 source pixels to the 7×7 Core ML convolution.
kernel void spGameMotionInput(texture2d<float> previous [[texture(0)]],
                              texture2d<float> current [[texture(1)]],
                              device half *lumaPair [[buffer(0)]],
                              constant uint &format [[buffer(1)]],
                              uint2 at [[thread_position_in_grid]]) {
    float2 p = (float2(at) - 3.0f) * 4.0f + 2.0f;
    uint i = at.y * 518 + at.x;
    lumaPair[i] = half(luma(previous, p, format));
    lumaPair[i + 294*518] = half(luma(current, p, format));
}

// One SIMD group per 16x16 tile. Both paths refine the coarse displacement
// at single-pixel precision, with the same wide-pan candidate and tie break.
inline void matchTile(texture2d<float> previous, texture2d<float> current,
                      device GameMatch *matches, uint format, float4 pan,
                      uint2 tile, uint2 count, ushort lane, device const half *coarseCost) {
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
    uint at = tile.y * 128 + tile.x;
    float ea = coarseCost ? float(coarseCost[i*72*128 + at]) : cost(previous, origin + float2(a), ref, format);
    float eb = coarseCost ? float(coarseCost[j*72*128 + at]) : cost(previous, origin + float2(b), ref, format);
    float e = simd_min(min(ea,eb));
    uint coarse = simd_min(min(ea == e ? tie(i,a) : ~0u, eb == e ? tie(j,b) : ~0u)) % 64;
    int2 center = offset(coarse,7) * 4;
    // A foreground tile may disagree with camera motion. Compare its own
    // descriptor before refining around the wide displacement.
    if (any(pan.xy != 0)) {
        float panCost = simd_sum(abs(luma(previous, p + pan.xy, format) - ref)) / 32;
        if (panCost + 1.0f/255 < 0.90f * e) center = int2(pan.xy);
    }
    i = min(i,24u);
    int2 d = center + offset(i,5);
    float candidate = cost(previous, origin + float2(d), ref, format);
    float best = simd_min(candidate);
    uint fine = simd_min(candidate == best ? tie(i,d) : ~0u) % 64;
    int2 back = center + offset(fine,5);
    float second = simd_min(any(abs(d-back) >= 2u) ? candidate : 1.0f);
    if (!lane) matches[index] = {float2(back), best, second, still, texture};
}

kernel void spGameMatch(texture2d<float> previous [[texture(0)]],
                        texture2d<float> current [[texture(1)]],
                        device GameMatch *matches [[buffer(0)]],
                        constant uint &format [[buffer(1)]],
                        device const float4 &pan [[buffer(2)]],
                        uint2 tile [[threadgroup_position_in_grid]],
                        uint2 count [[threadgroups_per_grid]],
                        ushort lane [[thread_index_in_simdgroup]]) {
    matchTile(previous, current, matches, format, pan, tile, count, lane, nullptr);
}

kernel void spGameMotionRefine(texture2d<float> previous [[texture(0)]],
                        texture2d<float> current [[texture(1)]],
                        device GameMatch *matches [[buffer(0)]],
                        constant uint &format [[buffer(1)]],
                        device const float4 &pan [[buffer(2)]],
                        device const half *coarseCost [[buffer(3)]],
                        uint2 tile [[threadgroup_position_in_grid]],
                        uint2 count [[threadgroups_per_grid]],
                        ushort lane [[thread_index_in_simdgroup]]) {
    matchTile(previous, current, matches, format, pan, tile, count, lane, coarseCost);
}

kernel void spGameForecast(device const GameMatch *matches [[buffer(0)]],
                           device atomic_uint *counts [[buffer(1)]],
                           device const float4 &pan [[buffer(2)]],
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
                                        saturate(length(m.back)/14), saturate(disagreement/14),
                                        any(abs(pan.xy) > 14.0f));
            atomic_fetch_add_explicit(counts + 1, uint(gain*1024 + 0.5f), memory_order_relaxed);
        }
    }
    float2 back = m.still > 1.0f/255 ? consensus(matches, p, w, h, m, gain) : float2(0);
    float2 shift = back * 0.5f;
    if (any(pan.zw != 0) && gain > 0.5f && all(abs(back-pan.xy) <= 1.5f)) {
        shift += pan.zw;
        atomic_fetch_add_explicit(counts + 2, 1u, memory_order_relaxed);
    }
    flow.write(half4(half2(shift), 0, 0), p);
}

namespace sp_game {
inline float energy(float3 v) { return dot(v,v); }

// The same contour can remain in screen space even as the colours behind a
// translucent overlay change. Check both time directions. A strong edge alone
// cannot lock a newly exposed area when the old picture moved as expected.
inline bool overlay(float3 now, float3 last, float3 fromPrevious, float3 toCurrent,
                    float contour, float floorEnergy) {
    float fixed = energy(now-last);
    float3 forward = last-toCurrent;
    float evidence = max(dot(now-fromPrevious, forward), min(contour,energy(forward)));
    return fixed < 1.5f*floorEnergy && evidence > 2*fixed + floorEnergy;
}

// A semi-transparent stroke need not be the same colour in the two captures.
// Subtract the background estimated on each side of its screen position.
// Stable ink pushes both residuals in the same direction.
inline bool stroke(float3 residual, float3 priorResidual, float floorEnergy) {
    return dot(residual, priorResidual) > 0.35f * floorEnergy &&
           min(energy(residual),energy(priorResidual)) > 0.10f * floorEnergy;
}
} // namespace sp_game

kernel void spGameWarp(texture2d<float> previous [[texture(0)]],
                       texture2d<float> current [[texture(1)]],
                       texture2d<float> uv [[texture(2)]],
                       texture2d<half> flow [[texture(3)]],
                       texture2d<float,access::write> output [[texture(4)]],
                       texture2d<float> previousUV [[texture(5)]],
                       constant uint4 &settings [[buffer(0)]],
                       device const GamePan &cameraMatch [[buffer(2)]],
                       uint2 pixel [[thread_position_in_grid]]) {
    float4 pan = cameraMatch.motion;
    float2 p = float2(pixel) + 0.5f;
    // The motion field, mouse correction and matching checks use the same
    // half-step units for every rate. Scale only the actual projection.
    const float phase = as_type<float>(settings.w);
    const float stepScale = 2 * phase;
    float2 blend = float2(flow.sample(linearPixels, p/16).xy);
    float2 shift = blend;
    float4 here = current.read(pixel);
    float4 result = here;
    bool recover = false;
    float3 last = previous.read(pixel).rgb;
    if (any(last != here.rgb)) {
        // A bilinear field can average two different velocities across a
        // silhouette. Restore the nearest tile or the camera vector only
        // if it explains this pixel substantially better than the blend.
        float2 limit = float2(current.get_width(),current.get_height()) - 0.5f;
        float2 back = round(2 * shift);
        float2 nearest = float2(flow.read(pixel / 16).xy);
        if (any(abs(nearest-shift) > 0.75f) && any(nearest != 0)) {
            float2 local = round(2 * nearest);
            if (energy(here.rgb-previous.sample(linearPixels,p+local).rgb) + 0.001f <
                0.5f * energy(here.rgb-previous.sample(linearPixels,p+back).rgb)) {
                shift = nearest;
                back = local;
            }
        }
        if (any(pan.xy != 0)) {
            // Compare against the observed camera motion, without the
            // forward-looking correction from the mouse.
            float2 camera = 0.5f*pan.xy + pan.zw;
            if (all(abs(camera-shift) <= 0.75f)) {
                back = pan.xy;
            } else if (energy(here.rgb-previous.sample(linearPixels,p+pan.xy).rgb) + 0.002f <
                       0.5f * energy(here.rgb-previous.sample(linearPixels,p+back).rgb)) {
                shift = camera;
                back = pan.xy;
            }
        }
        // At a crossing edge, the foreground may enter a pixel which
        // still matches the background. Check a tile farther into the
        // opposing motion. Its projected source must agree in both
        // captures and disagree with the camera trajectory.
        if (any(pan.xy != 0)) {
            float2 inside = clamp(p - pan.xy, float2(0.5f), limit);
            float2 inner = float2(flow.read(uint2(inside) / 16).xy);
            float2 step = dot(inner, pan.xy) < 0 ? inner : nearest;
            // A solid shape has no texture to track. Along a ray into
            // its interior, a leading edge at distance d will reach us
            // after this phase if it was at least d + d/phase away
            // one frame ago.
            if (all(inside == p - pan.xy)) {
                float3 fill = current.read(uint2(inside)).rgb;
                if (all(fill == previous.read(uint2(inside)).rgb) && any(fill != here.rgb)) {
                    // Locate the current edge along the ray.
                    float span = max(abs(pan.x),abs(pan.y));
                    float2 ray = -pan.xy / span;
                    float near = 0, far = span;
                    for (int n=0; n<6 && far-near > 1; ++n) {
                        float mid = floor((near+far)*0.5f);
                        if (all(current.read(uint2(p + round(ray*mid))).rgb == fill)) far = mid;
                        else near = mid;
                    }
                    float2 probe = round(ray*far);
                    // Stop just short of the projected past edge.
                    float past = far + round(far / phase) - 1;
                    if (past < span && any(previous.read(uint2(p + probe)).rgb != fill) &&
                        all(current.read(uint2(p + round(ray*past))).rgb == fill) &&
                        energy(previous.read(uint2(p + round(ray*past))).rgb - fill) > 0.001f) {
                        shift = probe / stepScale;
                        back = round(2 * shift);
                    }
                }
            }
            float2 local = round(2 * step);
            float2 origin = p + step * stepScale;
            float2 source = origin + local;
            float2 camera = origin + pan.xy;
            if (any(abs(blend - 0.5f*pan.xy) > 0.75f) && dot(local,pan.xy) < 0 && all(abs(local - 2*step) < 0.02f) &&
                all(min(source,camera) >= 0.5f) && all(max(source,camera) <= limit)) {
                float3 object = current.sample(linearPixels,origin).rgb;
                if (all(object == previous.sample(linearPixels,source).rgb) &&
                    energy(object - previous.sample(linearPixels,camera).rgb) > 0.02f) {
                    shift = step;
                    back = local;
                }
            }
        }
        float2 q = p + shift * stepScale;
        if (all(q >= 0.5f) && all(q <= limit)) {
            float4 moved = current.sample(linearPixels,q);
            float3 prior = previous.sample(linearPixels,q).rgb;
            // Protect both the original stroke and the place a displaced
            // copy would land. Never infer a contour from a clamped edge.
            float contour = dot(here.rgb-moved.rgb,last-prior);
            float floorEnergy = settings.x ? 0.012f : 0.05f; // luma or three RGB channels
            float2 lo = 0.5f + abs(back), hi = limit - abs(back);
            bool validP = all(p >= lo) && all(p <= hi);
            bool validQ = all(q >= lo) && all(q <= hi);
            float4 under = previous.sample(linearPixels,p+back);
            float3 oldUnder = current.sample(linearPixels,p-back).rgb;
            float4 ahead = previous.sample(linearPixels,q+back);
            float3 oldAhead = current.sample(linearPixels,q-back).rgb;
            bool anchored = validP && overlay(here.rgb,last,under.rgb,oldUnder,contour,floorEnergy);
            bool ghost = validQ && overlay(moved.rgb,prior,ahead.rgb,oldAhead,contour,floorEnergy);
            bool camera = any(pan.xy != 0) && all(abs(back - pan.xy) <= 1);
            if (camera) {
                anchored |= validP && stroke(here.rgb-under.rgb,last-oldUnder,floorEnergy);
                ghost |= validQ && stroke(moved.rgb-ahead.rgb,prior-oldAhead,floorEnergy);
            }
            // Thick strokes can hide the background in either temporal
            // direction. Stable colour and a sharp projected displacement
            // can still identify them even when one reference is missing.
            if (any(pan.xy != 0) && dot(pan.xy,back)>0 && !anchored) {
                float contrast = energy(here.rgb-moved.rgb);
                float delta = energy(here.rgb-last);
                if (contrast > floorEnergy && delta < 0.20f*contrast) {
                    float3 going = previous.sample(linearPixels,p+pan.xy).rgb;
                    float3 coming = current.sample(linearPixels,p-pan.xy).rgb;
                    float dNow = energy(here.rgb-going), dLast = energy(last-coming);
                    // A uniform blocker in the earlier capture often
                    // describes an area just uncovered, not a fixed overlay.
                    float3 detail = previous.sample(linearPixels,p+pan.xy+0.5f).rgb - going;
                    float2 rim = max(abs(pan.xy) + 1.0f, 2.0f);
                    if (max(dNow,dLast) > 0.10f*floorEnergy && (dLast > dNow || energy(detail)>0.00001f) &&
                        all(p >= 0.5f + rim) && all(p <= limit-rim)) {
                        // Both images must contain a similar local edge.
                        // A lone disocclusion has no matching contour.
                        for (int sign = -1; sign <= 1; sign += 2) {
                            float2 r = p + float2(2*sign);
                            float3 a = here.rgb - current.sample(linearPixels,r).rgb;
                            float3 b = last - previous.sample(linearPixels,r).rgb;
                            float edge = dot(a,b);
                            anchored |= edge > 0.6f*floorEnergy && energy(a-b) < 0.6f*edge;
                        }
                    }
                }
            }
            if (anchored && camera && validP && validQ) {
                float3 bg = under.rgb - oldUnder;
                float3 mix = here.rgb - last;
                float v = dot(bg,bg);
                float through = dot(mix,bg)/max(1e-6f,v);
                if (v > floorEnergy && through > 0 && through < 0.75f &&
                    energy(mix - through*bg) < 0.001f) {
                    float3 next = ghost ? ahead.rgb : moved.rgb;
                    float3 residual = here.rgb - through * under.rgb;
                    if (all(residual >= -0.02f) && all(residual <= 1.02f - through))
                        result.rgb = saturate(residual + through * next);
                }
            }
            if (!anchored) {
                if (camera && validQ && (ghost || all(moved.rgb == prior)) &&
                    energy(here.rgb - under.rgb) < 0.1f * floorEnergy &&
                    energy(moved.rgb - ahead.rgb) > 0.1f * floorEnergy &&
                    (energy(moved.rgb - prior) < 0.5f*floorEnergy ||
                     stroke(moved.rgb-ahead.rgb,prior-oldAhead,floorEnergy))) {
                    // The projected scene was covered by the HUD in this
                    // capture. Reuse the unobstructed previous sample.
                    result = ahead;
                    p = q + back;
                    recover = true;
                } else if (any(moved.rgb != prior) && !ghost) {
                    result = moved;
                    p = q;
                }
            }
        }
    }
    if (settings.x != 0) {
        bool video = settings.x == 1;
        float y = video ? (result.x * 255 - 16) / 219 : result.x;
        float2 pos = (p + float2(settings.z * 0.5f,0)) * 0.5f;
        float2 chroma = recover ? previousUV.sample(linearPixels,pos).rg : uv.sample(linearPixels,pos).rg;
        // NV12's first plane carries only luma. A color pattern can
        // still move across a flat tone. Require a well-supported pan
        // and two matching chroma correspondences before projecting it.
        if (here.r == last.r && cameraMatch.support >= .625f && any(pan.xy != 0)) {
            float2 old = previousUV.sample(linearPixels,pos).rg;
            float change = distance(chroma,old);
            if (change > 2.f/255) {
                float2 q = p + (pan.xy*.5f + pan.zw)*stepScale;
                float2 a = p + pan.xy, b = q + pan.xy;
                float2 limit = float2(current.get_width(),current.get_height()) - .5f;
                if (all(min(min(q,a),b) >= .5f) && all(max(max(q,a),b) <= limit) &&
                    abs(current.sample(linearPixels,q).r - here.r) <= 1.f/255) {
                    float2 back = pan.xy*.5f, to = pos + (q-p)*.5f;
                    float2 candidate = uv.sample(linearPixels,to).rg;
                    float error = max(distance(chroma,previousUV.sample(linearPixels,pos+back).rg),
                                      distance(candidate,previousUV.sample(linearPixels,to+back).rg));
                    if (error < min(3.f/255,change*.25f)) chroma = candidate;
                }
            }
        }
        float2 c = (chroma * 255 - 128) / (video ? 224.0f : 255.0f);
        float3 rgb = settings.y ? float3(1.402f*c.y, -0.344136f*c.x - 0.714136f*c.y, 1.772f*c.x)
                                : float3(1.5748f*c.y, -0.187324f*c.x - 0.468124f*c.y, 1.8556f*c.x);
        result = float4(y + rgb, 1);
    }
    output.write(result,pixel);
}
