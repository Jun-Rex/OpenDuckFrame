#import "SPGameInputMonitor.h"
#import <AppKit/AppKit.h>
#import <mach/mach_time.h>
#import <unistd.h>
#include <algorithm>
#include <array>
#include <cmath>
#include <deque>
#include <vector>

namespace {
double seconds(int64_t ticks) {
    static const mach_timebase_info_data_t scale = [] {
        mach_timebase_info_data_t info{};
        mach_timebase_info(&info);
        return info;
    }();
    // Round just once, so an event on a frame boundary stays in that interval.
    return double(ticks) * scale.numer / (double(scale.denom) * 1e9);
}
double now() { return seconds(mach_absolute_time()); }

struct Motion { double time; CGPoint delta; };
struct Frame { double capture, display; };
struct Click { double time, previous; Frame frame; };

// Capture metadata belongs to this frame. Do not reuse the previous
// window's coordinate scale or infer it from the output screen.
double pixelScale(NSDictionary *geometry, pid_t owner) {
    if (![geometry isKindOfClass:NSDictionary.class]) return 0;
    NSNumber *pid = geometry[@"pid"], *window = geometry[@"windowID"];
    NSNumber *factor = geometry[@"scaleFactor"], *content = geometry[@"contentScale"];
    if (![pid isKindOfClass:NSNumber.class] || ![window isKindOfClass:NSNumber.class] ||
        ![factor isKindOfClass:NSNumber.class] || ![content isKindOfClass:NSNumber.class] ||
        pid.doubleValue != owner || window.doubleValue <= 0 || window.doubleValue != window.unsignedIntValue ||
        !(factor.doubleValue >= 1 && factor.doubleValue <= 4)) return 0;
    const double scale = factor.doubleValue * content.doubleValue;
    return scale > 0 && std::isfinite(scale) ? scale : 0;
}

double length(CGPoint p) { return std::hypot(p.x,p.y); }
CGPoint scaled(CGPoint p, double scale) { return CGPointMake(p.x * scale, p.y * scale); }
bool aligned(CGPoint a, CGPoint b, double threshold = 0.85) {
    return a.x*b.x + a.y*b.y >= threshold * length(a) * length(b);
}

struct Turn {
    CGPoint head{}, tail{};
    bool quiet = false, stopped = false;
    CGPoint total() const { return CGPointMake(head.x + tail.x, head.y + tail.y); }
    bool stopOrTurn() const {
        if (length(head) < 1) return false;
        return length(tail) < 0.5 ? quiet : !aligned(head,tail,0.5);
    }
};

struct TurnLearning {
    // A median over recent estimates rejects the occasional unrelated pan.
    // Require four agreeing ratios before changing camera sensitivity.
    std::array<double,7> history{};
    unsigned samples = 0, misses = 0, matches = 0, holds = 0;
    double gain = 1, lastPair = 0, lastHold = 0;
    CGPoint lastPan{};
    double forecastUntil = 0, forecastScale = 0;
    bool retracted = false;
    bool calibrated = false, cursor = false;

    // A high-refresh capture can contain zero mouse reports, followed
    // by two in the next one. Match distances over the same time span.
    struct Travel { double pixels = 0, points = 0; };
    std::array<Travel,4> recent{};
    size_t next = 0;

    bool learn(double pixels, double points, bool adjacent) {
        if (!adjacent) recent = {};
        recent[next++ % recent.size()] = {pixels,points};
        Travel sum;
        for (auto t : recent) { sum.pixels += t.pixels; sum.points += t.points; }
        if (sum.points < 1) return false;
        const double ratio = sum.pixels / sum.points;
        if (!(ratio >= 0.25 && ratio <= 4)) return false;
        history[samples++ % history.size()] = ratio;
        if (samples < 5) return false;
        auto sorted = history;
        const auto end = sorted.begin() + std::min<size_t>(history.size(), samples);
        std::sort(sorted.begin(),end);
        const double median = sorted[(end-sorted.begin())/2];
        const auto consistent = std::count_if(sorted.begin(),end,[&](double v) {
            return std::abs(v-median) <= 0.2 * median;
        });
        if (consistent < 4 || (calibrated && std::abs(gain-median) < gain * 0.02)) return false;
        gain = median;
        calibrated = true;
        return true;
    }

    NSString *state(double time) const {
        if (cursor) return @"cursor";
        if (lastHold > 0 && time - lastHold < 0.25) return @"turning";
        return calibrated ? @"tracking" : @"learning";
    }
};

// The game can animate without an input. Only time a distinct onset after
// quiet frames, not during steady motion or for a single blinking pixel. Keep
// timestamps alone so an AppKit click arriving after presentation can match.
struct VisualChanges {
    struct Onset { double quiet, source, capture, displayed = 0; };
    std::deque<Onset> onsets;
    uint32_t window = 0;
    double lastSource = 0, lastCapture = 0, quietStart = 0, quietReady = 0;

    void observe(uint32_t id, double source, double capture,
                 const uint8_t *previous, const uint8_t *current) {
        if (id != window || !previous || !current || source <= lastSource || capture <= lastCapture) {
            *this = {};
            if (current) { window = id; lastSource = source; lastCapture = capture; }
            return;
        }
        lastCapture = capture;
        // ContentFrameGate forwards a duplicate just over every 250 ms.
        // A longer gap invalidates the baseline, not already timed results.
        if (source - lastSource > 0.5) {
            lastSource = source;
            quietStart = quietReady = 0;
            return;
        }
        unsigned total = 0, strong = 0;
        for (int i = 0; i < 64; ++i) {
            int difference = std::abs(int(current[i]) - int(previous[i]));
            total += difference;
            if (difference >= 24) ++strong;
        }
        // Keep the scene detector's quiet threshold. Require at least three
        // large luma changes across the existing grid for a visible onset.
        if (total <= 3 * 64 && strong < 2) {
            if (!quietStart) quietStart = lastSource;
            if (!quietReady && source-quietStart >= 0.016) quietReady = source;
        } else {
            if (quietReady && strong >= 3) {
                if (onsets.size() >= 128) onsets.pop_front();
                onsets.push_back({quietReady, source, capture});
            }
            quietStart = quietReady = 0;
        }
        lastSource = source;
    }

    void present(double capture, double display) {
        for (auto it = onsets.rbegin(); it != onsets.rend() && it->capture >= capture; ++it) {
            if (it->capture == capture) it->displayed = display;
        }
    }

    std::vector<double> delays(const std::deque<Click> &clicks, double time) {
        while (!onsets.empty() && onsets.front().source < time-5) onsets.pop_front();
        std::vector<double> values;
        for (const auto &onset : onsets) {
            if (!onset.displayed) continue;
            const auto click = std::find_if(clicks.rbegin(), clicks.rend(), [&](const Click &c) {
                return c.time < onset.source;
            });
            // Keep a burst ambiguous even when its first click has just
            // dropped out of the five-second rolling window.
            const double start = std::max(onset.quiet, onset.capture-0.25);
            if (click != clicks.rend() && click->time >= start && click->previous < start &&
                onset.displayed-click->time <= 0.5) values.push_back(onset.displayed-click->time);
        }
        return values;
    }
};

struct Samples {
    double since = now();
    std::deque<Motion> moves;
    std::deque<Click> clicks;
    std::deque<Frame> frames;
    TurnLearning camera;
    VisualChanges changes;

    void prune(double time) {
        while (!moves.empty() && moves.front().time < time - 0.15) moves.pop_front();
        while (!clicks.empty() && clicks.front().time < time - 5) clicks.pop_front();
        // Global events may arrive on the main thread after the drawable callback.
        while (!frames.empty() && frames.front().display < time - 0.25) frames.pop_front();
    }

    void input(double time, double received, bool down, CGPoint delta) {
        if (!(time >= since && time <= received && time >= received - 0.25)) return;
        prune(received);
        if (down) {
            if (!clicks.empty() && time <= clicks.back().time) return;
            if (clicks.size() >= 128) clicks.pop_front();
            Click click{time, clicks.empty() ? 0 : clicks.back().time, {}};
            for (auto frame : frames) if (frame.capture > time) { click.frame = frame; break; }
            clicks.push_back(click);
        } else if (std::isfinite(delta.x) && std::isfinite(delta.y)) {
            if (!moves.empty() && time < moves.back().time) return;
            if (moves.size() >= 512) moves.pop_front();
            moves.push_back({time, delta});
        }
    }

    CGPoint motion(double from, double to, double received) {
        prune(received);
        if (from < since || to <= from || to - from > 0.08 || to > received) return CGPointZero;
        CGPoint out{};
        for (const Motion &move : moves) if (move.time > from && move.time <= to) {
            out.x += move.delta.x;
            out.y += move.delta.y;
        }
        return out;
    }

    Turn turn(double from, double to, double received, double scale) {
        prune(received);
        const double mid = (from + to) / 2;
        Turn turn;
        // A camera turn moves the scene against the mouse.
        for (const Motion &move : moves) if (move.time > from && move.time <= to) {
            const bool early = move.time <= mid;
            auto &delta = early ? turn.head : turn.tail;
            delta.x -= move.delta.x * scale;
            delta.y -= move.delta.y * scale;
        }
        // Missing events are evidence of a stop only after two recent
        // reporting periods. AppKit may coalesce low-rate mouse reports.
        double latest = 0, earliest = 0, longest = 0;
        int count = 0;
        for (auto it=moves.rbegin(); it!=moves.rend() && count<5; ++it) {
            if (it->time > to || it->time == earliest || (!it->delta.x && !it->delta.y)) continue;
            if (!count) latest = it->time;
            else longest = std::max(longest, earliest - it->time);
            earliest = it->time;
            ++count;
        }
        turn.quiet = !count || (count > 1 && to-latest > 2*(latest-earliest)/(count-1));
        // Silence after capture is less reliable than a reversal. Require
        // consistent reports and allow two of the longest recent intervals.
        turn.stopped = count == 5 && to - latest > std::max(0.003, 2 * longest);
        return turn;
    }

    bool contradictsPan(double capture, double until, double received, double scale, CGPoint scene) {
        const double end = std::min(until,received);
        if (end <= capture) return false;
        const auto later = turn(capture,end,received,scale);
        return (length(later.total()) >= 1 && !aligned(later.total(),scene,0.5)) ||
            (length(later.head) >= 1 && length(later.tail) >= 1 &&
             aligned(later.head,scene) && !aligned(later.tail,scene,0.5)) ||
            (length(later.total()) < 1 && later.stopped);
    }

    void present(double capture, double display, double received) {
        if (!(capture >= since && display >= capture && display <= received)) return;
        prune(received);
        if (!frames.empty() && (capture <= frames.back().capture || display <= frames.back().display)) return;
        if (frames.size() >= 128) frames.pop_front();
        frames.push_back({capture,display});
        changes.present(capture,display);
        for (Click &click : clicks) if (!click.frame.capture && capture > click.time)
            click.frame = {capture,display};
    }

    static double median(std::vector<double> &values) {
        if (values.empty()) return -1;
        std::sort(values.begin(), values.end());
        return (values[(values.size()-1)/2] + values[values.size()/2]) * 500.0;
    }

    NSDictionary *stats(double time, NSString *state) {
        prune(time);
        std::vector<double> capture, display;
        for (auto click : clicks) {
            // A stopped or hidden game can come back seconds later.
            if (!click.frame.capture || click.frame.capture-click.time > 0.25 ||
                click.frame.display-click.time > 0.5) continue;
            capture.push_back(click.frame.capture-click.time);
            display.push_back(click.frame.display-click.time);
        }
        auto visual = changes.delays(clicks,time);
        double changeMedian = median(visual); // also sorts for nearest-rank P95
        double changeP95 = visual.size() < 20 ? -1 : visual[visual.size()-1-visual.size()/20] * 1000;
        return @{@"gameClickToChangeMs": @(changeMedian), @"gameClickToChangeP95Ms": @(changeP95),
                 @"gameChangeSamples": @(visual.size()),
                 @"mouseMonitorActive": @([state isEqual:@"active"]), @"gameInputState":state,
                 @"mouseToPresentMs": @(median(display)), @"gameClickToCaptureMs": @(median(capture)),
                 @"gameClickSamples": @(display.size())};
    }
};
}

// A subscription is unique to one request. AppKit owns only weak callbacks.
// Detaching a previous subscription cannot remove a replacement monitor.
@interface SPGameMouseWatch : NSObject
@property(nonatomic) pid_t pid;
@property(atomic) BOOL compensate, measure;
@property(nonatomic,copy) NSString *gameIdentifier;
@property(nonatomic,weak) SPGameInputMonitor *owner;
- (void)attach;
- (void)narrowMask;
- (void)detach;
@end

@interface SPGameInputMonitor ()
- (void)watch:(SPGameMouseWatch *)watch changed:(NSString *)state;
- (void)watch:(SPGameMouseWatch *)watch time:(double)time down:(BOOL)down delta:(CGPoint)delta;
@end

@implementation SPGameMouseWatch {
    NSRunningApplication *_target;
    id _mouse;
    NSEventMask _mask;
}

- (void)receive:(NSEvent *)event {
    if (!_mouse || !_target.active) return;
    CGEventRef cg = event.CGEvent;
    if (!cg) return;
    const int64_t recipient = CGEventGetIntegerValueField(cg, kCGEventTargetUnixProcessID);
    if (recipient && recipient != _pid) return;
    switch (event.type) {
        case NSEventTypeLeftMouseDown: case NSEventTypeRightMouseDown: case NSEventTypeOtherMouseDown:
            if (self.measure) [_owner watch:self time:event.timestamp down:YES delta:CGPointZero];
            break;
        case NSEventTypeMouseMoved: case NSEventTypeLeftMouseDragged:
        case NSEventTypeRightMouseDragged: case NSEventTypeOtherMouseDragged:
            if (self.compensate) [_owner watch:self time:event.timestamp down:NO delta:CGPointMake(event.deltaX,event.deltaY)];
            break;
        default: break;
    }
}

- (void)refresh:(NSNotification *)notification {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self refresh:notification]; });
        return;
    }
    if (!_owner || !_target || (notification && ![notification.userInfo[NSWorkspaceApplicationKey] isEqual:_target])) return;
    if (_target.terminated) {
        [self detach];
        [_owner watch:self changed:@"unavailable"];
        return;
    }
    if (!_target.active) {
        if (_mouse) [NSEvent removeMonitor:_mouse];
        _mouse = nil;
        [_owner watch:self changed:@"waiting"];
    } else {
        NSEventMask mask = 0;
        if (self.measure) mask |= NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown | NSEventMaskOtherMouseDown;
        if (self.compensate) mask |= NSEventMaskMouseMoved | NSEventMaskLeftMouseDragged |
                                 NSEventMaskRightMouseDragged | NSEventMaskOtherMouseDragged;
        if (_mouse && mask == _mask) return;
        if (_mouse) [NSEvent removeMonitor:_mouse];
        _mask = mask;
        __weak SPGameMouseWatch *weak = self;
        _mouse = [NSEvent addGlobalMonitorForEventsMatchingMask:mask handler:^(NSEvent *event) {
            [weak receive:event];
        }];
        [_owner watch:self changed:_mouse ? @"active" : @"unavailable"];
    }
}

- (void)narrowMask {
    if (_mouse) [self refresh:nil];
}

- (void)attach {
    if (!_owner) return;
    _target = [NSRunningApplication runningApplicationWithProcessIdentifier:_pid];
    if (!_target || _target.terminated) { [_owner watch:self changed:@"unavailable"]; return; }
    if (self.compensate) self.gameIdentifier = _target.bundleIdentifier;
    NSNotificationCenter *center = NSWorkspace.sharedWorkspace.notificationCenter;
    for (NSString *name in @[NSWorkspaceDidActivateApplicationNotification,
                             NSWorkspaceDidDeactivateApplicationNotification,
                             NSWorkspaceDidTerminateApplicationNotification])
        [center addObserver:self selector:@selector(refresh:) name:name object:nil];
    [self refresh:nil];
}

- (void)detach {
    if (_mouse) [NSEvent removeMonitor:_mouse];
    _mouse = nil;
    if (_target) [NSWorkspace.sharedWorkspace.notificationCenter removeObserver:self];
    _target = nil;
}
@end

@implementation SPGameInputMonitor {
    SPGameMouseWatch *_watch;
    NSString *_state;
    Samples _samples;
    NSCache<NSString *,NSNumber *> *_sensitivity;
}

- (void)startWithTargetPID:(pid_t)pid compensate:(BOOL)compensate measure:(BOOL)measure {
    if (!compensate && !measure) { [self stop]; return; }
    @synchronized(self) {
        if (_watch && _watch.pid == pid && _watch.compensate == compensate && _watch.measure == measure) return;
        [self stop];
        if (pid <= 0 || pid == getpid()) { _state = @"unavailable"; return; }
        SPGameMouseWatch *watch = [SPGameMouseWatch new];
        watch.pid = pid;
        watch.compensate = compensate;
        watch.measure = measure;
        watch.owner = self;
        _watch = watch;
        _state = @"waiting";
        __weak SPGameInputMonitor *weak = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            SPGameInputMonitor *owner = weak;
            if (!owner) return;
            @synchronized(owner) { if (owner->_watch != watch) return; }
            [watch attach];
        });
    }
}

- (void)disableCompensation:(BOOL)compensation measurement:(BOOL)measurement {
    @synchronized(self) {
        SPGameMouseWatch *watch = _watch;
        if ((!watch.compensate || compensation) && (!watch.measure || measurement)) {
            [self stop];
            return;
        }
        if (!(compensation && watch.compensate) && !(measurement && watch.measure)) return;
        if (compensation) {
            watch.compensate = NO;
            _samples.moves.clear();
            _samples.camera = {};
        }
        if (measurement) {
            watch.measure = NO;
            _samples.changes = {};
            _samples.frames.clear();
            _samples.clicks.clear();
        }
        // The old callback is already filtered. Replace its AppKit mask
        // on main without discarding the other channel's samples.
        dispatch_async(dispatch_get_main_queue(), ^{ [watch narrowMask]; });
    }
}

- (void)stop {
    @synchronized(self) {
        SPGameMouseWatch *watch = _watch;
        // A queued mask change or activation cannot resubscribe after Stop.
        watch.owner = nil;
        _watch = nil;
        _state = @"off";
        _samples = {};
        if (watch) dispatch_async(dispatch_get_main_queue(), ^{ [watch detach]; });
    }
}

- (void)dealloc { [self stop]; }

- (void)resetSamples {
    @synchronized(self) {
        _samples = {};
        if (_watch.compensate && [_state isEqual:@"active"] && _watch.gameIdentifier.length) {
            NSNumber *gain = [_sensitivity objectForKey:_watch.gameIdentifier];
            if (gain) {
                _samples.camera.gain = gain.doubleValue;
                _samples.camera.calibrated = true;
            }
        }
    }
}

- (void)watch:(SPGameMouseWatch *)watch changed:(NSString *)state {
    @synchronized(self) {
        if (_watch != watch || [_state isEqual:state]) return;
        _state = state;
        [self resetSamples];
    }
}

- (void)watch:(SPGameMouseWatch *)watch time:(double)time down:(BOOL)down delta:(CGPoint)delta {
    @synchronized(self) {
        if (_watch == watch && [_state isEqual:@"active"] && (down ? watch.measure : watch.compensate))
            _samples.input(time,now(),down,delta);
    }
}

- (CGPoint)motionFromHost:(int64_t)previous toHost:(int64_t)current {
    @synchronized(self) {
        if (!_watch.compensate || ![_state isEqual:@"active"]) return CGPointZero;
        return _samples.motion(seconds(previous),seconds(current),now());
    }
}

- (CGPoint)predictionHintFromHost:(int64_t)previous toHost:(int64_t)current
                       geometry:(NSDictionary *)geometry {
    @synchronized(self) {
        if (!_watch.compensate || ![_state isEqual:@"active"] || _samples.camera.cursor) return CGPointZero;
        const double scale = pixelScale(geometry,_watch.pid);
        const double from = seconds(previous), to = seconds(current), received = now();
        if (!scale || from < _samples.since || to <= from || to-from > 0.08 || to > received) return CGPointZero;
        const auto turn = _samples.turn(from,to,received,scale);
        if (length(turn.total()) < 1 || length(turn.tail) < 0.5 || turn.stopOrTurn()) return CGPointZero;
        return scaled(turn.total(), 0.5 * _samples.camera.gain);
    }
}

- (BOOL)shouldHoldForecastFromHost:(int64_t)previous toHost:(int64_t)current
                         geometry:(NSDictionary *)geometry sceneMotion:(CGPoint)scene {
    @synchronized(self) {
        if (!_watch.compensate || ![_state isEqual:@"active"]) return NO;
        const double scale = pixelScale(geometry,_watch.pid);
        const double from = seconds(previous), to = seconds(current), received = now();
        auto &camera = _samples.camera;
        if (!scale || from < _samples.since || to <= from || to-from > 0.08 || to > received ||
            received-to > 0.07 || to <= camera.lastPair || !std::isfinite(length(scene))) return NO;
        const auto turn = _samples.turn(from,to,received,scale);
        const double motion = length(turn.total());
        const double pan = length(scene);
        const bool continued = from-camera.lastPair <= 2*(to-from) &&
            length(camera.lastPan) >= 2 && aligned(camera.lastPan,scene);
        const bool following = motion >= 1 && pan >= 2 && aligned(turn.total(),scene);
        // Motion reported during GPU work can invalidate a forecast before
        // it is queued. Never use these later events to train this pair.
        const double until = to + (to - from) * .5;
        const bool hold = !camera.cursor && pan >= 2 && (
            (turn.stopOrTurn() && aligned(turn.head,scene)) ||
            (continued && (motion < 1 ? turn.quiet : !aligned(turn.total(),scene,0.5))) ||
            (following && _samples.contradictsPan(to,until,received,scale,scene)));
        const bool adjacent = continued && camera.lastPair == from;
        camera.lastPair = to;
        camera.forecastUntil = until;
        camera.forecastScale = scale;
        camera.retracted = false;
        camera.lastPan = CGPointZero;
        const bool betweenReports = adjacent && pan >= 2 && motion < 1 && !turn.quiet;
        if (!hold && (following || betweenReports) && !turn.stopOrTurn()) {
            if (following) {
                camera.misses = 0;
                if (++camera.matches >= 2) camera.cursor = false;
            }
            camera.lastPan = scene;
            if (!camera.cursor && camera.learn(pan,motion,adjacent) && _watch.gameIdentifier.length) {
                if (!_sensitivity) {
                    _sensitivity = [NSCache new];
                    _sensitivity.countLimit = 32;
                }
                [_sensitivity setObject:@(camera.gain) forKey:_watch.gameIdentifier];
            }
        } else if (!hold && motion >= 1 && !turn.stopOrTurn()) {
            // A moving pointer with no matching scene motion typically means
            // a menu or cursor-controlled game. Keep ordinary visual prediction.
            camera.matches = 0;
            if (++camera.misses >= 3) camera.cursor = true;
        }
        if (hold) {
            camera.lastHold = received;
            ++camera.holds;
        }
        return hold;
    }
}

- (BOOL)shouldRetractForecastForCaptureHost:(int64_t)capture {
    @synchronized(self) {
        if (!_watch.compensate || ![_state isEqual:@"active"]) return NO;
        auto &camera = _samples.camera;
        const double time = seconds(capture), received = now();
        if (camera.cursor || camera.lastPair != time || received - time > 0.08) return NO;
        if (camera.retracted) return YES;
        if (length(camera.lastPan) < 2 ||
            !_samples.contradictsPan(time,camera.forecastUntil,received,camera.forecastScale,camera.lastPan)) return NO;
        // Rejection never relearns the pair, and cannot count twice if
        // new input and the display timer inspect the same queued forecast.
        camera.lastPan = CGPointZero;
        camera.retracted = true;
        camera.lastHold = received;
        ++camera.holds;
        return YES;
    }
}

- (void)observeCaptureHost:(int64_t)capture geometry:(NSDictionary *)geometry
              previousLuma:(const uint8_t *)previous currentLuma:(const uint8_t *)current {
    @synchronized(self) {
        if (!_watch.measure || ![_state isEqual:@"active"]) return;
        const double arrival = seconds(capture);
        NSNumber *sourceHost = [geometry isKindOfClass:NSDictionary.class] ? geometry[@"sourceDisplayHost"] : nil;
        const double source = [sourceHost isKindOfClass:NSNumber.class] ? seconds(sourceHost.longLongValue) : 0;
        if (source <= 0 || source < _samples.since || source > arrival || arrival-source > 0.25 ||
            arrival > now() || !pixelScale(geometry, _watch.pid)) {
            _samples.changes = {};
            return;
        }
        _samples.changes.observe([geometry[@"windowID"] unsignedIntValue], source, arrival, previous, current);
    }
}

- (void)recordSourceCaptureHost:(int64_t)capture presentedTime:(double)presentedTime {
    @synchronized(self) {
        if (_watch.measure && [_state isEqual:@"active"])
            _samples.present(seconds(capture),presentedTime,now());
    }
}

- (NSDictionary *)stats {
    @synchronized(self) {
        const auto time = now();
        NSMutableDictionary *result = [_samples.stats(time,_state ?: @"off") mutableCopy];
        const auto &camera = _samples.camera;
        result[@"mouseTurnState"] = !_watch.compensate ? @"off" :
            ([_state isEqual:@"active"] ? camera.state(time) : @"waiting");
        result[@"mouseTurnGain"] = @(camera.gain);
        result[@"mouseTurnSamples"] = @(camera.samples);
        result[@"mouseTurnHolds"] = @(camera.holds);
        return result;
    }
}
@end
