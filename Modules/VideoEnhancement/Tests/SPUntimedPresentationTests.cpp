#include "SPUntimedPresentation.hpp"
#include <cstdio>
#include <cstdlib>
#include <thread>
#include <vector>

static void check(bool ok, const char *what) {
    if (!ok) { std::printf("FAIL untimed presentation: %s\n", what); std::exit(1); }
}

int main() {
    using sp::UntimedPresentTracker;
    const uint32_t untimedDisplay = 7, timedDisplay = 3, otherDisplay = 9;
    sp::TimedDisplayHistory first, second;
    UntimedPresentTracker t;
    t.useHistory(&first);
    uint64_t seq = 0;
    auto run = [&](uint64_t epoch, uint64_t generation, uint32_t count, uint32_t display = 7) {
        bool reveal = false;
        for (uint32_t i = 0; i < count; ++i) reveal = t.untimed(epoch, generation, ++seq, display);
        return reveal;
    };

    uint64_t e4 = t.reset(4);
    check(!t.unavailable(), "a new source starts with timing assumed");
    check(!run(e4, 4, UntimedPresentTracker::revealCount - 1, untimedDisplay) && !t.unavailable(), "29 untimed presents keep the cover");
    check(t.untimed(e4, 4, ++seq, untimedDisplay) && t.unavailable(), "the 30th untimed present lifts the cover");
    check(run(e4, 4, 1, untimedDisplay), "later untimed presents keep it lifted");

    // A timed present of the current source ends the fallback even if it was not visible.
    t.timed(e4, 4, ++seq, untimedDisplay);
    check(!t.unavailable(), "a timed present clears the flag");
    check(first.contains(untimedDisplay) && !run(e4, 4, 40, untimedDisplay), "that display now has a clock: its zeros are drops");
    t.useHistory(&second);

    // The run must be unbroken and only newer than the last break counts.
    uint64_t e5 = t.reset(5);
    run(e5, 5, 20, untimedDisplay);
    uint64_t breakAt = ++seq;
    t.interrupted(e5, 5, breakAt);
    for (uint64_t late = breakAt - 15; late < breakAt; ++late) t.untimed(e5, 5, late, untimedDisplay);
    check(!run(e5, 5, UntimedPresentTracker::revealCount - 1, untimedDisplay), "late zeros older than a break do not count");
    check(run(e5, 5, 1, untimedDisplay), "a full run after the break lifts the cover");

    // Changing display restarts the run but keeps an established fallback.
    uint64_t e6 = t.reset(6);
    run(e6, 6, 20, untimedDisplay);
    check(!run(e6, 6, 20, otherDisplay), "moving to another display restarts the run");
    check(run(e6, 6, 10, otherDisplay), "a full run on the new display lifts the cover");

    // Earlier sources, stop and resume.
    uint64_t e7 = t.reset(7);
    check(!t.unavailable(), "reset clears the flag before any present of the new source");
    check(!run(e6, 6, 40, untimedDisplay) && !t.unavailable(), "presents of the previous source never count");
    check(!run(e7, 6, 40, untimedDisplay), "a mismatched generation never counts");
    run(e7, 7, UntimedPresentTracker::revealCount - 1, untimedDisplay);
    t.reset(0);
    uint64_t resumed = t.reset(7);
    check(!run(e7, 7, 40, untimedDisplay), "presents from before a stop never count after resume");
    check(!run(resumed, 7, UntimedPresentTracker::revealCount - 1, untimedDisplay), "resume starts a new run");
    check(run(resumed, 7, 1, untimedDisplay), "the resumed run lifts the cover on its own");
    t.reset(0);
    check(!run(t.epoch(), 0, 40, untimedDisplay), "a stopped view never counts");
    uint64_t e8 = t.reset(8);
    check(!run(e8, 8, 40, 0), "an unknown display never counts");

    // A timed present of an earlier source still teaches the history.
    t.timed(e7, 7, ++seq, timedDisplay);
    check(second.contains(timedDisplay) && !run(e8, 8, 40, timedDisplay), "timed history is independent of the source");

    // Either Metal callback may arrive first; the untimed present settles exactly once.
    for (int order = 0; order < 2; ++order) {
        sp::PresentOutcome o;
        if (order == 0) {
            o.present = sp::PresentOutcome::untimed; check(o.settleUntimed() == sp::PresentOutcome::pending, "presented first waits for the GPU");
            o.gpu = sp::PresentOutcome::gpuCompleted; check(o.settleUntimed() == sp::PresentOutcome::gpuCompleted, "GPU completion settles it");
        } else {
            o.gpu = sp::PresentOutcome::gpuFailed; check(o.settleUntimed() == sp::PresentOutcome::pending, "GPU first waits for the present");
            o.present = sp::PresentOutcome::untimed; check(o.settleUntimed() == sp::PresentOutcome::gpuFailed, "the present settles a failed GPU run");
        }
        check(o.settleUntimed() == sp::PresentOutcome::pending, "settles only once");
    }
    sp::PresentOutcome timedOutcome;
    timedOutcome.gpu = sp::PresentOutcome::gpuCompleted; timedOutcome.present = sp::PresentOutcome::timed;
    check(timedOutcome.settleUntimed() == sp::PresentOutcome::pending, "timed presents are not untimed outcomes");
    for (int i = 0; i < 2000; ++i) {
        sp::PresentOutcome o; std::atomic<int> settled{0};
        std::thread gpu([&] { o.gpu = sp::PresentOutcome::gpuCompleted; if (o.settleUntimed()) ++settled; });
        std::thread present([&] { o.present = sp::PresentOutcome::untimed; if (o.settleUntimed()) ++settled; });
        gpu.join(); present.join();
        check(settled == 1, "concurrent callbacks settle exactly once");
    }
    std::printf("untimed presentation assertions passed\n");
}
