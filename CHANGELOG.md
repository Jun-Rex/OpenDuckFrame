# Changelog

This file covers earlier releases. For every version, including the latest, see the
[release notes](https://openduckframe.cn/en/changelog/) or [Distribution/release-notes](Distribution/release-notes/).

## 0.14.2 — 2026-12-14

- Keep automatic frame rate detection and interpolation steadier when a browser delays or skips video frames.
- Adapt buffering to live video timing with Apple low-latency 2×, including real-time upscaling.
- Adjust intermediate frame detail during sustained load when automatic sizing is active and upscaling is off or skipped.
- Recover from missed refreshes during movie playback and reduce blending across some scene cuts.

## 0.14.1 — 2026-12-13

- Restore adaptive Apple low-latency 2× playback in large windows when automatic upscaling keeps the original resolution.
- Reuse resized inputs for adjacent frames and skip expired midpoints before Apple low-latency upscaling.

## 0.8.2 — 2026-12-04

- Sign community builds with one stable self-signed certificate and pin the
  designated requirement of the app and its Quick Look extension, so Screen
  Recording and Accessibility permissions carry over across updates. Updating
  from 0.8.1 or earlier may ask once more (#48).
- Recognise the chosen window or display before macOS 15.2, where the
  workbench showed "No source" and could not start enhancement after a window
  was chosen (#50).

## 0.8.1 — 2026-12-03

- Check each live Apple low-latency candidate size with one real inference
  before using it, and copy window captures that are not compatible with the
  session's source attributes. Windows whose width or height is not a multiple
  of 16 and 16:10 displays now generate frames instead of failing every frame
  (#45).
- Lift the output cover on displays that never report a presentation time
  (monitor off, virtual displays) and show presented FPS as unavailable there
  (#44).
- Keep the Input and Library pages inside the workbench window at its default
  width (#42).
- Keep the page switcher and Settings out of the English toolbar overflow menu
  (#43).

## 0.8.0 — 2026-11-25

- Keep the captured pixels in unchanged 16×16 tiles of live generated frames,
  so static text and controls around a video stay sharp (#37). Detail next to
  motion can still soften; ODF-VFI window optimization is not covered.
- Add an optional 720p inference budget for live Apple low latency, preserving
  output geometry and saved choices.
- Confirm duplicate frames against full pixels so small motion is kept, and
  reserve at least 3 ms before Apple low-latency presentation deadlines.
- Label source-only stop as Stop Capture, enable Content timing and
  Interpolation detail when interpolation is turned on, and release the
  duplicate-check snapshot when capture stops.
- Move the update feed to `jun-rex.github.io` after the repository transfer.
  Installed 0.6.2 and earlier builds still check the retired address and need
  one manual download.

## 0.5.0 — 2026-11-14

- Offer ODF-VFI (default), Apple low-latency interpolation and Apple FRC in the
  workbench, with source-specific settings and runtime capability checks.
- Fit large live Apple low-latency inputs to supported inference sizes and
  restore generated frames to source dimensions. Buffer eligible output frames
  in order; reduced inference can soften detail and buffering adds latency.
- Add optional Automatic video timing for live Apple low latency, detecting
  common 24/25/30 FPS content and using a bounded, more uniform timeline.
  General window stays the default; source audio may lead enhanced video.
- Replace the device-model whitelist for Fast X2 window optimization with GPU
  capabilities, memory limits and measured preparation timing. Keep native
  dimensions when the preparation budget fits; otherwise use the bounded path.
- Keep ordinary file preparation separate. No sustained FPS guarantee is added.

## 0.4.1 — 2026-11-12

- Remove the fullscreen preview option for display sources; display output
  follows the source, including when an older profile had fullscreen enabled.
- Keep the fullscreen output option for video files.

## 0.4.0 — 2026-11-12

- Redesign the compact workbench with grouped settings, aligned control columns,
  independent scrolling, and fixed source and run-action areas.
- Add ArtCNN C4F32/C4F16 native 2× SDR super resolution for live and file inputs.
- Add a skippable, replayable three-step guide for selecting and enhancing a source.
- Keep signed in-app update delivery. Community builds remain ad-hoc signed and
  not Apple notarized; macOS may request permissions again after an update.

## 0.3.1 — 2026-11-10

- Automatically select the optimized live-window pipeline on M3 MacBook Air
  for RIFE 4.25 / Fast / X2 with stream caching enabled and scaling disabled.
- Fuse conversion and resize work, reuse prepared GPU textures, and align
  presentation with actual source intervals. Generated pictures use adaptive
  lower-resolution inference and reconstruction; originals retain capture size.
- Restrict this path to SDR BT.709, 60 Hz and captures up to 2648×1668 pixels.
  Unsupported inputs in the optimized path use original-picture passthrough
  with an explanation in the existing status area.
- Preserve the existing workbench controls and use a three-second default
  delayed-enhancement countdown.

## 0.3.0 — 2026-11-06

- Add delayed window enhancement: focus a window during the full-screen
  countdown and start automatically when it ends. Settings preserve a 1–20
  second countdown, with a 5 second default.
- Add workbench language and appearance settings alongside the project links.
- Reduce live RIFE target-FPS inference work by retaining source pictures,
  scheduling interpolation from timestamps and admitting only jobs within the
  output budget. Slow jobs fall back to source pictures without inflating the
  motion-frame counter.
- Validate 28→60 and 30→60 controlled model scheduling. These queue measurements
  do not establish physical-display performance or compatibility with every app.

## 0.1.2 — 2026-11-04

- Bound local-file frame-generation waits so a slow model no longer holds up
  original frames indefinitely. Late synthetic frames fall back to the original.
- Keep current-provider errors visible after a frame's deadline, while ignoring
  results from a previous video or plan.
- Validate slow-model playback, seek/replacement, decoded cadence combinations
  and file-player transactions. This does not establish M1 Pro physical-display
  performance or guarantee the requested multiplier.

## 0.1.0 — Unreleased

- Prepare the public source repository with bilingual documentation, getting
  started and feature guides, contribution templates and automated checks.
- First OpenDuckFrame release: real-time frame generation and upscaling for a
  selected window, display or video file, with a frame-rate overlay.
- Detects the real content frame rate, lowers the multiplier automatically when
  the Mac cannot keep up, and passes frames through at the display limit.
- Plays local video files with subtitles, Quick Look previews and an interface
  in 17 languages.
- Ships without an update feed until the official one is available.
