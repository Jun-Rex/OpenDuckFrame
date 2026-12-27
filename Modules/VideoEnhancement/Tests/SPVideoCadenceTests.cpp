#include "SPVideoCadence.hpp"
#include <cstdio>
#include <vector>
#include <cstdlib>

static void require(bool ok, const char *message) { if (!ok) { std::fprintf(stderr,"%s\n",message); std::exit(1); } }
static void feed(sp::VideoCadenceDetector &detector, double fps, int capture, double begin, double seconds, int zones = 6) {
    int previous = -1;
    for (int tick = 0; tick < int(seconds*capture); ++tick) {
        double time = begin + double(tick)/capture;
        int frame = int(std::floor((time + 1e-7)*fps));
        std::array<bool,6> changes{};
        for(int z=0; z<zones; ++z) changes[z] = previous >= 0 && frame != previous;
        detector.observeChanges(changes,std::llround(time*1e9)); previous=frame;
    }
}

struct PictureRun {
    sp::VideoCadenceRetimer retimer;
    int fps = 0, pending = -1, last = -1, repeated = 0, skipped = 0, emitted = 0, prompt = 0;
    int64_t lastBucket = INT64_MIN, took = 0, lastRelease = 0;
    sp::SPRational lastPts{};
    double lead = 0;
    std::vector<double> late;

    void emit(int64_t now) {
        lastRelease = now;
        const auto bucket = retimer.bucket();
        const auto pts = retimer.take();
        if (lastBucket != INT64_MIN) {
            require(sp::spCmp(pts, lastPts) > 0, "retimed PTS did not advance");
            sp::SPRational delta{};
            require(bucket > lastBucket && sp::spSub(pts, lastPts, delta) &&
                    sp::spCmp(delta, sp::spMake(bucket - lastBucket, fps)) == 0,
                    "capture phase correction altered the output PTS grid");
        }
        const double at = double(pts.num) * 1e9 / pts.den;
        lead += (at - took) / 1e6;
        late.push_back((now - at) / 1e6);
        if (last >= 0) {
            repeated += pending == last;
            skipped += std::max(0, pending - last - 1);
        }
        last = pending;
        lastBucket = bucket;
        lastPts = pts;
        pending = -1;
        ++emitted;
    }

    void capture(const sp::VideoCaptureTiming &timing, int picture, int64_t appeared, int64_t ns) {
        if (pending >= 0 && ns >= retimer.deadline()) emit(retimer.deadline());
        if (fps != timing.fps) {
            retimer.reset();
            fps = timing.fps;
            pending = -1;
            lastBucket = INT64_MIN;
        }
        // The live processor passes captures through while unlocked.
        if (!fps) { if (last >= 0) last = picture; return; }
        const auto action = retimer.offer(timing, ns, [&] { emit(ns); });
        require(action != sp::VideoCadenceRetimer::Reversed, "phase tracking reversed bucket order");
        if (action == sp::VideoCadenceRetimer::Coalesce) return;
        if (pending < 0) {
            const auto deadline = retimer.deadline();
            require(deadline >= ns && deadline - ns <= (1000000000LL + fps - 1) / fps,
                    "adjusted bucket is not aligned to its capture");
        }
        pending = picture;
        took = appeared;
        if (action == sp::VideoCadenceRetimer::Release) { ++prompt; emit(ns); }
    }

    double latency() {
        std::sort(late.begin(), late.end());
        return lead / emitted + late[late.size() * 95 / 100];
    }
};

// A subtitle can cover both moving regions or two of three. A real
// picture may change only under a comment and have no later replacement.
static void checkAmbiguousPaints() {
    for (int movie : {0x18, 0x38, 0x3f}) {
        const int fps = movie == 0x3f ? 30 : 25;
        sp::VideoCadenceDetector detector;
        PictureRun run;
        for (int tick = 0; tick <= 604; ++tick) {
            const int frame = tick * fps / 60;
            const bool fresh = frame != (tick - 1) * fps / 60;
            if (fps == 25 && !fresh && tick % 60 != 2) continue;
            if (fps == 30 && tick == 603) continue;
            const int mask = fps == 25 ? (fresh ? movie : 0x18) : (fresh && tick != 602 ? 0x3f : 0x01);
            std::array<bool, 6> changed{};
            for (int z = 0; z < 6; ++z) changed[z] = mask & (1 << z);
            const auto ns = 10000000000LL + std::llround(tick * 1e9 / 60);
            detector.observeChanges(changed, ns);
            run.capture(detector.timing(), frame, ns, ns);
            if (tick == 602) require(run.pending == frame, "ambiguous paint did not wait for the next picture");
            if (movie == 0x38 && tick == 603) {
                require(run.last == frame && run.pending < 0, "replacement did not release immediately");
                run.capture({fps, detector.timing().phaseNs}, frame, ns, ns + 10000000);
                require(run.pending < 0, "released bucket reopened");
            }
        }
        if (run.pending >= 0) run.emit(run.retimer.deadline());
        require(run.fps == fps && run.last == 604 * fps / 60 && !run.skipped && !run.repeated,
                "ambiguous paint displaced a movie picture");
    }
}

// A stationary movie must not freeze comments that keep repainting at 60 Hz.
static void checkMoviePause(int fps, int pauseTicks, int phase, int zones) {
    sp::VideoCadenceDetector detector;
    PictureRun run;
    const int start = 8 * 60, resume = start + pauseTicks;
    int previous = -1, prompt = 0, before = 0;
    for (int tick = 0; tick < resume + 5 * 60; ++tick) {
        const int movieTick = tick - std::clamp(tick - start + 1, 0, pauseTicks);
        const int frame = (movieTick * fps + phase) / 60;
        std::array<bool, 6> changed{};
        changed.fill(frame != previous);
        std::fill_n(changed.begin(), zones, true);
        previous = frame;
        const auto ns = 10000000000LL + std::llround(tick * 1e9 / 60);
        detector.observeChanges(changed, ns);
        if (tick == start) before = run.emitted;
        if (tick == resume) prompt = run.prompt;
        const auto last = run.lastRelease;
        run.capture(detector.timing(), frame, ns, ns);
        if (tick == resume + 59) require(run.prompt > prompt, "early release did not resume within a second");
        if (tick >= start && tick <= resume) {
            require(ns - last <= std::llround(2e9 / fps + 1e9 / 60), "comments froze during a movie pause");
            if (tick < resume && run.emitted > before + 1)
                require(run.lastRelease - last <= (1000000000LL + fps - 1) / fps, "comments missed a slot");
        }
    }
    if (run.pending >= 0) run.emit(run.retimer.deadline());
    require(!run.skipped && run.last == previous, "resume skipped a movie picture");
}

enum class Motion { None, Page, Copies, Comments, Row, Spinner, Subtitles, Controls, Local, Drop, Switch, Burst };

// Run both policies on the same two minutes of captures. A repaint keeps
// the original picture's arrival time, even when it opens a new bucket.
static double checkPictureOrder(int fps, int capture, bool fractional, Motion motion, bool jitter,
                                int phase, double quiet, bool fractionalCapture = false) {
    sp::VideoCadenceDetector detector;
    PictureRun wait, early;
    int input = -1, nextExtra = 10 * capture, direct = 0, singles = 0;
    int64_t appeared = 0;
    const bool steady = motion == Motion::None || motion == Motion::Page || motion == Motion::Copies;
    const int other = fps == 24 ? 30 : 24;
    bool dropped = false;
    // Warm the rate estimator before measuring steady playback. End on a
    // movie change so a final repaint still has a chance to be replaced.
    for (int tick = (steady || motion == Motion::Row ? 2 : 10) * capture; tick < 131 * capture; ++tick) {
        const int after = tick - 70 * capture;
        const int rate = motion == Motion::Switch && after >= 0 ? other : fps;
        const int frames = tick * fps + after * (rate - fps);
        const int picture = (frames * (fractionalCapture ? 1001 : 1000) + phase * capture * 1000 / 9) /
                            (capture * (fractional ? 1001 : 1000));
        const bool fresh = picture != input;
        if (motion == Motion::Drop && !dropped && after >= 0 && fresh) {
            dropped = true;
            continue;
        }
        const bool comments = motion == Motion::Page || motion == Motion::Comments ||
            motion == Motion::Local || motion == Motion::Drop || motion == Motion::Switch ||
            (motion == Motion::Burst && std::abs(after) < 30 * capture);
        const bool extra = (motion == Motion::Spinner || motion == Motion::Subtitles) && !fresh && tick >= nextExtra;
        if (extra) nextExtra += motion == Motion::Spinner ? capture / 5 : capture;
        const bool row = motion == Motion::Row || (motion == Motion::Controls && after >= 0 && after < capture * 3 / 10);
        if (!fresh && !comments && !extra && !row && motion != Motion::Copies) continue;
        std::array<bool, 6> changed{};
        changed.fill(fresh);
        if (comments) std::fill_n(changed.begin(), motion == Motion::Comments ? 1 : 2, true);
        const bool local = motion == Motion::Local && fresh && picture % 7 == 0;
        if (local) changed = {false, false, false, false, false, true};
        if (extra && motion == Motion::Subtitles) changed[4] = changed[5] = true;
        if (row) changed[0] = changed[1] = changed[2] = true;
        input = picture;
        int64_t ns = std::llround(tick * (fractionalCapture ? 1.001e9 : 1e9) / capture);
        if (jitter) ns += ((tick * 7919) % 4001 - 2000) * 1000;
        if (fresh) appeared = ns;
        detector.observeChanges(changed, ns);
        if (tick < 10 * capture) continue;
        if (!detector.fps() && fresh) ++direct;
        if (steady && detector.fps()) require(detector.fps() == fps, "wrong video rate under page motion");
        wait.capture({detector.fps(), detector.phaseNs(), detector.concentratedPhase(), detector.filmCatchUp()},
                     picture, appeared, ns);
        const auto previous = early.retimer.bucket();
        early.capture(detector.timing(), picture, appeared, ns);
        if (motion == Motion::None && detector.fps()) {
            singles = early.retimer.bucket() == previous + 1 ? singles + 1 : 1;
            require((early.pending < 0) == (singles > 2 * fps), "single-capture release changed after a gap");
        }
        if (local && detector.fps()) require(early.pending == picture, "lost or rushed a local movie change");
        if (tick >= 130 * capture && fresh) break;
    }
    if (wait.pending >= 0) wait.emit(wait.retimer.deadline());
    if (early.pending >= 0) early.emit(early.retimer.deadline());
    const int minimum = motion == Motion::Switch ? 55 * (24 + 30) : 115 * fps;
    // The legacy phase vote can reject 30 on 48 Hz. The live processor
    // passes those pictures through and has no retimed latency to measure.
    const bool intermittent = fps == 30 && capture == 48;
    const int expected = motion == Motion::Switch ? other : fps;
    require(detector.fps() == expected || (intermittent && !detector.fps()), "movie did not retain or recover its rate");
    const int passed = intermittent ? direct : 0;
    require(std::min(wait.emitted, early.emitted) + passed >= minimum, "too few movie pictures");
    require(bool(early.emitted) == bool(wait.emitted), "inconsistent source fallback");
    if (!early.emitted) return 0;
    const double latency = early.latency();
    const double baseline = wait.latency();
    require(early.repeated <= wait.repeated && early.skipped <= wait.skipped, "early release lost picture order");
    if (motion == Motion::Local) require(!early.skipped, "lost a local movie picture");
    if (motion == Motion::Row) require(latency <= baseline, "a row of comments increased movie latency");
    if (motion == Motion::Spinner || motion == Motion::Subtitles || (motion == Motion::Row && capture == 60 && fps != 30))
        require(early.prompt >= early.emitted * 0.95, "page paints stalled early release");
    if (steady) {
        // A nominal grid has one extra slot per thousand fractional pictures.
        const int extraSlots = fractional ? (early.emitted + 999) / 1000 : 0;
        require(early.repeated <= extraSlots && early.skipped == 0, "cadence drift repeated or skipped video pictures");
        if (motion == Motion::Page || (motion == Motion::Copies && fps < 30) || (!fractional && !intermittent))
            require(early.prompt >= early.emitted * 0.95, "the movie's own pictures waited for their buckets to close");
        require(latency <= baseline && (motion == Motion::None || (intermittent && !quiet) || latency <= quiet + 6), "excessive movie latency");
    }
    return latency;
}

// A quiet shot may have motion in a different part of each picture.
// No individual zone meets the dense-motion threshold. The page controls
// can change at the full display rate independently of the video.
static void checkSparseMotion(int fps, bool controls) {
    sp::VideoCadenceDetector detector;
    sp::VideoLumaSamples samples{};
    int previous = -1;
    for (int tick = 0; tick < 60 * 20; ++tick) {
        const int frame = tick * fps / 60;
        if (frame == previous && !controls) continue;
        for (int zone = 0; zone < 6; ++zone) {
            const bool redraw = controls && zone < 2;
            if (redraw || (frame != previous && (frame + zone) % 5 < 3))
                for (int i = 0; i < 12; ++i) samples[zone][i] ^= 64;
        }
        previous = frame;
        const int jitter = ((tick * 7919) % 4001 - 2000) * 1000;
        detector.observe(samples, 10000000000LL + std::llround(tick * 1e9 / 60) + jitter);
        if (tick >= 5 * 60) require(detector.fps() == fps, "lost sparse video cadence");
    }
}

// Admit actual scene changes only. Sparse and dense scenes alternate while
// the capture phase slips by a display tick in either direction.
static void checkPhaseSteps() {
    sp::VideoCadenceDetector detector;
    sp::VideoCadenceClock clock;
    int64_t bucket = INT64_MIN;
    for (int frame = 0; frame < 24 * 40; ++frame) {
        const int tick = (frame * 5 + 1) / 2 + (frame >= 144 ? (frame / 24) % 2 : 0);
        const int jitter = ((frame * 7919) % 4001 - 2000) * 1000;
        const int64_t ns = 10000000000LL + std::llround(tick * 1e9 / 60) + jitter;
        std::array<bool, 6> changes{};
        changes.fill(frame < 144 || frame % 72 >= 44);
        changes[4] = true;
        detector.observeChanges(changes, ns);
        if (frame < 24 * 5) continue;
        require(detector.fps() == 24, "intermittent motion lost the confirmed picture rate");
        if (bucket == INT64_MIN) clock.start(24, ns, detector.phaseNs(), detector.concentratedPhase());
        clock.trackPhase(detector.phaseNs(), detector.concentratedPhase());
        const auto next = clock.index(ns);
        require(bucket == INT64_MIN || next == bucket + 1, "phase step merged or skipped a picture");
        bucket = next;
    }
}

// A 24 FPS movie sampled at 30 Hz lands on ticks 1, 1, 1, 2 apart.
// During playback the capture grid can change without the movie changing.
// After the opening shot, different regions move on successive pictures.
static void checkChangingCapture(int fps, bool controls, bool fractional = false) {
    sp::VideoCadenceDetector detector;
    sp::VideoCadenceClock clock;
    int previous = -1, pending = -1, emitted = -1, extra = 0;
    int64_t bucket = INT64_MIN, deadline = 0;
    for (int tick = 0; tick < 60 * 48; ++tick) {
        const int second = tick / 60;
        const bool slow = (second / 6) % 2 == 0;
        if (tick % 2 && (slow || (second >= 24 && tick % 5 == 1))) continue;
        const int picture = tick * fps * 1000 / (60 * (fractional ? 1001 : 1000));
        const bool redraw = controls && tick % 2 == 0;
        if (picture == previous && !redraw) continue;
        std::array<bool, 6> changed{};
        for (int z = 0; z < 6; ++z)
            changed[z] = (controls && z < 2) ? redraw :
                (picture != previous && (second < 8 || (picture + z) % 5 < 3));
        previous = picture;
        const int jitter = ((tick * 7919) % 4001 - 2000) * 1000;
        const int64_t ns = 10000000000LL + std::llround(tick * 1e9 / 60) + jitter;
        detector.observeChanges(changed, ns);
        if (second < 5) continue;
        require(detector.fps() == fps, "a changing capture grid overrode the video cadence");
        if (bucket == INT64_MIN) clock.start(fps, ns, detector.phaseNs(), detector.concentratedPhase());
        clock.trackPhase(detector.phaseNs(), detector.concentratedPhase());
        const auto next = clock.index(ns);
        if (next == bucket) {
            if (ns < deadline) pending = picture;
            continue;
        }
        if (bucket != INT64_MIN) {
            require(next > bucket, "variable capture reversed the clock");
            extra += int(next - bucket - 1);
        }
        if (emitted >= 0) {
            require(pending == emitted || pending == emitted + 1, "variable capture skipped an original");
            extra += pending == emitted;
        }
        emitted = pending;
        pending = picture;
        bucket = next;
        deadline = clock.closesNs(bucket);
    }
    // A nominal clock has one more slot per thousand fractional pictures.
    require(extra <= (fractional ? (43 * fps + 999) / 1000 : 0), "unexpected repeat or gap during variable capture");
}

static void checkCaptureInterruptions(int fps) {
    sp::VideoCadenceDetector detector;
    int previous = -1;
    for (int tick = 0; tick < 30 * 24; ++tick) {
        // A 100 ms capture interruption every two seconds.
        if (tick % 60 < 3) continue;
        const int frame = tick * fps / 30;
        if (frame == previous) continue;
        previous = frame;
        std::array<bool, 6> changed{};
        changed.fill(true);
        detector.observeChanges(changed, 10000000000LL + std::llround(tick * 1e9 / 30));
        if (tick >= 5 * 30) require(detector.fps() == fps, "short capture interruption changed the movie rate");
    }
}

static void checkSlowAnimationWithControls(int fps) {
    sp::VideoCadenceDetector detector;
    for (int tick = 0; tick < 30 * 12; ++tick) {
        std::array<bool, 6> changed{};
        changed.fill(tick > 0 && tick * fps / 30 != (tick - 1) * fps / 30);
        changed[0] = changed[1] = true;
        detector.observeChanges(changed, 10000000000LL + std::llround(tick * 1e9 / 30));
        require(!detector.fps(), "two controls over slow animation were mistaken for a movie");
    }
}

static void checkPageBursts(int fps, int phase, bool overlap) {
    sp::VideoCadenceDetector detector;
    sp::VideoCadenceClock clock;
    int lastPicture = -1;
    int64_t lastBucket = INT64_MIN;
    for (int tick = 0; tick < 60 * 24; ++tick) {
        const int picture = (tick * fps + phase) / 60;
        const bool changed = picture != lastPicture;
        const bool controls = tick >= 8 * 60 && (overlap ? tick % 120 < 12 : tick % 300 < 60);
        if (!controls && !changed) continue;
        std::array<bool, 6> changes{};
        // Brief subtitles can occupy both moving regions of a partial video.
        changes.fill(!overlap && changed);
        changes[0] = changes[1] = changed || controls;
        lastPicture = picture;
        const int64_t ns = 10000000000LL + std::llround(tick * 1e9 / 60);
        detector.observeChanges(changes, ns);
        if (tick < 5 * 60) continue;
        require(detector.fps() == fps, "a control animation changed the detected rate");
        if (lastBucket == INT64_MIN) clock.start(fps, ns, detector.phaseNs(), detector.concentratedPhase());
        clock.trackPhase(detector.phaseNs(), detector.concentratedPhase());
        const auto bucket = clock.index(ns);
        require(bucket >= lastBucket, "a control animation reversed bucket order");
        if (changed && lastBucket != INT64_MIN)
            require(bucket == lastBucket + 1, "control animation stole a picture slot");
        if (changed) lastBucket = bucket;
    }
}

// Only a control repaint can fill the tick between two film pictures.
// Also exercise real pictures whose motion is confined to the same areas.
static void checkIntermittentControls(int before, int fps, int phase, bool fractional, bool localMotion) {
    sp::VideoCadenceDetector detector;
    sp::VideoCadenceClock clock;
    int previous = -1, pending = -1, emitted = -1, rate = 0;
    int64_t bucket = INT64_MIN, deadline = 0;
    for (int tick = before ? -240 : 0; tick < 30 * (fractional ? 60 : 12); ++tick) {
        const int picture = tick < 0 ? (tick + 240) * before / 30 :
            (tick * fps + phase * 30 / 12) * 1000 / (30 * (fractional ? 1001 : 1000));
        const bool fresh = tick == 0 || picture != previous;
        const bool controls = tick >= 0 && !localMotion && (tick + phase * 2) % 90 < 15;
        if (!fresh && !controls) continue;
        std::array<bool, 6> changes{};
        changes.fill(fresh && !(localMotion && (picture + phase) % 49 == 0));
        changes[1] = changes[4] = true;
        if (!before && tick == 0) changes.fill(false);
        previous = picture;
        const int jitter = ((tick + 240) * 7919 + phase * 137) % 4001 - 2000;
        const auto ns = 88000000000LL + std::llround(tick * 1e9 / 30) + jitter * 1000;
        if (!tick) require(detector.fps() == before, "missing initial rate before control burst");
        detector.observeChanges(changes, ns);
        if (tick >= 150 || (before == fps && tick >= 0) ||
            (tick >= 120 && before && before < 30 && fps < 30))
            require(detector.fps() == fps, "intermittent controls changed the film cadence");
        if (rate != detector.fps()) {
            rate = detector.fps();
            pending = emitted = -1;
            bucket = INT64_MIN;
            if (rate) clock.start(rate, ns, detector.phaseNs(), detector.concentratedPhase());
        }
        if (!rate) continue;
        clock.trackPhase(detector.phaseNs(), detector.concentratedPhase());
        const auto next = clock.index(ns);
        if (next <= bucket) {
            if (next == bucket && ns < deadline) pending = picture;
            continue;
        }
        if (tick >= 150 && emitted >= 0) {
            require(pending - emitted <= 1, "a control repaint displaced a film picture");
            if (!fractional) require(pending > emitted && next == bucket + 1, "uneven film buckets");
        }
        emitted = pending;
        pending = picture;
        bucket = next;
        deadline = clock.closesNs(bucket);
    }
}

// Controls disappear at a cut. The next shot has the same rate but a
// different phase. A stale fit can merge pictures without losing FPS lock.
static void checkControlExit(int phase, int shift) {
    sp::VideoCadenceDetector detector;
    sp::VideoCadenceClock clock;
    int previous = -1;
    int64_t bucket = INT64_MIN;
    for (int tick = 0; tick < 30 * 18; ++tick) {
        const int picture = (tick * 25 + (tick < 240 ? 0 : shift)) / 30;
        const bool controls = tick < 240 && (tick + 2 * phase) % 90 < 15;
        if (picture == previous && !controls) continue;
        std::array<bool, 6> changed{};
        changed.fill(tick && picture != previous);
        if (controls && tick) changed[0] = changed[1] = true;
        previous = picture;
        const int jitter = ((tick + 240) * 7919 + phase * 137) % 4001 - 2000;
        const auto ns = 88000000000LL + std::llround(tick * 1e9 / 30) + jitter * 1000;
        detector.observeChanges(changed, ns);
        if (tick >= 150) require(detector.fps() == 25, "lost 25 FPS at a phase change");
        if (detector.fps() != 25) continue;
        if (bucket == INT64_MIN) clock.start(25, ns, detector.phaseNs(), detector.concentratedPhase());
        clock.trackPhase(detector.phaseNs(), detector.concentratedPhase());
        const auto next = clock.index(ns);
        if (tick > 240) require(next == bucket + 1, "stale control phase displaced a picture");
        bucket = next;
    }
}

static void checkAnimation(int fps, int burst) {
    sp::VideoCadenceDetector detector;
    int previous = -1;
    for (int tick = 0; tick < 60 * 12; ++tick) {
        const int frame = tick * fps / 60;
        std::array<bool, 6> changes{};
        changes.fill(frame != previous);
        previous = frame;
        changes[0] = true;
        if ((tick % 60) < burst * 2 && tick % 2) changes[2] = changes[3] = true;
        detector.observeChanges(changes, 10000000000LL + std::llround(tick * 1e9 / 60));
        require(!detector.fps(), "low-rate animation mistaken for double its rate");
    }
}

// A paused player may send no input, occasional forced copies, or repeated
// samples at the display rate. None establish a new picture cadence.
static void checkResume(int fps, int idleStride, int resumedFPS, bool missing = false) {
    sp::VideoCadenceDetector detector;
    feed(detector, fps, 60, 10, 8);
    require(detector.fps() == fps, "resume test failed to acquire its initial lock");
    if (idleStride) for (int i = 0; i < 56 * 60; i += idleStride)
        detector.observeChanges({}, 18000000000LL + std::llround(i * 1e9 / 60));
    require(detector.fps() == fps, "pause alone dropped the lock");
    std::array<bool, 6> changes{};
    changes.fill(true);
    int previous = -1;
    for (int tick = 0; tick < 8 * 60; ++tick) {
        const int image = tick * resumedFPS / 60;
        if (previous == image) continue;
        previous = image;
        if (missing && image == 7) continue;
        const int jitter = ((tick * 7919) % 4001 - 2000) * 1000;
        detector.observeChanges(changes, 74000000000LL + std::llround(tick * 1e9 / 60) + jitter);
        if (resumedFPS == fps)
            require(detector.fps() == fps, "resuming the same movie interrupted frame generation");
        if (resumedFPS == 60 && tick >= 6)
            require(detector.fps() == 0, "a fast new source inherited the paused movie's lock");
    }
    require(detector.fps() == (resumedFPS == 60 ? 0 : resumedFPS), "wrong rate after a pause");
}

// At a 30 Hz browser refresh, missing one film picture every half
// second lowers the delivered rate below 24 Hz. The display ticks alone
// must not be mistaken for a 30 FPS movie.
static void checkThrottledBrowser(int fps, int skipEvery = 12, int skipPhase = 0) {
    sp::VideoCadenceDetector detector;
    sp::VideoCadenceClock clock;
    int previous = -1, lastPicture = -1;
    int64_t lastBucket = INT64_MIN;
    for (int tick = 0; tick < 30 * 30; ++tick) {
        const int frame = tick * fps / 30;
        if (frame == previous) continue;
        previous = frame;
        if (frame % skipEvery == skipPhase) continue;
        std::array<bool, 6> changed{};
        for (int z = 0; z < 6; ++z)
            changed[z] = tick < 30 * 8 || (frame + z) % 5 < 3;
        const int jitter = ((tick * 7919) % 4001 - 2000) * 1000;
        const auto ns = 10000000000LL + std::llround(tick * 1e9 / 30) + jitter;
        detector.observeChanges(changed, ns);
        if (detector.fps() == fps) {
            if (lastPicture < 0) clock.start(fps, ns, detector.phaseNs(), detector.concentratedPhase());
            clock.trackPhase(detector.phaseNs(), detector.concentratedPhase());
            const auto bucket = clock.index(ns);
            if (lastPicture >= 0) {
                require(bucket > lastBucket, "throttled input merged distinct pictures");
                require(bucket - lastBucket == frame - lastPicture, "missing picture moved the wrong bucket");
            }
            lastBucket = bucket;
            lastPicture = frame;
        }
        if (tick < 30 * 5) continue;
        if (fps == 20) require(!detector.fps(), "sparse browser ticks invented a movie rate");
        else require(detector.fps() == fps, "throttled input changed the film rate");
    }
    feed(detector, 30, 30, 40, 8);
    require(detector.fps() == 30, "sustained 30 FPS video did not replace throttled input");
}

// Replay the live retimer's one pending capture, including expiry.
// A missed source picture must still cause a gap at its original index.
static void checkLatePaintAfterGap(int seed, bool switchTo60) {
    sp::VideoCadenceDetector detector;
    sp::VideoCadenceClock clock;
    int previous = -1, pending = -1;
    int64_t lastIndex = INT64_MIN, lastNs = 0, pendingIndex = 0, pendingNs = 0, deadline = 0;
    sp::VideoSingleCaptures singles;
    int early = 0;
    auto emit = [&] {
        if (previous >= 0) require(pendingIndex - lastIndex == pending - previous, "late paint displaced a picture");
        lastIndex = pendingIndex;
        lastNs = pendingNs;
        previous = pending;
        pending = -1;
    };
    for (int frame = 0; frame < 24 * 18; ++frame) {
        const bool changedTiming = frame >= 24 * 6;
        if (switchTo60 ? frame == 145 : changedTiming && frame % 9 == 0) continue;
        int tick = 2 * ((frame * 30 + 23) / 24);
        if (changedTiming && switchTo60) tick = (frame * 60 + 23) / 24;
        else if (changedTiming && frame % 13 == 0) ++tick;
        const int jitter = ((tick * 7919 + seed * 137) % 4001 - 2000) * 1000;
        const auto ns = 10000000000LL + std::llround(tick * 1e9 / 60) + jitter;
        std::array<bool, 6> changes{};
        changes.fill(frame > 0);
        detector.observeChanges(changes, ns);
        if (changedTiming) require(detector.fps() == 24, "late paint lost 24 FPS");
        if (!detector.fps()) continue;
        require(detector.fps() == 24, "late paint selected the wrong movie rate");
        if (pending < 0 && previous < 0) clock.start(24, ns, detector.phaseNs(), detector.concentratedPhase());
        if (pending >= 0 && ns >= deadline) emit();
        clock.trackPhase(detector.phaseNs(), detector.concentratedPhase());
        const auto index = clock.index(ns);
        require(index > lastIndex, "late paint arrived in a closed bucket");
        if (pending >= 0) {
            if (index == pendingIndex && detector.filmCatchUp() &&
                clock.canSeparatePending(lastIndex, lastNs, index, pendingNs, ns)) --pendingIndex;
            require(index > pendingIndex, "late paint merged distinct movie pictures");
            emit();
        }
        pending = frame;
        pendingIndex = index;
        pendingNs = ns;
        deadline = clock.closesNs(index);
        if (singles.ready(lastIndex, index, 24)) { ++early; emit(); }
    }
    if (pending >= 0) emit();
    require(early > 24, "steady playback kept waiting for its buckets to close");
}

// The same five-plus-one capture intervals can also follow a real
// missed picture. The prior grid leaves a different tick vacant here.
static void checkMissingBeforeLatePaint() {
    sp::VideoCadenceDetector detector;
    for (int frame = 0; frame <= 192; ++frame) {
        if (frame == 187 || frame == 190) continue;
        const int tick = 2 * ((frame * 30 + 23) / 24) + (frame == 191);
        const int jitter = ((tick * 8897 + 4110) % 4001 - 2000) * 1000;
        std::array<bool, 6> changes{};
        changes.fill(frame > 0);
        detector.observeChanges(changes, 10000000000LL + std::llround(tick * 1e9 / 60) + jitter);
    }
    require(detector.fps() == 24 && !detector.filmCatchUp(), "catch-up filled a genuine missing picture");
}

static void checkPendingGapBounds() {
    sp::VideoCadenceClock clock;
    clock.start(24, 10000000000LL, 0);
    const int64_t current = clock.closesNs(3) - 2000000;
    const int64_t pending = current - 16666667;
    const int64_t last = pending - 116666667;
    require(clock.canSeparatePending(0, last, 3, pending, current), "missed the catch-up after a skipped picture");
    require(!clock.canSeparatePending(INT64_MIN, last, 3, pending, current), "split across a reset");
    require(!clock.canSeparatePending(2, last, 3, pending, current), "rewrote an occupied slot");
    require(!clock.canSeparatePending(0, last, 3, pending, current - 8000000), "split without a catch-up");
    require(!clock.canSeparatePending(0, last, 3, pending, current + 3000000), "split past the closing edge");
}

// The browser switches to a 30 Hz grid after the movie rate has already
// locked. The processor keeps the same clock when FPS and source match.
static void checkThrottleAfterLock(int fps) {
    sp::VideoCadenceDetector detector;
    sp::VideoCadenceClock clock;
    bool started = false;
    int previous = -1, lastFrame = -1;
    int64_t lastBucket = 0;
    const auto all = std::array<bool, 6>{true,true,true,true,true,true};
    for (int frame = 0; frame < fps * 8; ++frame) {
        const auto ns = 10000000000LL + std::llround(frame * 1e9 / fps);
        detector.observeChanges(all, ns);
        if (detector.fps() != fps) continue;
        if (!started) clock.start(fps, ns, detector.phaseNs(), detector.concentratedPhase());
        started = true;
        clock.trackPhase(detector.phaseNs(), detector.concentratedPhase());
    }
    require(started && detector.concentratedPhase(), "expected a tight initial lock");
    for (int tick = 0; tick < 30 * 12; ++tick) {
        const int frame = tick * fps / 30;
        if (frame == previous) continue;
        previous = frame;
        if (frame % 10 == 8) continue;
        const int jitter = ((tick * 7919) % 4001 - 2000) * 1000;
        const auto ns = 18000000000LL + std::llround(tick * 1e9 / 30) + jitter;
        detector.observeChanges(all, ns);
        require(detector.fps() == fps, "throttling broke the existing movie lock");
        clock.trackPhase(detector.phaseNs(), detector.concentratedPhase());
        const auto bucket = clock.index(ns);
        // After a full detector history and its next 400 ms evaluation.
        if (tick >= 108)
            require(bucket - lastBucket == frame - lastFrame, "old phase bias merged original pictures");
        lastFrame = frame;
        lastBucket = bucket;
    }
}

// A throttled web page can paint a frame one 60 Hz tick late. That
// displaces two adjacent gaps even when the movie rate is unchanged.
static void checkLateWebRedraw(int fps, int shift, bool drop) {
    sp::VideoCadenceDetector d;
    sp::VideoCadenceClock clock;
    int previous = -1, previousRate = 0, lastPicture = -1;
    int64_t lastBucket = 0;
    for (int tick = 0; tick < 30 * 24; ++tick) {
        const int frame = tick * fps / 30;
        if (frame == previous) continue;
        previous = frame;
        if (drop && frame % 15 == 0) continue;
        const int64_t lag = frame % shift == 1 ? 16666667 : 0;
        const auto ns = 10000000000LL + std::llround(tick * 1e9 / 30) + lag;
        d.observeChanges({true,true,true,true,true,true}, ns);
        if (tick >= 5 * 30)
            require(d.fps() == (fps == 20 ? 0 : fps), "mixed browser ticks changed the movie rate");
        if (d.fps() != previousRate) {
            previousRate = d.fps();
            lastPicture = -1;
            if (previousRate) clock.start(previousRate, ns, d.phaseNs(), d.concentratedPhase());
        }
        if (!d.fps()) continue;
        clock.trackPhase(d.phaseNs(), d.concentratedPhase());
        const auto bucket = clock.index(ns);
        if (tick >= 5 * 30 && lastPicture >= 0)
            require(bucket - lastBucket == frame - lastPicture, "late paint displaced a movie frame");
        lastPicture = frame;
        lastBucket = bucket;
    }
}

// A browser occasionally skips a picture and paints a run of frames one
// refresh late, then catches up. Exercise both joining and staying in sync.
static void checkBrowserCatchUp(int fps, int leadIn, int cycle, int late, int offset = 1,
                                bool fractional = false, int skipOffset = 0, int jitterOffset = -1) {
    sp::VideoCadenceDetector d;
    sp::VideoCadenceClock clock;
    int previous = -1;
    int64_t bucket = 0;
    int extra = 0;
    for (int frame = 0; frame < (leadIn + 16) * fps; ++frame) {
        const bool irregular = frame >= leadIn * fps;
        if (irregular && frame % fps == skipOffset) continue;
        const int tick = (frame * 60 * (fractional ? 1001 : 1000) + fps * 1000 - 1) / (fps * 1000);
        const bool delayed = irregular && (frame + offset) % cycle < late;
        const int paint = tick + delayed;
        const int jitterNs = jitterOffset < 0 ? 0 : ((paint + jitterOffset) * 7919 % 4001 - 2000) * 1000;
        const auto ns = 10000000000LL + std::llround(paint * 1e9 / 60) + jitterNs;
        d.observeChanges({true,true,true,true,true,true}, ns);
        if (fps == 23) {
            require(!d.fps(), "catch-up paints promoted unsupported motion to film");
            continue;
        }
        if (frame >= 5 * fps || d.fps())
            require(d.fps() == fps, "repeated catch-up paints interrupted film detection");
        if (!d.fps()) continue;
        if (previous < 0) clock.start(d.fps(), ns, d.phaseNs(), d.concentratedPhase());
        clock.trackPhase(d.phaseNs(), d.concentratedPhase());
        const auto next = clock.index(ns);
        if (frame >= 5 * fps && previous >= 0) {
            const auto delta = (next - bucket) - (frame - previous);
            require(delta >= 0, "catch-up paints merged film pictures");
            extra += int(delta);
            // The nominal 24 Hz clock can gain one slot per 1,000 pictures.
            require(extra <= (fractional ? (frame + 999) / 1000 : 0), "catch-up paints displaced a film picture");
        }
        bucket = next;
        previous = frame;
    }
}

// On a 60 Hz display, a browser can miss one paint and catch up on a
// different pair. Check the very first locked pair, even during startup.
static void checkQuietBrowserStart(int start, bool fractional) {
    sp::VideoCadenceDetector d;
    sp::VideoCadenceClock clock;
    int previous = -1;
    int64_t firstNs = 0, bucket = 0;
    for (int i = 0; i < 12 * 24; ++i) {
        const int frame = start + i;
        // Three of every four paints arrive one refresh late. Alternate
        // skipping the fourth paint and delivering it on time every 16 frames.
        if (frame % 32 == 3) continue;
        const bool late = frame % 4 != 0 && frame % 32 != 19;
        const double ticks = frame * 2.5 * (fractional ? 1.001 : 1.0);
        const auto ns = 90000000000LL + std::llround((std::ceil(ticks - 0.75) + late) * 1e9 / 60);
        // Alternate a quiet second with a cut followed by local motion.
        std::array<bool,6> changed{};
        if (i % 48 >= 24) {
            changed[1] = changed[2] = true;
            if (i % 48 < 29) changed.fill(true);
        }
        if (!firstNs) firstNs = ns;
        d.observeChanges(changed, ns);
        if (previous < 0) {
            require(ns - firstNs <= 5000000000LL, "quiet browser start exceeded five seconds");
            if (!d.fps()) continue;
        }
        require(d.fps() == 24, "quiet browser start failed to establish and hold film cadence");
        if (previous < 0) clock.start(d.fps(), ns, d.phaseNs(), d.concentratedPhase());
        clock.trackPhase(d.phaseNs(), d.concentratedPhase());
        const auto next = clock.index(ns);
        if (previous >= 0)
            require(next - bucket == frame - previous, "startup merged or displaced a film picture");
        bucket = next;
        previous = frame;
    }
}

// Short runs of changes on a 30 Hz grid can briefly resemble film.
// A final-rate-only assertion would miss the temporary false lock.
static void checkIntermittentAnimationStart() {
    sp::VideoCadenceDetector d;
    int previous = -1;
    for (int tick = 0; tick < 14 * 30; ++tick) {
        const int frame = (tick * 22 + 17) / 30;
        if (frame == previous) continue;
        previous = frame;
        std::array<bool,6> changed{};
        changed.fill(tick > 0 && frame % 10 < 5);
        const int jitter = (tick * 7919 % 4001 - 2000) * 1000;
        d.observeChanges(changed, 88000000000LL + std::llround(tick * 1e9 / 30) + jitter);
        require(!d.fps(), "intermittent 22 Hz motion acquired a spurious movie clock");
    }
}

// A 24 FPS film is captured at 60 Hz. A few missed paints and a quiet shot
// leave the long-window input rate low when delivery shifts by one tick.
static void checkQuietFilmAfterDrops() {
    sp::VideoCadenceDetector d;
    sp::VideoCadenceClock clock;
    int previous = -1;
    int64_t bucket = INT64_MIN;
    for (int tick = 0; tick < 60 * 9; ++tick) {
        const int frame = tick * 24 / 60;
        if (previous == frame) continue;
        previous = frame;
        if (tick >= 240 && tick < 360 && frame % 12 == 0) continue;
        const auto ns = 10000000000LL + std::llround((tick + (tick >= 360)) * 1e9 / 60);
        std::array<bool, 6> motion{};
        motion.fill(tick < 240);
        d.observeChanges(motion, ns);
        if (tick >= 240) require(d.fps() == 24, "quiet film lost its rate");
        if (!d.fps()) continue;
        if (bucket == INT64_MIN) clock.start(d.fps(), ns, d.phaseNs(), d.concentratedPhase());
        clock.trackPhase(d.phaseNs(), d.concentratedPhase());
        auto next = clock.index(ns);
        if (tick >= 380) require(next == bucket + 1, "regular film cadence did not recover after missed paints");
        bucket = next;
    }
}

// After a dropped source picture, an animated control may be the only
// region with a strong motion vote. Do not follow it into the next slot.
static void checkSparseFilmControls(bool moving, int stride) {
    sp::VideoCadenceDetector d;
    sp::VideoCadenceClock clock;
    int previous = -1, pending = -1, last = -1;
    int64_t bucket = INT64_MIN, deadline = 0;
    for (int tick = 0; tick < 23 * 60; ++tick) {
        int frame = tick * 24 / 60;
        if (frame == 168) frame = 167;
        const bool control = tick >= 420 && tick % stride == stride - 1;
        if (frame == previous && !control) continue;
        std::array<bool, 6> changed{};
        if (tick < 420) changed.fill(true);
        else {
            changed[0] = changed[1] = control;
            if (moving) changed[2] = frame != previous;
        }
        previous = frame;
        const auto ns = 10000000000LL + std::llround(tick * 1e9 / 60);
        d.observeChanges(changed, ns);
        if (tick >= 420) require(d.fps() == 24, "controls disrupted the film rate");
        if (!d.fps()) continue;
        if (bucket == INT64_MIN) clock.start(24, ns, d.phaseNs(), d.concentratedPhase());
        clock.trackPhase(d.phaseNs(), d.concentratedPhase());
        const auto next = clock.index(ns);
        if (next <= bucket) {
            if (next == bucket && ns < deadline) pending = frame;
            continue;
        }
        if (last >= 0)
            require(pending - last <= 1 || (last == 167 && pending == 169), "controls displaced an available picture");
        last = pending;
        pending = frame;
        bucket = next;
        deadline = clock.closesNs(bucket);
    }
}

// Replay the same visible motion as deduplicated captures, display copies,
// and a page repainting two regions continuously above the player.
static void checkPlaybackRate(double rate, int fastFPS, int mode, bool jitter,
                              int capture = 60, int zones = 6, int dropEvery = 0) {
    sp::VideoCadenceDetector detector;
    int previous = -1;
    for (int tick = 0; tick < capture * 10; ++tick) {
        const int frame = int(tick * rate / capture);
        if (dropEvery && frame % dropEvery == dropEvery - 2) continue;
        if (!mode && frame == previous) continue;
        std::array<bool, 6> changed{};
        std::fill_n(changed.rbegin(), zones, previous >= 0 && frame != previous);
        if (mode == 2) changed[0] = changed[1] = true;
        previous = frame;
        const int offset = jitter ? (tick * 7919 % 4001 - 2000) * 1000 : 0;
        detector.observeChanges(changed, 10000000000LL + std::llround(tick * 1e9 / capture) + offset);
        const auto timing = detector.timing();
        require(!timing.fps, "playback speed acquired a spurious movie clock");
        if (!fastFPS || tick >= 3 * capture)
            require(timing.fastFPS == fastFPS, "wrong high-rate motion hint");
    }
}

static void checkSpeedChanges() {
    sp::VideoCadenceDetector detector;
    feed(detector, 24, 60, 10, 8);
    require(detector.fps() == 24, "normal playback never locked");
    feed(detector, 18, 60, 18, 2);
    require(!detector.fps(), "0.75x playback kept the original movie clock");
    feed(detector, 30, 60, 20, 8);
    require(detector.fps() == 30, "1.25x playback failed to reacquire 30 FPS");
    feed(detector, 60, 60, 28, 2);
    require(!detector.fps() && detector.timing().fastFPS == 60, "new 60 FPS scene retained the old clock");
    detector.observeChanges({}, 31000000000LL);
    require(!detector.timing().fastFPS, "pause kept the high-rate motion hint");
    feed(detector, 60, 60, 32, 1);
    require(!detector.timing().fastFPS, "brief scroll identified as high-rate content");
    feed(detector, 60, 60, 33, 4, 3);
    require(!detector.timing().fastFPS, "a row of comments identified as high-rate content");
    feed(detector, 50, 60, 37, 4);
    require(detector.timing().fastFPS == 50, "50 FPS did not recover after a pause");
    feed(detector, 24, 60, 41, 0.2);
    require(!detector.timing().fastFPS, "film inherited a high-rate hint");
    feed(detector, 24, 60, 42, 8);
    require(detector.fps() == 24, "film did not relock after a high-rate scene");
    feed(detector, 18, 60, 55, 2);
    require(!detector.fps(), "slow playback inherited a paused movie clock");
    feed(detector, 25, 60, 57, 8);
    require(detector.fps() == 25, "25 FPS did not recover after slow playback");
    feed(detector, 31.25, 60, 65, 2);
    require(!detector.fps(), "1.25x playback kept the 25 FPS clock");
}

int main() {
    for (int mode : {0, 1, 2}) for (bool jitter : {false, true}) {
        // At 48 Hz the phases for 23 and 25 Hz mirror each other. At
        // 50 Hz the same ambiguity applies to 26 and 24 Hz.
        for (int skip : {0, 71}) {
            checkPlaybackRate(23., 0, mode, jitter, 48, 6, skip);
            checkPlaybackRate(26., 0, mode, jitter, 50, 6, skip);
            checkPlaybackRate(23., 0, mode, jitter, 30, 6, skip);
        }
        for (double rate : {18., 18000. / 1001, 18.75, 22.5, 31.25, 36., 37.5, 45.})
            checkPlaybackRate(rate, 0, mode, jitter);
        for (double rate : {48., 50., 60000. / 1001, 60.})
            checkPlaybackRate(rate, std::lround(rate), mode, jitter);
    }
    checkPlaybackRate(18., 0, 2, true, 60, 2, 71);
    checkPlaybackRate(22.5, 0, 2, true, 30);
    checkPlaybackRate(48., 48, 0, true, 50);
    checkPlaybackRate(60., 60, 0, true, 60, 6, 31); // Occasional missed capture on a 60 Hz clock.
    checkSpeedChanges();
    {
        sp::VideoCadenceStartup startup;
        constexpr int64_t first = 5000000000;
        require(startup.permits(first), "shortcut can start without waiting for lock");
        require(startup.permits(first + 3500000000), "startup covers normal initial detection");
        require(!startup.permits(first + 4200000000), "unrecognized motion must time out");
        require(!startup.permits(first + 4300000000), "no continuous retry on native 60 Hz");
        startup = {};
        require(startup.permits(first), "a new session gets a new interval");
        startup.finish();
        require(!startup.permits(first + 100000000), "loss of lock cannot restart startup interpolation");
        startup = {};
        require(!startup.permits(0) && !startup.permits(first), "missing capture time ends startup");
    }
    checkAmbiguousPaints();
    {
        sp::VideoCadenceDetector detector;
        for (int i = 0; i < 8 * 30; ++i) {
            const bool half = i % 2;
            detector.observeChanges({true, true, true, half, half, half}, 10000000000LL + std::llround(i * 1e9 / 30));
        }
        require(detector.fps() == 30, "half-rate regions prevented the 30 FPS lock");
    }
    {
        sp::VideoCadenceDetector detector;
        feed(detector, 24, 60, 10, 8);
        require(detector.fps() == 24, "movie did not lock before local motion");
        // With repeat captures the old detector unlocked after 303 ticks. Allow one evaluation.
        for (int i = 0; i <= 303 + 24; ++i)
            detector.observeChanges({true, true}, 18000000000LL + std::llround(i * 1e9 / 60));
        require(!detector.fps(), "local 60 Hz motion retained the movie lock");
    }
    for (int fps : {24, 25, 30}) for (int ticks : {12, 30, 60, 120, 240})
        for (int phase = 0; phase < 60; phase += 5) for (int zones : {2, 3}) checkMoviePause(fps, ticks, phase, zones);
    checkMissingBeforeLatePaint();
    checkPendingGapBounds();
    for (int seed = 0; seed < 16; ++seed) {
        checkLatePaintAfterGap(seed, false);
        checkLatePaintAfterGap(seed, true);
    }
    for (int phase = 0; phase < 12; ++phase)
        for (int shift : {0, 7, 12, 17, 23, 28}) checkControlExit(phase, shift);
    for (int phase = 0; phase < 12; ++phase) {
        for (int fps : {24, 25, 30}) {
            for (int before : {0, 24, 25, 30})
                checkIntermittentControls(before, fps, phase, false, false);
            checkIntermittentControls(0, fps, phase, false, true);
        }
        checkIntermittentControls(0, 24, phase, true, false);
    }
    for (int stride : {10, 15}) for (bool moving : {false, true})
        checkSparseFilmControls(moving, stride);
    checkBrowserCatchUp(24, 0, 12, 10, 2, true, 2, 0);
    checkBrowserCatchUp(24, 7, 12, 10, 2, true, 0, 29);
    for (int skip : {0, 2}) checkBrowserCatchUp(24, 7, 12, 10, 2, true, skip);
    checkBrowserCatchUp(24, 7, 8, 4, 3);
    checkBrowserCatchUp(24, 7, 10, 3, 4);
    checkBrowserCatchUp(24, 7, 15, 11, 11);
    checkBrowserCatchUp(24, 7, 16, 15, 7);
    checkBrowserCatchUp(25, 0, 4, 2, 1);
    checkBrowserCatchUp(24, 7, 12, 10, 2);
    checkBrowserCatchUp(25, 7, 10, 2, 3);
    checkBrowserCatchUp(25, 7, 10, 3, 2);
    checkBrowserCatchUp(25, 7, 10, 6, 9);
    for (int leadIn : {0, 7}) {
        checkBrowserCatchUp(24, leadIn, 4, 3);
        checkBrowserCatchUp(24, leadIn, 6, 3);
        checkBrowserCatchUp(25, leadIn, 6, 3);
        checkBrowserCatchUp(23, leadIn, 12, 6);
    }
    checkQuietFilmAfterDrops();
    checkQuietBrowserStart(3, false);
    checkQuietBrowserStart(19, true);
    checkIntermittentAnimationStart();
    for (int fps : {20, 24, 25, 30}) for (int shift : {6, 8, 11})
        for (bool drop : {false,true}) checkLateWebRedraw(fps, shift, drop);
    for (int fps : {24, 25}) checkThrottleAfterLock(fps);
    for (int fps : {20, 24, 25, 30}) checkThrottledBrowser(fps);
    checkThrottledBrowser(25, 10, 8);  // Double ticks can mean either a missing or a delayed picture.
    checkThrottledBrowser(25, 15, 0);  // A missing picture can also span three ticks.
    for (int fps : {24, 25, 30}) for (bool controls : {false, true}) checkChangingCapture(fps, controls);
    for (int fps : {24, 30}) for (bool controls : {false, true}) checkChangingCapture(fps, controls, true);
    for (int fps : {24, 25, 30}) checkCaptureInterruptions(fps);
    for (int fps : {12, 15}) checkSlowAnimationWithControls(fps);
    for (int fps : {24, 25, 30}) for (int stride : {0, 16, 1}) {
        checkResume(fps, stride, fps);
        checkResume(fps, stride, fps, true);
        checkResume(fps, stride, fps == 30 ? 24 : 30);
        checkResume(fps, stride, 60);
    }
    for (int fps : {24, 25, 30}) {
        checkSparseMotion(fps, false);
        checkSparseMotion(fps, true);
        for (int phase = 0; phase < 60; phase += 5) {
            checkPageBursts(fps, phase, false);
            checkPageBursts(fps, phase, true);
        }
    }
    checkPhaseSteps();
    for (int fps : {12, 15}) for (int burst : {3, 6}) checkAnimation(fps, burst);
    for (int phase = 0; phase < 9; ++phase) for (bool jitter : {false, true}) {
        for (int fps : {24, 25, 30}) for (int capture : {30, 48, 50, 60}) for (bool fractional : {false, true}) {
            if (fractional && fps == 25) continue;
            const double quiet = checkPictureOrder(fps, capture, fractional, Motion::None, jitter, phase, 0);
            checkPictureOrder(fps, capture, fractional, Motion::Page, jitter, phase, quiet);
            // A 30 or 29.97 Hz capture can deliver every tick while all
            // sampled regions still show the previous movie picture.
            if (capture == 30) {
                checkPictureOrder(fps, capture, fractional, Motion::Copies, jitter, phase, quiet);
                if (fps < 30 || fractional) {
                    const double base = checkPictureOrder(fps, capture, fractional, Motion::None, jitter, phase, 0, true);
                    checkPictureOrder(fps, capture, fractional, Motion::Copies, jitter, phase, base, true);
                }
            }
            // At 49.95 Hz an occasional single tick between 25 FPS
            // pictures is a phase slip, not a switch to 26 FPS.
            if (capture == 50 && fps == 25) {
                const double base = checkPictureOrder(fps, capture, false, Motion::None, jitter, phase, 0, true);
                checkPictureOrder(fps, capture, false, Motion::Page, jitter, phase, base, true);
            }
            if (capture == 48 || capture == 60)
                checkPictureOrder(fps, capture, fractional, Motion::Row, jitter, phase, 0);
        }
        for (int fps : {24, 25, 30}) {
            for (auto motion : {Motion::Comments, Motion::Spinner, Motion::Subtitles, Motion::Controls,
                                Motion::Local, Motion::Drop, Motion::Burst})
                checkPictureOrder(fps, 60, false, motion, jitter, phase, 0);
            if (fps != 25) checkPictureOrder(fps, 60, false, Motion::Switch, jitter, phase, 0);
        }
    }
    for(int fps : {24,25,30}) for(int capture : {48,60}) {
        sp::VideoCadenceDetector detector;
        feed(detector,fps,capture,10,7);
        require(detector.fps()==fps,"common video cadence did not lock");
        for(int i=0;i<240;++i) detector.observeChanges({},17000000000LL+i*16666667LL);
        require(detector.fps()==fps,"still scene discarded the lock");
    }
    sp::VideoCadenceDetector single;
    feed(single,25,60,10,8,1);
    require(single.fps()==0,"one animated control selected a video cadence");
    sp::VideoCadenceDetector high;
    feed(high,60,60,10,8);
    require(high.fps()==0,"60 FPS content was mislabeled as a low-rate video");
    sp::VideoCadenceDetector change;
    feed(change,25,60,10,7);feed(change,30,60,17,8);
    require(change.fps()==30,"video change did not relock");
    feed(change,60,60,25,8);
    require(change.fps()==0,"unsupported sustained motion retained an old lock");
    change.observeChanges({},1000000000);
    require(change.fps()==0,"backwards timestamp retained old evidence");
    for(int fps : {24,25,30}) {
        sp::VideoCadenceClock clock;clock.start(fps,1726814000000000LL,7000000);
        auto first=clock.pts(0);
        for(int64_t i=1;i<500;++i) {
            auto current=clock.pts(i), previous=clock.pts(i-1);sp::SPRational delta;
            require(sp::spSub(current,previous,delta) && sp::spCmp(delta,sp::spMake(1,fps))==0,"normalized timeline was uneven");
            require(current.den<=INT32_MAX,"normalized PTS cannot enter VideoToolbox");
            require(clock.index(clock.closesNs(i)-1000000)==i,"bucket closed too early");
            require(clock.index(clock.closesNs(i)+1000000)==i+1,"next bucket did not open");
        }
        require(first.den>0,"clock origin invalid");
    }
    std::puts("video cadence detection and rational timeline assertions passed");
}
