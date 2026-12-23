#include "SPUntimedPresentation.hpp"
#include <cstdio>
#include <cstdlib>
#include <thread>

static void check(bool ok, const char *what) {
    if (!ok) { std::printf("FAIL untimed presentation: %s\n", what); std::exit(1); }
}

int main() {
    using sp::UntimedPresentTracker;
    const uint32_t untimedDisplay = 7, timedDisplay = 3, otherDisplay = 9;
    const uint32_t reveal = UntimedPresentTracker::revealCount;
    sp::TimedDisplayHistory first, second;
    UntimedPresentTracker t;
    t.useHistory(&first);
    uint64_t seq = 0;
    // Number of reveal requests in a run of untimed presents.
    auto run = [&](uint64_t epoch, uint64_t generation, uint32_t count, uint32_t display) {
        int requests = 0;
        for (uint32_t i = 0; i < count; ++i) requests += t.untimed(epoch, generation, ++seq, display);
        return requests;
    };

    uint64_t e4 = t.reset(4);
    check(!t.unavailable(untimedDisplay), "a new source starts with timing assumed");
    check(run(e4, 4, reveal - 1, untimedDisplay) == 0 && !t.unavailable(untimedDisplay), "29 untimed presents keep the cover");
    check(!t.visibleSequence(untimedDisplay), "isolated zeros cannot prevent recovery");
    check(run(e4, 4, 1, untimedDisplay) == 1 && t.unavailable(untimedDisplay), "the 30th asks to lift the cover");
    check(t.visibleSequence(untimedDisplay) == seq && !t.visibleSequence(otherDisplay), "progress is display specific");
    check(run(e4, 4, 40, untimedDisplay) == 0, "one request per run, not one per frame");
    check(t.visibleSequence(untimedDisplay) == seq, "visible progress continues beyond reveal");
    t.untimed(e4, 4, seq-10, untimedDisplay);
    check(t.visibleSequence(untimedDisplay) == seq, "a late callback cannot advance or reverse progress");
    check(!t.unavailable(otherDisplay) && !t.unavailable(0), "the flag belongs to the display it was seen on");
    t.revealDeferred(e4);
    check(run(e4, 4, 1, untimedDisplay) == 1, "a deferred reveal is asked for again");

    // A timed present of the current source ends the fallback even if it was not visible.
    t.timed(e4, 4, ++seq, untimedDisplay);
    check(!t.unavailable(untimedDisplay) && !t.visibleSequence(untimedDisplay), "a timed present clears the flag and progress");
    check(first.contains(untimedDisplay) && run(e4, 4, 40, untimedDisplay) == 0 && !t.unavailable(untimedDisplay),
          "that display now has a clock: its zeros are drops");
    first.forget(untimedDisplay);
    check(!first.contains(untimedDisplay) && run(e4, 4, reveal, untimedDisplay) == 1, "a reconfigured display must prove its clock again");
    t.useHistory(&second);

    // The run must be unbroken and only presents newer than the last break count.
    uint64_t e5 = t.reset(5);
    run(e5, 5, 20, untimedDisplay);
    uint64_t breakAt = ++seq;
    t.interrupted(e5, 5, breakAt);
    for (uint64_t late = breakAt - 15; late < breakAt; ++late) t.untimed(e5, 5, late, untimedDisplay);
    check(run(e5, 5, reveal - 1, untimedDisplay) == 0, "late zeros older than a break do not count");
    check(run(e5, 5, 1, untimedDisplay) == 1, "a full run after the break lifts the cover");

    // A visibility change breaks the run for presents drawn before it, whatever their source.
    uint64_t e6 = t.reset(6);
    run(e6, 6, reveal - 1, untimedDisplay);
    const uint64_t drawnBeforeHide = ++seq;
    t.interruptAll(seq);
    check(!t.untimed(e6, 6, drawnBeforeHide, untimedDisplay), "a present drawn before the change does not finish the run");
    check(run(e6, 6, reveal - 1, untimedDisplay) == 0 && run(e6, 6, 1, untimedDisplay) == 1, "a new run is needed after the change");

    // Changing display restarts the run and the flag; the old display no longer reports it.
    run(e6, 6, 20, otherDisplay);
    check(!t.unavailable(untimedDisplay) && !t.unavailable(otherDisplay), "moving to another display clears the flag");
    check(run(e6, 6, 10, otherDisplay) == 1 && t.unavailable(otherDisplay), "a full run on the new display lifts the cover");

    // Earlier sources, stop and resume.
    uint64_t e7 = t.reset(7);
    check(!t.unavailable(otherDisplay), "reset clears the flag before any present of the new source");
    check(run(e6, 6, 40, untimedDisplay) == 0 && !t.unavailable(untimedDisplay), "presents of the previous source never count");
    check(run(e7, 6, 40, untimedDisplay) == 0, "a mismatched generation never counts");
    run(e7, 7, reveal - 1, untimedDisplay);
    t.reset(0);
    uint64_t resumed = t.reset(7);
    check(run(e7, 7, 40, untimedDisplay) == 0, "presents from before a stop never count after resume");
    check(run(resumed, 7, reveal - 1, untimedDisplay) == 0, "resume starts a new run");
    check(run(resumed, 7, 1, untimedDisplay) == 1, "the resumed run lifts the cover on its own");
    t.revealDeferred(e7);
    check(run(resumed, 7, 1, untimedDisplay) == 0, "a deferral for an earlier epoch is ignored");
    t.reset(0);
    check(run(t.epoch(), 0, 40, untimedDisplay) == 0, "a stopped view never counts");
    uint64_t e8 = t.reset(8);
    check(run(e8, 8, 40, 0) == 0, "an unknown display never counts");

    // A timed present of an earlier source still teaches the history.
    t.timed(e7, 7, ++seq, timedDisplay);
    check(second.contains(timedDisplay) && run(e8, 8, 40, timedDisplay) == 0, "timed history is independent of the source");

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
