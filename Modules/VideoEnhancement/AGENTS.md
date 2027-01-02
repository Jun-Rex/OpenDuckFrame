# Frame generation, scheduling and file scaling

[SPFrameGeneration.h](SPFrameGeneration.h) defines the shared core/generator contract.
[SPRateSchedule.hpp](SPRateSchedule.hpp) and [SPRateBudget.hpp](SPRateBudget.hpp) own rational schedules and rate admission.
SPPresentationOrder, SPPresentationBudget and SPPresentationGeometry cover output policy. SPUntimedPresentation decides when a display that never reports presentation times (monitor off, virtual display) has shown the current source.
The SPFile* providers/scalers integrate decoded files with frame generation and scaling.
Live adapters remain in [Apps/Mac/Capture](../../Apps/Mac/Capture/AGENTS.md).

## Contracts to preserve

Keep rational source PTS, original frame pairs, source generations and configuration epochs intact.
Cancellation, seek and mode changes must reject stale work and retain valid source fallback behavior.
Track actual generated and presented frames separately from scheduled holds and skipped work.
For local playback, fixed FPS uses the rational grid anchored at the first decoded PTS after each reset. [SPFrameBudgetGeneratorRate.hpp](SPFrameBudgetGeneratorRate.hpp) admits up to 5×, including 23.976 → 120. Apple low latency rounds only the model phase to eighths, reusing A or B at the endpoints. FRC and ODF-VFI keep exact phases. Split a group on the same originals at four phases for low latency or three for the other engines. Under sustained measured overload, keep an even display divisor; without one, double the source, then return to source cadence. Give each lower step a second before the next. Try the whole grid again after ten seconds, waiting twice as long (up to 16 minutes) when it fails within a minute. Actual presentation also depends on display and processing limits.
The workbench exposes ODF-VFI (default), Apple low latency and Apple FRC; the internal `rife-v4.25` identifier remains for compatibility. Private comparison backends do not automatically become public choices.
While other apps keep the GPU busy, Apple FRC now and then returns the first picture of a pair with the brightness and contrast of the pair that session made before. [SPFRCLevels.hpp](SPFRCLevels.hpp) compares every generated picture with its pair, and both the playback engine and the export ask once more when that happens. Apple low latency does not use the GPU and never showed it.
Preserve model identity, quality tier, dimensions, padding, color metadata and cache semantics in comparisons.

## Offline export

[Offline/SPOfflineRender.h](Offline/SPOfflineRender.h) is the Swift-facing contract. Keep the file reader, writer and cancellation independent of live playback. Interpolate at the source size, sharpen the generated picture slightly, then scale both: this scored higher than scaling first and is faster. [Offline/SPOfflineDetail.h](Offline/SPOfflineDetail.h) upscales with bundled ArtCNN C4F32, then restores what the result lost against the source. Apple video super resolution is left out on purpose: mixing it in scored lower on clean sources, no better on compressed ones, and took most of the time. Quality comes before speed here. Judge changes at 2x and near 3x on clean and compressed sources; compare with the soft filter in [Offline/SPOfflineResample.hpp](Offline/SPOfflineResample.hpp), since a sharper one blurs the output. The detail step runs on the GPU; the CPU version it must match is in [Tests/SPOfflineDetailReference.mm](Tests/SPOfflineDetailReference.mm). Reading, interpolation and scaling run on their own thread, two pictures ahead of the writer, which only writes in time order. Read `outputURL` after success for the actual saved location. Use `bash Scripts/test_offline_render_policy.sh` for CPU policy, `bash Scripts/test_offline_detail.sh` for the detail step and `bash Scripts/build_offline_probe.sh` for the standalone tool. Validate both encoders, audio passthrough and VT output on supported hardware.

Color tags from CoreMedia are not always names: it returns `YCbCrMatrix#5` for a number without a CoreVideo constant, and fills gaps in decoded pictures by rules of its own. Read them through `knownColors` and use `SPOfflineMediaInfo.colors`, which is complete. `bash Scripts/test_offline_colors.sh` exports every kind of incomplete description.

With `animation` set, [Offline/SPOfflineDrawing.hpp](Offline/SPOfflineDrawing.hpp) finds pictures that repeat a drawing, comparing against the held drawing so that a slow pan never counts as a repeat. The reader merges a hold shorter than 0.13 seconds and spreads its pictures between the two drawings; longer holds, cuts and gaps keep their timing. Check it with `bash Scripts/test_offline_animation.sh` on a real Mac.

[Offline/SPOfflineHDR.mm](Offline/SPOfflineHDR.mm) inspects the selected stream and first decoded picture. HDR video uses the shared FFmpeg base-layer decoder for both container families. Keep AVFoundation track selection, geometry, audio and subtitles for MP4/MOV/M4V, and all of a movie joined from several edits: FFmpeg loses or misplaces pictures at the joins. Preserve BT.2020 NCL and PQ/HLG code values in tagged P010 and nonlinear half-float RGB. HDR also goes through ArtCNN: on PQ-coded pictures it scored above the plain filter on every clip. The model sees luma clamped to 0–1, and the residual step brings back what lies outside. A movie with HDR10 mastering metadata and no transfer function counts as PQ (`assumesPQ`), never as SDR. Cleanup works on the PQ or HLG code values: the compression model sees luma clamped to 0–1, and codes outside come back unchanged. Each cleaned picture must be as bright as its source, or the export fails. Ask `dropsDynamicMetadataInCodec:` before the export what it will lose. Verify the final file against the source color description and static metadata before publication, including resumed jobs. Run `bash Scripts/test_offline_hdr.sh --cpu` for inspection, decode and mux recovery, then `bash Scripts/test_offline_hdr.sh` on supported hardware for FRC, scaling and both encoders.

[Offline/SPOfflineDynamic.mm](Offline/SPOfflineDynamic.mm) carries Dolby Vision RPUs and HDR10+ messages through an HEVC export. Each picture keeps those of its source, and a generated one those of the nearer original. They are saved beside each segment and enter the HEVC samples when the segments are joined, so only an export with `keepsProgress` has them. Cropping and scaling rewrite the active area of the RPU (level 5) and nothing else. Profile 5 becomes 8.1: the player's own reconstruction writes the picture as PQ BT.2020, and the RPU gets an identity mapping. `bash Scripts/test_offline_dynamic.sh --cpu` compares every RPU with `dovi_tool`; `--color` and `--export` need a real Mac.

## Verification entry points

Policy sources have focused tests in [Tests](Tests/) with wrappers under Scripts.
Use `./Scripts/test_rate_budget.sh` for budget and FPS HUD behavior.
Use `./Scripts/test_presentation_order.sh`, `./Scripts/test_presentation_budget.sh` or `./Scripts/test_untimed_presentation.sh` for their respective policies.
Use `./Scripts/test_live_display_queue.sh` for live queue selection and bounded lag. The visible Apple live presentation probe and its scope are documented in the capture entry.
`SPVideoCadence.hpp` owns the visible-content estimator and rational bucket clock for the opt-in live Apple mode; `./Scripts/test_video_cadence.sh` checks its CPU policy. File decoder timestamps remain independent.
Run `./Scripts/test_file_display_match.sh` for CPU grid, seek, cut and overload checks. With IOSurface, `./Scripts/test_file_display_generator.sh` checks the generator with a recording provider. On a Mac with VT low latency, `./Scripts/test_file_low_latency_display.sh` times 120 synthetic 1080p pairs at 24 → 60 and 24 → 120. The paced sink has eight slots of wait credit and 200 ms of lead. Missing ticks include holds. These are generator results, not physical presentation.
Read file-provider/scaler test scripts before running them; some need built frameworks, models, macOS features or GPU work.
Select the existing test that exercises the changed normal entry point.
[Shaders/FrameBudget.metal](Shaders/FrameBudget.metal) produces lazily loaded FrameBudget.metallib in the media framework.
Keep it separate from the normal playback shader library and preserve the Motion+ disabled path.
Component output, inference throughput and physical presented FPS have different acceptance scopes.
Record failures and actual denominators; Air-specific or simulated results stay limited to their recorded conditions.
