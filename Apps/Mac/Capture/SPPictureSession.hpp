#pragma once
#include "SPPlaybackBars.hpp"
#include <cmath>
#include "SPFileOutputPool.hpp"
#import "SPFRCEngine.h"

namespace sp::picture {
inline NSString *const SPLLErrorDomain = @"app.openduckframe.lowlatency";
inline bool rejectedSize(NSError *error) {
    if (@available(macOS 26.0, *))
        return ([error.domain isEqual:VTFrameProcessorErrorDomain] && error.code==VTFrameProcessorUnsupportedResolution) ||
               ([error.domain isEqual:SPLLErrorDomain] && error.code==6); // configuration rejected
    return false;
}

inline BarRect lowLatencyArea(BarRect requested, BarRect full) {
    if (@available(macOS 26.0, *))
        return supported(requested,full,VTLowLatencyFrameInterpolationConfiguration.class);
    return full;
}

inline CGSize fullInferenceSize(BarRect full, BarRect active, CGSize inference) {
    if (active==full) return inference;
    return CGSizeMake(std::round(full.width()*inference.width/active.width()),
                      std::round(full.height()*inference.height/active.height()));
}

// Input pools belong to the serial submitter. Keep the owned crop of B,
// never the borrowed capture, for the adjacent pair and split phase groups.
class Inputs {
    SPFileOutputPool pool;
    struct Crop {
        FrameKey key;
        BarRect rect{};
        SPOwnedPixelBuffer *image=nil;
    };
    // Prefetch can already have C when the generator requests B/C.
    Crop previous, last;
public:
    void reset() { previous={}; last={}; pool.clear(); }
    SPOwnedPixelBuffer *crop(Buffer source, BarRect area, CMTime time) {
        if (area==extent(source)) return [[SPOwnedPixelBuffer alloc] initRetainingBuffer:source];
        FrameKey next(source,time);
        for (auto item : {&last,&previous})
            if (next==item->key && area==item->rect) return item->image;
        auto b=pool.create(source,area.width(),area.height());
        if (!b) return nil;
        auto box=[[SPOwnedPixelBuffer alloc] initWithBufferNoCopy:b];
        Pixels src(source), dst(b,0);
        if (!src.buffer || !dst.buffer) return nil;
        int bytes=src.bgra ? 4 : tenBit(CVPixelBufferGetPixelFormatType(source)) ? 2 : 1;
        for (int p=0;p<(src.bgra ? 1:2);++p) {
            auto s=src.pitch(p), t=dst.pitch(p);
            auto from=src.base(p)+(area.top>>p)*s+area.left*bytes, to=dst.base(p);
            for (int row=0;row<(area.height()>>p);++row) {
                memcpy(to,from,area.width()*bytes);
                from+=s; to+=t;
            }
        }
        previous=last;
        last={next,area,box};
        return box;
    }
};

class Outputs {
    SPFileOutputPool pool, converted;
    VTPixelTransferSessionRef transfer=nullptr;

    SPOwnedPixelBuffer *convert(Buffer source, OSType format, BarRect size) {
        if (CVPixelBufferGetPixelFormatType(source)==format && extent(source)==size)
            return [[SPOwnedPixelBuffer alloc] initRetainingBuffer:source];
        if (!transfer && VTPixelTransferSessionCreate(nullptr,&transfer)) return nil;
        auto b=converted.createRaw(format,size.right,size.bottom);
        if (!b) return nil;
        auto box=[[SPOwnedPixelBuffer alloc] initWithBufferNoCopy:b];
        if (VTPixelTransferSessionTransferImage(transfer,source,b)) return nil;
        SPFileOutputPool::copyImageTags(source,b);
        return box;
    }

public:
    ~Outputs() { if (transfer) CFRelease(transfer); }
    NSArray<SPOwnedPixelBuffer *> *restore(NSArray<SPOwnedPixelBuffer *> *frames, NSArray<NSNumber *> *phases,
                                          Buffer a, Buffer b, PicturePair pair, BarRect active, OSType format,
                                          SPOwnedPixelBuffer *delivered=nil) {
        auto full=extent(a);
        if (active==full && pair.a==full && pair.b==full) return frames;
        // Live SR keeps the full field of view at inference size. Its supplied
        // originals are usually already prescaled by the live processor.
        auto size=active==full ? extent(frames.firstObject.buffer) : full;
        NSMutableArray *result=[NSMutableArray arrayWithCapacity:frames.count];
        SPOwnedPixelBuffer *left=nil, *right=nil;
        for (NSUInteger i=0;i<frames.count;++i) {
            // A game quarter already handed to the presenter must stay immutable.
            if (frames[i]==delivered) { [result addObject:delivered]; continue; }
            double phase=phases[i].doubleValue;
            auto visible=active.intersect(pair.visible(phase));
            if (size!=full) visible=visible.scaled(full.right,full.bottom,size.right,size.bottom);
            if (phase<=.5 && !left) left=convert(a,format,size);
            if (phase>.5 && !right) right=convert(b,format,size);
            auto src=phase<=.5 ? left : right;
            if (!src) return nil;
            if (active==full) {
                if (!compose(frames[i].buffer,src.buffer,visible)) return nil;
                [result addObject:frames[i]];
            } else {
                auto middle=convert(frames[i].buffer,format,extent(frames[i].buffer));
                if (!middle) return nil;
                auto dst=pool.createRaw(format,full.right,full.bottom);
                if (!dst) return nil;
                [result addObject:[[SPOwnedPixelBuffer alloc] initWithBufferNoCopy:dst]];
                if (!compose(dst,src.buffer,visible,middle.buffer,active)) return nil;
                SPFileOutputPool::copyImageTags(middle.buffer,dst);
                CVBufferRemoveAttachment(dst,kCVImageBufferCleanApertureKey);
                CVBufferRemoveAttachment(dst,kCVImageBufferPreferredCleanApertureKey);
                CVBufferRemoveAttachment(dst,kCVImageBufferDisplayDimensionsKey);
            }
        }
        return result;
    }
};
}
