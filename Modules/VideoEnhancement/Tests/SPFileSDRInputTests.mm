#include "SPFileSDRInput.hpp"
#include "SPFilePrecision.hpp"
#include <algorithm>
#include <array>
#include <cassert>
#include <chrono>
#include <cstdio>
#include <thread>

constexpr OSType video10 = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange;
constexpr OSType full10 = kCVPixelFormatType_420YpCbCr10BiPlanarFullRange;
constexpr OSType video8 = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
constexpr OSType full8 = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;

static uint16_t sample(size_t x, size_t y, size_t plane) {
    return (x + 19*y + 127*plane) % 1024;
}

static void tag709(CVPixelBufferRef b) {
    CVBufferSetAttachment(b,kCVImageBufferColorPrimariesKey,kCVImageBufferColorPrimaries_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(b,kCVImageBufferYCbCrMatrixKey,kCVImageBufferYCbCrMatrix_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(b,kCVImageBufferTransferFunctionKey,kCVImageBufferTransferFunction_ITU_R_709_2,kCVAttachmentMode_ShouldNotPropagate);
}

static CVPixelBufferRef fixture(OSType format, int width, int height) {
    CVPixelBufferRef b = nullptr;
    assert(CVPixelBufferCreate(nullptr, width, height, format,
        (__bridge CFDictionaryRef)@{(id)kCVPixelBufferIOSurfacePropertiesKey:@{}}, &b) == kCVReturnSuccess);
    if (!sp::FileSDRInput::is10Bit(b)) return b;
    tag709(b);
    assert(CVPixelBufferLockBaseAddress(b, 0) == kCVReturnSuccess);
    for (size_t p=0; p<2; ++p) {
        auto *ptr = static_cast<uint16_t *>(CVPixelBufferGetBaseAddressOfPlane(b,p));
        const auto stride = CVPixelBufferGetBytesPerRowOfPlane(b,p)/2;
        for (size_t y=0; y<CVPixelBufferGetHeightOfPlane(b,p); ++y)
            for (size_t x=0; x<stride; ++x) ptr[y*stride+x] = sample(x,y,p)<<6;
    }
    CVPixelBufferUnlockBaseAddress(b, 0);
    return b;
}

static void checkPixels(CVPixelBufferRef b, bool tenBit, bool fixturePadding=true) {
    assert(CVPixelBufferLockBaseAddress(b, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess);
    for (size_t p=0; p<2; ++p) {
        const auto *ptr = static_cast<const uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(b,p));
        const auto stride = CVPixelBufferGetBytesPerRowOfPlane(b,p);
        const auto width = tenBit && fixturePadding ? stride/2 : CVPixelBufferGetWidth(b);
        for (size_t y=0; y<CVPixelBufferGetHeightOfPlane(b,p); ++y) {
            const auto *row = ptr + y*stride;
            for (size_t x=0; x<width; ++x) {
                if (tenBit) assert(reinterpret_cast<const uint16_t *>(row)[x] == sample(x,y,p)<<6);
                else assert(row[x] == sample(x,y,p)>>2);
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
}

static void validate(sp::FileSDRInput &converter, OSType format, int w, int h) {
    CVPixelBufferRef source = fixture(format,w,h);
    const auto dstFmt = format==video10 ? video8 : full8;
    CFDictionaryRef aspect = (__bridge CFDictionaryRef)@{
        (id)kCVImageBufferPixelAspectRatioHorizontalSpacingKey: @4,
        (id)kCVImageBufferPixelAspectRatioVerticalSpacingKey: @3};
    CFDictionaryRef crop = (__bridge CFDictionaryRef)@{
        (id)kCVImageBufferCleanApertureWidthKey: @(w-8), (id)kCVImageBufferCleanApertureHeightKey: @(h-4),
        (id)kCVImageBufferCleanApertureHorizontalOffsetKey: @2, (id)kCVImageBufferCleanApertureVerticalOffsetKey: @0};
    CVBufferSetAttachment(source,kCVImageBufferCleanApertureKey,crop,kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(source,kCVImageBufferPixelAspectRatioKey,aspect,kCVAttachmentMode_ShouldNotPropagate);
    CVBufferSetAttachment(source,kCVImageBufferChromaLocationBottomFieldKey,kCVImageBufferChromaLocation_Left,kCVAttachmentMode_ShouldNotPropagate);
    CVBufferSetAttachment(source,kCVImageBufferChromaLocationTopFieldKey,kCVImageBufferChromaLocation_Left,kCVAttachmentMode_ShouldPropagate);
    assert(converter.accepts10Bit(source));
    CVPixelBufferRef saved = converter.copy(source);
    assert(saved && saved!=source && CVPixelBufferGetIOSurface(saved));
    assert(CVPixelBufferGetWidth(saved)==size_t(w) && CVPixelBufferGetHeight(saved)==size_t(h));
    assert(CVPixelBufferGetPixelFormatType(saved)==dstFmt);
    for (auto key : { kCVImageBufferColorPrimariesKey, kCVImageBufferYCbCrMatrixKey,
                      kCVImageBufferTransferFunctionKey, kCVImageBufferPixelAspectRatioKey,
                      kCVImageBufferCleanApertureKey, kCVImageBufferChromaLocationTopFieldKey,
                      kCVImageBufferChromaLocationBottomFieldKey }) {
        CVAttachmentMode a,b;
        auto before=CVBufferCopyAttachment(source,key,&a), after=CVBufferCopyAttachment(saved,key,&b);
        assert(before && after && CFEqual(before,after) && a==b);
        CFRelease(before); CFRelease(after);
    }
    assert(CGRectEqualToRect(CVImageBufferGetCleanRect(source), CVImageBufferGetCleanRect(saved)));
    CVBufferRemoveAttachment(source,kCVImageBufferCleanApertureKey);
    CVBufferRemoveAttachment(source,kCVImageBufferChromaLocationBottomFieldKey);
    CVBufferRemoveAttachment(source,kCVImageBufferPixelAspectRatioKey);
    CVBufferRemoveAttachment(source,kCVImageBufferChromaLocationTopFieldKey);
    for (int i=0;i<12;++i) {
        auto copy=converter.copy(source);
        assert(copy && copy!=saved && !CVBufferHasAttachment(copy,kCVImageBufferPixelAspectRatioKey));
        assert(!CVBufferHasAttachment(copy,kCVImageBufferChromaLocationTopFieldKey));
        assert(!CVBufferHasAttachment(copy,kCVImageBufferChromaLocationBottomFieldKey));
        assert(!CVBufferHasAttachment(copy,kCVImageBufferCleanApertureKey));
        CVBufferSetAttachment(copy,kCVImageBufferPixelAspectRatioKey,aspect,kCVAttachmentMode_ShouldNotPropagate);
        CVBufferSetAttachment(copy,kCVImageBufferChromaLocationTopFieldKey,kCVImageBufferChromaLocation_Center,kCVAttachmentMode_ShouldPropagate);
        CVPixelBufferRelease(copy);
    }
    checkPixels(source,true);
    CVPixelBufferRelease(source);
    checkPixels(saved,false);
    CVPixelBufferRelease(saved);
}

static void rejected(sp::FileSDRInput &converter) {
    assert(!converter.accepts10Bit(nullptr) && !converter.copy(nullptr));
    for (auto format : {video8,full8}) {
        auto b=fixture(format,128,64);
        auto copy=converter.copy(b);
        assert(copy==b);
        CVPixelBufferRelease(b);
        assert(CVPixelBufferGetPixelFormatType(copy)==format);
        CVPixelBufferRelease(copy);
    }
    auto b=fixture(kCVPixelFormatType_32BGRA,128,64);
    assert(!converter.copy(b)); CVPixelBufferRelease(b);
    b=fixture(video10,640,360);
    for (auto key : {kCVImageBufferMasteringDisplayColorVolumeKey, kCVImageBufferContentLightLevelInfoKey,
                     kCVImageBufferAmbientViewingEnvironmentKey, kSPDoviFrameMetadata, kSPDoviEnhancementFrame,
                     kSPDoviReconstructedFrame, kSPDoviPictureMetadata, kSPDoviMissingEnhancement}) {
        CVBufferSetAttachment(b,key,kCFBooleanTrue,kCVAttachmentMode_ShouldNotPropagate);
        assert(!converter.accepts10Bit(b) && !converter.copy(b));
        CVBufferRemoveAttachment(b,key);
    }
    for (auto trc : {kCVImageBufferTransferFunction_ITU_R_2100_HLG, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ}) {
        CVBufferSetAttachment(b,kCVImageBufferTransferFunctionKey,trc,kCVAttachmentMode_ShouldPropagate);
        assert(!converter.accepts10Bit(b) && !converter.copy(b));
    }
    for (auto key : {kCVImageBufferTransferFunctionKey, kCVImageBufferColorPrimariesKey, kCVImageBufferYCbCrMatrixKey}) {
        tag709(b);
        CVBufferRemoveAttachment(b,key);
        assert(!converter.accepts10Bit(b) && !converter.copy(b));
    }
    tag709(b);
    // CoreVideo may canonicalize a BT.2020 transfer tag alone to BT.709.
    // A BT.2020 source must still be rejected by its primaries or matrix.
    CVBufferSetAttachment(b,kCVImageBufferTransferFunctionKey,kCVImageBufferTransferFunction_ITU_R_2020,kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(b,kCVImageBufferColorPrimariesKey,kCVImageBufferColorPrimaries_ITU_R_2020,kCVAttachmentMode_ShouldPropagate);
    assert(!converter.copy(b));
    CVPixelBufferRelease(b);
    b=fixture(video10,638,358);
    CVBufferSetAttachment(b,kCVImageBufferYCbCrMatrixKey,kCVImageBufferYCbCrMatrix_ITU_R_2020,kCVAttachmentMode_ShouldPropagate);
    assert(!converter.copy(b)); CVPixelBufferRelease(b);
    CVPixelBufferRef odd = nullptr;
    if (CVPixelBufferCreate(nullptr, 127, 65, video10, nullptr, &odd)==kCVReturnSuccess) {
        tag709(odd);
        assert(!converter.accepts10Bit(odd) && !converter.copy(odd));
        CVPixelBufferRelease(odd);
    }
}

static void checkRecovery(OSType format) {
    sp::FileSDRInput input;
    sp::FilePrecision precision;
    auto a=fixture(format,638,358), b=fixture(format,638,358);
    auto model=input.copy(a);
    assert(model);
    auto identical=precision.copyAtPhase(a,b,model,.5);
    assert(identical && identical!=a && identical!=b && CVPixelBufferGetPixelFormatType(identical)==format);
    // A new output has no defined padding. The two inputs still include canaries.
    checkPixels(identical,true,false);
    checkPixels(a,true); checkPixels(b,true);
    CVPixelBufferRelease(identical);
    assert(!precision.copyAtPhase(a,b,model,0) && !precision.copyAtPhase(a,b,model,1));
    assert(!precision.copyAtPhase(a,b,model,NAN) && !precision.copyAtPhase(a,b,model,INFINITY));
    auto wrong=fixture(format==video10?full8:video8,638,358);
    assert(!precision.copyAtPhase(a,b,wrong,.5));
    CVPixelBufferRelease(wrong);
    wrong=fixture(format,636,358);
    assert(!precision.copyAtPhase(a,wrong,model,.5));
    CVPixelBufferRelease(wrong);
    // First pixel in both inputs belongs to code 100, second only
    // in A, third only in B. Fourth pixel has no matching original.
    // Fifth is a moving edge with a common residual. Sixth is unchanged
    // but unrelated. Test the vectorized group and scalar tail alike.
    const uint16_t first[]={400,401,410,800,803,803}, second[]={403,407,403,801,123,803};
    for(auto frame:{a,b,model}) {
        assert(!CVPixelBufferLockBaseAddress(frame,0));
        for(int plane=0;plane<2;++plane) {
            auto *p=CVPixelBufferGetBaseAddressOfPlane(frame,plane);
            for(int base : {0,632}) for(int i=0;i<6;++i) {
                const int x=base+i;
                if(frame==model) static_cast<uint8_t *>(p)[x]=100;
                else static_cast<uint16_t *>(p)[x]=(frame==a?first[i]:second[i])<<6;
            }
        }
        CVPixelBufferUnlockBaseAddress(frame,0);
    }
    for(unsigned phase=1;phase<8;++phase){
        auto out=precision.copyAtPhase(a,b,model,phase/8.);
        assert(out && CVPixelBufferGetPixelFormatType(out)==format);
        assert(!CVPixelBufferLockBaseAddress(out,kCVPixelBufferLock_ReadOnly));
        const unsigned expected[]={400+(phase*3+4)/8,401,403,400,403,400};
        for(int plane=0;plane<2;++plane){
            auto *p=static_cast<const uint16_t *>(CVPixelBufferGetBaseAddressOfPlane(out,plane));
            for(int base : {0,632}) for(int i=0;i<6;++i)assert(p[base+i]==(expected[i]<<6));
        }
        CVPixelBufferUnlockBaseAddress(out,kCVPixelBufferLock_ReadOnly);
        CVPixelBufferRelease(out);
    }
    for(auto frame:{a,b}){
        assert(!CVPixelBufferLockBaseAddress(frame,kCVPixelBufferLock_ReadOnly));
        for(int plane=0;plane<2;++plane){
            auto *p=static_cast<const uint16_t *>(CVPixelBufferGetBaseAddressOfPlane(frame,plane));
            for(int base : {0,632}) for(int i=0;i<6;++i)assert(p[base+i]==((frame==a?first[i]:second[i])<<6));
        }
        CVPixelBufferUnlockBaseAddress(frame,kCVPixelBufferLock_ReadOnly);
    }
    // Every residual pair occurs both in a SIMD group and the last
    // scalar lane. Compare exact fifths to the ordinary VT eighths.
    for (auto image : {a,b,model}) {
        assert(!CVPixelBufferLockBaseAddress(image,0));
        for (int p=0;p<2;++p) for (int i=0;i<16;++i) {
            auto *row=static_cast<uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(image,p))+
                (i+1)*CVPixelBufferGetBytesPerRowOfPlane(image,p);
            for (int x : {i,637}) {
                if (image==model) row[x]=100;
                else reinterpret_cast<uint16_t *>(row)[x]=(400+(image==a ? i/4 : i%4))<<6;
            }
        }
        CVPixelBufferUnlockBaseAddress(image,0);
    }
    for (int d : {5,8}) for (int k=1;k<d;++k) {
        auto out=precision.copyAtPhase(a,b,model,double(k)/d);
        assert(out && !CVPixelBufferLockBaseAddress(out,kCVPixelBufferLock_ReadOnly));
        for (int p=0;p<2;++p) for (int i=0;i<16;++i) {
            auto *row=static_cast<const uint16_t *>(CVPixelBufferGetBaseAddressOfPlane(out,p))+
                (i+1)*CVPixelBufferGetBytesPerRowOfPlane(out,p)/2;
            const int residual=((i/4)*(d-k)+(i%4)*k+d/2)/d;
            for (int x : {i,637}) assert(row[x]==((400+residual)<<6));
        }
        CVPixelBufferUnlockBaseAddress(out,kCVPixelBufferLock_ReadOnly);
        CVPixelBufferRelease(out);
    }
    CVBufferSetAttachment(a,kCVImageBufferTransferFunctionKey,kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ,
                          kCVAttachmentMode_ShouldPropagate);
    assert(!precision.copyAtPhase(a,b,model,.5));
    CVPixelBufferRelease(a);CVPixelBufferRelease(b);CVPixelBufferRelease(model);
}

static void timeRecovery() {
    sp::FileSDRInput input;
    sp::FilePrecision precision;
    auto a=fixture(video10,1920,1080), b=fixture(video10,1920,1080);
    auto model=input.copy(a);
    std::array<double,100> times;
    for (int i=-8; i<100; ++i) {
        auto t0=std::chrono::steady_clock::now();
        auto out=precision.copyAtPhase(a,b,model,.5);
        assert(out);
        CVPixelBufferRelease(out);
        if (i>=0) times[i]=std::chrono::duration<double,std::milli>(std::chrono::steady_clock::now()-t0).count();
    }
    CVPixelBufferRelease(a);CVPixelBufferRelease(b);CVPixelBufferRelease(model);
    std::sort(times.begin(),times.end());
    printf("1080p P010 restoration, 100 CPU calls, median %.3f ms, P95 %.3f ms\n",(times[49]+times[50])/2,times[94]);
}

int main() { @autoreleasepool {
    checkRecovery(video10);
    checkRecovery(full10);
    timeRecovery();
    sp::FileSDRInput input;
    rejected(input);
    validate(input,video10,1920,1080);
    validate(input,full10,1278,718);
    std::array<std::thread,4> threads;
    for (size_t i=0;i<threads.size();++i)
        threads[i] = std::thread([&input,i] { @autoreleasepool {
            validate(input,i%2==0?video10:full10,640+int(i)*2,360);
        }});
    for (auto &thread : threads) thread.join();
    auto source=fixture(video10,1920,1080);
    std::array<double,100> times;
    for (int i=-8; i<100; ++i) {
        const auto start=std::chrono::steady_clock::now();
        auto frame=input.copy(source);
        assert(frame);
        CVPixelBufferRelease(frame);
        if (i>=0) times[i]=std::chrono::duration<double,std::milli>(std::chrono::steady_clock::now()-start).count();
    }
    CVPixelBufferRelease(source);
    std::sort(times.begin(),times.end());
    printf("1080p x420 to 420v, 100 CPU calls, median %.3f ms, P95 %.3f ms\n", (times[49]+times[50])/2,times[94]);
    puts("PASS SDR sample precision, range, attachments, lifetime, pooled reuse, concurrent sizes and unsupported frames");
}}
