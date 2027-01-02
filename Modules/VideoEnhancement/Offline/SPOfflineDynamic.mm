#import "SPOfflineDynamic.hpp"
#import "../../MediaCore/Bridge/SPDoviRPU.hpp"
#import <Metal/Metal.h>
#define AVMediaType FFMediaType
extern "C" {
#include <libavutil/crc.h>
#include <libavutil/hdr_dynamic_metadata.h>
#include <libavutil/intreadwrite.h>
}
#undef AVMediaType

namespace sp::offline {
NSData *frameRPU(const AVFrame *frame) {
    auto side = av_frame_get_side_data(frame, AV_FRAME_DATA_DOVI_RPU_BUFFER);
    if (!side) return nil;
    // FFmpeg preserves the HEVC emulation prevention bytes here.
    uint8_t header[] = {62 << 1, 1};
    auto nal = [NSMutableData dataWithBytes:header length:2];
    [nal appendBytes:side->data length:side->size];
    return nal;
}

using Bytes = std::vector<uint8_t>;
static NSData *escape(int type, const Bytes &rbsp) {
    Bytes nal{uint8_t(type << 1), 1};
    for (uint8_t byte : rbsp) {
        if (byte <= 3 && !nal.back() && !nal[nal.size()-2]) nal.push_back(3);
        nal.push_back(byte);
    }
    return [NSData dataWithBytes:nal.data() length:nal.size()];
}

static Bytes unescape(const uint8_t *data, size_t size) {
    Bytes raw;
    for (size_t i = 2; i < size; ++i) {
        if (i >= 4 && data[i] == 3 && !data[i-1] && !data[i-2]) continue;
        raw.push_back(data[i]);
    }
    return raw;
}

NSData *hdr10PlusSEI(const AVFrame *frame) {
    auto side = av_frame_get_side_data(frame, AV_FRAME_DATA_DYNAMIC_HDR_PLUS);
    if (!side) return nil;
    uint8_t *data = nullptr;
    size_t size;
    if (av_dynamic_hdr_plus_to_t35((const AVDynamicHDRPlus *)side->data, &data, &size) < 0) return nil;
    static constexpr uint8_t t35[] = {0xb5, 0, 0x3c, 0, 1, 4};
    Bytes rbsp{4}; // user_data_registered_itu_t_t35
    size_t length = size + sizeof(t35);
    rbsp.insert(rbsp.end(), length / 255, 255);
    rbsp.push_back(length % 255);
    rbsp.insert(rbsp.end(), std::begin(t35), std::end(t35));
    rbsp.insert(rbsp.end(), data, data+size);
    av_free(data);
    rbsp.push_back(0x80);
    return escape(39, rbsp);
}

// The decoded metadata has no bit offsets and omits unknown extensions. Walk only
// the syntax needed to splice the original DM blocks, without re-encoding them.
struct Bits {
    Bytes &bytes;
    size_t pos = 0;
    bool valid = true;
    unsigned get(unsigned count) {
        if (pos + count > bytes.size()*8) { valid = false; return 0; }
        unsigned value = 0;
        while (count--) {
            value = (value << 1) | ((bytes[pos/8] >> (7-pos%8)) & 1);
            ++pos;
        }
        return value;
    }
    unsigned ue() {
        unsigned n = 0;
        while (valid && !get(1)) if (++n > 30) { valid = false; return 0; }
        return (1u << n) - 1 + get(n);
    }
    void put(unsigned value, unsigned count) {
        while (count--) {
            if (pos == bytes.size()*8) bytes.push_back(0);
            uint8_t mask = 1 << (7-pos%8);
            bytes[pos/8] = (bytes[pos/8] & ~mask) | (((value >> count) & 1) ? mask : 0);
            ++pos;
        }
    }
    void copy(Bits &src, unsigned count) {
        while (count--) put(src.get(1), 1);
    }
    void align() { pos = (pos + 7) & ~size_t(7); }

    bool skipMapping(bool &hasDM) {
        if (get(8) != 0x19 || get(6) != 2 || get(11) != 18) return false;
        pos += 8; // profile and level
        if (!get(1)) return false;
        get(1);
        unsigned type = get(2), denom = type ? 32 : ue();
        pos += 3;
        unsigned depth = ue() + 8;
        ue(); ue();
        pos += 5;
        if (!get(1)) return false; // no enhancement layer
        hasDM = get(1);
        if (!hasDM) return valid;
        if (get(1)) { ue(); return valid; } // previous mapping
        ue(); ue(); ue();
        unsigned pieces[3];
        for (auto &n : pieces) {
            n = ue() + 1;
            if (n > 8 || depth > 16 || denom > 32) return false;
            pos += (n + 1) * depth;
        }
        ue(); ue(); // partitions
        for (unsigned n : pieces) for (unsigned i = 0; i < n; ++i) {
            unsigned method = ue(), coefficients;
            if (!method) {
                unsigned order = ue() + 1;
                if (order > 2 || (order == 1 && get(1))) return false;
                coefficients = order + 1;
            } else if (method == 1) {
                coefficients = 1 + 7 * (get(2) + 1);
            } else return false;
            for (unsigned k = 0; k < coefficients; ++k) {
                if (!type) ue(); // signed integer part uses the same code length
                pos += denom;
            }
        }
        return valid;
    }
};

static void profile81(Bits &out, Bits &src, size_t ids) {
    // Profile 8.1 single-layer header, 10-bit BL and 23 fractional bits.
    out.put(0x19, 8); out.put(2, 6); out.put(18, 11);
    out.put(1, 4); out.put(0, 4); out.put(1, 1); out.put(0, 3);
    out.put(24, 9); out.put(1, 2); out.put(0, 1);
    out.put(3, 3); out.put(3, 3); out.put(5, 5);
    out.put(6, 8); // disable residual, DM present, new mapping
    out.put(7, 3); // mapping id, color space, chroma format
    for (int c = 0; c < 3; ++c) {
        out.put(1, 1); out.put(0, 10); out.put(1023, 10);
    }
    out.put(3, 2);
    for (int c = 0; c < 3; ++c) {
        out.put(6, 3); // first-order polynomial
        out.put(1, 1); out.put(0, 23);
        out.put(2, 3); out.put(0, 23);
    }
    size_t matrix = src.pos;
    src.pos = ids;
    out.copy(src, matrix - ids); // DM IDs and scene refresh
    for (int v : {9574, 0, 13802, 9574, -1540, -5348, 9574, 17610, 0}) out.put(v, 16);
    for (int v : {16777216, 134217728, 134217728}) out.put(v, 32);
    for (int v : {7222, 8771, 390, 2654, 12430, 1300, 0, 422, 15962}) out.put(v, 16);
    src.pos += 384;
    out.copy(src, 85); // EOTF and signal depth
    out.put(0, 2); // YCbCr
    src.pos += 2;
    out.copy(src, 38); // chroma, range, source PQ limits and diagonal
}

NSData *outputRPU(NSData *nal, bool p5, CGSize coded, CGRect rect, CGSize output) {
    bool resize = !CGRectEqualToRect(rect, {CGPointZero, coded}) || !CGSizeEqualToSize(coded, output);
    if (!p5 && !resize) return nal;
    Bytes raw = unescape((const uint8_t *)nal.bytes, nal.length);
    while (!raw.empty() && !raw.back()) raw.pop_back();
    auto table = av_crc_get_table(AV_CRC_32_IEEE);
    if (raw.size() < 6 || raw.back() != 0x80 || av_crc(table, UINT32_MAX, raw.data()+1, raw.size()-2)) return nil;
    raw.resize(raw.size()-5);
    Bits src{raw};
    bool hasDM;
    if (!src.skipMapping(hasDM)) return nil;
    if (!hasDM) return p5 ? nil : nal;
    size_t ids = src.pos;
    src.ue(); src.ue(); src.ue();
    Bytes converted;
    Bits dst{converted};
    if (p5) profile81(dst, src, ids);
    else src.pos += 509; // matrix, signal description and source display
    size_t start = src.pos;
    unsigned count = src.ue();
    if (!src.valid) return nil;
    size_t end = src.pos;
    src.align();
    if (p5) {
        Bits blocks{raw, start};
        dst.copy(blocks, end-start);
        converted.insert(converted.end(), raw.begin()+src.pos/8, raw.end());
    }
    Bytes &result = p5 ? converted : raw;
    Bits blocks{result, p5 ? (dst.pos+7)/8*8 : src.pos};
    bool changed = p5;
    for (unsigned i = 0; resize && i < count; ++i) {
        unsigned length = blocks.ue(), level = blocks.get(8);
        if (!blocks.valid || blocks.pos + size_t(length)*8 > result.size()*8) return nil;
        if (level == 5) {
            if (length != 7) return nil;
            double crop[] = {rect.origin.x, coded.width-CGRectGetMaxX(rect), rect.origin.y, coded.height-CGRectGetMaxY(rect)};
            Bits update = blocks;
            for (int j = 0; j < 4; ++j) {
                double scale = j < 2 ? output.width/rect.size.width : output.height/rect.size.height;
                int old = blocks.get(13);
                int value = std::max(0, int(std::round((old-crop[j])*scale)));
                if (value > 8191) return nil;
                update.put(value, 13);
                changed |= old != value;
            }
            break;
        }
        blocks.pos += size_t(length)*8;
    }
    if (!changed) return nal;
    uint32_t crc = av_crc(table, UINT32_MAX, result.data()+1, result.size()-1);
    for (int i = 0; i < 4; ++i) result.push_back(crc >> (8*i));
    result.push_back(0x80);
    return escape(62, result);
}

NSData *doviConfiguration(int compatibility, CGSize size, double fps) {
    // Dolby Vision profiles and levels, maximum width and luma samples per second.
    static constexpr struct { int width; int64_t rate; } limits[] = {
        {1280, 22118400}, {1280, 27648000}, {1920, 49766400}, {2560, 62208000},
        {3840, 124416000}, {3840, 199065600}, {3840, 248832000}, {3840, 398131200},
        {3840, 497664000}, {3840, 995328000}, {7680, 995328000}, {7680, 1990656000}, {7680, 3981312000}
    };
    int level = 0;
    for (auto limit : limits) {
        ++level;
        if (size.width > limit.width || size.width*size.height*fps > limit.rate) continue;
        uint8_t record[24] = {1, 0};
        AV_WB16(record+2, (8 << 9) | (level << 3) | 5);
        record[4] = compatibility << 4;
        return [NSData dataWithBytes:record length:sizeof(record)];
    }
    return nil;
}

CMVideoFormatDescriptionRef doviFormat(CMVideoFormatDescriptionRef format, NSData *configuration) {
    if (!configuration) return nullptr;
    NSMutableDictionary *extensions = [(__bridge NSDictionary *)CMFormatDescriptionGetExtensions(format) mutableCopy];
    [extensions removeObjectForKey:(id)kCMFormatDescriptionExtension_VerbatimSampleDescription];
    id key = (id)kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms;
    NSMutableDictionary *atoms = [extensions[key] mutableCopy];
    atoms[@"dvvC"] = configuration;
    extensions[key] = atoms;
    CMVideoDimensions size = CMVideoFormatDescriptionGetDimensions(format);
    CMVideoFormatDescriptionRef result = nullptr;
    CMVideoFormatDescriptionCreate(nullptr, CMFormatDescriptionGetMediaSubType(format), size.width, size.height,
                                   (__bridge CFDictionaryRef)extensions, &result);
    return result;
}

CMSampleBufferRef injectMetadata(CMSampleBufferRef sample, CMVideoFormatDescriptionRef format,
                                 const CMSampleTimingInfo &timing, const DynamicMetadata &metadata) {
    NSDictionary *atoms = (__bridge NSDictionary *)CMFormatDescriptionGetExtension(format,
        kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms);
    NSData *hvcc = atoms[@"hvcC"];
    if (hvcc.length < 22) return nullptr;
    int width = (((const uint8_t *)hvcc.bytes)[21] & 3) + 1;
    CMBlockBufferRef input = CMSampleBufferGetDataBuffer(sample);
    size_t size = CMBlockBufferGetDataLength(input);
    size_t length = size;
    for (NSData *nal : {metadata.sei, metadata.rpu}) if (nal) {
        if (nal.length >= (1ULL << (8*width))) return nullptr;
        length += width + nal.length;
    }
    CMBlockBufferRef block = nullptr;
    if (CMBlockBufferCreateWithMemoryBlock(nullptr, nullptr, length, kCFAllocatorDefault, nullptr,
                                          0, length, kCMBlockBufferAssureMemoryNowFlag, &block)) return nullptr;
    char *base = nullptr;
    CMSampleBufferRef result = nullptr;
    auto build = [&] {
        if (CMBlockBufferGetDataPointer(block, 0, nullptr, nullptr, &base)) return;
        auto dst = (uint8_t *)base;
        auto add = [&](NSData *nal) {
            for (int i = width-1; i >= 0; --i) *dst++ = nal.length >> (8*i);
            memcpy(dst, nal.bytes, nal.length);
            dst += nal.length;
        };
        size_t start = 0;
        if (metadata.sei) {
            // Leave AUD, parameter sets and existing prefix messages before the new SEI.
            for (;;) {
                uint8_t prefix[5];
                if (CMBlockBufferCopyDataBytes(input, start, width+1, prefix)) return;
                size_t n = 0;
                for (int i = 0; i < width; ++i) n = (n << 8) | prefix[i];
                if (n < 2 || n > size-start-width) return;
                if (((prefix[width] >> 1) & 63) < 32) break;
                start += width+n;
            }
            if (start && CMBlockBufferCopyDataBytes(input, 0, start, dst)) return;
            dst += start;
            add(metadata.sei);
        }
        if (CMBlockBufferCopyDataBytes(input, start, size-start, dst)) return;
        dst += size-start;
        if (metadata.rpu) add(metadata.rpu);
        if (CMSampleBufferCreateReady(nullptr, block, format, 1, 1, &timing, 1, &length, &result)) return;
        CMPropagateAttachments(sample, result);
        NSArray *attachments = (__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sample, false);
        if (attachments.count) {
            NSArray *copy = (__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(result, true);
            [copy.firstObject addEntriesFromDictionary:attachments.firstObject];
        }
    };
    build();
    CFRelease(block);
    return result;
}

bool DynamicSegment::write(NSURL *url) const {
    // Intern each payload independently. A scene can have a constant RPU
    // and a different HDR10+ message on every picture (or the reverse).
    NSMutableDictionary<NSData *, NSNumber *> *index = [NSMutableDictionary dictionary];
    NSMutableArray *payloads = [NSMutableArray arrayWithObject:[NSData data]];
    auto intern = [&](NSData *data) -> NSNumber * {
        if (!data) return @0;
        if (!index[data]) {
            index[data] = @(payloads.count);
            [payloads addObject:data];
        }
        return index[data];
    };
    NSMutableArray *rows = [NSMutableArray arrayWithCapacity:pictures.size()];
    for (auto &[pts, picture] : pictures)
        [rows addObject:@[@(pts), intern(picture.rpu), intern(picture.sei)]];
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:@[payloads, rows]
        format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
    return [data writeToURL:url options:0 error:nil];
}

bool DynamicSegment::read(NSURL *url) {
    NSArray *file = [NSArray arrayWithContentsOfURL:url error:nil];
    if (file.count != 2) return false;
    NSArray *payloads = file[0];
    for (NSArray *row in file[1]) {
        if (row.count != 3) return false;
        NSUInteger rpu = [row[1] unsignedIntegerValue], sei = [row[2] unsignedIntegerValue];
        if (rpu >= payloads.count || sei >= payloads.count) return false;
        pictures[[row[0] longLongValue]] = {rpu ? payloads[rpu] : nil, sei ? payloads[sei] : nil};
    }
    return !pictures.empty();
}
} // namespace sp::offline

// Compile the player's reconstruction functions and our P010 store in the same
// library. No display curve, scene trim or intermediate RGB surface.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wc23-extensions"
static NSString *p5Source() {
    static const unsigned char video[] = {
#embed "../../MediaCore/Shaders/Video.metal"
    };
    NSString *source = [[NSString alloc] initWithBytes:video length:sizeof(video) encoding:NSUTF8StringEncoding];
    return [source stringByAppendingString:@R"metal(
kernel void offlineP5(texture2d<float> y [[texture(0)]], texture2d<float> uv [[texture(1)]],
                      texture2d<float, access::write> luma [[texture(2)]],
                      texture2d<float, access::write> chroma [[texture(3)]],
                      constant DoviUniforms &dv [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {
    int4 meta = int4(10, y.get_width(), y.get_height(), 0);
    float2 sum = 0;
    for (uint j = 0; j < 2; ++j) for (uint i = 0; i < 2; ++i) {
        uint2 q = 2*p + uint2(i,j);
        float3 raw = doviSourceSignal(y, uv, uv, q, meta);
        float3 lin = doviReconstruct(raw, (float2(q)+0.5)/float2(meta.yz), y, uv, dv);
        float3 pq = saturate(float3(oetfPQ(lin.r), oetfPQ(lin.g), oetfPQ(lin.b)));
        float l = dot(pq, float3(0.2627, 0.6780, 0.0593));
        luma.write(float4(round(64 + 876*l) * (64.0/65535)), q);
        sum += (pq.br - l) / float2(1-0.0593, 1-0.2627);
    }
    chroma.write(float4(round(512 + 112*sum) * (64.0/65535), 0, 0), p);
}
)metal"];
}
#pragma clang diagnostic pop

@implementation SPOfflineP5 {
    std::unique_ptr<sp::DoviParser> _parser;
    id<MTLCommandQueue> _queue;
    id<MTLComputePipelineState> _pipeline;
}

- (instancetype)init {
    if ((self = [super init])) {
        _parser = std::make_unique<sp::DoviParser>(5);
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        id<MTLLibrary> library = [device newLibraryWithSource:p5Source() options:nil error:nil];
        id<MTLFunction> kernel = [library newFunctionWithName:@"offlineP5"];
        if (!kernel || !(_pipeline = [device newComputePipelineStateWithFunction:kernel error:nil]) ||
            !(_queue = [device newCommandQueue])) return nil;
    }
    return self;
}

static bool parse(sp::DoviParser &parser, NSData *rpu, sp::DoviReshape &reshape) {
    return rpu && parser.parse({{(const uint8_t *)rpu.bytes, rpu.length}}, reshape) == sp::DoviParser::Result::Valid;
}

- (void)skip:(NSData *)rpu {
    sp::DoviReshape reshape;
    parse(*_parser, rpu, reshape);
}

- (BOOL)convert:(CVPixelBufferRef)source into:(CVPixelBufferRef)output rpu:(NSData *)rpu {
    sp::DoviReshape reshape;
    if (!parse(*_parser, rpu, reshape)) return NO;
    float uniforms[sp::dovi_gpu::FloatCount];
    sp::doviToGpuFloats(reshape, uniforms);
    id<MTLCommandBuffer> command = [_queue commandBuffer];
    id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
    [encoder setComputePipelineState:_pipeline];
    [encoder setBytes:uniforms length:sizeof(uniforms) atIndex:0];
    for (int i = 0; i < 4; ++i) {
        CVPixelBufferRef pixels = i < 2 ? source : output;
        int plane = i % 2;
        auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:plane ? MTLPixelFormatRG16Unorm : MTLPixelFormatR16Unorm
            width:CVPixelBufferGetWidthOfPlane(pixels, plane) height:CVPixelBufferGetHeightOfPlane(pixels, plane) mipmapped:NO];
        desc.storageMode = MTLStorageModeShared;
        desc.usage = i < 2 ? MTLTextureUsageShaderRead : MTLTextureUsageShaderWrite;
        auto texture = [_queue.device newTextureWithDescriptor:desc iosurface:CVPixelBufferGetIOSurface(pixels) plane:plane];
        if (!texture) { [encoder endEncoding]; return NO; }
        [encoder setTexture:texture atIndex:i];
    }
    [encoder dispatchThreads:MTLSizeMake(CVPixelBufferGetWidth(source)/2, CVPixelBufferGetHeight(source)/2, 1)
       threadsPerThreadgroup:MTLSizeMake(_pipeline.threadExecutionWidth, 4, 1)];
    [encoder endEncoding];
    [command commit];
    [command waitUntilCompleted];
    return command.status == MTLCommandBufferStatusCompleted;
}
@end
