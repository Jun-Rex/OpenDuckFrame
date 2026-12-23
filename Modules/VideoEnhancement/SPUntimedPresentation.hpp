#pragma once
#include <algorithm>
#include <atomic>
#include <cstdint>
#include <mutex>
#include <set>

// Some displays never report when a drawable reached the screen: presentedTime is 0 for
// every present on a Mac whose monitor is off and on a CGVirtualDisplay, although the
// picture is composited (macOS 27). A source cover that waits for a timed present would
// stay black there for the whole session. These types decide when such a display has
// shown the current source. Metal reports GPU completion and presentation on other
// threads in no fixed order, and a drop on an ordinary display also returns 0.
namespace sp {

// Displays that reported a presentation time in this process. A zero time on one of
// them is a dropped frame, not a missing clock, so it never counts as untimed.
class TimedDisplayHistory {
    mutable std::mutex mutex_;
    std::set<uint32_t> displays_;
public:
    void note(uint32_t display) {
        if (!display) return;
        std::lock_guard<std::mutex> lock(mutex_);
        displays_.insert(display);
    }
    bool contains(uint32_t display) const {
        std::lock_guard<std::mutex> lock(mutex_);
        return displays_.count(display) != 0;
    }
    // A reconfigured display (connected, removed, mode or mirroring change) must prove its clock again.
    void forget(uint32_t display) {
        std::lock_guard<std::mutex> lock(mutex_);
        displays_.erase(display);
    }
    static TimedDisplayHistory &shared() {
        static TimedDisplayHistory *history = new TimedDisplayHistory();
        return *history;
    }
};

// One drawable's GPU completion and presentation. Each callback stores its half and then
// calls settleUntimed(); whichever sees both halves settles the untimed present, once.
struct PresentOutcome {
    enum : int { pending = 0, gpuCompleted = 1, gpuFailed = 2 };
    enum : int { timed = 1, untimed = 2 };
    std::atomic<int> gpu{pending}, present{pending};
    std::atomic<bool> settled{false};
    // gpuCompleted or gpuFailed for an untimed present ready to settle; pending otherwise.
    int settleUntimed() {
        if (present.load() != untimed) return pending;
        const int status = gpu.load();
        if (status == pending || settled.exchange(true)) return pending;
        return status;
    }
};

// Counts the current source's untimed presents on a display that never reported a time.
// The run must be unbroken: a timed present, a present that could not be seen (hidden,
// occluded, not yet exposed, GPU failure), a visibility change or a change of display
// restarts it. Events of an earlier source, or older than the last break, never count.
// The flag belongs to the display the run was seen on. The visible sequence
// is progress evidence for stall recovery only. It cannot measure screen FPS.
class UntimedPresentTracker {
    mutable std::mutex mutex_;
    TimedDisplayHistory *history_ = &TimedDisplayHistory::shared();
    uint64_t epoch_ = 0, generation_ = 0, breakSequence_ = 0, visibleSequence_ = 0;
    uint32_t display_ = 0, streak_ = 0;
    bool unavailable_ = false, revealRequested_ = false;
    bool current(uint64_t epoch, uint64_t generation) const {
        return generation && epoch == epoch_ && generation == generation_;
    }
public:
    static constexpr uint32_t revealCount = 30;
    void useHistory(TimedDisplayHistory *history) { history_ = history; }
    // A new presenting source, including stop (generation 0) and resuming the same
    // source. Returns the epoch that events of this source carry.
    uint64_t reset(uint64_t generation) {
        std::lock_guard<std::mutex> lock(mutex_);
        ++epoch_; generation_ = generation; breakSequence_ = 0; visibleSequence_ = 0; display_ = 0; streak_ = 0;
        unavailable_ = false; revealRequested_ = false;
        return epoch_;
    }
    uint64_t epoch() const { std::lock_guard<std::mutex> lock(mutex_); return epoch_; }
    // Whether the current source's output on this display has no presentation times.
    bool unavailable(uint32_t display) const {
        std::lock_guard<std::mutex> lock(mutex_);
        return unavailable_ && display && display == display_;
    }
    uint64_t visibleSequence(uint32_t display) const {
        std::lock_guard<std::mutex> lock(mutex_);
        return unavailable_ && display && display == display_ ? visibleSequence_ : 0;
    }
    // Any timed present of the current source ends the fallback, visible or not.
    void timed(uint64_t epoch, uint64_t generation, uint64_t sequence, uint32_t display) {
        history_->note(display);
        std::lock_guard<std::mutex> lock(mutex_);
        if (!current(epoch, generation)) return;
        breakSequence_ = std::max(breakSequence_, sequence); streak_ = 0; unavailable_ = false; revealRequested_ = false;
    }
    void interrupted(uint64_t epoch, uint64_t generation, uint64_t sequence) {
        std::lock_guard<std::mutex> lock(mutex_);
        if (!current(epoch, generation)) return;
        breakSequence_ = std::max(breakSequence_, sequence); streak_ = 0;
    }
    // Visibility changed: presents drawn up to sequence no longer count, whatever their source.
    void interruptAll(uint64_t sequence) {
        std::lock_guard<std::mutex> lock(mutex_);
        breakSequence_ = std::max(breakSequence_, sequence); streak_ = 0;
    }
    // A visible, GPU-completed present without a time. True when the caller should ask
    // the main thread to lift the cover: once per established run, and again after
    // revealDeferred().
    bool untimed(uint64_t epoch, uint64_t generation, uint64_t sequence, uint32_t display) {
        if (!display || history_->contains(display)) return false;
        std::lock_guard<std::mutex> lock(mutex_);
        if (!current(epoch, generation) || sequence <= breakSequence_) return false;
        if (display != display_) { display_ = display; visibleSequence_ = 0; streak_ = 0; unavailable_ = false; revealRequested_ = false; }
        visibleSequence_ = std::max(sequence, visibleSequence_);
        if (streak_ < revealCount) ++streak_;
        if (streak_ >= revealCount) unavailable_ = true;
        if (!unavailable_ || revealRequested_) return false;
        revealRequested_ = true;
        return true;
    }
    // The main thread could not lift the cover (hidden by then); the next eligible present asks again.
    void revealDeferred(uint64_t epoch) {
        std::lock_guard<std::mutex> lock(mutex_);
        if (epoch == epoch_) revealRequested_ = false;
    }
};

}  // namespace sp
