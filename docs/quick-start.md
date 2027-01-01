# Quick start

## Choose what to enhance

Open **File → Quality Workbench** (⇧⌘E). Choose a source on the left or,
in a narrow window, at the top. To replay the three tips, choose
**Help → Getting Started**.

- **Web video, games and streaming apps.** Select **Window**. Click **Allow Access…**
  if shown. Press ⌘F to search by app or window title. If only one match remains,
  Return selects it. You can also expand an app in the list to pick its window.
- **Local movies.** Drop one video onto the workbench or use **Video File → Choose File**.
  The movie plays in a separate window. Drag the timeline to check the elapsed
  and remaining time, then release to jump to that point. You can also pause,
  skip five seconds in either direction or click **Show Player**.
  For a movie already open in the player, click **Motion+** below the picture, or choose
  **Playback → Motion Boost → Quality Workbench…** for more settings.
- **Save an enhanced copy.** Open the **Input** page and choose **Export Enhanced Video**.
  Export has its own settings. It uses Apple frame-rate conversion to add
  frames and ArtCNN to enlarge pictures when you choose those effects.
  See [Exporting an enhanced copy](features.md#exporting-an-enhanced-copy).
- **Entire display.** Select **Display → Choose Display**.
- **Part of a window or display.** After choosing it, click **Select Area** and drag over
  the part to enhance. **Whole Picture** undoes this.

A capture card can be used through a preview window in an application such as
OBS; OpenDuckFrame does not expose a separate capture-card input.

For window and display capture, grant Screen Recording access in **System
Settings → Privacy & Security** when macOS prompts. The precise setting name
varies by macOS version. If the window list is blocked, click **Open System
Settings**, allow OpenDuckFrame to record the screen and return to the workbench.
Reopen the app if macOS asks. If the list is still blocked, click **Check Again**
or expand **Already allowed access?** for help. Video files need no capture permission.
From 0.8.2, community updates keep the same signing certificate, so capture and
Accessibility permission carry over. When updating from 0.8.1 or earlier, macOS
may ask once more for any of them the app uses.

## Check for updates

In the community build, click the download arrow next to the workbench
settings gear, or choose **OpenDuckFrame → Check for Updates…**. A red dot
and **Update** mean the app found a newer version. Open **Settings** for
the installed version, the latest known version and the time of the last
check. If a check fails, the last verified version stays visible.

Automatic checks are on by default. The app checks shortly after launch
unless it checked in the last 15 minutes. While running, it normally checks
every four hours. During playback or enhancement, the toolbar can show an
update while the automatic prompt waits for the app to be active and idle.
Turn off automatic checks in Settings or the app menu to check manually.
Your automatic download preference is separate.

## Start with a simple setup

On a fresh installation or when resetting the default preset, frame generation
uses Apple low latency matched to the display when macOS 26+ and the runtime support it.
A 24 FPS movie can then target 60 FPS, or 120 on a 120 Hz display and a
[high-tier Mac](features.md#performance-tiers). Where 60 is too much for the Mac, a movie file
can run at 48. Other supported devices use ODF-VFI, fast quality and X2. Window output follows the
source, and scaling is off. **Performance** shows the tier
this Mac was given and lets you choose another.
Continuous caching is always on. Profiles saved with RIFE 4.25 use ODF-VFI.

1. Open the profile menu next to **Enhancement**. Try **Film** for a movie
   or choose **Default**. Film starts at this Mac's
   [tier](features.md#performance-tiers) with scaling off. Switching profiles
   keeps your selected source and restores the saved settings for that profile.
   To save your own setup, open the adjacent ellipsis menu and choose
   **New Config…**. The same menu lets you rename or delete a profile.
2. Choose a frame rate. **Match display** suits most video. Apple low latency also offers
   2× for files, 2× or 4× for live video, and 2×, 3× or 4× for games.
   For a fixed FPS target, expand **Engine & quality**, choose ODF-VFI
   or Apple frame-rate conversion, then select **FPS**. A file's fixed target
   can be at most five times its source rate.
3. While OpenDuckFrame runs in the background, press **⌃⇧A** in the video
   window to start frame generation without a countdown. Press again to cancel
   or stop. After a few seconds a note over the picture tells you the measured
   result, such as 24 to 60 FPS, or why nothing was added. Leaving the window
   stops the work, and coming back to it continues by itself until you press the
   shortcut again. A browser tab change may
   keep the same window, so stop first. **Workbench → Window → Window shortcut** lets you
   change or disable the key. The separate stop shortcut still works.
   The duck in the menu bar offers the same action for the front window.
   To keep the shortcut ready, turn on **Settings → Open at login**. The app then
   waits in the menu bar. You can also hide the Dock icon while no window is open.
   For manual selection, click **Enhance Selected Window** at the bottom. You can also
   click **Delayed Enhancement** and bring the desired window to the front
   before the countdown ends. The delay defaults to 3 seconds.
   You can set 1 to 20 seconds in **Settings**. For a display or file, click
   **Start Enhancement**. In the workbench, Esc cancels the countdown.
4. Turn on **Show FPS** to check the output, and for windows and displays the delay and
   missed pictures. With a 24 FPS movie at 2×,
   48 FPS is the target. A dash means no measurement is available.
   Turn on **Compare side by side** to see the original left of a line you can drag.
   With enough display timing samples, the workbench shows how long
   the gaps between frames were. A long gap can explain a visible pause
   even if the average FPS looks good.
5. Click **Apply Changes** after adjusting a running enhancement. With a source
   selected, ⌘Return starts or applies changes without a countdown.
   **Stop Enhancement** stays at the bottom as you scroll through settings.
   Click it to return to the original picture.

With Apple low latency, **Content** says what the window shows. **Video** is the
default for web video. With **Match display**, a 60 FPS video on a 60 Hz display
plays without extra frames once the app recognizes its rate. At other playback
speeds, the app can use capture timestamps when the movie rate is unknown.
Check the bottom of the workbench to see whether
frame generation and upscaling are active.
At 2×, and at 4× without upscaling, buffering can decrease once processing settles. Audio stays in the source app. If the picture
falls behind the sound, choose **Other**.

Local videos use the file's own timestamps. For Apple low latency, start with
**Playback priority → Balanced**. If a 25 FPS movie matched to a 60 Hz screen stays
at its original size despite upscaling, try **Favor detail**. This targets
50 FPS to leave more time for upscaling. **Favor smoothness** lets the
player reduce interpolation detail under load. See [Local movies](features.md#local-movies).

### Set up a game

Before capture, click **Test this Mac** to try synthetic 1080p pictures
without recording your screen. **Use suggestion** fills in the controls.
You can review them before starting enhancement.

On a supported Mac running macOS 26 or later, select a window or display
and choose **Apple low latency**. Start with **Content → Game** for ordinary
interpolation. Try the following settings if you want prediction.

1. Choose **Content → Game prediction (Beta)**. Turn off **Scale** or
   use a spatial scaler with automatic output size.
2. For quick reactions, start with **Game output → Fixed multiplier** and **2×**.
   To fill more refreshes, choose **Match display**. A 40 FPS game can then
   target 120 FPS on a 120 Hz screen. To leave more headroom, choose
   **Custom limit…** and enter a whole number from 30 to 240 FPS.
   For example, try 48 FPS for a 24 FPS source. You can also fix the rate at 3× or 4×.
3. Set **Prediction target** to 0% for interpolation or 100% to attempt
   prediction for the first added frame of each pair at 2×, 3× or 4×. Other
   added frames use interpolation. Tick **Auto** to let the app reduce prediction
   below your chosen limit during turns. If already running, click **Apply Changes**.
4. Watch the counts for the last two seconds in the status line. If fast
   turns distort edges, lower the target. To try another motion search, open
   **Engine & quality** and enable **Core ML search (Beta)**.

For a selected game window, enable **Mouse turn assist** to learn turn
speed or **Measure click delay** to time the next displayed original.
Let the picture settle and click once to try **Click → visual change**.
An unrelated change can trigger this estimate. Both options start off
and sample only while the game is in front. Press **⌃⌥⌘G** in the game for
[quick controls](features.md#game-prediction-and-mouse-controls).

### Change the live picture

For a whole window, choose **Window output → Fullscreen viewer**, then a
connected display. Input pauses until you press Esc. For pointer control,
first turn off comparison and read the [mouse mapping requirements](features.md#input-and-output).
During mapping, use the menu bar instead of the floating controls.

For a window or display, open **Picture effects**. Adjust **Sharpness** or
combine **CRT**, **Scanlines** and **Grid**. **SDR to HDR** expands SDR
highlights when the display has brightness headroom. These controls also
work with frame generation and scaling off.

### Adjust detail under load

For video in a window or on a display, choose **Apple low latency**,
**Content → Video** and **Interpolation detail → Automatic**. The player
keeps the largest size the engine accepts, even with upscaling enabled.
If your Mac falls behind with **Match display**, a 24 FPS movie can drop
from a target of 60 FPS to 48 FPS and return to 60 when playback stabilizes.
You can also limit interpolation to 720p yourself. Games can reduce
interpolation detail under load.

If you saved a local movie profile with Apple low latency, the player can
start loading its system model after the first frame. This also works with
MetalFX or with scaling off. Low Power Mode skips the warmup.

For local movies, **GPU-assisted** means Apple low latency and Metal
are working together on intermediate frames. A group can contain two to
four pictures, depending on the source and display. A large movie may use
a smaller picture to estimate motion. The player keeps both originals
at full size. Check **Output** to see the measured frame rate. The coverage percentage applies to the current
rate, including when the player has reduced it under load.

## Use frame generation and upscaling together

For a 1080p or higher-resolution movie, play the same scene first with
**Film** and then with enhancement stopped. Compare fine details such as
subtitles at the same window size. If you also want to upscale, open the
menu next to **Enhancement** and try one of these profiles.

- **Frames + Upscale** starts with **MetalFX Spatial** where supported for
  local files, windows and displays. It enlarges the full picture. Apple
  low latency matches video to the display. Macs without Apple low latency
  use ODF-VFI fast at 2×. For visible noise, try **Denoising → Low** and
  compare at the same size. Leave it off to preserve film grain.
- **Efficient Duo** limits Apple real-time super resolution to 480p input and
  picks the smallest supported enlargement. On windows and displays it also
  limits Apple low-latency interpolation to a 720p processing budget.

Apple real-time super resolution requires macOS 26 or later and a compatible
Mac. If MetalFX is unavailable, **Frames + Upscale** on a window or display
starts with **Apple real-time SR** and 2× frame generation. Manually saved
choices take priority. With Apple low latency and automatic detail, use
[automatic SR input](features.md#live-video-input) or **Source size**
to keep the capture resolution. If scaling stops, frame generation can continue.
Check the status line for the active scaler.

**Apple video SR** is a separate option. Turn off frame generation
to use it on a window or display. When the Mac can't keep up with it at an
automatic output size, the real-time one takes over.

For a local movie, open **Scale → Technology** to compare **Lanczos** and
**MetalFX Spatial** where supported. Start with automatic output size.
For a final look at thin colored lines in an SDR movie, turn off
**Compare side by side**. This lets MetalFX use its direct RGB display path
when available.

To try spatial scaling directly on a window or display, open **Scale → Technology**.
Compare **MetalFX Spatial** (where supported), **Lanczos**, **Bilinear**,
**Catmull-Rom**, **Edge-adaptive** and **AMD FSR 1** at the same window size.
FSR 1 already sharpens the enlarged image. Start with **Sharpness** off.
For retro games,
try **Integer (pixel art)**. It keeps the original size if a full 2× enlargement
would exceed 3840 × 2160. See [scaling options](features.md#scaling-and-super-resolution).

**Efficient Duo** keeps the 480p cap and can produce a smaller, softer picture.
To lift it, set **Output size** to **Automatic (supported factor)**. For live
sources, you can also open **Engine & quality** and set **Interpolation detail**
to **Automatic**. If enhancement is running, click **Apply Changes**.
Manual output sizes follow their own sizing rules.

Automatically resizing the source window requires Accessibility access.
You can play a file fullscreen on a selected display.

Frame generation creates intermediate pictures; it does not change the source
application's simulation rate or recover detail that was never present.
Performance, latency and artifacts vary with motion, resolution and backend.

## If the picture or rate is unexpected

- **Missed originals** in a game. Output FPS includes generated pictures.
  Compare the same scene at a lower multiplier. Check whether the warning
  clears and whether **Original to screen** improves. If the workbench
  reports that upscaling has paused, leave your settings in place. The
  app will retry automatically.
- **Waiting for a keyframe.** Keep playing. The player uses the original
  frame rate until it can verify the video. If the wait lasts, you can
  drag the timeline back or restart the movie.
- **Absent capture:** check permission and source selection. Protected content
  may not be capturable.
- **Softer moving edges in a local movie.** Try **Playback priority → Balanced** or
  **Favor detail** with Apple low latency. If your Mac reports a size limit,
  Apple low latency may generate the intermediate frames at a smaller size and
  restore them to the original dimensions. Decoded frames retain their original
  resolution unless you enable scaling. See [Local movies](features.md#local-movies)
  for input requirements.
- **Enhancement didn't start.** The status line says why and what to try. Hover
  over it to read the engine's own message.
- **A brief hold at a cut.** For compatible movies, Apple low latency and ODF-VFI
  can keep an original frame to avoid blending two different shots.
- **Output below target.** Under sustained load, 2× frame generation can skip some
  intermediate frames to keep the movie moving. Try 2× with scaling off.
  A 60 Hz output display cannot present 120 distinct frames per second.
  During a game, **High load · Adding fewer frames** means the player
  has temporarily reduced interpolation. Your saved prediction target
  is unchanged.
- **Softness or motion artifacts:** compare at the same output size, then switch
  the scaling technology or disable one enhancement to identify the stage that
  changes the picture.
- **Unavailable engine:** check the [feature requirements](features.md). Some
  backends need newer macOS, a specific input size, or an optional runtime.
- **Resize / fullscreen problems:** reselect the source and report the source
  application, size and fullscreen mode if the problem persists.

## Report a problem

Use the [bug form](https://github.com/Jun-Rex/OpenDuckFrame/issues/new?template=bug_report.yml).
Include app and macOS versions, Mac model, source type and resolution, engine,
requested rate, actual output and reproduction steps. Inspect logs and screenshots
before sharing: window titles and media paths can be personal.

## Manage privacy

In community packages with reporting enabled, open **Settings → Privacy Settings**
to switch off **Share Usage Statistics** or **Prompt Me to Send Error Reports**.
Both controls start on. You can also change them in the first privacy notice.
No error report is sent until you choose **Send Report**. For the fields and
retention period see [Privacy](../PRIVACY.md).
