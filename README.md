<p align="center"><a href="https://openduckframe.cn/en/"><img src="docs/images/banner.jpg" alt="OpenDuckFrame, visit the official website" width="900"></a></p>
<h1 align="center">OpenDuckFrame</h1>
<p align="center"><b>Real-time frame generation and upscaling for your Mac.</b></p>
<p align="center">Choose a window, a display, or a video. Make it smoother. Make it clearer.</p>
<h3 align="center"><a href="https://openduckframe.cn/en/#download">Download free at openduckframe.cn</a></h3>
<p align="center"><a href="https://openduckframe.cn/en/">Website</a> · <a href="https://openduckframe.cn/en/#guides">Guides</a> · <a href="https://openduckframe.cn/en/changelog/">Release notes</a> · <a href="https://openduckframe.cn/feedback/?lang=en">Feedback</a></p>
<p align="center"><a href="https://rex.openduckframe.cn/en/"><img src="docs/images/rex.webp" alt="" width="24" align="center"></a> <a href="https://rex.openduckframe.cn/en/"><b>More work and Skills by Rex</b></a></p>
<p align="center"><b>English</b> · <a href="README.zh-CN.md">简体中文</a></p>
<p align="center">Apple silicon · macOS 14+ · <a href="LICENSE">Source available, commercial use by permission</a></p>

First use and resetting the default preset select **Apple low latency** on supported macOS 26+ devices, with the frame rate matched to the display. Other supported Macs start with ODF-VFI fast X2. Saved engine choices are preserved. ODF-VFI remains selectable: it is a four-stage structural reduction of RIFE 4.25 using the upstream weights without retraining. Existing RIFE 4.25 profiles remain compatible and run ODF-VFI; the app validates the actual four-stage weights when loading. Visual results remain content-dependent.

## About

OpenDuckFrame is a native Mac app that enhances the picture you are already watching.
Select a browser window, game or stream, a display, or a local video file, then
control frame generation and upscaling from one workbench. Processing happens on
your Mac, without an account or uploading your picture.

- **Frame generation.** Choose Apple low latency (default where supported), ODF-VFI, or Apple FRC.
  With **Match display**, a 24 FPS movie can target 60 or 120 FPS.
  Available frame-rate and quality settings follow the selected engine and source;
  Apple options require runtime hardware/system support. Watch the actual output rate.
  Achieved performance depends on the source, settings and Mac.
- **Upscaling.** Try Lanczos or, on supported Macs, MetalFX Spatial with a movie, window or display. Windows and displays also offer AMD FSR 1, Bilinear, Catmull-Rom, Edge-adaptive and Integer for pixel art. Apple real-time and Apple video super resolution require a supported Mac running macOS 26 or later. Larger inputs may be reduced before processing. Turn off frame generation to use Apple video SR with a window or display.
- **See what it does.** Drag a line between the original and the enhanced picture, and watch the delay and missed pictures.
- **A workbench for everyday use.** Save profiles for games, films and animation, or enhance part of a window. Remembered apps can start enhancement automatically and stop it when you switch apps.
  Live output follows the source by default. A whole window or local movie can go fullscreen on a selected display.
- **A local video player, too.** Open formats including MKV, MP4, MOV and WebM,
  with subtitles, HDR playback on compatible displays, playback resume, speed
  control, and Finder Quick Look previews.
- **Export an enhanced copy.** Save an MP4, MOV, M4V, MKV or WebM at 1440p or 4K, at 60 or 120 FPS,
  in slow motion, sharpened, or with noise or compression blocks removed. HDR10, HLG, Dolby Vision 5, 8.1
  and 8.4, and HDR10+ movies keep their HDR. Pick a smaller file when it should play on a TV.
  Try ten seconds first. [Export](docs/features.md#exporting-an-enhanced-copy) uses Apple frame-rate conversion and ArtCNN independently of playback settings. Jobs queue in the background. The original stays as it is.
- **On-device subtitles.** Generate, translate and export text subtitles on
  supported macOS versions. macOS may download its language models first.
- **Private by design.** No account or ads. Community packages with usage statistics default to sharing installation-level activity. You can switch it off in Settings → Privacy Settings. Each error or frame rate report requires your approval. See [PRIVACY.md](PRIVACY.md).

The player has 17 interface languages; the enhancement workbench supports Chinese
and English. Experimental backends and constraints are described in [the feature guide](docs/features.md).

<p align="center"><a href="https://openduckframe.cn/en/"><img src="docs/images/workbench.webp" alt="The OpenDuckFrame workbench with frame generation and upscaling on" width="800"></a></p>
<p align="center"><sub>The workbench, shown in Chinese. See it in motion on the <a href="https://openduckframe.cn/en/">official website</a>.</sub></p>

## Get started

Download the [Mac app](https://openduckframe.cn/en/#download)
or [browse archived releases](https://github.com/Jun-Rex/OpenDuckFrame/releases).
The community download is self-signed and **not Apple notarized**, so macOS may
block its first launch. Only allow it in System Settings → Privacy & Security if
you trust the source. From 0.8.2 every community build uses the same signing
certificate, so Screen Recording and Accessibility access carry over to later
updates. When updating from 0.8.1 or earlier, macOS may ask once more for any of
them the app uses. Apple silicon and macOS 14+ are required.

For community builds, check for updates from the workbench toolbar, next to
Settings. A red dot and **Update** appear when a newer version is available.
Settings shows version details, the last check and the automatic check switch.
The app checks on launch unless it checked within the last 15 minutes, then
normally every four hours while running. [Update checks](docs/quick-start.md#check-for-updates)
use a signed feed and do not upload your media.

### Quality Workbench

Starting with **0.13.1 (67)**, updates come from the official website. GitHub retains releases through 0.8.2.

Open **File → Quality Workbench** (⇧⌘E). Choose a source on the left and
adjust enhancement on the right. In a narrow window, the source moves above
the controls. Start and stop stay at the bottom.

- **Web video.** Choose **Window** and click **Allow Access…** if shown.
  If access was denied, click **Open System Settings**, grant Screen Recording access
  and restart the app if prompted. While OpenDuckFrame is running, press **⌃⇧A**
  in your browser to start frame generation for the front window. Press again to
  cancel or stop. A note over the picture shows the measured result after a few
  seconds. Leaving the window stops the work, and coming back continues it. Stop
  before switching tabs in the same window. Change or disable the key in **Workbench → Window → Window shortcut**.
  The duck in the menu bar offers the same action. Turn on **Settings → Open at login** to keep it ready after a restart. You can also hide the Dock icon while no window is open.
  To choose manually, press ⌘F in the workbench to find your browser window, select it
  and click **Enhance Selected Window**.
  Alternatively, click **Delayed Enhancement** and switch to the video before
  the countdown ends. The default is 3 seconds, adjustable from 1 to 20 in **Settings**.
- **Local video.** Drop one video onto the workbench or use **Video File → Choose File**.
  Click **Start Enhancement**. The movie plays in a separate window. Use the
  workbench to pause, skip five seconds or drag the timeline to a scene.
  Local playback doesn't need Screen Recording access.
- **Entire display.** Use **Display → Choose Display**, then click **Start Enhancement**.
- **Enhanced copy.** On the **Input** page, use **Export Enhanced Video → Choose Video…**.
  Pick a size, frame rate, speed and format. **Try 10 Seconds** compares the result with the
  original and estimates the whole video. For a batch, the trial uses the first video
  that needs the chosen changes. Check the warning before exporting if the format
  would leave out audio or subtitles. Exports go on after you quit the app, and the
  menu bar duck shows the progress. If a player could pick up an old subtitle,
  the new movie and its subtitles get the same number to keep them together.
  In builds with **Export load**, choose a lower setting to leave more time for other
  apps. Use **Pause** and **Resume** on eligible [local file jobs](docs/command-line.md#background-jobs).
  An AI assistant or a script can [export with one command](docs/command-line.md),
  from a movie file or a download link to a finished copy on a network drive, with a limit
  on how busy it keeps this Mac.
- **NAS library.** In a direct build with **File → NAS Library…**, choose a dedicated
  folder for finished downloads and the mounted NAS folder that contains `Movies` and `TV`.
  [Background imports](docs/command-line.md#nas-library) include existing videos and leave originals in place.
  Press **⌘F** to search by filename or folder. Press **Return** to select a result,
  then **Return** again to play a completed video. You can also double-click a completed
  video to play it. For a naming conflict, use **Show Original in Finder** to locate the file.
  To add subtitles or audio later, put matching files beside the unchanged original.
  The Mac verifies both videos and only adds missing files.

In the workbench, open **Settings → Control bar** to keep the bar visible, auto-hide it or hide it completely. By default, hover over the small arrow in the top right to reveal the controls. Press **⌃⌥⌘S** (US layout) to stop window or display enhancement. Change the shortcut in the same settings panel. If the shortcut is unavailable, the window keeps an exit tab. Interactive fullscreen retains its exit notice.

For video in a window or on a display, choose **Apple low latency** and
leave **Interpolation detail** on **Automatic**. The app keeps the largest
processing size the engine accepts, even on the low performance tier or
with upscaling on. You can still choose a 720p limit. Games can reduce
detail under load to keep controls responsive.

With **Match display**, the app can use capture timestamps while it detects
the video rate. If a 24 FPS video targeting 60 FPS falls behind, the app
can lower the target to 48 FPS and try 60 again when playback is stable.
The target and actual output are shown separately.

#### Choose a profile

On Macs with Apple low-latency interpolation, new and reset default profiles use automatic video timing with upscaling off. A performance tier picked from this Mac's GPU and memory limits how many pictures are made; you can also choose the tier. Existing profiles keep their saved settings.

Open the menu next to **Enhancement**. Switching profiles keeps your source and
restores any settings saved for that profile. Use the adjacent ellipsis menu to
create, rename or delete a profile.

| Profile | Starting settings |
|---|---|
| **Default** or **Film** | Frame generation matched to the display, with scaling off. [High-tier Macs](docs/features.md#performance-tiers) can target 120 FPS on a 120 Hz display. For 1080p or higher, try Film and compare with the original picture first. |
| **Frames + Upscale** | Use MetalFX Spatial where available for local files, windows and displays. The preset leaves denoising off. |
| **Efficient Duo** | Apple real-time super resolution with input capped at 480p and the smallest supported scale factor. For windows and displays, Apple low-latency interpolation also has a separate 720p processing limit. |

With a new or reset default profile, turning on **Scale** for a window or
display selects MetalFX Spatial where supported. When matching the display,
the low tier can limit frame generation to 2× to keep the full output
within its processing budget. MetalFX enlarges the captured
picture directly, up to 2× within 3840 × 2160. **Frames + Upscale** pairs it
with **Apple low latency** and **Match display** where available. Other
supported Macs use ODF-VFI fast X2 for frame generation.

Apple real-time super resolution requires a supported Mac with macOS 26 or
later. On a Mac without MetalFX, **Frames + Upscale** for windows and
displays starts with that upscaler and fixed 2× frame generation. With
Apple low latency and automatic detail for video,
[automatic SR input](docs/features.md#live-video-input) uses the capture
size rounded down to multiples of four. If upscaling is
skipped, frame generation can continue at the original size. Check the
status line for the active scaler.

For a grainy source, try **Scale → MetalFX Spatial → Denoising** on **Low**.
Compare fine texture at the same output size before increasing the strength.
Files and live inputs remember separate levels. With automatic sizing, a 3840 × 2160
movie stays at its original size. MetalFX and its denoising step are skipped,
and frame generation can still run.

For a final check of colored edges in a local SDR movie, turn off **Compare
side by side**. MetalFX can then display its RGB result directly on supported Macs.

**Efficient Duo** uses a smaller input. The result can lose detail or be
smaller than the source.
For a custom output, use even dimensions up to 3840×2160 or choose **Automatic**.

To lift the 480p cap, choose **Scale → Output size → Automatic (supported factor)**.
The separate 720p setting is under **Engine & quality → Interpolation detail**.

With a source selected, press ⌘Return to start or apply changes immediately.
Esc cancels the countdown. A 24 FPS movie at 2× targets 48 FPS. Use **Show FPS**
to check the actual output. A dash means no measurement is available.

See [Quick start](docs/quick-start.md) for permissions and troubleshooting.

## Requirements

| Capability | Requirements |
|---|---|
| App and local playback | Apple silicon Mac, macOS 14 or later |
| Window / display capture | Screen Recording permission; protected content may not be capturable |
| Apple low-latency interpolation | macOS 26+ and runtime support. Manual multipliers are 2× for files, 2× or 4× for live video, and 2×, 3× or 4× for games. |
| Apple FRC | macOS 15.4+ and runtime support; quality-oriented, added delay and speed vary |
| Apple super resolution | macOS 26+ and a supported Mac; sizes and factors depend on the processor; video SR may download an Apple model |
| Exporting an enhanced copy | macOS 15.4+ to double the frame rate; MP4, MOV, M4V, MKV or WebM, SDR, HDR10, HDR10+, HLG or Dolby Vision 5 and 8, up to 1920×1080, or 1080×1920 in portrait, when upscaling |
| ODF-VFI frame generation | Apple silicon; throughput depends on resolution, quality and display rate |
| Subtitle generation and translation | macOS 26+ and an available system language model |
| Experimental animation backends | Additional models / runtimes; see [features](docs/features.md) |

Intel Macs, Windows, iPhone and iPad are not currently supported. A multiplier is
a requested processing mode, not a guarantee of a particular displayed frame rate.

For windows and displays, Apple low latency fits frame generation to the
Mac's supported dimensions. Processing at a smaller size can soften moving
detail. Where compatible, frame generation and real-time super resolution
share the same input to avoid resizing it twice.

Live Apple low latency adjusts buffering gradually based on recent processing
times, queued work and the Mac's thermal state. A burst of work can add a
little delay. The buffer shrinks again when processing settles.

**Content** is available with Apple low latency on window and display inputs. For a game,
choose **Game** to adjust the buffer to this Mac's measured processing time.
Under sustained load, a game set to 3× or 4× can temporarily run at 2×.
If 2× also falls behind, the game's own frames play without added delay and the app tries again later.

Before capture, **Test this Mac** measures processing on synthetic 1080p
frames. **Use suggestion** fills in the controls. Start enhancement when ready.

For **Game** or **Game prediction (Beta)**, choose a fixed 2×, 3× or 4×
under **Frame rate**. Alternatively, use **Game output** to match the
display or set an FPS ceiling. Choose **Custom limit…** to enter a whole
number from 30 to 240 FPS. On a 120 Hz screen, a 30 FPS
game can target 4×, a 40 FPS game 3× and a 90 FPS game just 30 extra
frames per second. For prediction or a fixed 3× or 4×, turn **Scale** off
or choose a spatial scaler with automatic output size.

In **Game prediction (Beta)**, **Prediction target** applies to the first
added frame between two originals at 2×, 3× and 4×. At 3×, for example,
100% asks to predict the first extra picture and interpolate the second.
Choose 0% to use only interpolation.
At a fixed 4× with prediction enabled and **Auto** off, a busy Mac can
insert fewer frames before dropping the game to 2×. At 100% this can
happen when scaling is also on and processing reaches its time limit.
Your saved prediction target stays the same.
**Auto** can reduce prediction during turns. The predictor tries to keep
crosshairs and counters steady as the background moves. **Core ML search
(Beta)** is off by default. If enabled, it can fall back to Metal.

For a selected foreground game window, opt in to **Mouse turn assist** or
**Measure click delay** separately. The latter times the next displayed
original frame. If you click after a quiet moment, you may also see
**Click → visual change**. The change could be unrelated to your click.
**Original to screen** shows the five-second median from receipt of a
game capture to its actual display. Compare this value at different
prediction settings. You can leave mouse sampling off. If you see
**Missed originals**, some game frames are missing even if the output
FPS looks high. If the problem persists, the app can pause full-input
MetalFX or FSR 1 to protect originals and retry automatically. You can
also try a lower multiplier and compare the same scene.
Press **⌃⌥⌘G** to open
[Game Controls](docs/features.md#game-prediction-and-mouse-controls).

Under **Window output**, **Fullscreen viewer** pauses input. **Fullscreen +
mouse (Beta)** maps the pointer for this session and needs Input Monitoring,
Accessibility and a working stop shortcut. During mapping, use the menu bar
instead of the floating controls. For live SDR pictures, **Picture effects**
combines sharpness, CRT, scanlines, a grid and optional highlight expansion on
compatible displays. See [live output options](docs/features.md#input-and-output).

**Video** suits web video. It tracks the movie when the capture speed varies.
It estimates 24, 25 or 30 FPS. **Match display** can also estimate a target for
48, 50 or 60 FPS video. For example, once the app recognizes 60 FPS video on a
60 Hz display, it uses the original frames. Moving overlays can affect the estimate.
**Video** initially requests a 140 ms buffer, subject to limits. At 2×, and at
4× without upscaling, the app can shorten the buffer as processing settles,
including when Apple real-time super resolution is active. Audio stays in the source app, so you may
notice an audio/video offset. New and reset Apple low-latency profiles use this option. You can change it at any time. While detecting the initial frame rate, the
window shortcut uses capture timestamps for interpolation. Manual starts show the original frames during detection. After
detection, the status shows which enhancements are running. When you resume a
video, the app can keep the previous rate if picture timing still matches.

Fast X2 window optimization uses GPU capabilities, memory limits and measured
preparation timing instead of a device-model whitelist. It keeps native dimensions
when the preparation budget fits; otherwise it reduces the generated-frame
processing size. Preparation timing is not a sustained-FPS guarantee.

When you turn on frame generation partway through some local H.264 or HEVC
movies, the player can check recently read video data without seeking.
If it can't confirm progressive video yet, playback continues at the
original rate while the player waits for a keyframe.

Apple low latency works with compatible, uncropped BT.709 SDR movies,
including some 10-bit files. The motion model uses 8-bit pictures.
When a source exceeds the Mac's hardware limits, the app can process
intermediate frames at a smaller size. Decoded originals keep their
resolution through frame generation.

With Apple low latency, set **Playback priority** below **Frame rate**
for local movies. **Balanced** (default) and **Favor detail** keep the supported
interpolation size under load. **Favor smoothness** can use a smaller
size to keep up, which may soften moving edges. For example, when matching
a 25 FPS movie to a 60 Hz screen, **Favor detail** targets 50 FPS to leave
more time for each picture. A manual 2× stays at 2×.

When **Match display** needs several pictures between originals, Apple low
latency and Metal can share the work. Apple produces the midpoint. Metal uses
that picture and both originals to estimate motion at the display times.
For [video in a window](docs/features.md#video-timing), this requires
full-size inference. For [local movies](docs/features.md#local-movies),
the midpoint can be smaller when the source exceeds a hardware limit.
Both originals and the final pictures keep the source dimensions.
Check **GPU-assisted** in the workbench to see when a local movie uses
this path.

With a saved local file profile that uses Apple low latency, the player can
warm up interpolation after the first picture appears, including when using
MetalFX or leaving scaling off. You still choose when to start enhancement.

To enlarge a local movie, try **Scale → Technology → MetalFX Spatial** or
**Lanczos**. Both accept and return compatible 10-bit BT.709 SDR frames.
For 10-bit intermediate frames, try **Apple frame-rate conversion** with
**Lanczos**. Apple real-time super resolution uses an 8-bit model. With
compatible 10-bit files, the player also uses the source to reconstruct
fine color steps for 10-bit output. The visible result depends on the display.

With automatic output, Apple real-time super resolution tries to enlarge
the full movie frame. If the Mac can't keep up, the player can show the
original size and retry once playback is stable and the Mac has spare
capacity. **Efficient Duo** can use a smaller input to save processing time.
Check the actual size and frame rate in the workbench.

For compatible local movies, Apple low latency and ODF-VFI can hold an
original frame at a hard cut to avoid blending two shots. Apple low latency
also checks slow pans and the edges of burned-in subtitles when refining
intermediate frames. If only a small part of the picture moves, it can
process that region at the original resolution and copy the unchanged surroundings. Under sustained load, 2× frame generation may skip
a midpoint to keep the next original on time. Actual output can fall below
the target.

## Build from source

Use an Apple silicon Mac with Xcode and the macOS 26.4 SDK or later, Python 3,
and these build tools:

```sh
brew install xcodegen meson ninja cmake pkg-config
git clone https://github.com/Jun-Rex/OpenDuckFrame.git
cd OpenDuckFrame
./Apps/Mac/Scripts/build.sh Debug
open .build/Build/Products/Debug/OpenDuckFrame.app
```

For an optimized local build:

```sh
./Apps/Mac/Scripts/build.sh Release
```

The build fetches pinned dependencies, generates the Xcode project, bundles runtime
libraries and verifies the application. Debug output stays under `.build/`; Release
also publishes a local `OpenDuckFrame.app` at the repository root. Local builds use
ad-hoc signing. Developer ID signing, notarization and App Store packaging have
their own [release workflow](RELEASING.md).

RifeMetal is prepared from a pinned source archive with the local stream IO
patch before project generation. See [the runtime recipe](ThirdParty/rife-metal/README.md)
for provenance, licenses and the generated package boundary.

Edit [`Apps/Mac/project.yml`](Apps/Mac/project.yml), not the generated Xcode project.
Optional experimental runtimes are not built by default; see [the feature guide](docs/features.md#optional-runtimes).

## Repository

```text
Apps/Mac/          Native UI, live capture, resources, Quick Look and build definition
Modules/           Media playback, video enhancement and subtitle source
Platform/macOS/    Mac rendering and audio implementations
Scripts/           Build, verification, localization and release tools
ThirdParty/        Dependency lock, selected source and license notices
Design/            App icon source and deterministic exports
Website/           Earlier static page and README images; openduckframe.cn is maintained separately
docs/              Getting started, features and project documentation
```

These are source boundaries, not independently released packages. See
[REPOSITORY_LAYOUT.md](REPOSITORY_LAYOUT.md) for compilation and ownership details.
Generated projects, apps, dependency builds, private keys, local logs and test media stay outside Git.

## Community and contributing

In community builds with reporting enabled (0.14.0+), choose **Report Quality…**
in the workbench if frame generation for a window or display looks unchanged,
stutters or introduces artifacts. Choose a symptom and review the summary before
sending. If you confirm while enhancement is running, you can cancel the queued
report before it sends. You can leave usage statistics off.

Use [Issues](https://github.com/Jun-Rex/OpenDuckFrame/issues) for bugs and
feature requests, and [Discussions](https://github.com/Jun-Rex/OpenDuckFrame/discussions)
for questions and setup sharing. Include app and macOS versions, Mac model, source
resolution, engine and observed output rate. Review logs and screenshots for private content before sharing.

[CONTRIBUTING.md](CONTRIBUTING.md) covers development and checks;
[SECURITY.md](SECURITY.md) explains private vulnerability reporting.
See [CHANGELOG.md](CHANGELOG.md) for changes.

## Author

OpenDuckFrame is made by Rex. See more at [rex.openduckframe.cn](https://rex.openduckframe.cn/en/), including
agent Skills that install into Claude Code, Codex and other AI tools with one command,
and an AI model fingerprint detector.

## License and acknowledgments

The source code is public under the [PolyForm Noncommercial License 1.0.0](LICENSE).

- **Free without asking.** Read, change and share the code for noncommercial purposes,
  such as personal projects, study and research. The license also covers schools,
  charities and public institutions.
- **Free for everyone.** Run the official app from [openduckframe.cn](https://openduckframe.cn/en/)
  in your own work, paid or unpaid, and publish the videos you make with it.
- **Needs written permission first.** Any other commercial use, such as building a product
  or service on the code or the app, or selling, bundling or hosting it. Ask through the
  [contact form](https://openduckframe.cn/feedback/?lang=en) and leave an email address.

Releases up to 0.8.2 were published under the MIT license and stay available on
those terms. OpenDuckFrame builds on [Khua Player](https://github.com/nake13/khuaplayer);
its MIT notice is preserved in [OpenDuckFrame-MIT.txt](Apps/Mac/Resources/Notices/OpenDuckFrame-MIT.txt).
FFmpeg, RIFE, model weights and other dependencies retain their own licenses;
see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
See [TRADEMARK.md](TRADEMARK.md) for the project name and icon.
