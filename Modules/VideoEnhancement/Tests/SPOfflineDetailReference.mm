#import "SPOfflineDetailReference.h"
#import "../Offline/SPOfflinePolicy.hpp"
#import "SPOfflineResampleReference.hpp"
#import <CoreML/CoreML.h>
#include <memory>
#include <vector>

using namespace sp::offline;

namespace {
using Half = _Float16;

NSError *detailError(NSString *text, NSError *cause = nil) {
    NSMutableDictionary *info = [@{NSLocalizedDescriptionKey:text} mutableCopy];
    if (cause) info[NSUnderlyingErrorKey] = cause;
    return [NSError errorWithDomain:@"app.openduckframe.offline-detail" code:1 userInfo:info];
}

struct Image {
    vImage_Buffer b{};
    Image() = default;
    Image(const Image &) = delete;
    ~Image() { free(b.data); }
    bool create(size_t width, size_t height, uint32_t bits) {
        return vImageBuffer_Init(&b, height, width, bits, kvImageNoFlags) == kvImageNoError;
    }
};

Half *row(const vImage_Buffer &b, size_t y) {
    return reinterpret_cast<Half *>(static_cast<uint8_t *>(b.data) + y * b.rowBytes);
}

struct Lock {
    CVPixelBufferRef p;
    CVPixelBufferLockFlags flags;
    bool ok;
    Lock(CVPixelBufferRef buffer, CVPixelBufferLockFlags f)
        : p(buffer), flags(f), ok(!CVPixelBufferLockBaseAddress(buffer, f)) {}
    ~Lock() { if (ok) CVPixelBufferUnlockBaseAddress(p, flags); }
    vImage_Buffer view() const {
        return {CVPixelBufferGetBaseAddress(p), CVPixelBufferGetHeight(p), CVPixelBufferGetWidth(p), CVPixelBufferGetBytesPerRow(p)};
    }
};

// One fixed-size run of the 2x model.
struct Pass {
    MLModel *model;
    MLMultiArray *input;
    MLDictionaryFeatureProvider *provider;
    size_t width, height;

    bool prepare(NSURL *url, size_t w, size_t h, NSError **error) {
        width = w;
        height = h;
        MLModelConfiguration *config = [MLModelConfiguration new];
        config.computeUnits = MLComputeUnitsAll;
        if (@available(macOS 14.4, *)) {
            MLOptimizationHints *hints = [MLOptimizationHints new];
            hints.reshapeFrequency = MLReshapeFrequencyHintInfrequent;
            config.optimizationHints = hints;
        }
        model = [MLModel modelWithContentsOfURL:url configuration:config error:error];
        input = [[MLMultiArray alloc] initWithShape:@[@1, @1, @(h), @(w)] dataType:MLMultiArrayDataTypeFloat16 error:error];
        MLFeatureValue *value = input ? [MLFeatureValue featureValueWithMultiArray:input] : nil;
        if (!model || !value || ![model.modelDescription.inputDescriptionsByName[@"input"] isAllowedValue:value]) return false;
        provider = [[MLDictionaryFeatureProvider alloc] initWithDictionary:@{@"input":value} error:error];
        return provider != nil;
    }

    bool run(const vImage_Buffer &from, const vImage_Buffer &to, NSError **error) {
        const size_t w = width, h = height;
        [input getMutableBytesWithHandler:^(void *bytes, NSInteger, NSArray<NSNumber *> *strides) {
            const size_t line = strides[2].unsignedLongValue, step = strides[3].unsignedLongValue;
            parallel(h, ^(size_t y) {
                Half *t = static_cast<Half *>(bytes) + y * line, *s = row(from, y);
                for (size_t x = 0; x < w; ++x) t[x * step] = std::clamp(s[x], Half(0), Half(1));
            });
        }];
        MLMultiArray *output = [[model predictionFromFeatures:provider error:error] featureValueForName:@"output"].multiArrayValue;
        if (![output.shape isEqual:@[@1, @1, @(2 * h), @(2 * w)]] || output.dataType != MLMultiArrayDataTypeFloat16) return false;
        NSArray<NSNumber *> *strides = output.strides;
        [output getBytesWithHandler:^(const void *bytes, NSInteger) {
            const size_t line = strides[2].unsignedLongValue, step = strides[3].unsignedLongValue;
            parallel(2 * h, ^(size_t y) {
                const Half *s = static_cast<const Half *>(bytes) + y * line;
                Half *t = row(to, y);
                for (size_t x = 0; x < 2 * w; ++x) t[x] = s[x * step];
            });
        }];
        return true;
    }
};
}


@implementation SPOfflineDetailReference {
    std::vector<std::unique_ptr<Pass>> _passes;
    std::vector<std::unique_ptr<Image>> _luma; // the original, then the output of each pass
    Image _fitted, _small, _back;
    Image _side, _upright; // what the model takes and gives for a portrait picture
    Resampler _down, _up;
    float _red, _green, _blue;
}

- (instancetype)initWithSource:(CGSize)source target:(CGSize)target colors:(NSDictionary *)colors error:(NSError **)error {
    if (!(self = [super init])) return nil;
    id matrix = colors[(id)kCVImageBufferYCbCrMatrixKey];
    struct { CFStringRef name; float red, blue; } known[] = {
        {kCVImageBufferYCbCrMatrix_ITU_R_601_4, 0.299f, 0.114f}, {kCVImageBufferYCbCrMatrix_ITU_R_2020, 0.2627f, 0.0593f},
        {kCVImageBufferYCbCrMatrix_SMPTE_240M_1995, 0.212f, 0.087f}};
    _red = 0.2126f;
    _blue = 0.0722f;
    for (const auto &k : known) if ([matrix isEqual:(__bridge id)k.name]) { _red = k.red; _blue = k.blue; }
    _green = 1 - _red - _blue;
    NSURL *url = [NSBundle.mainBundle URLForResource:@"ArtCNN_C4F32" withExtension:@"mlmodelc"];
    if (!url) {
        if (error) *error = detailError(@"The bundled detail model is missing");
        return nil;
    }
    NSError *cause = nil;
    size_t w = source.width, h = source.height;
    const size_t width = target.width, height = target.height;
    _luma.push_back(std::make_unique<Image>());
    bool ok = _luma[0]->create(w, h, 16) && _small.create(w, h, 64) && _fitted.create(width, height, 16) &&
        _back.create(width, height, 64);
    if (h > w) { // x and y swapped, so the model sees no more than 1080 rows
        std::swap(w, h);
        ok = ok && _side.create(w, h, 16);
    }
    for (int pass = detailPasses(source, target); ok && pass > 0; --pass) {
        _passes.push_back(std::make_unique<Pass>());
        _luma.push_back(std::make_unique<Image>());
        ok = _passes.back()->prepare(url, w, h, &cause) && _luma.back()->create(w *= 2, h *= 2, 16);
    }
    if (ok && _side.b.data) ok = _upright.create(h, w, 16);
    _down.prepare(width, height, source.width, source.height);
    _up.prepare(source.width, source.height, width, height);
    if (ok) return self;
    if (error) *error = detailError(@"Cannot prepare the detail model", cause);
    return nil;
}

- (BOOL)upscale:(CVPixelBufferRef)original into:(CVPixelBufferRef)result error:(NSError **)error {
    Lock from(original, kCVPixelBufferLock_ReadOnly), to(result, 0);
    NSError *cause = nil;
    if (from.ok && to.ok && [self upscale:from.view() to:to.view() error:&cause]) return YES;
    if (error) *error = detailError(@"Cannot upscale the frame", cause);
    return NO;
}

- (BOOL)upscale:(vImage_Buffer)source to:(vImage_Buffer)target error:(NSError **)error {
    const vImage_Buffer luma = _luma[0]->b, fitted = _fitted.b, small = _small.b, back = _back.b;
    const float r = _red, g = _green, b = _blue;
    parallel(source.height, ^(size_t y) {
        const Half *s = row(source, y);
        Half *t = row(luma, y);
        for (size_t x = 0; x < source.width; ++x) t[x] = r * s[4*x] + g * s[4*x+1] + b * s[4*x+2];
    });
    auto turn = [](const vImage_Buffer &from, const vImage_Buffer &to) {
        for (size_t y = 0; y < to.height; ++y) for (size_t x = 0; x < to.width; ++x) row(to, y)[x] = row(from, x)[y];
    };
    const bool turned = _side.b.data;
    if (turned) turn(luma, _side.b);
    for (size_t i = 0; i < _passes.size(); ++i)
        if (!_passes[i]->run(i || !turned ? _luma[i]->b : _side.b, _luma[i+1]->b, error)) return NO;
    if (turned) turn(_luma.back()->b, _upright.b);
    const vImage_Buffer &modeled = turned ? _upright.b : _luma.back()->b;
    if (vImageScale_Planar16F(&modeled, &fitted, nullptr, kvImageHighQualityResampling) ||
        vImageScale_ARGB16F(&source, &target, nullptr, kvImageHighQualityResampling)) return NO;
    // The model only knows brightness, so color comes from plain scaling.
    parallel(target.height, ^(size_t y) {
        const Half *l = row(fitted, y);
        Half *t = row(target, y);
        for (size_t x = 0; x < target.width; ++x, t += 4) {
            const float lift = l[x] - (r * t[0] + g * t[1] + b * t[2]);
            for (int c = 0; c < 3; ++c) t[c] += lift;
        }
    });
    // Put back what is still missing when the result is compared with the original.
    for (int pass = 0; pass < 3; ++pass) {
        _down.run(target, small);
        parallel(small.height, ^(size_t y) {
            const Half *s = row(source, y);
            Half *t = row(small, y);
            for (size_t x = 0; x < 4 * small.width; ++x) t[x] = withoutNoise(s[x] - t[x]);
        });
        _up.run(small, back);
        parallel(target.height, ^(size_t y) {
            const Half *s = row(back, y);
            Half *t = row(target, y);
            for (size_t x = 0; x < 4 * target.width; ++x) t[x] += s[x];
        });
    }
    return YES;
}
@end
