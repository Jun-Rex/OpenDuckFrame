#import <AppKit/AppKit.h>
#import <mach/mach_time.h>
#import <unistd.h>
#include <cassert>
#include <cmath>
#include <cstdio>

// Replace all AppKit entry points at compile time. No real process discovery,
// event posting or user input observation is performed by this test.
static constexpr pid_t game = 42;
static uint64_t tick(double time) {
    mach_timebase_info_data_t info{};
    mach_timebase_info(&info);
    return llround(time * 1e9 * info.denom / info.numer);
}
static double clockTime = 100;

@interface FixtureGame : NSObject
@property(nonatomic,getter=isActive) BOOL active;
@property(nonatomic,getter=isTerminated) BOOL terminated;
@property(nonatomic,copy) NSString *bundleIdentifier;
+ (instancetype)runningApplicationWithProcessIdentifier:(pid_t)pid;
@end
static FixtureGame *target;
@implementation FixtureGame
+ (instancetype)runningApplicationWithProcessIdentifier:(pid_t)pid { return pid == game ? target : nil; }
@end

@interface FixtureWorkspace : NSObject
@property(nonatomic) NSNotificationCenter *notificationCenter;
+ (instancetype)sharedWorkspace;
@end
@implementation FixtureWorkspace
+ (instancetype)sharedWorkspace {
    static FixtureWorkspace *workspace = [FixtureWorkspace new];
    return workspace;
}
@end

@interface FixtureEvent : NSObject
@property(nonatomic) double timestamp, deltaX, deltaY;
@property(nonatomic) NSEventType type;
@property(nonatomic) CGEventRef CGEvent;
@end
static void (^handler)(FixtureEvent *);
static NSEventMask observed;
static int installs, removals;
@implementation FixtureEvent
+ (id)addGlobalMonitorForEventsMatchingMask:(NSEventMask)mask handler:(void (^)(FixtureEvent *))callback {
    assert(NSThread.isMainThread && !handler && mask && !(mask & NSEventMaskKeyDown));
    ++installs;
    observed = mask;
    handler = callback;
    return [NSObject new];
}
+ (void)removeMonitor:(id)token {
    assert(NSThread.isMainThread && token && handler);
    ++removals;
    handler = nil;
}
@end

#define NSEvent FixtureEvent
#define NSWorkspace FixtureWorkspace
#define NSRunningApplication FixtureGame
#define mach_absolute_time() tick(clockTime)
#import "SPGameInputMonitor.mm"
#undef mach_absolute_time
#undef NSRunningApplication
#undef NSWorkspace
#undef NSEvent

static void drainMain() {
    __block BOOL done = NO;
    dispatch_async(dispatch_get_main_queue(), ^{ done = YES; });
    while (!done) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
}

static void event(double time, NSEventType type, int pid = game, double x = 0, double y = 0) {
    FixtureEvent *e = [FixtureEvent new];
    e.timestamp = time;
    e.type = type;
    e.deltaX = x;
    e.deltaY = y;
    CGEventRef cg = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseDown, CGPointZero, kCGMouseButtonLeft);
    assert(cg);
    CGEventSetIntegerValueField(cg,kCGEventTargetUnixProcessID,pid);
    e.CGEvent = cg;
    handler(e);
    CFRelease(cg);
}
static void activate(BOOL active) {
    target.active = active;
    [FixtureWorkspace.sharedWorkspace.notificationCenter
        postNotificationName:active ? NSWorkspaceDidActivateApplicationNotification : NSWorkspaceDidDeactivateApplicationNotification
        object:nil userInfo:@{NSWorkspaceApplicationKey:target}];
}
static void near(double value, double expected) {
    if (std::abs(value-expected) >= .001) fprintf(stderr, "got %.4f, expected %.4f\n",value,expected);
    assert(std::abs(value-expected) < .001);
}

// A fixed scene, then a known four-point bright patch. Test the same
// presentation timeline both with and without an observable response.
static void visualResponse(SPGameInputMonitor *monitor) {
    auto value = [&](NSString *key) { return [[monitor stats][key] doubleValue]; };
    auto response = [&] { return value(@"gameClickToChangeMs"); };
    auto count = [&] { return value(@"gameChangeSamples"); };
    const auto down = NSEventTypeLeftMouseDown;
    uint8_t dark[64] = {}, bright[64] = {}, noise[64] = {};
    for (int i : {27,28,35,36}) bright[i] = 230;
    noise[0] = 200;
    auto observe = [&](double source, double capture, const uint8_t *a, const uint8_t *b,
                       int owner = game, int window = 12) {
        clockTime = capture;
        NSDictionary *geometry = @{@"windowID":@(window), @"pid":@(owner), @"scaleFactor":@2,
            @"contentScale":@1, @"sourceDisplayHost":@(tick(source))};
        [monitor observeCaptureHost:tick(capture) geometry:geometry previousLuma:a currentLuma:b];
    };
    auto present = [&](double capture, double display) {
        clockTime = display + .001;
        [monitor recordSourceCaptureHost:tick(capture) presentedTime:display];
    };
    auto steady = [&] {
        double t = clockTime + .01;
        observe(t, t+.001, dark, dark);
        observe(t+.01, t+.011, dark, dark);
        observe(t+.02, t+.021, dark, dark);
        clockTime = t+.03;
        return clockTime;
    };
    [monitor resetSamples];
    auto click = steady();
    event(click,down);
    observe(click+.006, click+.010, dark, dark);
    present(click+.010,click+.018);
    near(value(@"mouseToPresentMs"),18);
    near(response(),-1);
    observe(click+.033, click+.036, dark, bright);
    near(response(),-1); // queued originals are not yet visible
    present(click+.036,click+.060);
    near(response(),60);
    near(value(@"mouseToPresentMs"),18);
    near(count(),1);
    near(value(@"gameClickToChangeP95Ms"),-1);
    activate(NO); near(count(),0); near(response(),-1);
    activate(YES);
    // Pre-click picture delivered after a click: the arrival metric is still
    // valid, the onset metric must not use it.
    click = steady();
    event(click, down);
    observe(click-.001, click+.002, dark, bright);
    present(click+.002,click+.010);
    near(value(@"mouseToPresentMs"),10);
    near(response(),-1);
    [monitor resetSamples];
    click = steady();
    observe(click+.020,click+.030,dark,bright);
    present(click+.030,click+.050);
    event(click,down);
    near(response(),50); // late original event still matches the observation
    event(click+.005,down);
    near(count(),0); // do not attribute the change to either of two clicks
    clockTime = click+5.001;
    near(count(),0); // the first click expiring cannot disambiguate the burst
    [monitor resetSamples];
    for (int i = 0; i < 8; ++i) {
        click = steady();
        event(click,down);
        if (i == 0) observe(click+.020, click+.025, dark, noise);
        if (i == 1) observe(click+.020, click+.025, dark, bright, game+1);
        if (i == 2) observe(click+.020, click+.025, dark, bright, game, 13);
        if (i == 3) observe(click+.026, click+.025, dark, bright);
        if (i == 4) observe(click+.020, click+.025, nullptr, bright);
        if (i == 5) observe(click+.020, click+.025, dark, bright);
        if (i == 6) observe(click+.020, click+.025, dark, bright);
        if (i == 7) observe(0, click+.025, dark, bright);
        present(click+(i==5 ? .026 : .025),click+(i==6 ? .52 : .045));
        near(response(),-1);
        [monitor resetSamples];
    }
    // Slow keep-alives from the capture gate still establish a baseline.
    double t = clockTime+.01;
    observe(t,t+.002,dark,dark);
    observe(t+.26,t+.262,dark,dark);
    click = clockTime; event(click,down);
    observe(click+.02,click+.024,dark,bright);
    present(click+.024,click+.045);
    near(response(),45);
    observe(click+.6,click+.601,bright,dark);
    near(response(),45);
    [monitor resetSamples];
    // Sustained motion was under way before the click.
    click = steady()+.03;
    observe(click-.02,click-.01,dark,bright);
    clockTime = click; event(click,down);
    observe(click+.01,click+.02,bright,dark);
    present(click+.02,click+.04);
    near(response(),-1);
    [monitor resetSamples];
    for (int i = 0; i < 20; ++i) {
        click = steady();
        event(click,down);
        observe(click+.01,click+.02,dark,bright);
        present(click+.02,click+.04+i*.001);
    }
    near(count(),20); near(response(),49.5);
    near(value(@"gameClickToChangeP95Ms"),58);
    clockTime += 5.1;
    near(response(), -1); near(count(), 0);
    click = steady();
    event(click,down);
    observe(click+.01,click+.02,dark,bright);
    [monitor disableCompensation:NO measurement:YES];
    present(click+.02,click+.04);
    near(response(), -1);
    drainMain();
    std::puts("Click to next original 18 ms, detected change 60 ms; 20 samples median 49.5 ms P95 58 ms. Synthetic.");
}

int main() { @autoreleasepool {
    FixtureWorkspace.sharedWorkspace.notificationCenter = [NSNotificationCenter new];
    target = [FixtureGame new];
    SPGameInputMonitor *m = [SPGameInputMonitor new];
    auto stats = [&] { return [m stats]; };
    auto active = [&] { return [stats()[@"mouseMonitorActive"] boolValue]; };
    auto count = [&] { return [stats()[@"gameClickSamples"] intValue]; };
    auto latency = [&] { return [stats()[@"mouseToPresentMs"] doubleValue]; };
    auto delta = [&](double from, double to) { return [m motionFromHost:tick(from) toHost:tick(to)]; };
    near(latency(),-1);
    [m startWithTargetPID:game compensate:NO measure:NO];
    [m startWithTargetPID:getpid() compensate:YES measure:YES];
    [m startWithTargetPID:0 compensate:YES measure:YES];
    [m startWithTargetPID:game+1 compensate:YES measure:YES];
    drainMain();
    assert(!handler && !active() && [stats()[@"gameInputState"] isEqual:@"unavailable"]);
    [m startWithTargetPID:game compensate:YES measure:YES];
    drainMain();
    assert(!handler && [stats()[@"gameInputState"] isEqual:@"waiting"]);
    activate(YES);
    [m startWithTargetPID:game compensate:YES measure:YES];
    drainMain();
    assert(installs==1 && active() && (observed & NSEventMaskMouseMoved) && (observed & NSEventMaskLeftMouseDown));
    clockTime = 100.050;
    event(100.000, NSEventTypeMouseMoved, game, 100, 100);
    event(100.004, NSEventTypeMouseMoved, game, 3, -8);
    event(100.006, NSEventTypeMouseMoved, 99, 100, 100);
    event(100.010, NSEventTypeLeftMouseDragged, game, 7, 2);
    event(100.011, NSEventTypeMouseMoved, game, 123, 123);
    CGPoint d = delta(100.000,100.010);
    near(d.x,10); near(d.y,-6);
    assert(count()==0);
    near(latency(),-1);
    event(100.012, NSEventTypeLeftMouseDown, 99);
    event(100.020, NSEventTypeLeftMouseDown);
    // Ignore an earlier capture even when shown after the click, and reject invalid clocks.
    [m recordSourceCaptureHost:tick(100.019) presentedTime:100.030];
    [m recordSourceCaptureHost:tick(100.025) presentedTime:0];
    [m recordSourceCaptureHost:tick(100.025) presentedTime:100.020];
    [m recordSourceCaptureHost:tick(100.025) presentedTime:100.090];
    assert(count()==0);
    [m recordSourceCaptureHost:tick(100.028) presentedTime:100.044];
    [m recordSourceCaptureHost:tick(100.028) presentedTime:100.048];
    assert(count()==1);
    near(latency(),24);
    near([stats()[@"gameClickToCaptureMs"] doubleValue],8);
    // Asynchronous input can reach AppKit after a valid presentation callback.
    clockTime = 100.150;
    [m recordSourceCaptureHost:tick(100.120) presentedTime:100.140];
    event(100.100, NSEventTypeRightMouseDown);
    assert(count()==2);
    near(latency(),32);
    [m resetSamples];
    assert(active() && count()==0);
    event(100.110, NSEventTypeRightMouseDown);
    clockTime=100.180;
    [m recordSourceCaptureHost:tick(100.167) presentedTime:100.178];
    assert(count()==0);
    event(100.177, NSEventTypeOtherMouseDown);
    clockTime=101;
    [m recordSourceCaptureHost:tick(100.790) presentedTime:100.800];
    assert(count()==0 && CGPointEqualToPoint(delta(100,100.010),CGPointZero));
    activate(NO);
    assert(!handler && !active());
    activate(YES);
    [m startWithTargetPID:game compensate:NO measure:YES];
    drainMain();
    assert(active() && !(observed & NSEventMaskMouseMoved));
    clockTime = 101.1;
    event(101.010,NSEventTypeLeftMouseDown);
    [m recordSourceCaptureHost:tick(101.02) presentedTime:101.060];
    near(latency(),50);
    clockTime = 106.1;
    near(latency(),-1);
    [m startWithTargetPID:game compensate:YES measure:NO];
    drainMain();
    assert(active() && !(observed & NSEventMaskLeftMouseDown));
    [m stop];
    assert(!active());
    drainMain();
    assert(!handler && installs==removals);
    // Same-frame capture metadata is sufficient. No output alignment,
    // absolute pointer location or window-server observation is needed.
    [m startWithTargetPID:game compensate:YES measure:NO];
    drainMain();
    NSMutableDictionary *g = [@{@"pid":@(game), @"windowID":@12,
        @"scaleFactor":@1, @"contentScale":@1} mutableCopy];
    auto hint = [&](NSDictionary *geometry) {
        return [m predictionHintFromHost:tick(clockTime-.04) toHost:tick(clockTime) geometry:geometry];
    };
    auto nextPair = [&](double first, double last) {
        clockTime += .1;
        event(clockTime-.032,NSEventTypeMouseMoved,game,first,0);
        event(clockTime-.005,NSEventTypeMouseMoved,game,last,0);
        return hint(g);
    };
    clockTime += .1;
    assert(CGPointEqualToPoint(hint(g),CGPointZero));
    event(clockTime-.032,NSEventTypeMouseMoved,game,4,-2);
    event(clockTime-.005,NSEventTypeMouseMoved,game,8,-4);
    near(hint(g).x,-6);
    near(hint(g).y,3);
    g[@"scaleFactor"] = @2;
    near(hint(g).x,-12);
    near(hint(g).y,6);
    g[@"contentScale"] = @0.5;
    near(hint(g).x,-6);
    g[@"contentScale"] = @0.75;
    near(hint(g).y,4.5);
    assert(CGPointEqualToPoint(hint(nil),CGPointZero));
    for (NSString *key in @[@"windowID",@"pid",@"scaleFactor",@"contentScale"]) {
        NSMutableDictionary *bad = [g mutableCopy];
        [bad removeObjectForKey:key];
        assert(CGPointEqualToPoint(hint(bad),CGPointZero));
        bad[key] = NSNull.null;
        assert(CGPointEqualToPoint(hint(bad),CGPointZero));
        bad[key] = @0;
        assert(CGPointEqualToPoint(hint(bad),CGPointZero));
    }
    g[@"pid"] = @(game+1);
    assert(CGPointEqualToPoint(hint(g),CGPointZero));
    g[@"pid"] = @(game);
    g[@"contentScale"] = @(NAN);
    assert(CGPointEqualToPoint(hint(g),CGPointZero));
    g[@"contentScale"] = @1;
    g[@"scaleFactor"] = @1;
    assert(CGPointEqualToPoint(nextPair(8,-3),CGPointZero));
    assert(CGPointEqualToPoint(nextPair(3,-8),CGPointZero));
    assert(CGPointEqualToPoint(nextPair(8,-8),CGPointZero));
    assert(CGPointEqualToPoint(nextPair(8,0),CGPointZero));
    assert(CGPointEqualToPoint(nextPair(0,.3),CGPointZero));
    assert(CGPointEqualToPoint(nextPair(0,0),CGPointZero));
    near(nextPair(-.2,8).x,-3.9);
    near(nextPair(-4,-8).x,6);
    clockTime += .1;
    event(clockTime-.032,NSEventTypeMouseMoved,game,8,-6);
    assert(CGPointEqualToPoint(hint(g),CGPointZero));
    event(clockTime-.005,NSEventTypeMouseMoved,game,-12,0);
    assert(CGPointEqualToPoint(hint(g),CGPointZero));
    [m stop];
    drainMain();
    // A real pair of captures may move twice as many pixels as AppKit's
    // deltas suggest. Learn from aligned pans only, not clicks or other apps.
    target.bundleIdentifier = @"test.game.one";
    [m startWithTargetPID:game compensate:YES measure:YES];
    drainMain();
    auto report = [&](CGPoint pan) {
        return [m shouldHoldForecastFromHost:tick(clockTime-.04) toHost:tick(clockTime)
                                    geometry:g sceneMotion:pan];
    };
    auto state = [&](NSString *expected) { assert([stats()[@"mouseTurnState"] isEqual:expected]); };
    state(@"learning");
    for(int i=0;i<5;++i) {
        near(nextPair(4,4).x,-4);
        assert(!report(CGPointMake(i==2 ? -3 : -16,0)));
        assert(!report(CGPointMake(-4,0))); // duplicate callback
    }
    state(@"tracking");
    near([stats()[@"mouseTurnSamples"] doubleValue],5);
    near([stats()[@"mouseTurnGain"] doubleValue],2);
    near(nextPair(4,4).x,-8);
    assert(!report(CGPointMake(-16,0)));
    near(nextPair(4,4).x,-8);
    assert(!report(CGPointMake(-16,0)));
    // The last capture still shows a pan to the left, but the user has
    // stopped, turned 90 degrees, or reversed after the capture arrived.
    nextPair(0,0);
    assert(report(CGPointMake(-16,0)));
    state(@"turning");
    nextPair(0,0);
    assert(!report(CGPointMake(-16,0)));
    clockTime += .1;
    event(clockTime-.032,NSEventTypeMouseMoved,game,4,0);
    event(clockTime-.005,NSEventTypeMouseMoved,game,0,5);
    assert(CGPointEqualToPoint(hint(g),CGPointZero));
    assert(report(CGPointMake(-16,0)));
    nextPair(4,4);
    clockTime+=.004;
    event(clockTime-.001,NSEventTypeMouseMoved,game,-5,0);
    assert([m shouldHoldForecastFromHost:tick(clockTime-.044) toHost:tick(clockTime-.004)
                               geometry:g sceneMotion:CGPointMake(-16,0)]);
    near([stats()[@"mouseTurnHolds"] doubleValue],3);
    nextPair(4,4); assert(!report(CGPointMake(-16,0)));
    nextPair(-4,-4); assert(report(CGPointMake(-16,0)));
    nextPair(-4,-4); assert(!report(CGPointMake(16,0))); // scene caught up

    // The GPU has finished and an A-B forecast is queued. Only a turn
    // before B + (B-A)/2 can revoke it. Later events belong to B-C.
    auto queuedPair = [&] {
        nextPair(4,4);
        assert(!report(CGPointMake(-16,0)));
        return tick(clockTime);
    };
    auto capture = queuedPair();
    const auto holds = [stats()[@"mouseTurnHolds"] intValue];
    const auto trained = [stats()[@"mouseTurnSamples"] intValue];
    assert(![m shouldRetractForecastForCaptureHost:capture]);
    clockTime += .006;
    event(clockTime-.001,NSEventTypeMouseMoved,game,0,4);
    assert(![m shouldRetractForecastForCaptureHost:capture-1]);
    assert([m shouldRetractForecastForCaptureHost:capture]);
    assert([m shouldRetractForecastForCaptureHost:capture]);
    assert([stats()[@"mouseTurnHolds"] intValue] == holds+1);
    assert([stats()[@"mouseTurnSamples"] intValue] == trained);

    capture=queuedPair();
    clockTime += .024;
    event(clockTime-.001,NSEventTypeMouseMoved,game,-8,0);
    assert(![m shouldRetractForecastForCaptureHost:capture]);
    // A late GPU callback must use the same time bound.
    nextPair(4,4);
    const auto end=clockTime;
    clockTime += .024;
    event(clockTime-.001,NSEventTypeMouseMoved,game,0,8);
    assert(![m shouldHoldForecastFromHost:tick(end-.04) toHost:tick(end)
                                  geometry:g sceneMotion:CGPointMake(-16,0)]);

    capture=queuedPair();
    clockTime += .006;
    event(clockTime-.001,NSEventTypeMouseMoved,game+1,-5,0);
    event(clockTime,NSEventTypeMouseMoved,game,0,.2);
    assert(![m shouldRetractForecastForCaptureHost:capture]);
    clockTime += .002;
    event(clockTime,NSEventTypeMouseMoved,game,-6,0);
    assert([m shouldRetractForecastForCaptureHost:capture]);
    [m resetSamples];
    assert(![m shouldRetractForecastForCaptureHost:capture]);

    // A sustained high-rate stream stopping as capture finishes has time
    // to miss multiple reports. Silence at low rates is not enough evidence.
    clockTime += .1;
    for (int i=8; i>0; --i) event(clockTime-.002*i,NSEventTypeMouseMoved,game,1,0);
    assert(!report(CGPointMake(-16,0)));
    capture=tick(clockTime);
    clockTime += .009;
    assert([m shouldRetractForecastForCaptureHost:capture]);
    capture=queuedPair();
    clockTime += .015;
    assert(![m shouldRetractForecastForCaptureHost:capture]);
    clockTime += .001;
    event(clockTime,NSEventTypeMouseMoved,game,0,6);
    [m disableCompensation:YES measurement:NO];
    assert(![m shouldRetractForecastForCaptureHost:capture]);
    [m startWithTargetPID:game compensate:YES measure:YES]; drainMain();

    // Menu motion pauses compensation, not click timing or visual-only frames.
    for (int i=0;i<3;++i) {
        nextPair(4,4);
        assert(!report(CGPointZero));
    }
    state(@"cursor");
    capture=tick(clockTime);
    clockTime+=.006;
    event(clockTime,NSEventTypeMouseMoved,game,0,8);
    assert(![m shouldRetractForecastForCaptureHost:capture]);
    assert(CGPointEqualToPoint(nextPair(4,4),CGPointZero));
    assert(!report(CGPointMake(-16,0)));
    state(@"cursor");
    assert(CGPointEqualToPoint(nextPair(4,4),CGPointZero));
    assert(!report(CGPointMake(-16,0)));
    state(@"tracking");
    near(nextPair(4,4).x,-8);
    event(clockTime-.025,NSEventTypeLeftMouseDown,game);
    [m recordSourceCaptureHost:tick(clockTime-.010) presentedTime:clockTime-.005];
    near(latency(),20);
    activate(NO);
    state(@"waiting");
    assert(!active() && !count() && !handler);
    assert(!report(CGPointMake(-16,0)));
    activate(YES);
    state(@"tracking");
    assert(CGPointEqualToPoint(hint(g),CGPointZero));
    near(nextPair(4,4).x,-8);
    [m stop];
    drainMain();
    state(@"off");
    assert(!report(CGPointMake(-16,0)));
    // Turning one feature off must immediately stop its observations,
    // including events still delivered before AppKit changes the mask.
    for (bool warpOff : {false,true}) {
        [m startWithTargetPID:game compensate:YES measure:YES];
        drainMain();
        near(nextPair(4,4).x,-8);
        event(clockTime-.025,NSEventTypeLeftMouseDown);
        [m recordSourceCaptureHost:tick(clockTime-.010) presentedTime:clockTime-.005];
        near(latency(),20);
        [m disableCompensation:warpOff measurement:!warpOff];
        assert(active() && count()==(warpOff ? 1 : 0));
        assert((observed & NSEventMaskMouseMoved) && (observed & NSEventMaskLeftMouseDown));
        event(clockTime-.002,NSEventTypeMouseMoved,game,4,0);
        event(clockTime-.002,NSEventTypeLeftMouseDown);
        [m recordSourceCaptureHost:tick(clockTime-.001) presentedTime:clockTime];
        near(hint(g).x,warpOff ? 0 : -12);
        assert(count()==(warpOff ? 2 : 0));
        drainMain();
        assert(active() && count()==(warpOff ? 2 : 0));
        near(hint(g).x,warpOff ? 0 : -12);
        assert(!!(observed & NSEventMaskMouseMoved)==!warpOff);
        assert(!!(observed & NSEventMaskLeftMouseDown)==warpOff);
        const int installed=installs;
        [m disableCompensation:warpOff measurement:!warpOff];
        drainMain();
        assert(installs==installed);
        [m disableCompensation:!warpOff measurement:warpOff];
        assert(!active() && count()==0);
        drainMain();
        assert(!handler && installs==removals);
    }
    // Turning both switches off in one run-loop turn must cancel a queued
    // mask change. The old watcher may only detach, never reinstall.
    [m startWithTargetPID:game compensate:YES measure:YES];
    drainMain();
    const int oldCount=installs;
    [m disableCompensation:NO measurement:YES];
    [m disableCompensation:YES measurement:NO];
    drainMain();
    if (handler || installs!=oldCount) {
        fprintf(stderr,"Stopped subscription was installed again\n");return 1;
    }
    // A restriction issued before subscribe must also apply to the pending mask.
    [m startWithTargetPID:game compensate:YES measure:YES];
    [m disableCompensation:YES measurement:NO];
    drainMain();
    assert(active() && (observed & NSEventMaskLeftMouseDown) && !(observed & NSEventMaskMouseMoved));
    [m stop];
    drainMain();
    // A recycled PID with a different app identifier starts fresh. The
    // previous game's learned sensitivity is reused only after opting in.
    target.bundleIdentifier=@"test.game.two";
    [m startWithTargetPID:game compensate:YES measure:NO];
    drainMain();
    state(@"learning");
    near(nextPair(4,4).x,-4);
    g[@"pid"]=@(game+1);
    assert(!report(CGPointMake(-16,0)));
    g[@"pid"]=@(game);
    near([stats()[@"mouseTurnSamples"] doubleValue],0);
    for (int i=0;i<6;++i) {
        nextPair(4,4);
        assert(!report(CGPointMake(-4,0)));
    }
    near(nextPair(4,4).x,-2);
    [m stop]; drainMain();
    target.bundleIdentifier=@"test.game.one";
    [m startWithTargetPID:game compensate:NO measure:YES]; drainMain();
    state(@"off");
    assert(!report(CGPointMake(-16,0)));
    [m startWithTargetPID:game compensate:YES measure:NO]; drainMain();
    state(@"tracking");
    near(nextPair(4,4).x,-8);
    [m resetSamples];
    near([stats()[@"mouseTurnSamples"] doubleValue],0);
    near([stats()[@"mouseTurnHolds"] doubleValue],0);
    assert(!report(CGPointMake(-16,0))); // prior generation
    near(nextPair(4,4).x,-8);
    // A low polling rate may yield exactly one event before the midpoint
    // even through a continuous pan. Missing tail samples alone are not a stop.
    for (int i=0;i<12;++i) {
        clockTime += .016;
        event(clockTime-.011,NSEventTypeMouseMoved,game,4,0);
        bool held = [m shouldHoldForecastFromHost:tick(clockTime-.016) toHost:tick(clockTime)
                                        geometry:g sceneMotion:CGPointMake(-8,0)];
        if (held) {
            fprintf(stderr,"Mistook a sustained pan for a stop on sample %d.\n",i+1);
            return 1;
        }
    }
    // A burst of movement with a clear stop before the midpoint is different.
    clockTime += .04;
    event(clockTime-.038,NSEventTypeMouseMoved,game,4,0);
    event(clockTime-.032,NSEventTypeMouseMoved,game,4,0);
    assert(report(CGPointMake(-16,0)));
    // Don't learn from stale work delivered after a pause.
    const int learned=[stats()[@"mouseTurnSamples"] intValue];
    nextPair(4,4);
    clockTime+=.085;
    assert(![m shouldHoldForecastFromHost:tick(clockTime-.125) toHost:tick(clockTime-.085)
                               geometry:g sceneMotion:CGPointMake(-16,0)]);
    assert([stats()[@"mouseTurnSamples"] intValue]==learned);
    [m stop]; drainMain();
    // With no identifier, a new foreground session must learn afresh.
    // A mouse at 60 Hz and a 120 FPS capture can deliver two reports to
    // one pair and none to the next. The apparent pauses are not stops.
    target.bundleIdentifier=nil;
    [m startWithTargetPID:game compensate:YES measure:NO]; drainMain();
    for (int fps : {30,60,120}) for (int hz : {60,125,500,1000}) {
        [m resetSamples];
        state(@"learning");
        const double start = clockTime;
        int packet=1;
        for(int frame=0;frame<120;++frame) { @autoreleasepool {
            const int64_t previous = tick(clockTime);
            clockTime = start + (frame+1.0)/fps;
            while(true) {
                const double t = start + (packet + (packet%2 ? -.18 : .18))/hz;
                if (t > clockTime) break;
                event(t,NSEventTypeMouseMoved,game,240./hz,0);
                ++packet;
            }
            assert(![m shouldHoldForecastFromHost:previous toHost:tick(clockTime) geometry:g
                                      sceneMotion:CGPointMake(-480./fps,0)]);
        }}
        state(@"tracking");
        assert(std::abs([stats()[@"mouseTurnGain"] doubleValue]-2) < .1);
    }
    [m stop]; drainMain();
    int before = installs;
    [m startWithTargetPID:game compensate:YES measure:YES];
    [m stop];
    drainMain();
    assert(installs==before);
    [m startWithTargetPID:game compensate:YES measure:YES];
    drainMain();
    assert(active());
    target.terminated = YES;
    [FixtureWorkspace.sharedWorkspace.notificationCenter postNotificationName:NSWorkspaceDidTerminateApplicationNotification
        object:nil userInfo:@{NSWorkspaceApplicationKey:target}];
    assert(!handler && !active());
    target = [FixtureGame new];
    target.active = YES;
    [m stop];
    dispatch_queue_t worker = dispatch_queue_create("test.input.worker", DISPATCH_QUEUE_SERIAL);
    auto onWorker = [&](void (^action)(void)) {
        dispatch_semaphore_t finished = dispatch_semaphore_create(0);
        dispatch_async(worker, ^{
            assert(!NSThread.isMainThread);
            action();
            dispatch_semaphore_signal(finished);
        });
        assert(!dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, 2*NSEC_PER_SEC)));
    };
    __weak SPGameInputMonitor *weak = m;
    onWorker(^{ [weak startWithTargetPID:game compensate:YES measure:YES]; });
    drainMain();
    assert(active());
    clockTime += .1;
    event(clockTime - .03, NSEventTypeMouseMoved, game, -3, 4);
    event(clockTime - .03, NSEventTypeLeftMouseDown);
    onWorker(^{
        CGPoint motion = [weak motionFromHost:tick(clockTime-.04) toHost:tick(clockTime-.02)];
        near(motion.x, -3);
        [weak recordSourceCaptureHost:tick(clockTime-.02) presentedTime:clockTime-.01];
        near([[weak stats][@"mouseToPresentMs"] doubleValue], 20);
        [weak stop];
    });
    // AppKit teardown is still queued, but late events cannot change stats.
    assert(!active() && count()==0 && handler);
    event(clockTime, NSEventTypeLeftMouseDown);
    drainMain();
    assert(!handler && count()==0);
    [m startWithTargetPID:game compensate:YES measure:YES];
    drainMain();
    assert(active());
    visualResponse(m);
    m = nil;
    drainMain();
    assert(!handler && installs==removals);
    printf("Mouse monitor: isolated foreground, geometry, per-game learning, turns, cursor, click pairing, timeout and shutdown passed (%d installs).\n",installs);
}}
