#pragma once

#import <Metal/Metal.h>
#import "SPFRCEngine.h"
#include "SPFileOutputPool.hpp"
#include <memory>
#include <cmath>

// Each file or live session owns one guide on its serial queue. Every
// normal field starts from two originals and the Apple midpoint for that
// pair. The early game quarter may use the two originals while VT runs.
// No rendered output is fed back into VT.
class SPFileMotionGuide {
    static constexpr int levels = 5; // Top level of spGuideSearch.
    int width, height;
    id<MTLCommandQueue> queue;
    id<MTLComputePipelineState> pyramid, search, phase, quarterSearch, quarterPhase;
    id<MTLTexture> luma[levels], vectors[levels];
    CVMetalTextureCacheRef cache = nullptr;

    id<MTLTexture> plane(CVPixelBufferRef image, int index, NSMutableArray *views) {
        CVMetalTextureRef view = nullptr;
        auto format = index ? MTLPixelFormatRG8Unorm : MTLPixelFormatR8Unorm;
        if (CVMetalTextureCacheCreateTextureFromImage(nullptr, cache, image, nullptr, format,
                CVPixelBufferGetWidthOfPlane(image,index), CVPixelBufferGetHeightOfPlane(image,index), index, &view) != kCVReturnSuccess) return nil;
        auto texture = CVMetalTextureGetTexture(view);
        [views addObject:CFBridgingRelease(view)];
        return texture;
    }

    SPFileMotionGuide(int w, int h) : width(w), height(h) {}
public:
    SPFileMotionGuide(const SPFileMotionGuide &) = delete;
    SPFileMotionGuide &operator=(const SPFileMotionGuide &) = delete;
    ~SPFileMotionGuide() { if (cache) CFRelease(cache); }

    static std::unique_ptr<SPFileMotionGuide> make(id<MTLDevice> device, id<MTLLibrary> library, int w, int h,
                                                    bool gameQuarter=false) {
        if (!device || !library || w<16 || h<16 || ((w|h)&1)) return {};
        auto result = std::unique_ptr<SPFileMotionGuide>(new SPFileMotionGuide(w,h));
        auto kernel = [&](NSString *name) -> id<MTLComputePipelineState> {
            auto fn = [library newFunctionWithName:name];
            return fn ? [device newComputePipelineStateWithFunction:fn error:nil] : nil;
        };
        result->pyramid = kernel(@"spGuideLuma");
        result->search = kernel(@"spGuideSearch");
        result->phase = kernel(@"spGuidePhase");
        if (gameQuarter) {
            result->quarterSearch = kernel(@"spQuarterSearch");
            result->quarterPhase = kernel(@"spQuarterPhase");
        }
        result->queue = [device newCommandQueue];
        if (!result->pyramid || !result->search || !result->phase || !result->queue ||
            CVMetalTextureCacheCreate(nullptr, nullptr, device, nullptr, &result->cache) != kCVReturnSuccess) return {};
        auto texture = [&](int x, int y, MTLPixelFormat format) {
            auto d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:x height:y mipmapped:NO];
            d.storageMode = MTLStorageModePrivate;
            d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
            return [device newTextureWithDescriptor:d];
        };
        // Both searches share scratch storage on the engine's serial
        // queue. Only the early quarter needs the reverse field in zw.
        const auto format = result->quarterSearch && result->quarterPhase
            ? MTLPixelFormatRGBA16Float : MTLPixelFormatRG16Float;
        for (int i=0; i<levels; ++i) {
            result->luma[i] = texture(w,h,MTLPixelFormatRGBA8Unorm);
            w=(w+1)/2; h=(h+1)/2;
            // The finest field refines the same grid as level 1, using
            // original-pitch samples. Luma and output keep the source size.
            result->vectors[i] = texture(i ? w : (w+1)/2, i ? h : (h+1)/2, format);
            if (!result->luma[i] || !result->vectors[i]) return {};
        }
        return result;
    }

    // Keep a separate, valid VT group for retries. Reject endpoints and
    // collisions instead of silently inventing or dropping a picture.
    static NSArray<NSNumber *> *nativePhases(NSArray<NSNumber *> *positions, bool allowContinuous) {
        if (!positions.count || positions.count>4) return nil;
        NSMutableArray<NSNumber *> *rounded = nil;
        int prior=0;
        NSUInteger index=0;
        for (NSNumber *position in positions) {
            const double p=position.doubleValue;
            if (!(p>0 && p<1)) return nil;
            const int eighth=int(std::lround(p*8));
            if (eighth<=prior || eighth>=8) return nil;
            if (p*8!=eighth) {
                if (!allowContinuous) return nil;
                if (!rounded) rounded=[positions mutableCopy];
                rounded[index]=@(eighth/8.);
            }
            prior=eighth;
            ++index;
        }
        return rounded ?: positions;
    }

    uint64_t allocatedBytes() const {
        uint64_t total = 0;
        for (int i=0; i<levels; ++i) total += luma[i].allocatedSize + vectors[i].allocatedSize;
        return total;
    }

    enum class Midpoint { native, halfGuide, fittedGame };

    SPOwnedPixelBuffer *firstQuarter(CVPixelBufferRef a, CVPixelBufferRef b, SPFileOutputPool &pool) {
        if (!quarterSearch || !quarterPhase || !a || !b) return nil;
        return renderGroup(a,nil,b,@[@.25],pool,Midpoint::native,true).firstObject;
    }

    NSArray<SPOwnedPixelBuffer *> *render(CVPixelBufferRef a, SPOwnedPixelBuffer *mid, CVPixelBufferRef b,
                                          NSArray<NSNumber *> *phases, SPFileOutputPool &pool,
                                          Midpoint mode=Midpoint::native) {
        return renderGroup(a,mid,b,phases,pool,mode,false);
    }

private:
    NSArray<SPOwnedPixelBuffer *> *renderGroup(CVPixelBufferRef a, SPOwnedPixelBuffer *mid, CVPixelBufferRef b,
                                               NSArray<NSNumber *> *phases, SPFileOutputPool &pool,
                                               Midpoint mode, bool early) {
        // Files return requested midpoints from the normal restoration
        // path. Only a live game reconstructs the midpoint in this pass.
        if (mode==Midpoint::halfGuide && [phases containsObject:@0.5]) return nil;
        const auto format = CVPixelBufferGetPixelFormatType(a);
        if (format!=kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange &&
            format!=kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) return nil;
        auto views = [NSMutableArray array];
        id<MTLTexture> y[3], uv[3];
        CVPixelBufferRef frames[] = {a,mid.buffer,b};
        for (int i=0; i<3; ++i) {
            // Keep the same packed luma layout. The two-endpoint search
            // only reads red and blue. Green equals red for the still mask.
            if (early && i==1) {
                y[i]=y[0]; uv[i]=uv[0];
                continue;
            }
            auto buffer=frames[i];
            if (!buffer || CVPixelBufferGetPixelFormatType(buffer)!=format ||
                !CVPixelBufferGetIOSurface(buffer)) return nil;
            const size_t w=CVPixelBufferGetWidth(buffer), h=CVPixelBufferGetHeight(buffer);
            if (i==1 && mode==Midpoint::fittedGame) {
                if (w>size_t(width) || h>size_t(height) || w*2<size_t(width) || h*2<size_t(height) ||
                    (w|h)&1) return nil;
            } else {
                const int scale=i==1 && mode==Midpoint::halfGuide ? 2 : 1;
                if (w*scale!=size_t(width) || h*scale!=size_t(height)) return nil;
            }
            y[i]=plane(buffer,0,views);
            uv[i]=plane(buffer,1,views);
            if (!y[i] || !uv[i]) return nil;
        }
        auto command = [queue commandBuffer];
        auto encode = [&](id<MTLComputePipelineState> kernel, id<MTLTexture> target,
                          std::initializer_list<id<MTLTexture>> textures, const auto &parameter) {
            auto encoder = [command computeCommandEncoder];
            if (!encoder) return false;
            [encoder setComputePipelineState:kernel];
            [encoder setBytes:&parameter length:sizeof(parameter) atIndex:0];
            NSUInteger slot=0;
            for (auto texture:textures) [encoder setTexture:texture atIndex:slot++];
            [encoder dispatchThreads:MTLSizeMake(target.width,target.height,1)
                 threadsPerThreadgroup:MTLSizeMake(16,8,1)];
            [encoder endEncoding];
            return true;
        };
        for (int i=0; i<levels; ++i)
            if (!encode(pyramid,luma[i],{y[0],y[1],y[2],i ? luma[i-1] : y[0],luma[i]},i)) return nil;
        for (int i=levels-1; i>=0; --i)
            if (!encode(early ? quarterSearch : search,vectors[i],{luma[i],i+1<levels ? vectors[i+1] : luma[i],vectors[i]},i)) return nil;

        auto outputs = [NSMutableArray arrayWithCapacity:phases.count];
        for (NSNumber *position in phases) {
            if (position.doubleValue == .5 && mode==Midpoint::native) {
                [outputs addObject:mid];
                continue;
            }
            auto frame = pool.createRaw(format,width,height);
            if (!frame) return nil;
            [outputs addObject:[[SPOwnedPixelBuffer alloc] initWithBufferNoCopy:frame]];
            SPFileOutputPool::copyImageTags(a,frame);
            auto l=plane(frame,0,views), c=plane(frame,1,views);
            if (!l || !c || !encode(early ? quarterPhase : phase,c,{luma[0],uv[0],uv[1],uv[2],vectors[0],l,c,luma[3]},position.floatValue)) return nil;
        }
        [command commit];
        [command waitUntilCompleted];
        // Keep all CVMetalTexture wrappers alive through GPU completion.
        [views removeAllObjects];
        return command.status == MTLCommandBufferStatusCompleted ? outputs : nil;
    }
};
