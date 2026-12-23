# Live capture and enhancement adapters

[WindowCapture.swift](WindowCapture.swift) contains WindowCaptureSource and ScreenCaptureKit selection/capture.
[SPLiveProcessor.h](SPLiveProcessor.h) defines live request and resolved-plan contracts.
[SPLiveProcessor.mm](SPLiveProcessor.mm) processes, schedules and presents live enhancement.
[SPRifeEngine.swift](SPRifeEngine.swift) bridges the pinned RIFE runtime.
The Apple and animation scaler adapters here also serve file playback through the media framework.
Read [project.yml](../project.yml) for their actual target membership.

## Preserve pipeline contracts

Keep source generation, configuration epochs, frame ownership, timestamps and cancellation coherent across asynchronous work.
Keep source identity separate from capture running state; Stop can retain a selectable source.
Preserve verified source/content geometry, Retina/display mappings and stale-frame rejection when following windows.
Keep capture callbacks distinct from source-content changes and physical presentation observations.
Apple low-latency live preparation fits inference to runtime size limits, accepts a candidate size only after one real inference succeeds (session start alone does not prove it; the check waits at most one second and a timeout stops the search), and restores generated frames to source dimensions. Pass a capture buffer to the session only if it is compatible with the session's source attributes; otherwise copy it. Keep the strict file preparation path separate. Report actual inference dimensions; reduced inference can soften generated detail and does not enable super resolution.
Generated live frames at the submitted pair's dimensions pass through SPStaticTileRestorer: 16×16 tiles whose submitted BGRA pair is bit-identical take the current source pixels. It uses the exact engine inputs (low-prescaled pair when that path is active), fetches the pair only for a generated frame of matching size, converts non-BGRA captures per job without retaining them, and skips size or format mismatches. The fused window-optimization presentation is always skipped, including when its processing size equals the capture. `./Scripts/test_static_tile_restore.sh` checks it on the GPU.
The optional 720p processing preset caps only live Apple interpolation at 921,600 pixels and a 1280-pixel edge; preserve aspect ratio, source/output geometry and the existing automatic sizing default. ContentFrameGate must confirm full active pixel bytes before discarding a sampled match. Its previous-pixel snapshot is owned CPU memory; never retain a borrowed capture surface for duplicate detection.
Apple low-latency presentation reserves at least 3 ms before the existing CA submission deadline for mapping and encoding. Other engines keep their existing guard. This changes selection lead only; preserve source PTS, prospective display targets, queue limits and epoch checks.
Apple low-latency enhanced live output requests at least 80 ms adaptive buffering (60 ms where automatic video measures its own need) within existing time/memory caps, and reuses the bounded temporal display queue. Keep this scoped to that engine/mode; preserve RIFE, FRC and source-only behavior.
The opt-in automatic-video mode samples six interior regions before inference queue eviction, estimates visible 24/25/30 FPS, and retimes full captures into rational 60 kHz PTS buckets. Sampling never alone discards picture detail: a bucket retains its latest full capture until closure, except that two seconds of single-capture buckets release each picture on arrival until a second capture appears. One owned pending capture is released on stop/context changes; old timers and model outputs retain revision/generation/clock guards. Keep the movie clock independent of whole-window callbacks. Generated phases stop one second after the output leaves the screen, while originals continue. `startsLight` begins at the 720p budget unless warm inference fits half a 24 FPS picture.
For live Apple multiplier requests with `matchesDisplayRate`, use the detected 24/25/30 FPS clock and the output screen's refresh rate. `displayMatchRatio` limits output to 2.5 or 5 pictures per input. Keep the integer multiplier (including `followsDisplayRate`) while unlocked or without a distinct target. Other automatic requests retain source-only detection fallback after startup. `matchedTargetFPS` is zero outside matching and otherwise equals `estimatedRequestedFPS`. Only VT phases are rounded to eighths. Preserve the rational display grid, reuse each original once and submit up to four phases per pair. Prewarm the selectable integer sessions separately. Keep the existing adaptive delay and 160 MiB budget, allowing 480 MiB for bursts of four or more on Macs with at least 24 GB. For sustained overload in unscaled video, reduce inference through 900p and 720p before selecting the next lower display divisor.
For capture and inference sizing or performance admission, follow the root [hardware optimization scope](../../../AGENTS.md#hardware-optimization-scope). Derive limits from the selected source and engine capabilities; do not turn a test machine's model identifier or screen dimensions into product eligibility rules. Keep model identifiers in diagnostic evidence, and preserve real API compatibility checks.
The automatic Fast X2 window fallback uses Metal/Apple GPU/unified-memory capabilities and a bounded BGRA capture budget, never model identifiers. Preparation first measures three warmed full-size inference jobs; preserve native dimensions when the median fits 75% of a display interval. Only a budget miss or preparation failure selects the shared 1080p-area fallback and its existing keeper/presenter. Unsupported fallback formats or refresh rates retain ordinary engine preparation. Preparation timings are not sustained FPS acceptance. File preparation remains separate.
UI selectors and persisted profile behavior belong to [UI](../UI/AGENTS.md).
File cadence and shared provider contracts belong to [VideoEnhancement](../../../Modules/VideoEnhancement/AGENTS.md).

## Focused verification

Choose the scripts relevant to the changed policy and read their prerequisites first.
`./Scripts/test_capture_callback_policy.sh` checks callback policy.
`./Scripts/test_capture_resize_policy.sh` checks resize state and stale callback guards.
`./Scripts/test_content_frame_gate.sh` checks content gating.
`./Scripts/test_apple_live_size.sh` uses the built Debug app for real Apple inference, large/portrait input geometry and live plan activation; it does not record or present a window.
`./Scripts/test_live_display_queue.sh` checks queue selection and bounded temporal order on CPU. `./Scripts/probe_apple_live_presentation.sh OUTPUT.json [steady|jitter]` opens a 23-second synthetic test window using the built Debug app's processor/presenter. It records actual drawable presentation, not ScreenCaptureKit or user-media acceptance.
`./Scripts/test_video_cadence.sh` covers estimation, still scenes, rate changes and rational retiming. The visible probe also accepts `source25`, `auto24`, `auto25`, `auto30` (26 seconds); automatic profiles must actually detect their source rate and release pending capture on stop.
`./Scripts/test_display_match.sh` checks display grids, eighths, cuts, pauses and rate transitions on CPU. With the Debug app, run `./Scripts/probe_apple_live_presentation.sh OUTPUT.json match60` and `match120` separately on the corresponding displays. After 12 seconds of warmup every sample must report 24 FPS and the requested match. Require at least 95% of target FPS, at least 95% of actual drawable intervals within 20% of one tick, and no duplicate or reversed PTS. Inspect `presentationIntervals` and `sourceCaptureToDisplay` separately from configured delay. `./Scripts/probe_apple_low_latency_session.sh` compares dedicated X2/X4 and level-3 sessions on identical moving NV12 inputs at 720p and 1080p, reporting median/P95 service time and active-byte differences.
`./Scripts/test_output_geometry.sh` and `./Scripts/test_shared_geometry.sh` cover geometry policies.
`./Scripts/test_air_window_optimization.sh` checks GPU capability and native frame-budget admission.
`./Scripts/test_air_beta_sizing.sh` checks byte-bounded capture and adaptive processing sizing.
`bash Scripts/test_window_optimization_preparation.sh` requires the built Debug app and runs real GPU preparation/generation for native and forced-budget fallback, ordinary preparation and oversized rejection. It does not capture or present a window.
These checks do not establish Screen Recording permission, real source capture or physical output correctness.
For a live task, record selected source, dimensions, generation/configuration and actual presented output.
Capture, requested target and presented FPS are separate measurements.
Keep diagnostic hooks task-scoped and gated; remove temporary instrumentation before delivery.
