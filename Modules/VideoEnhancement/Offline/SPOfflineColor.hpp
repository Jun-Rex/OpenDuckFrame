#pragma once
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#include <optional>
#include <simd/simd.h>

namespace sp::offline {
inline bool isHDRTransfer(id transfer) {
    return [transfer isEqual:(id)kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ] ||
           [transfer isEqual:(id)kCVImageBufferTransferFunction_ITU_R_2100_HLG];
}

struct Weights { double red, blue; };

constexpr Weights rec709{0.2126, 0.0722};

inline std::optional<Weights> weights(id matrix) {
    if ([matrix isEqual:(id)kCVImageBufferYCbCrMatrix_ITU_R_709_2]) return rec709;
    if ([matrix isEqual:(id)kCVImageBufferYCbCrMatrix_ITU_R_601_4]) return Weights{0.299, 0.114};
    if ([matrix isEqual:(id)kCVImageBufferYCbCrMatrix_ITU_R_2020]) return Weights{0.2627, 0.0593};
    if ([matrix isEqual:(id)kCVImageBufferYCbCrMatrix_SMPTE_240M_1995]) return Weights{0.212, 0.087};
    return std::nullopt;
}

// Keep footroom and headroom in HDR. Codes 0..3 and 1020..1023 are reserved.
struct Conversion { simd_float3 weights, chroma, limits; };

inline std::optional<Conversion> conversion(id matrix, bool hdr) {
    auto w = weights(matrix);
    if (!w) return std::nullopt;
    auto [r, b] = *w;
    simd_float3 rgb = {float(r), float(1-r-b), float(b)};
    float cb = 448.0f / float(1-b), cr = 448.0f / float(1-r);
    return Conversion{rgb, {cb*rgb.x, -cr*rgb.y, -cr*rgb.z},
                      hdr ? simd_float3{4, 1019, 1019} : simd_float3{64, 940, 960}};
}
}
