#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <array>
#include <cassert>
#include <cmath>
#include <cstdio>

// Match the 8-byte value bound at fragment slot 0 by SPLivePreviewView.
struct Look { uint16_t mask = 0, sharpness = 0; float white = 1; };
constexpr int size = 16;
using Pixels = std::array<float, size * size * 4>;

int main(int argc, char **argv) { @autoreleasepool {
    assert(argc==2);
    auto device = MTLCreateSystemDefaultDevice();
    auto queue = [device newCommandQueue];
    NSError *error = nil;
    auto source = [NSString stringWithContentsOfFile:@(argv[1]) encoding:NSUTF8StringEncoding error:&error];
    auto lib = source ? [device newLibraryWithSource:source options:nil error:&error] : nil;
    if (!lib) { NSLog(@"Failed to load live shaders: %@", error); return 1; }
    auto makeTexture = [&](MTLPixelFormat format, int edge, MTLTextureUsage usage) {
        auto d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:edge height:edge mipmapped:NO];
        d.storageMode = MTLStorageModeShared;
        d.usage = usage;
        return [device newTextureWithDescriptor:d];
    };
    auto input = makeTexture(MTLPixelFormatBGRA8Unorm, size, MTLTextureUsageShaderRead);
    std::array<uint32_t, size * size> gray;
    gray.fill(0xff808080);
    auto upload = [&] {
        [input replaceRegion:MTLRegionMake2D(0,0,size,size) mipmapLevel:0 withBytes:gray.data() bytesPerRow:size*4];
    };
    upload();

    for (bool extended : {false, true}) for (bool lanczos : {false, true}) {
        auto format = extended ? MTLPixelFormatRGBA16Float : MTLPixelFormatBGRA8Unorm;
        auto output = makeTexture(format, size, MTLTextureUsageRenderTarget);
        MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
        desc.colorAttachments[0].pixelFormat = format;
        desc.vertexFunction = [lib newFunctionWithName:@"spPresentVertex"];
        desc.fragmentFunction = [lib newFunctionWithName:lanczos ? @"spAirPresentLanczos" : @"spPresentFragment"];
        auto pipeline = [device newRenderPipelineStateWithDescriptor:desc error:&error];
        assert(input && output && pipeline);
        auto readback = [&](Look look, bool split = false, float shift = 0) {
            const float quad[] = {-1,1,shift,0, -1,-1,shift,1, 1,1,1+shift,0, 1,-1,1+shift,1};
            auto command = [queue commandBuffer];
            auto pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture = output;
            pass.colorAttachments[0].storeAction = MTLStoreActionStore;
            auto encoder = [command renderCommandEncoderWithDescriptor:pass];
            [encoder setRenderPipelineState:pipeline];
            [encoder setVertexBytes:quad length:sizeof(quad) atIndex:0];
            [encoder setFragmentTexture:input atIndex:0];
            for (int i=0; i<(split ? 2 : 1); ++i) {
                if (i) {
                    [encoder setScissorRect:{0,0,size/2,size}];
                    look = {};
                }
                [encoder setFragmentBytes:&look length:sizeof(look) atIndex:0];
                [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            }
            [encoder endEncoding];
            [command commit];
            [command waitUntilCompleted];
            assert(command.status==MTLCommandBufferStatusCompleted);
            Pixels values;
            if (extended) {
                std::array<__fp16, size * size * 4> data;
                [output getBytes:data.data() bytesPerRow:size*8 fromRegion:MTLRegionMake2D(0,0,size,size) mipmapLevel:0];
                for (size_t i=0;i<values.size();++i) values[i]=data[i];
            } else {
                std::array<uint8_t, size * size * 4> data;
                [output getBytes:data.data() bytesPerRow:size*4 fromRegion:MTLRegionMake2D(0,0,size,size) mipmapLevel:0];
                // Compare RGBA on both paths. The SDR target stores BGRA.
                for (size_t i=0;i<values.size();i+=4) {
                    values[i]=data[i+2]/255.f; values[i+1]=data[i+1]/255.f;
                    values[i+2]=data[i]/255.f; values[i+3]=data[i+3]/255.f;
                }
            }
            return values;
        };
        gray.fill(0xff808080);
        upload();
        const auto plain = readback({});
        for (size_t i=0;i<plain.size();++i)
            assert(fabs(plain[i] - (i%4==3 ? 1.f : 128.f/255.f)) < .002f);
        const auto scan = readback({2}), grid = readback({4}), crt = readback({1});
        assert(scan[0]==plain[0] && scan[4*size]<0.81f*plain[4*size]);
        assert(grid[0]==plain[0] && grid[3*4]<0.86f*plain[3*4]);
        assert(crt[0]>crt[1] && crt[0]<plain[0]);
        const auto compare = readback({7,1000,extended ? 1.3f : 1.f},true);
        for (int i=0;i<size*size;++i) {
            for (int c=0;c<3;++c) {
                int j=i*4+c;
                if (i%size<size/2) assert(compare[j]==plain[j]);
                else assert(compare[j]<=plain[j]+.002f);
            }
        }
        assert(compare[(size*size-1)*4]<.75f*plain[0]);
        gray[7]=0xff000000;gray[8]=0xffc0c0c0;gray[9]=0xffffffff;
        upload();
        const auto sharp = readback({0,1000});
        assert(sharp[8*4]>.81f && sharp[8*4]<=1.f);
        assert(sharp[7*4]==0 && sharp[9*4]==1);
        if (!lanczos) {
            const auto nearest = readback({8},false,.375f/size);
            const auto smooth = readback({},false,.375f/size);
            assert(nearest[7*4]==0 && smooth[7*4]>.2f);
        }
        if (extended) {
            const auto hdr = readback({0,0,1.3f});
            assert(fabs(hdr[9*4]-1.3f)<.002f && hdr[0]==plain[0] && hdr[7*4]==0);
            const auto hdrCompare = readback({0,0,1.3f},true);
            assert(hdrCompare[9*4]>1 && hdrCompare[0]==plain[0]);
        }
    }
    puts("Live look: SDR and float targets, linear and Lanczos, nearest, masks, sharpening, split and highlight ceiling passed.");
}}
