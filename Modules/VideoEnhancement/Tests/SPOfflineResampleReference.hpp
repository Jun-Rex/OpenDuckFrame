#pragma once
#import <Accelerate/Accelerate.h>
#include <algorithm>
#include <cmath>
#include <simd/simd.h>
#include <vector>

namespace sp::offline {
// Differences up to two 8-bit codes are mostly compression noise. Leave those out.
inline float withoutNoise(float d) {
    constexpr float noise = 2.f / 255;
    return d > noise ? d - noise : d < -noise ? d + noise : 0;
}

using Half4 = simd_half4;

inline void parallel(size_t count, void (^body)(size_t)) {
    dispatch_apply(count, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), body);
}

/// Bicubic RGBA half-float scaling that averages when shrinking, like the filter most
/// masters are made with. Sharper system filters make an upscaled frame look too
/// detailed when it is compared with its source, and the comparison then blurs it.
class Resampler {
    struct Axis {
        int size = 0, taps = 0;
        std::vector<int> index;
        std::vector<float> weight;

        void build(int from, int to) {
            const double step = double(from) / to, widen = std::max(step, 1.0);
            size = to;
            taps = 2 * int(std::ceil(2 * widen));
            index.resize(size_t(to) * taps);
            weight.resize(size_t(to) * taps);
            for (int i = 0; i < to; ++i) {
                const double center = (i + 0.5) * step - 0.5;
                const int first = int(std::floor(center)) - taps / 2 + 1;
                float *w = &weight[size_t(i) * taps], sum = 0;
                for (int k = 0; k < taps; ++k) {
                    const double d = std::abs(first + k - center) / widen;
                    w[k] = d < 1 ? (1.5*d - 2.5)*d*d + 1 : d < 2 ? ((-0.5*d + 2.5)*d - 4)*d + 2 : 0;
                    sum += w[k];
                    index[size_t(i) * taps + k] = std::clamp(first + k, 0, from - 1);
                }
                for (int k = 0; k < taps; ++k) w[k] /= sum;
            }
        }
    } _x, _y;
    std::vector<simd_float4> _rows;

public:
    void prepare(vImagePixelCount fromWidth, vImagePixelCount fromHeight, vImagePixelCount toWidth, vImagePixelCount toHeight) {
        _x.build(int(fromWidth), int(toWidth));
        _y.build(int(fromHeight), int(toHeight));
        _rows.resize(fromHeight * toWidth);
    }

    void run(const vImage_Buffer &from, const vImage_Buffer &to) {
        const Axis *x = &_x, *y = &_y;
        simd_float4 *rows = _rows.data();
        const vImage_Buffer in = from, out = to;
        parallel(in.height, ^(size_t j) {
            auto *s = reinterpret_cast<const Half4 *>(static_cast<const uint8_t *>(in.data) + j * in.rowBytes);
            simd_float4 *t = rows + j * x->size;
            const int *at = x->index.data();
            const float *w = x->weight.data();
            for (int i = 0; i < x->size; ++i, at += x->taps, w += x->taps) {
                simd_float4 sum = 0;
                for (int k = 0; k < x->taps; ++k) sum += w[k] * simd_float(s[at[k]]);
                t[i] = sum;
            }
        });
        parallel(out.height, ^(size_t j) {
            auto *t = reinterpret_cast<Half4 *>(static_cast<uint8_t *>(out.data) + j * out.rowBytes);
            const int *at = &y->index[j * y->taps];
            const float *w = &y->weight[j * y->taps];
            for (int i = 0; i < x->size; ++i) {
                simd_float4 sum = 0;
                for (int k = 0; k < y->taps; ++k) sum += w[k] * rows[size_t(at[k]) * x->size + i];
                t[i] = simd_half(sum);
            }
        });
    }
};
}
