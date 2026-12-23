#include "SPAVCScanHistory.hpp"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <initializer_list>

using sp::AVCScanHistory;
static constexpr uint64_t config = 42;

static void check(bool ok, const char *message) {
    if (!ok) {
        std::fprintf(stderr, "FAIL AVC scan history: %s\n", message);
        std::exit(1);
    }
}

// AVCC sample framing only. No parser, decoder or media file is involved.
struct Sample {
    AVPacket p{};
    explicit Sample(int64_t dts, bool key = false, int size = 6) {
        check(av_new_packet(&p, size) == 0, "packet allocation");
        const unsigned length = size - 4;
        p.data[0] = length >> 24;
        p.data[1] = length >> 16;
        p.data[2] = length >> 8;
        p.data[3] = length;
        p.data[4] = key ? 0x65 : 0x41;
        std::memset(p.data + 5, 0, size - 5 + AV_INPUT_BUFFER_PADDING_SIZE);
        p.data[5] = 0x80;
        p.flags = key ? AV_PKT_FLAG_KEY : 0;
        p.pts = p.dts = dts;
        p.duration = 1;
    }
    ~Sample() { av_packet_unref(&p); }
    Sample(const Sample &) = delete;
    Sample &operator=(const Sample &) = delete;
};

static void lifecycle() {
    Sample idr(-2, true), p(-1), b(0), next(1);
    idr.p.pts = 0;
    p.p.pts = 3;
    b.p.pts = 1;
    b.p.data[4] = 0x01;
    next.p.pts = 2;
    auto refs = [&] { return av_buffer_get_ref_count(idr.p.buf); };
    {
        AVCScanHistory h;
        h.retain(idr.p);
        check(!h.size() && refs() == 1, "disabled by default");
        h.configure(config);
        h.retain(p.p);
        check(!h.size(), "non-key cannot start history");
        h.retain(idr.p);
        check(h.size() == 1 && refs() == 2 && h[0]->data == idr.p.data, "reference original payload");
        h.retain(p.p);
        h.retain(b.p);
        check(h.size() == 3 && h[1]->pts == 3 && h[2]->pts == 1 && h.canPrime(next.p, config),
              "negative DTS and reordered PTS");
        check(!h.canPrime(next.p, config + 1), "mismatched fingerprint");
        h.configure(config + 1);
        check(!h.size() && refs() == 1, "reconfigure releases originals");
        h.retain(idr.p);
        h.clear();
        check(!h.size() && refs() == 1, "clear releases originals");
        h.retain(idr.p);
        check(h.canPrime(p.p, config + 1), "restart after clear");
    }
    check(refs() == 1, "destruction releases originals");
}

static void discontinuities() {
    AVCScanHistory h;
    h.configure(config);
    Sample idr(0, true), later(10, true), next(11);
    auto reject = [&](auto change, const char *reason) {
        Sample bad(1), tail(2);
        change(bad.p);
        h.retain(idr.p);
        check(!h.canPrime(bad.p, config), reason);
        h.retain(bad.p);
        h.retain(tail.p);
        check(!h.size(), reason);
    };
    reject([](AVPacket &p) { p.dts = 2; }, "missing DTS interval");
    reject([](AVPacket &p) { p.dts = 0; }, "duplicate DTS");
    reject([](AVPacket &p) { p.pts = AV_NOPTS_VALUE; }, "missing PTS");
    reject([](AVPacket &p) { p.dts = AV_NOPTS_VALUE; }, "missing DTS");
    reject([](AVPacket &p) { p.duration = 0; }, "unknown duration");
    reject([](AVPacket &p) { p.stream_index++; }, "changed stream");
    reject([](AVPacket &p) { p.flags |= AV_PKT_FLAG_CORRUPT; }, "corrupt");
    reject([](AVPacket &p) { p.flags |= AV_PKT_FLAG_DISCARD; }, "discard");
    reject([](AVPacket &p) {
        static uint8_t borrowed[6 + AV_INPUT_BUFFER_PADDING_SIZE] = {0,0,0,2,0x41,0x80};
        av_buffer_unref(&p.buf);
        p.data = borrowed;
    }, "non-refcounted packet");
    reject([](AVPacket &p) { p.size++; }, "insufficient padding");
    reject([](AVPacket &p) { ++p.data; --p.size; }, "offset payload");
    reject([](AVPacket &p) { p.opaque_ref = av_buffer_alloc(1); }, "opaque data");
    reject([](AVPacket &p) { av_packet_new_side_data(&p, AV_PKT_DATA_NEW_EXTRADATA, 1); }, "side data");
    Sample first(INT64_MAX, true);
    h.retain(first.p);
    check(!h.canPrime(next.p, config), "DTS addition overflow");
    h.retain(later.p);
    check(h.size() == 1 && h.canPrime(next.p, config), "new key restarts after discontinuity");
}

static void sampleFraming() {
    AVCScanHistory h;
    h.configure(config);
    Sample idr(0, true), next(1), tail(2), key(1, true);
    h.retain(idr.p);
    check(!h.canPrime(key.p, config), "next key needs no replay");
    Sample padding(1);
    padding.p.data[padding.p.size + AV_INPUT_BUFFER_PADDING_SIZE - 1] = 1;
    check(!h.canPrime(padding.p, config), "nonzero padding in next sample");
    h.retain(padding.p);
    check(!h.canPrime(tail.p, config), "nonzero padding in history");
    Sample seiIDR(0, true, 12);
    constexpr uint8_t bytes[] = {0,0,0,2,0x06,0x80,0,0,0,2,0x65,0x80};
    std::memcpy(seiIDR.p.data, bytes, sizeof(bytes));
    h.retain(seiIDR.p);
    check(h.canPrime(next.p, config), "SEI followed by one IDR slice");
    Sample fake(0, true);
    fake.p.data[4] = 0x41;
    h.retain(fake.p);
    check(!h.canPrime(next.p, config), "key flag without IDR");
    Sample noReference(0, true);
    noReference.p.data[4] = 0x05;
    h.retain(noReference.p);
    check(!h.canPrime(next.p, config), "IDR without nal_ref_idc");
    auto invalid = [&](std::initializer_list<uint8_t> bytes, const char *reason) {
        Sample bad(1, false, int(bytes.size()));
        std::memcpy(bad.p.data, bytes.begin(), bytes.size());
        h.retain(idr.p);
        check(!h.canPrime(bad.p, config), reason);
        h.retain(bad.p);
        check(!h.canPrime(tail.p, config), reason);
    };
    invalid({0,0,0,0,0x41,0x80}, "empty NAL");
    invalid({0,0,0,3,0x41,0x80}, "length beyond sample");
    invalid({0,0,0,2,0x41,0x80,0}, "truncated next length");
    invalid({0,0,0,2,0x41,0x40}, "non-first slice");
    invalid({0,0,0,2,0xc1,0x80}, "forbidden bit");
    invalid({0,0,0,2,0x65,0x80}, "unmarked second IDR");
    invalid({0,0,0,2,0x06,0x80}, "no picture");
    invalid({0,0,0,2,0x67,0x80,0,0,0,2,0x41,0x80}, "in-band configuration");
    invalid({0,0,0,2,0x41,0x80,0,0,0,2,0x41,0x80}, "multiple slices");
}

static void bounds() {
    AVCScanHistory h;
    h.configure(config);
    Sample idr(0, true), next(1);
    h.retain(idr.p);
    for (int i = 1; i < 192; ++i) h.retain(Sample(i).p);
    Sample extra(192);
    check(h.size() == 192 && h.canPrime(extra.p, config), "packet limit inclusive");
    h.retain(extra.p);
    check(!h.size() && av_buffer_get_ref_count(idr.p.buf) == 1, "packet overflow clears window");
    constexpr int payload = 2 * 1024 * 1024 - AV_INPUT_BUFFER_PADDING_SIZE;
    Sample full(0, true, payload), over(0, true, payload + 1);
    h.retain(full.p);
    check(h.size() == 1 && h.canPrime(next.p, config), "byte limit inclusive");
    h.retain(next.p);
    check(!h.size() && av_buffer_get_ref_count(full.p.buf) == 1, "cumulative byte overflow");
    h.retain(over.p);
    check(!h.size(), "count backing storage including padding");
}

int main() {
    lifecycle();
    discontinuities();
    sampleFraming();
    bounds();
    std::puts("PASS AVC scan history: packet ownership, continuity, AVCC framing and bounds");
}
