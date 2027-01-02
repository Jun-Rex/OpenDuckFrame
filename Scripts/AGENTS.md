# Build, validation and distribution automation

All commands below run from the repository root.
[Apps/Mac/Scripts/build.sh](../Apps/Mac/Scripts/build.sh) is the product build entry; [build.sh](build.sh) forwards arguments to it.
Build inputs and target configuration live in [Apps/Mac/project.yml](../Apps/Mac/project.yml).

## Choose an entry by task

- [check_public_repo.sh](check_public_repo.sh) runs source boundaries, shell syntax, resource, icon, localization and plist checks.
- [check_repo.py](check_repo.py) includes tracked and non-ignored new files in path/credential scans.
- [l10n.py](l10n.py) provides status, export/merge and `check --full` for localized strings.
- `test_*.sh` wrappers cover specific policies or integrations. Read the selected script for prerequisites and side effects.
- [test_playback_bars.sh](test_playback_bars.sh) checks detection, tracking and composition with `--cpu`. Run it without arguments against a built Debug app to check edge damage, startup and aspect-ratio changes on hardware.
- [test_offline_hdr.sh](test_offline_hdr.sh) generates PQ, HLG and rejection fixtures with ffmpeg. Use `--cpu` for metadata, P010 samples and mux recovery. The full run needs a Mac with Metal, VT frame rate conversion and both encoders. It compares tagged and untagged half-float FRC samples, then checks decoded 10-bit patches, color metadata, frame counts, timestamps and resume.
- [test_offline_dynamic.sh](test_offline_dynamic.sh) checks that exports keep Dolby Vision and HDR10+. It needs `dovi_tool`, `hdr10plus_tool` and `MP4Box`. `--cpu` covers the metadata itself, `--color` the profile 5 conversion on a real GPU, and `--export` whole exports, resumed and cropped ones included.
- [test_offline_bars.sh](test_offline_bars.sh) exports movies with black bars on a real Mac and checks that nothing leaks into the bars, captions in them stay, and the picture next to them matches an export without bars.
- [test_offline_portrait.sh](test_offline_portrait.sh) takes a built `odf`, exports portrait and rotated movies on a real Mac and compares them with the same movie exported lying down.
- [test_offline_colors.sh](test_offline_colors.sh) exports movies that name their colors in part or by an unusual number and compares the picture colors. Use `--cpu` to only inspect them. The full run needs a Mac with Metal and both encoders.
- [test_offline_animation.sh](test_offline_animation.sh) exports drawings held for two and three pictures on a real Mac and checks that every picture then moves equally far.
- [test_offline_detail.sh](test_offline_detail.sh) runs the bundled ArtCNN model on small synthetic frames and checks that lost texture and tone come back.
- [compile_detail_model.sh](compile_detail_model.sh) puts the compiled model next to a tool that upscales; the probe build and the test above call it.
- [test_export_command.sh](test_export_command.sh) takes a built `odf` and a short local movie and checks exit codes, JSON output, a real export and the skip on a second run. It also runs [test_export_queue.sh](test_export_queue.sh), which drives the background worker without a GPU, server or share.
- [test_export_logic.sh](test_export_logic.sh) checks downloads, copies, job records and the load limit without a GPU or the network.
- [test_offline_cancel.sh](test_offline_cancel.sh) takes a local movie, stops a real 4K export at several moments and fails on a crash or a published file. It does not check temporary folders. Run it after changing how the export opens, uses or ends a system video session.
- [test_offline_render_policy.sh](test_offline_render_policy.sh) checks offline geometry, timing and admission without a GPU. [build_offline_probe.sh](build_offline_probe.sh) builds `.build/SPOfflineRenderProbe` with Command Line Tools. Use `--info FILE` to inspect a movie. A successful render replaces the destination, so choose a dedicated output path.
- `test_screen_capture_permission.sh` and `test_window_permission_prompt.sh` cover the permission gate and denied-access refresh button without changing macOS privacy settings.
- [test_apple_live_size.sh](test_apple_live_size.sh) needs a built Debug app and Apple low-latency runtime support; it checks real inference and live activation without screen recording or physical presentation.
- [test_static_tile_restore.sh](test_static_tile_restore.sh) needs a built Debug app and a Metal device; it checks static-tile restoration on synthetic buffers, not live capture or presentation.
- `bash Scripts/test_low_latency_smoke_contract.sh` checks the low2k preparation predicate on CPU, including 720p and 1080p inference. The GPU smoke separately checks restored output and baseline geometry.
- [test_portable.sh](test_portable.sh) runs every test that needs no Mac, on Linux too. The repository check runs it for every change. Add a new portable test to its list.
- [test_live_display_queue.sh](test_live_display_queue.sh) checks live display queue selection on CPU. [probe_apple_live_presentation.sh](probe_apple_live_presentation.sh) needs a built Debug app, an active graphical session and Apple low-latency support; it opens an owned window for 23 seconds and records actual presentation. Run GPU comparisons sequentially, with the same source profile and display conditions.
- [test_video_cadence.sh](test_video_cadence.sh) checks visible cadence estimation and rational retiming on CPU. The presentation probe's `auto24`/`auto25`/`auto30` profiles add a texture across sampling regions and corner animation, run for 26 seconds, and verify actual detection and pending-input release on stop. `source25` runs the same 25 FPS input with general timing.
- [verify_app_bundle.sh](verify_app_bundle.sh) checks a supplied packaged app and its manifest/dependency closure.
- [lib/build_common.sh](lib/build_common.sh) and [lib/deps_lock.py](lib/deps_lock.py) provide shared dependency/staging logic.
- [patches/README.md](patches/README.md) records downstream FFmpeg invariants.

## Side effects

`./Apps/Mac/Scripts/build.sh Release` deploys and registers a repository-root app and Quick Look copy.
`./Scripts/run.sh` builds and opens the Debug app. Choose these actions with the root installation rule in mind.
Reconcile authorized test copies and registrations with `/Applications/OpenDuckFrame.app` before handoff.
A script's successful return does not identify which existing process is running; verify its executable path and version/build.
Keep fresh output paths, transactional publication and recipe/stamp checks in scripts that create artifacts.
Preserve upstream hashes, patch inputs, cancellation and failure reporting when changing recipes.

## Release boundary

Read [RELEASING.md](../RELEASING.md) and [Distribution/AGENTS.md](../Distribution/AGENTS.md) before archive/export/notarization/publication work.
AppStore scripts use Xcode embedding/signing. The local ad-hoc bundler is a separate lane.
`community_release.py` prepares signed files locally. Website publication needs current task authorization.
Keep signing keys and account credentials in their existing secure stores.
For script/document-only changes, run `./Scripts/check_public_repo.sh` with the documented check-tools Python environment.
