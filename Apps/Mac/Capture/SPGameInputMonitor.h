#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Optional, read-only mouse observations for one foreground game process.
/// All methods may be called from the processor queue. AppKit subscriptions
/// live on the main thread. No coordinates, key events or event objects persist.
@interface SPGameInputMonitor : NSObject
- (void)startWithTargetPID:(pid_t)pid compensate:(BOOL)compensate measure:(BOOL)measure;
/// Narrow an existing opt-in. This never starts a new observation.
- (void)disableCompensation:(BOOL)compensation measurement:(BOOL)measurement;
- (void)stop;
- (void)resetSamples;

/// Relative mouse deltas in (previous, current], timestamps in mach_absolute_time
/// ticks. Positive X is right and positive Y is down. No display scaling applied.
- (CGPoint)motionFromHost:(int64_t)previous toHost:(int64_t)current;

/// Half-frame scene displacement in capture pixels (opposite the mouse).
/// Pass the current capture's own geometry. Uncertain motion returns zero.
- (CGPoint)predictionHintFromHost:(int64_t)previous toHost:(int64_t)current
                       geometry:(nullable NSDictionary *)geometry;

/// Call once per completed prediction, including rejected image matches.
/// sceneMotion is full-frame displacement in capture pixels (right/down),
/// or zero without a reliable camera pan. A stop or reversal can veto an
/// obsolete forecast even when it could not provide a useful mouse hint.
- (BOOL)shouldHoldForecastFromHost:(int64_t)previous toHost:(int64_t)current
                         geometry:(nullable NSDictionary *)geometry
                      sceneMotion:(CGPoint)sceneMotion;

/// Recheck an admitted half-step before interpolation or display takes
/// ownership. Only events up to that predicted instant can invalidate it.
/// Safe to repeat while the same capture is still the current pair.
- (BOOL)shouldRetractForecastForCaptureHost:(int64_t)capture;

/// Compare the processor's existing 8×8 luma samples. No picture or sample
/// values are retained. The geometry must be from this single source frame.
- (void)observeCaptureHost:(int64_t)capture geometry:(nullable NSDictionary *)geometry
              previousLuma:(const uint8_t * _Nullable)previous currentLuma:(const uint8_t * _Nullable)current;

/// Only distinct visible original presentations, excluding redraws and holds.
/// capture is the source arrival in mach_absolute_time ticks. presentedTime is
/// CAMetalDrawable.presentedTime in seconds, never callback arrival time.
- (void)recordSourceCaptureHost:(int64_t)capture presentedTime:(double)presentedTime;

/// mouseToPresentMs and gameClickToCaptureMs are rolling 5 s medians from
/// button-down to the next original captured and shown, or -1 without samples.
/// Timing is an estimate. It cannot establish the game's response to a click.
/// gameClickToChangeMs measures a distinct visual change after a quiet
/// baseline. It may be unrelated to the click. P95 needs at least 20 samples.
/// mouseTurnState is off, waiting, learning, tracking, cursor or turning.
/// Only calibrated sensitivity is cached in memory per game. No event,
/// click, coordinate or permission is restored from that cache.
- (NSDictionary<NSString *, id> *)stats;
@end

NS_ASSUME_NONNULL_END
