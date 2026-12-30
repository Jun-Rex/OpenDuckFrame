#include "SPGamePredictionPolicy.hpp"
#include <cassert>
#include <cstdio>
int main() {
    sp::GameMotionBudget cost;
    // Three scattered overruns in eight calls, including the final warp.
    for (int i = 1; i <= 8; ++i) {
        assert(cost.available(i));
        cost.record(i, true, i == 1 || i == 5 || i == 8 ? 4.1 : 4., 4.);
    }
    assert(!cost.available(9.99) && cost.available(10));
    cost.record(10, false, 0., 4.);
    assert(!cost.available(13.99) && cost.available(14));
    for (int i = 14; i < 22; ++i) cost.record(i, true, 3., 4.);
    cost.record(22, false, 0., 4.);
    assert(!cost.available(23.99) && cost.available(24));
    double time = 24;
    for (int wait : {4,8,16,32,32}) {
        cost.record(time, false, 0., 4.);
        time += wait;
        assert(cost.available(time) && !cost.available(time-.01));
    }
    cost = {};
    for (int i = 1; i <= 9; ++i) cost.record(i,true,i == 1 || i >= 8 ? 5. : 2.,4.);
    assert(cost.available(9));
    puts("Core ML deadline window, fallback, backoff, ceiling and recovery passed");
    sp::GamePredictionPolicy p;
    for(int i=1;i<=6;i++) assert(!p.observe(6,0,.9,true,false,false,i,i+1));
    assert(p.target(100)==100 && p.target(50)==50 && p.target(0)==0);
    assert(p.observe(0,7,.91,true,false,false,7,8));
    assert(p.target(100)==25 && p.suppressed==1);
    assert(!p.observe(-8,0,.9,true,false,false,11,12));
    assert(!p.observe(-8,0,.9,true,false,false,12,13));
    assert(p.share==45);
    assert(p.observe(-8,0,.9,true,true,false,13,14));
    assert(p.share==25 && p.suppressed==2);
    for(int i=14;i<24;i++) p.observe(0,0,0,false,false,false,i,i+1);
    assert(p.share==25);
    for(int i=24;i<34;i++) assert(!p.observe(10,0,.9,true,false,false,i,i+1));
    assert(p.share==100);
    p.observe(10,0,.9,true,false,true,34,35);
    assert(p.share==75);
    assert(p.observe(-10,0,.9,true,false,false,35,36));
    p={};
    assert(!p.observe(-4,0,.9,true,false,false,36,37) && p.suppressed==0);
    puts("Adaptive prediction: caps, adjacent turn, input veto, load, recovery and reset passed");
}
