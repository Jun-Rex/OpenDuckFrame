#pragma once
#import "SPOfflineInternal.hpp"
#include <map>

struct AVFrame;

namespace sp::offline {
// Complete HEVC NALs, without the sample's length prefix.
struct DynamicMetadata {
    NSData *rpu = nil, *sei = nil;
};
NSData *frameRPU(const AVFrame *frame);
NSData *hdr10PlusSEI(const AVFrame *frame);
NSData *outputRPU(NSData *nal, bool profile5, CGSize coded, CGRect aperture, CGSize output);
NSData *doviConfiguration(int compatibility, CGSize size, double fps);
CMVideoFormatDescriptionRef doviFormat(CMVideoFormatDescriptionRef format, NSData *configuration) CF_RETURNS_RETAINED;
CMSampleBufferRef injectMetadata(CMSampleBufferRef sample, CMVideoFormatDescriptionRef format,
                                 const CMSampleTimingInfo &timing, const DynamicMetadata &metadata) CF_RETURNS_RETAINED;

// The writer sees presentation order. The passthrough reader sees decode order.
// Keep just one segment on each side of that boundary.
struct DynamicSegment {
    std::map<int64_t, DynamicMetadata> pictures;
    bool write(NSURL *url) const;
    bool read(NSURL *url);
};
}

@interface SPOfflineP5 : NSObject
/// Pictures before a clip. The ones in it may refer to their mapping.
- (void)skip:(NSData *)rpu;
- (BOOL)convert:(CVPixelBufferRef)source into:(CVPixelBufferRef)output rpu:(NSData *)rpu;
@end
