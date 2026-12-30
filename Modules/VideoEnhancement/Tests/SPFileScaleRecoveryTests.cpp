#include "SPFileScaleRecovery.hpp"
#include <cassert>
#include <cstdio>
using Recovery = sp::FileScaleRecovery;

int main() {
    assert(Recovery::effectiveFPS(60, 50) == 50);
    assert(Recovery::effectiveFPS(120, 48) == 48);
    assert(Recovery::effectiveFPS(60, 0) == 60);
    Recovery state;
    state.defer(0);
    for (int t = 1; t < 10; ++t) assert(!state.canRetry(t, true));
    assert(!state.canRetry(10, false)); // Don't probe while the generator is struggling.
    assert(!state.canRetry(11, true) && !state.canRetry(12, true) && state.canRetry(13, true));
    assert(state.attempts == 1 && state.retryAfter == 33);
    for (int t = 14; t < 33; ++t) assert(!state.canRetry(t, true));
    assert(state.canRetry(33, true));
    assert(state.attempts == 2 && state.retryAfter == 73);
    for (int t = 73; t < 1500; ++t) {
        if (state.canRetry(t, true)) assert(state.retryAfter - t <= 180);
    }

    // Changes in cumulative data, not the most recent picture, drive relief.
    state = {};
    Recovery::Work work;
    auto window = [&](int micros, int failures = 0) {
        work.count += 50;
        work.micros += 50 * micros;
        work.failed += failures;
        return state.overloaded(work, 50);
    };
    assert(!window(24000) && !window(22000));
    assert(!window(10000));
    assert(!window(22000) && !window(22000) && window(22000));
    state.defer(20);
    for (int i = 0; i < 30; ++i) assert(!window(10000));
    assert(state.backoff == 0);
    assert(!window(0,20) && !window(0,20) && window(0,20));

    state = {};
    state.preference = Recovery::Preference::quality;
    state.last = work;
    for (int i = 0; i < 4; ++i) assert(!window(25000));
    assert(window(25000));
    state.defer(0);
    assert(state.retryAfter == 6);
    state = {};
    state.last = work;
    state.preference = Recovery::Preference::smooth;
    assert(!window(19500) && !window(19500) && window(19500));
    state.defer(0);
    assert(state.retryAfter == 20);
    assert(!state.overloaded({}, 60));
    // A stalled scaler may finish fewer than six pictures in a second.
    state = {};
    for (int i = 1; i <= 6; ++i) {
        work = {4u*i, 1000000u*i, 0};
        assert(state.overloaded(work, 50) == (i == 6));
    }
    assert(state.pressure == 12.5);
    assert(!state.overloaded({}, 50) && state.overload == 0);
    std::puts("PASS file scale: overload, failure, cooldown, retry backoff and reset");
}
