#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <utility>
#include <vector>

extern "C" {
#include <libavcodec/avcodec.h>
}

namespace sp {

// Decode-thread only. While interpolation is off, retain bounded references
// to already demuxed AVC/HEVC samples. No parser, decoded frames or extra reads
// are needed until the interpolation route commits.
class ScanHistory {
public:
    enum class Format { AVC1, HVC1, HEV1 };

    // Keep hvcC NAL boundaries in the same length-prefixed form as the samples.
    // Matching just a flattened Annex-B byte string could hide a missing NAL.
    struct HEVCSetup {
        unsigned mask = 0;
        bool valid = true;
        std::vector<uint8_t> sets;

        void append(unsigned type, const uint8_t *nal, size_t length) {
            if (!valid || type < 32 || type > 34 || length < 3 || length > UINT16_MAX ||
                nal[0] != (type << 1) || nal[1] != 1 || sets.size() + 4 + length > maxBytes) {
                valid = false;
                return;
            }
            mask |= 1u << (type - 32);
            sets.insert(sets.end(), {0, 0, uint8_t(length >> 8), uint8_t(length)});
            sets.insert(sets.end(), nal, nal + length);
        }
        bool complete() const { return valid && mask == 7; } // VPS, SPS and PPS
    };

private:
    Format format_ = Format::AVC1;
    std::vector<uint8_t> hev1Sets_;
    static constexpr size_t maxBytes = 2 * 1024 * 1024;
    static constexpr size_t maxPackets = 192;
    std::array<AVPacket *, maxPackets> packets_{};
    size_t count_ = 0, bytes_ = 0;
    uint64_t config_ = 0;

    static bool eligible(const AVPacket &p) {
        return p.data && p.size > 0 && p.buf && p.data == p.buf->data &&
            p.buf->size >= size_t(p.size) + AV_INPUT_BUFFER_PADDING_SIZE &&
            !p.side_data_elems && !p.opaque_ref &&
            !(p.flags & (AV_PKT_FLAG_CORRUPT | AV_PKT_FLAG_DISCARD)) &&
            p.dts != AV_NOPTS_VALUE && p.pts != AV_NOPTS_VALUE && p.duration > 0;
    }

    bool follows(const AVPacket &p) const {
        const auto &last = *packets_[count_ - 1];
        // Decode order is continuous even when B-frame PTS goes backwards.
        return last.stream_index == p.stream_index && last.dts <= INT64_MAX - last.duration &&
            last.dts + last.duration == p.dts;
    }

    // On only. Limit replay to unambiguous, single-picture samples with an
    // IDR at the beginning. A parameter change, malformed length, or unusual
    // packetization must take the normal wait-for-random-access path.
    bool ordinarySample(const AVPacket &p, bool first) const {
        const auto *data = p.data;
        size_t left = size_t(p.size);
        for (size_t i = 0; i < AV_INPUT_BUFFER_PADDING_SIZE; ++i)
            if (data[left + i] != 0) return false;
        bool picture = false;
        size_t matched = 0;
        while (left) {
            if (left < 5) return false;
            const size_t length = (size_t(data[0]) << 24) | (size_t(data[1]) << 16) |
                                  (size_t(data[2]) << 8) | data[3];
            if (length < 2 || length > left - 4 || (data[4] & 0x80)) return false;
            if (format_ != Format::AVC1) {
                // One base-layer picture, no leading pictures or open GOP.
                if (length < 3 || (data[4] & 1) || (data[5] & 0xf8) || !(data[5] & 7))
                    return false;
                const unsigned type = data[4] >> 1;
                if (type < 32) {
                    const bool idr = (type == 19 || type == 20) && data[5] == 1;
                    if (picture || !(data[6] & 0x80) || (first ? !idr : type > 1))
                        return false;
                    picture = true;
                } else if (type >= 32 && type <= 34) {
                    // hev1 can change even just its PPS in band. Only prime
                    // from a full, byte-identical repeat of the hvcC sets.
                    if (format_ != Format::HEV1 || !first || picture ||
                        hev1Sets_.size() - matched < length + 4 ||
                        std::memcmp(hev1Sets_.data() + matched, data, length + 4))
                        return false;
                    matched += length + 4;
                } else if (type == 35 || type == 39) {
                    if (picture) return false; // AUD or prefix SEI
                } else if (type != 38 && !(type == 40 && picture)) {
                    return false; // only filler or suffix SEI
                }
            } else if ((data[4] & 31) == (first ? 5 : 1)) {
                // First slice only (first_mb_in_slice = ue(0)). An IDR
                // without a reference marker is not a reliable starting point.
                if (picture || !(data[5] & 0x80) || (first && !(data[4] & 0x60))) return false;
                picture = true;
            } else {
                const unsigned type = data[4] & 31;
                if (type != 6 && type != 9 && type != 12) return false;
            }
            data += 4 + length;
            left -= 4 + length;
        }
        return picture && (format_ != Format::HEV1 || !first ||
                           (matched && matched == hev1Sets_.size()));
    }

public:
    ScanHistory() = default;
    ScanHistory(const ScanHistory &) = delete;
    ScanHistory &operator=(const ScanHistory &) = delete;
    ~ScanHistory() { clear(); }

    void clear() {
        while (count_) av_packet_free(&packets_[--count_]);
        bytes_ = 0;
    }
    void configure(uint64_t fingerprint) {
        clear();
        config_ = fingerprint;
        format_ = Format::AVC1;
        hev1Sets_ = std::vector<uint8_t>();
    }
    void configureHEVC(uint64_t fingerprint, Format format, HEVCSetup setup) {
        configure(setup.complete() ? fingerprint : 0);
        format_ = format;
        if (config_ && format == Format::HEV1) hev1Sets_ = std::move(setup.sets);
    }
    size_t size() const { return count_; }
    const AVPacket *operator[](size_t i) const { return packets_[i]; }

    void retain(const AVPacket &p) {
        if (!config_) return;
        const bool key = (p.flags & AV_PKT_FLAG_KEY) != 0;
        if (key) clear();
        else if (!count_) return;
        if (!eligible(p) || (!key && !follows(p)) || count_ == maxPackets ||
            p.buf->size > maxBytes - bytes_) {
            clear();
            return;
        }
        AVPacket *copy = av_packet_clone(&p);
        if (!copy) { clear(); return; }
        packets_[count_++] = copy;
        bytes_ += p.buf->size;
    }

    bool canPrime(const AVPacket &next, uint64_t fingerprint) const {
        if (!count_ || config_ != fingerprint || (next.flags & AV_PKT_FLAG_KEY) ||
            !eligible(next) || next.buf->size > maxBytes || !follows(next) ||
            (format_ != Format::AVC1 && next.pts < packets_[0]->pts) ||
            !ordinarySample(next, false)) return false;
        for (size_t i = 0; i < count_; ++i) {
            if ((format_ != Format::AVC1 && packets_[i]->pts < packets_[0]->pts) ||
                !ordinarySample(*packets_[i], i == 0)) return false;
        }
        return true;
    }
};

} // namespace sp
