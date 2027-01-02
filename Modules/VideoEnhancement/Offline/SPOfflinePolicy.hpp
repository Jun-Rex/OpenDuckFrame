#pragma once
#import "SPOfflineRender.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#include <algorithm>
#include <cmath>
#include <optional>
#include <string_view>
#include <vector>

namespace sp::offline {
struct FileID {
    dev_t device;
    ino_t inode;
    bool operator==(const FileID &) const = default;
};

enum class Publication { exclusive, replace, numbered };
inline Publication publication(FileID source, std::optional<FileID> initial, std::optional<FileID> current) {
    if (current == source || current != initial) return Publication::numbered;
    return initial ? Publication::replace : Publication::exclusive;
}

inline NSString *numberedName(NSString *name, NSUInteger number) {
    NSString *stem = [name.stringByDeletingPathExtension stringByAppendingFormat:@" %lu", (unsigned long)number];
    return name.pathExtension.length ? [stem stringByAppendingPathExtension:name.pathExtension] : stem;
}

// A P010 chroma sample covers a 2x2 luma block. Do not round a partial block.
inline bool validAperture(CGSize coded, CGRect rect) {
    auto aligned = [](double v) { return v >= 0 && std::fmod(v, 2) == 0; };
    return rect.size.width > 0 && rect.size.height > 0 &&
        aligned(rect.origin.x) && aligned(rect.origin.y) && aligned(rect.size.width) && aligned(rect.size.height) &&
        CGRectGetMaxX(rect) <= coded.width && CGRectGetMaxY(rect) <= coded.height;
}

inline bool portrait(CGSize size) { return size.height > size.width; }

// A portrait picture fits the same box stood upright.
inline CGSize target(CGSize display, SPOfflineUpscale height) {
    if (display.width <= 0 || display.height <= 0) return CGSizeZero;
    double scale = 1;
    if (height != SPOfflineUpscaleNone) {
        if (height != SPOfflineUpscale1440 && height != SPOfflineUpscale2160) return CGSizeZero;
        const double across = std::max(display.width, display.height), down = std::min(display.width, display.height);
        scale = std::min(double(height) * 16.0 / (9 * across), double(height) / down);
        if (scale <= 1) return CGSizeZero;
    }
    auto even = [scale](double v) { return 2 * std::round(v * scale / 2); };
    return CGSizeMake(even(display.width), even(display.height));
}

// The bundled detail model doubles sizes up to 1920 x 1080. Portrait pictures go through it with x and y swapped.
inline bool fitsDetail(CGSize size) {
    return std::max(size.width, size.height) <= 1920 && std::min(size.width, size.height) <= 1080;
}

// Repeat the model while the target needs more.
inline int detailPasses(CGSize source, CGSize target) {
    int passes = 0;
    for (; !passes || ((source.width < target.width || source.height < target.height) && fitsDetail(source)); ++passes)
        source = {source.width * 2, source.height * 2};
    return passes;
}

// One interpolation session leaves most of a large chip idle, so two take turns there. A base chip has nothing left for
// a second one while it also upscales: the export gets no faster and other apps wait. Each session holds up to 1 GB.
inline int interpolationLanes(bool upscales, int performanceCores, uint64_t memory) {
    return memory <= 8ull << 30 || (upscales && performanceCores <= 4) ? 1 : 2;
}

inline NSInteger mediaError(bool protectedContent, bool hdr, bool interlaced) {
    if (protectedContent) return SPOfflineErrorProtected;
    if (hdr) return SPOfflineErrorHDR;
    return interlaced ? SPOfflineErrorInterlaced : 0;
}

inline NSInteger planError(CGSize coded, CGSize display, SPOfflineUpscale height, bool twice) {
    if (!height && !twice) return SPOfflineErrorNothingToDo;
    if (height ? !fitsDetail(coded) : coded.width > 8192 || coded.height > 4320)
        return SPOfflineErrorUnsupportedSize;
    const CGSize size = target(display, height);
    if (CGSizeEqualToSize(size, CGSizeZero)) return SPOfflineErrorNothingToDo;
    if (size.width < 2 || size.height < 2) return SPOfflineErrorUnsupportedSize;
    return 0;
}

// AVAssetWriter reports the disk, the folder and the encoder in one error. Only the first two are about saving.
inline NSInteger writingCode(NSError *cause) {
    for (NSError *e = cause; e; e = e.userInfo[NSUnderlyingErrorKey]) {
        if (([e.domain isEqual:NSPOSIXErrorDomain] && e.code == ENOSPC) ||
            ([e.domain isEqual:AVFoundationErrorDomain] && e.code == AVErrorDiskFull) ||
            ([e.domain isEqual:NSCocoaErrorDomain] && e.code == NSFileWriteOutOfSpaceError)) return SPOfflineErrorDiskSpace;
        // VideoToolbox, VTErrors.h
        if ([e.domain isEqual:NSOSStatusErrorDomain] && e.code <= -12900 && e.code > -12920) return SPOfflineErrorProcessing;
    }
    return SPOfflineErrorWriting;
}

inline double remainingSeconds(double elapsedAfterWarmup, double warmupFraction, double fraction) {
    if (elapsedAfterWarmup < 3 || fraction <= warmupFraction) return -1;
    return elapsedAfterWarmup * (1 - fraction) / (fraction - warmupFraction);
}

enum class Mode { none, generate, repeat };
struct Step { Mode mode; CMTime pts; float phase = 0; bool next = false; int64_t copies = 1; };
inline Step between(CMTime a, CMTime b, bool twice, bool cut, double nominalFPS = 0) {
    if (!twice || CMTimeCompare(b, a) <= 0) return {Mode::none, kCMTimeInvalid};
    CMTime delta = CMTimeSubtract(b, a);
    double maxGap = nominalFPS > 0 ? std::max(0.25, 1.5 / nominalFPS) : 0.25;
    if (CMTimeGetSeconds(delta) > maxGap) return {Mode::none, kCMTimeInvalid};
    // Double the time base before halving an odd tick interval (e.g. 1001/30000).
    CMTime half = delta.timescale <= INT32_MAX / 2 ? CMTimeMake(delta.value, delta.timescale * 2)
                                                 : CMTimeMultiplyByRatio(delta, 1, 2);
    return {cut ? Mode::repeat : Mode::generate, CMTimeAdd(a, half)};
}

inline CMTimeRange clipRange(CMTime total, double start, double seconds) {
    if (!std::isfinite(start) || !std::isfinite(seconds) || start < 0 || seconds < 0 ||
        start >= CMTimeGetSeconds(total)) return kCMTimeRangeInvalid;
    CMTime begin = CMTimeMakeWithSeconds(start, 600000);
    CMTime end = seconds > 0 && start + seconds < CMTimeGetSeconds(total)
        ? CMTimeAdd(begin, CMTimeMakeWithSeconds(seconds, 600000)) : total;
    return CMTimeCompare(begin, end) < 0 ? CMTimeRangeFromTimeToTime(begin, end) : kCMTimeRangeInvalid;
}

// Drawings change on every second or third picture of 24, now and then the fourth.
// Anything held longer rests, and its next movement starts when the source says so.
inline bool withinHold(CMTime drawn, CMTime repeat) {
    return CMTimeGetSeconds(CMTimeSubtract(repeat, drawn)) < 0.13;
}

inline bool fractionalRate(double fps) {
    for (int n : {24, 30, 48, 60, 120})
        if (std::abs(fps - n * 1000.0 / 1001) < 0.001) return true;
    return false;
}

inline double outputFPS(double fps, SPOfflineRate rate) {
    if (rate == SPOfflineRate60 || rate == SPOfflineRate120)
        return fractionalRate(fps) ? double(rate) * 1000.0 / 1001 : double(rate);
    return (fps > 0 ? fps : 30) * (rate == SPOfflineRateTwice ? 2 : 1);
}

inline bool supportsRate(double fps, SPOfflineRate rate, NSInteger slow) {
    if (slow != 1 && slow != 2 && slow != 4) return false;
    if (rate == SPOfflineRateOriginal || rate == SPOfflineRateTwice) return true;
    if ((rate != SPOfflineRate60 && rate != SPOfflineRate120) || fps <= 0) return false;
    // Compare nominal NTSC rates as a ratio of integers at the 20x boundary.
    const double factor = fractionalRate(fps) ? int(rate) * slow / std::round(fps * 1.001)
                                              : int(rate) * slow / fps;
    return factor >= 1.98 && factor <= 20;
}

struct Grid {
    double fps;
    SPOfflineRate rate;
    int slow;
    CMTime start;

    CMTime output(CMTime time) const {
        return CMTimeAdd(start, CMTimeMultiply(CMTimeSubtract(time, start), slow));
    }

    CMTime fixedTick(CMTime base, int64_t index) const {
        return CMTimeAdd(base, CMTimeMake(index * (fractionalRate(fps) ? 1001 : 1000), int(rate) * 1000));
    }

    // Half-open pairs share no ticks. Seek and resume use the same absolute grid.
    std::vector<Step> interval(CMTime a, CMTime b, bool cut, bool last = false,
                               CMTime resume = kCMTimeInvalid, bool still = false) const {
        CMTime left = output(a), right = output(b);
        if (CMTimeCompare(right, left) <= 0) return {};
        auto mode = between(a, b, true, cut || last, fps).mode;
        const bool hold = mode == Mode::none || still;
        std::vector<Step> steps;
        auto add = [&](CMTime time) {
            double phase = CMTimeGetSeconds(CMTimeSubtract(time, left)) / CMTimeGetSeconds(CMTimeSubtract(right, left));
            steps.push_back({CMTimeCompare(time, left) == 0 || hold ? Mode::none : mode,
                             time, float(phase), !hold && !last && phase > .5});
        };
        if (rate == SPOfflineRate60 || rate == SPOfflineRate120) {
            auto firstTick = [&](CMTime time) {
                const int unit = fractionalRate(fps) ? 1001 : 1000;
                CMTime offset = CMTimeSubtract(CMTimeMaximum(time, start), start);
                int64_t ticks = CMTimeConvertScale(offset, int(rate) * 1000, kCMTimeRoundingMethod_RoundTowardPositiveInfinity).value;
                return (ticks + unit - 1) / unit;
            };
            const int64_t first = firstTick(CMTIME_IS_NUMERIC(resume) ? CMTimeMaximum(left, resume) : left);
            const int64_t end = firstTick(right);
            // Hold the last known source picture until the next one arrives, even across
            // a cut. A long pause needs one resize and a count, not a vector per tick.
            if (hold && end > first)
                return {{Mode::none, fixedTick(start, first), 0, false, end - first}};
            for (int64_t i = first; i < end; ++i) add(fixedTick(start, i));
        } else {
            // Still pairs keep all requested output timestamps, unlike gaps.
            int count = mode == Mode::none ? 1 : slow * (rate == SPOfflineRateTwice ? 2 : 1);
            CMTime delta = CMTimeSubtract(right, left);
            for (int i = 0; i < count; ++i) {
                CMTime offset = delta.timescale <= INT32_MAX/count ? CMTimeMake(delta.value*i, delta.timescale*count)
                                                                   : CMTimeMultiplyByRatio(delta, i, count);
                add(CMTimeAdd(left, offset));
            }
        }
        return steps;
    }

    // One drawing held from `a` over `repeats`, then the next one at `b`. Output times stay those
    // of the separate intervals. A movement is spread over the whole hold instead of its last interval.
    std::vector<Step> held(CMTime a, const std::vector<CMTime> &repeats, CMTime b) const {
        const CMTime left = output(a);
        const double span = CMTimeGetSeconds(CMTimeSubtract(output(b), left));
        std::vector<Step> steps;
        for (size_t i = 0; i <= repeats.size(); ++i)
            for (Step step : interval(i ? repeats[i-1] : a, i < repeats.size() ? repeats[i] : b, false)) {
                step.mode = CMTimeCompare(step.pts, left) == 0 ? Mode::none : Mode::generate;
                step.phase = float(CMTimeGetSeconds(CMTimeSubtract(step.pts, left)) / span);
                step.next = false;
                steps.push_back(step);
            }
        return steps;
    }
};

/// `source` is the size being enlarged and `sourceRate` its video data rate in bits per second.
inline double videoRate(CGSize size, double fps, SPOfflineCodec codec, CGSize source, double sourceRate,
                        SPOfflineBitrate bitrate = SPOfflineBitrateHigh) {
    const double pixels = size.width * size.height * fps;
    // ProRes 422 HQ nominal rate is about 220 Mb/s at 1080p29.97.
    if (codec != SPOfflineCodecHEVC10) return pixels * 220e6 / (1920 * 1080 * 29.97);
    // HEVC Main10 quality budget: 0.24 bits/pixel/frame (~60 Mb/s at UHD30).
    // Enlarging adds pixels but little detail. Half the budget at twice the
    // width scores 0.3 to 1.7 VMAF points lower, unless the source itself is dense
    // with grain, which shows in its own data rate.
    const double full = pixels * 0.24;
    const double scale = std::sqrt(size.width * size.height / (source.width * source.height));
    // The encoder picks the lowest HEVC level whose main tier holds the rate. At 4K and 59.94 pictures a second
    // these three ask for 119, 60 and 40 Mb/s, which are levels 6.1, 5.2 and 5.1.
    const double share = bitrate == SPOfflineBitrateLow ? 1 / 3.0 : bitrate == SPOfflineBitrateMedium ? 0.5 : 1;
    return share * std::clamp(4 * sourceRate, full / std::max(1.0, scale), full);
}

inline int64_t estimateBytes(double videoBits, double audioBits, double seconds) {
    // Allow for variable bitrate and container overhead in the temporary file.
    return std::ceil((videoBits + audioBits) * seconds / 8 * 1.15);
}

inline NSInteger spaceError(int64_t required, int64_t available) {
    return available < required ? SPOfflineErrorDiskSpace : 0;
}

// macOS keeps its swap files here. When memory and this space both run out, the Mac can freeze and restart.
constexpr const char *swapVolume = "/System/Volumes/VM";
constexpr int64_t swapReserve = 4'000'000'000, swapMinimum = 2'000'000'000;

// A short export takes too little to matter. One that goes on may use the space down to where it would pause.
inline int64_t roomForSwap(int64_t bytes, bool resumed) {
    return std::min(bytes, resumed ? swapMinimum : swapReserve);
}

// The volumes of a disk share its free space: disk3s5 and disk3s6 are both on disk3.
inline std::string_view wholeDisk(std::string_view device) {
    const size_t number = device.find_first_of("0123456789");
    return number == std::string_view::npos ? device : device.substr(0, device.find('s', number));
}
} // namespace sp::offline
