#pragma once
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

// One owner per single-in-flight scaler. CV retains outstanding surfaces across
// range changes and only recycles outputs after the last consumer releases them.
class SPFileOutputPool {
    CVPixelBufferPoolRef pool = nullptr;
    OSType range = 0;
    int poolWidth = 0, poolHeight = 0;
public:
    SPFileOutputPool() = default;
    SPFileOutputPool(const SPFileOutputPool &) = delete;
    SPFileOutputPool &operator=(const SPFileOutputPool &) = delete;
    ~SPFileOutputPool() { if (pool) CFRelease(pool); }

    // A conversion buffer can have a different format from the decoded frame.
    // Its caller supplies the current color tags, never those of a previous use.
    CVPixelBufferRef createRaw(OSType format, int width, int height) {
        if (!pool || range != format || poolWidth != width || poolHeight != height) {
            if (pool) { CFRelease(pool); pool = nullptr; }
            NSDictionary *attrs = @{(id)kCVPixelBufferWidthKey:@(width), (id)kCVPixelBufferHeightKey:@(height),
                                    (id)kCVPixelBufferPixelFormatTypeKey:@(format),
                                    (id)kCVPixelBufferIOSurfacePropertiesKey:@{}, (id)kCVPixelBufferMetalCompatibilityKey:@YES};
            if (CVPixelBufferPoolCreate(nullptr, nullptr, (__bridge CFDictionaryRef)attrs, &pool) != kCVReturnSuccess) return nullptr;
            range = format; poolWidth = width; poolHeight = height;
        }
        CVPixelBufferRef result = nullptr;
        if (CVPixelBufferPoolCreatePixelBuffer(nullptr, pool, &result) != kCVReturnSuccess) return nullptr;
        CVBufferRemoveAllAttachments(result);
        return result;
    }

    // Keep source color tags but omit geometry that no longer applies after scaling.
    CVPixelBufferRef create(CVPixelBufferRef source, int width, int height) {
        CVPixelBufferRef result = createRaw(CVPixelBufferGetPixelFormatType(source), width, height);
        if (!result) return nullptr;
        CVBufferPropagateAttachments(source, result);
        CVBufferRemoveAttachment(result, kCVImageBufferCleanApertureKey);
        CVBufferRemoveAttachment(result, kCVImageBufferPreferredCleanApertureKey);
        CVBufferRemoveAttachment(result, kCVImageBufferDisplayDimensionsKey);
        return result;
    }
};
