#pragma once

#include <array>
#include <cstddef>
#include <cstdint>

extern "C" {
#include <libavcodec/avcodec.h>
}

namespace sp {

// Decode-thread only. While interpolation is off, retain bounded references
// to already demuxed avc1 samples. No parser, decoded frames or payload reads
// are needed until the interpolation route commits.
class AVCScanHistory {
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
    static bool ordinarySample(const AVPacket &p, bool first) {
        const auto *data = p.data;
        size_t left = size_t(p.size);
        for (size_t i = 0; i < AV_INPUT_BUFFER_PADDING_SIZE; ++i)
            if (data[left + i] != 0) return false;
        bool picture = false;
        while (left) {
            if (left < 5) return false;
            const size_t length = (size_t(data[0]) << 24) | (size_t(data[1]) << 16) |
                                  (size_t(data[2]) << 8) | data[3];
            if (length < 2 || length > left - 4 || (data[4] & 0x80)) return false;
            const unsigned type = data[4] & 31;
            if (type == (first ? 5 : 1)) {
                // First slice only (first_mb_in_slice = ue(0)). An IDR
                // without a reference marker is not a reliable starting point.
                if (picture || !(data[5] & 0x80) || (first && !(data[4] & 0x60))) return false;
                picture = true;
            } else if (type != 6 && type != 9 && type != 12) {
                return false;
            }
            data += 4 + length;
            left -= 4 + length;
        }
        return picture;
    }

public:
    AVCScanHistory() = default;
    AVCScanHistory(const AVCScanHistory &) = delete;
    AVCScanHistory &operator=(const AVCScanHistory &) = delete;
    ~AVCScanHistory() { clear(); }

    void clear() {
        while (count_) av_packet_free(&packets_[--count_]);
        bytes_ = 0;
    }
    void configure(uint64_t fingerprint) { clear(); config_ = fingerprint; }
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
            !ordinarySample(next, false)) return false;
        for (size_t i = 0; i < count_; ++i) {
            if (!ordinarySample(*packets_[i], i == 0)) return false;
        }
        return true;
    }
};

} // namespace sp
