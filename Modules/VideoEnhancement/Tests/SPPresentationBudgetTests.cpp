#include "SPFPSMeter.hpp"
#include "SPPresentationBudget.hpp"
#include "SPRateSchedule.hpp"
#include <cassert>
#include <cstdio>
#include <cstring>

static constexpr int64_t S=1000000000LL, start=10000000000LL;
static void feed(sp::NativeCadenceGate &g, int count, int fps, int64_t &pts, int64_t &host,
                 bool phase=false, bool periodic=false, int omit=-1, uint64_t gen=1, int width=2560, int height=1410) {
    for (int i=0;i<count;i++) {
        pts += S/fps; host += S/fps;
        if (i==omit) { pts += S/fps; host += S/fps; }
        int64_t jitter = phase ? (i%2 ? 400000 : -400000) : 0;
        if (periodic && i%30==0) jitter += 1000000;
        g.observe(pts,host+jitter,gen,width,height);
    }
}
static void checkNativePause(int fps) {
    sp::NativeCadenceGate gate;
    gate.configure(fps,0);
    int64_t pts=0,host=start;
    auto observe = [&](int64_t dp, int64_t dh) {
        pts+=dp; host+=dh;
        gate.observe(pts,host,1,2560,1410);
        return gate.query(host);
    };
    const int64_t frame=S/fps;
    feed(gate,fps,fps,pts,host);
    assert(gate.query(host).active);
    // The 60 Hz game spike fixture pauses for 100 ms on both clocks.
    // Arrival jitter adds 215 us. The first callback after it must stay
    // native and the raw, unadjusted rates must still report the pause.
    const auto first=observe(frame+100000000,frame+100215000);
    assert(first.active && first.entries==1 && first.exits==0);
    assert(first.ptsFPS<fps*.94 && first.hostFPS<fps*.94);
    for(int i=0;i<fps;i++) assert(observe(frame,frame).active);
    // An independent pause is still allowed at the exact freshness boundary.
    assert(observe(150000000,150000000).active);
    for(int i=0;i<fps/3;i++) assert(observe(frame,frame).active);
    // The second pause fits the long window but is outside the short one.
    auto repeated=observe(frame+100000000,frame+100000000);
    assert(!repeated.active && !std::strcmp(repeated.reason,"cadence_slow"));
    feed(gate,fps,fps,pts,host);
    assert(gate.query(host).active);
    // A real drop to half rate immediately after one pause still exits.
    assert(observe(frame+100000000,frame+100000000).active);
    feed(gate,3,fps/2,pts,host);
    assert(!gate.query(host).active);
    for(bool hostOnly:{false,true}) {
        feed(gate,fps,fps,pts,host);
        assert(gate.query(host).active);
        assert(!observe(frame+(hostOnly?0:100000000),frame+(hostOnly?100000000:0)).active);
    }
    feed(gate,fps,fps,pts,host);
    assert(gate.query(host).active);
    const auto stale=observe(150000001,150000001);
    assert(!stale.active && !std::strcmp(stale.reason,"timestamp_discontinuity"));
}

static void checkNativeJitter() {
    sp::NativeCadenceGate gate;
    gate.configure(60,0);
    int64_t pts=0,host=start;
    constexpr int64_t frame=S/60;
    auto observe = [&](int64_t dp, int64_t dh) {
        pts+=dp; host+=dh;
        gate.observe(pts,host,1,2560,1410);
        return gate.query(host).active;
    };
    // Two groups from a 60 Hz capture with evenly spaced source PTS.
    // Timers that fire late are followed by earlier callbacks. The third
    // late callback in each group previously broke native presentation.
    feed(gate,60,60,pts,host);
    assert(gate.query(host).active);
    for (int64_t gap : {22843500,10713458,16488917,22736667,10619208,22583167,12844792})
        assert(observe(frame,gap));
    feed(gate,60,60,pts,host);
    for (int64_t gap : {15615667,22760750,10861542,24737250,7926958,22556250,13467333})
        assert(observe(frame,gap));
    assert(gate.query(host).exits==0);
    // A single 100 ms pause can land between two jittery callbacks.
    // The pause cannot also be counted as a third slow interval.
    feed(gate,60,60,pts,host);
    for (int64_t gap : {11037000,22501000,10824000,22579000,119547000,7889000,22457000,10804000,22717000,12649000})
        assert(observe(gap>100000000 ? frame+100000000 : frame,gap));
    assert(gate.query(host).exits==0);
    // Three slow callbacks on either clock or both still disengage.
    for (int clocks : {1,2,3}) {
        feed(gate,60,60,pts,host);
        assert(gate.query(host).active);
        for (int i=0;i<3;++i) observe(clocks&1 ? 2*frame : frame, clocks&2 ? 2*frame : frame);
        assert(!gate.query(host).active);
    }
    // An earlier arrival alone is not a catch-up if the pair is still slow.
    feed(gate,60,60,pts,host);
    assert(gate.query(host).active);
    for (int64_t gap : {22800000,15000000,22800000,15000000,22800000})
        observe(frame,gap);
    assert(!gate.query(host).active);
    // Source timing that jumps with the callback is not host-only jitter.
    feed(gate,60,60,pts,host);
    assert(gate.query(host).active);
    for (int64_t gap : {22800000,10600000,22800000,10600000,22800000})
        observe(gap,gap);
    assert(!gate.query(host).active);
}

int main() {
    checkNativeJitter();
    checkNativePause(60);
    checkNativePause(120);
    for (int variant=0;variant<4;variant++) {
        sp::NativeCadenceGate g; g.configure(120,0); int64_t pts=0,host=start;
        feed(g,620,120,pts,host,variant==1,variant==2,variant==3 ? 70 : -1);
        auto s=g.query(host+2000000); assert(s.active && s.ptsFPS>117.6 && s.hostFPS>114);
    }
    sp::NativeCadenceGate gate; gate.configure(120,0); int64_t pts=0,host=start;
    feed(gate,120,120,pts,host); assert(gate.query(host).active);
    feed(gate,1,120,pts,host,false,false,0); assert(gate.query(host).active); // isolated miss
    // Recorded delayed callback followed by two early catch-up callbacks:
    // evaluate immediately after each callback, not just after averaging.
    sp::NativeCadenceGate delayed; delayed.configure(120,0); int64_t dp=0,dh=start;
    feed(delayed,200,120,dp,dh); assert(delayed.query(dh).active);
    for (int64_t hostInterval : {29161375LL,2327166LL,1005375LL}) {
        dp+=S/120; dh+=hostInterval; delayed.observe(dp,dh,1,2560,1410);
        assert(delayed.query(dh).active);
    }
    feed(delayed,45,110,dp,dh); assert(!delayed.query(dh).active);
    feed(delayed,85,120,dp,dh); assert(delayed.query(dh).active);
    // Repeated long intervals without catch-up reduce the actual rate even
    // when each short window sees at most one anomaly. Test both clocks.
    for (bool slowPTS : {false, true}) {
        sp::NativeCadenceGate repeated; repeated.configure(120,0);
        int64_t rp=0,rh=start; feed(repeated,200,120,rp,rh); assert(repeated.query(rh).active);
        int exitedAt=-1;
        for (int i=0;i<600;i++) {
            const int64_t interval=i%30==0 ? 29161375LL : S/120;
            rp += slowPTS ? interval : S/120; rh += slowPTS ? S/120 : interval;
            repeated.observe(rp,rh,1,2560,1410);
            if (!repeated.query(rh).active && exitedAt<0) exitedAt=i;
        }
        assert(exitedAt>=0 && exitedAt<120 && !repeated.query(rh).active);
        feed(repeated,85,120,rp,rh); assert(repeated.query(rh).active);
    }
    for (int fps : {60,30}) {
        feed(gate,3,fps,pts,host); assert(!gate.query(host).active);
        feed(gate,80,fps,pts,host); assert(!gate.query(host).active);
        feed(gate,85,120,pts,host); assert(gate.query(host).active);
    }
    feed(gate,45,110,pts,host); assert(!gate.query(host).active);
    feed(gate,85,120,pts,host); assert(gate.query(host).active);
    assert(!gate.query(host+151000000).active);
    host += 151000000; pts += 151000000;
    feed(gate,85,120,pts,host); assert(gate.query(host).active);
    gate.observe(pts+S/120,host+S/120,2,2560,1410); assert(!gate.query(host+S/120).active);
    pts+=S/120; host+=S/120; feed(gate,85,120,pts,host,false,false,-1,2); assert(gate.query(host).active);
    gate.observe(pts+S/120,host+S/120,2,1920,1080); assert(!gate.query(host+S/120).active);
    pts+=S/120; host+=S/120; feed(gate,85,120,pts,host,false,false,-1,2,1920,1080); assert(gate.query(host).active);
    gate.configure(119.88,0); assert(!gate.query(host).active);
    feed(gate,85,120,pts,host,false,false,-1,2,1920,1080); assert(gate.query(host).active);
    gate.configure(119.88,60); assert(!gate.query(host).active);
    feed(gate,85,120,pts,host,false,false,-1,2,1920,1080); assert(gate.query(host).active);
    gate.configure(119.88,60,2); assert(!gate.query(host).active);
    feed(gate,85,120,pts,host,false,false,-1,2,1920,1080); assert(gate.query(host).active);
    gate.configure(119.88,60,3); assert(!gate.query(host).active); // same Hz, different screen
    feed(gate,85,120,pts,host,false,false,-1,2,1920,1080); assert(gate.query(host).active);
    gate.observe(pts,host+S/120,2,1920,1080); assert(!gate.query(host+S/120).active);
    auto after=gate.query(host+S/120); assert(!std::strcmp(after.reason,"timestamp_discontinuity"));
    // A slow pump/acceptance stream does not change the independently observed raw cadence.
    sp::NativeCadenceGate raw; raw.configure(120,0); sp::FPSMeter pump;
    int64_t rp=0,rh=start;
    for(int i=0;i<120;i++) { rp+=S/120; rh+=S/120; raw.observe(rp,rh,1,2560,1410); if(i%4==0) pump.input(rp,rh); }
    assert(raw.query(rh).active && pump.inputArrivalRate(rh)<35);
    // Scheduler still preserves its original multiplier and phase ordering.
    sp::SPRateScheduler scheduler; sp::SPRateRequest rate; rate.kind=sp::SPRateKind::Multiplier; rate.multiplier=2;
    assert(scheduler.reset(rate,1,sp::spMake(1,2)));
    sp::SPScheduleInput a; a.identity=1; a.generation=1; a.pts=sp::spMake(0,120);
    assert(scheduler.push(a).reject==sp::SPScheduleReject::None);
    a.identity=2; a.pts=sp::spMake(1,120); auto next=scheduler.push(a);
    assert(next.reject==sp::SPScheduleReject::None && next.events.size()==2);
    assert(next.events[0].action==sp::SPScheduleAction::Interpolate && next.events[1].action==sp::SPScheduleAction::PresentSource);
    std::puts("{\"ok\":true,\"scope\":\"production raw cadence gate and scheduler, simulated timestamps only\"}");
}
