#include "SPScanHistory.hpp"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <initializer_list>

using sp::ScanHistory;
static constexpr uint64_t config = 42;

static void check(bool ok, const char *message) {
    if (!ok) {
        std::fprintf(stderr, "FAIL scan history: %s\n", message);
        std::exit(1);
    }
}

// Length-prefixed sample framing only. No parser, decoder or media file is involved.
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
        ScanHistory h;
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
    ScanHistory h;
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
    ScanHistory h;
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

static void hevcFraming() {
    using Format = ScanHistory::Format;
    // Each fake NAL is a two-byte HEVC header and one payload byte.
    const uint8_t sets[] = {64,1,1, 66,1,2, 68,1,3, 68,1,4};
    ScanHistory::HEVCSetup setup;
    ScanHistory h;
    Sample idr(0, true, 7), next(1, false, 7), tail(2, false, 7);
    idr.p.data[4] = 40;
    next.p.data[4] = 2;
    tail.p.data[4] = 0;
    for (auto *p : {&idr.p, &next.p, &tail.p}) {
        p->data[5] = 1;
        p->data[6] = 0x80;
    }
    for (size_t pos = 0; pos < sizeof(sets); pos += 3) {
        setup.append(sets[pos] >> 1, sets + pos, 3);
        if (pos < 6) check(!setup.complete(), "incomplete hvcC");
    }
    check(setup.complete(), "VPS, SPS and two PPS");
    auto malformed = setup;
    malformed.append(33, sets, 3);
    h.configureHEVC(config, Format::HVC1, malformed);
    h.retain(idr.p);
    check(!h.size(), "bad hvcC array type alongside valid sets");
    h.configureHEVC(config, Format::HVC1, setup);
    h.retain(idr.p);
    next.p.pts = 2;
    tail.p.pts = 1;
    check(h.canPrime(next.p, config), "hvc1 IDR_N_LP");
    h.retain(next.p);
    check(h.canPrime(tail.p, config), "hvc1 reordered PTS");
    tail.p.pts = -1;
    check(!h.canPrime(tail.p, config), "leading picture");
    tail.p.pts = 1;
    auto reject = [&](std::initializer_list<uint8_t> bytes, const char *why) {
        Sample bad(1, false, int(bytes.size()));
        std::memcpy(bad.p.data, bytes.begin(), bytes.size());
        h.retain(idr.p);
        check(!h.canPrime(bad.p, config), why);
        h.retain(bad.p);
        check(!h.canPrime(tail.p, config), why);
    };
    reject({0,0,0,3,2,0,128}, "zero temporal_id_plus1");
    reject({0,0,0,3,2,9,128}, "nonzero layer");
    reject({0,0,0,3,2,1,0}, "not first slice");
    reject({0,0,0,2,2,1}, "truncated slice");
    reject({0,0,0,3,2,1,128,0,0,0,3,0,1,128}, "two pictures");
    reject({0,0,0,3,2,1,128,0,0,0,3,68,1,3}, "PPS after picture");
    idr.p.data[4] = 42;
    h.retain(idr.p);
    check(!h.canPrime(next.p, config), "CRA cannot stand in for IDR");
    idr.p.data[4] = 38;
    h.configureHEVC(config, Format::HEV1, setup);
    h.retain(idr.p);
    check(!h.canPrime(next.p, config), "hev1 without in-band setup");
    Sample key(0, true, 35);
    const uint8_t bytes[] = {0,0,0,3,64,1,1, 0,0,0,3,66,1,2,
                             0,0,0,3,68,1,3, 0,0,0,3,68,1,4, 0,0,0,3,38,1,128};
    std::memcpy(key.p.data, bytes, sizeof(bytes));
    h.retain(key.p);
    check(h.canPrime(next.p, config), "hev1 matched setup and IDR_W_RADL");
    for (int i : {6,13,20,27}) {
        Sample changed(0, true, 35);
        std::memcpy(changed.p.data, bytes, sizeof(bytes));
        changed.p.data[i] ^= 1;
        h.retain(changed.p);
        check(!h.canPrime(next.p, config), "changed parameter set");
    }
    Sample merged(0, true, 35);
    std::memcpy(merged.p.data, bytes, sizeof(bytes));
    merged.p.data[3] = 24;
    for (int i : {10,17,24}) merged.p.data[i] = 1;
    h.retain(merged.p);
    check(!h.canPrime(next.p, config), "flattened parameter sets in one NAL");
}

static void bounds() {
    ScanHistory h;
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
    hevcFraming();
    bounds();
    std::puts("PASS scan history: packet ownership, continuity, AVC/HEVC framing and bounds");
}
