# Features and availability

OpenDuckFrame combines live enhancement and local playback. The app reports
runtime availability; an interface entry does not mean every Mac or input
supports that backend.

## Input and output

This guide follows the current source tree. An older installed version may have fewer features.

The workbench opens at 904 × 646 points unless it has a saved window size.
The left column lists sources. The right
column contains profiles, frame generation, scaling and picture effects. In a narrower window
these stack into a single column. Start and stop stay at the bottom.

Use **Input** to choose a source and **Library** to compare engine requirements.
**Settings** groups appearance and language together and lets you set the countdown.
For a local movie, the workbench shows a timeline once the player knows the
duration. Drag to preview the time and release to seek in the separate player window.

Window and display inputs use ScreenCaptureKit. Local files use the player's
decoding path. Live output follows the source by default. Local movies can
play fullscreen on a selected display. The FPS overlay reports observed output.

After selecting a **whole window** manually, use **Window output** to pick
a presentation mode. For either fullscreen option, select a connected display.

- **Follow window** keeps the enhanced picture over the original window.
- **Fullscreen viewer** fits the picture without stretching and pauses input.
  Press Esc to return to the window.
- **Fullscreen + mouse (Beta)** maps the pointer back to the original window.
  Turn off **Compare side by side** first. Enable Input Monitoring and
  Accessibility for OpenDuckFrame in System Settings and confirm that the
  displayed stop shortcut works. Press that shortcut (default **⌃⌥⌘S** on
  a US keyboard) to stop. Mapping applies only to this session. Quick starts
  and remembered apps still use **Follow window**.

**Select Area** on the workbench captures and enhances one part of a window or
display, such as the video on a web page. Drag over it; Esc cancels. The enhanced
picture covers only that area, and clicks still reach the app underneath. An area
needs at least 160×90 pixels. Choosing another source returns to the whole picture.

**Compare side by side** shows the original left of a line and the enhanced picture
right of it, at the same moment. Drag the line to move it. It works for windows,
displays and local movies, and costs a little extra processing.

**Remember** next to a chosen window starts enhancement by itself the next time that
app plays a video or runs a game in front, with the settings you were using. Switching
to another app stops automatic enhancement. Browsers and players, including IINA,
count as playing while they keep the display awake for a video. If that signal stops
for about three seconds, enhancement stops too. A brief interruption while seeking
won't restart enhancement after you stop it by hand. The menu bar lists the remembered
apps and lets you pause or forget them. Settings remembered for IINA carry over.

## Frame generation

New and reset default profiles use **Apple low latency** when the macOS 26+
runtime reports support, matched to the display within this Mac's
[performance tier](#performance-tiers). Other supported Macs retain **ODF-VFI fast X2**.
Existing saved engine choices and legacy RIFE profiles remain unchanged.
ODF-VFI runs with Metal on Apple silicon; resolution and quality affect throughput. It is a
four-stage structural reduction of Practical-RIFE 4.25: the retained stages
keep the upstream weights, no additional training is applied, and model
processing overhead is lower. It does not guarantee lossless quality for every
scene. Profiles saved with RIFE 4.25 open with ODF-VFI; `rife-v4.25` remains
the compatibility resource and profile ID, not a second selectable model.
`fast` is the checked quality tier; `balanced` and `hq` remain experimental.

The workbench shows the rates available for the selected input and engine.
For example, 2× targets 48 FPS on a 24 FPS movie. Processing time and the
display refresh rate may limit actual output. **Show FPS** displays a dash
when a measurement is unavailable. For ODF-VFI or Apple FRC, select **FPS**
to set a fixed rate. File playback limits fixed targets to 5× the source rate and 240 FPS.
Continuous caching is always on.

**Match display** targets a rate the display can show evenly: 24 and 30 FPS video
becomes 60 on a 60 Hz display, and up to 120 on a 120 Hz one. Every picture then stays
on screen equally long, which 48 FPS on a 60 Hz display can't do. If this Mac falls
behind, the target drops to the next even rate instead of losing single pictures. A movie
file with no even rate left, such as 24 FPS on a 60 Hz display, runs at 2× instead, or at
its own rate if that is still too much. The player retries after about ten seconds.
Repeated slowdowns extend the wait. When it steps back up through 2×,
a failed attempt at the full rate no longer delays the return to 2×. During slow playback, the app compares targets using the file's
own timeline. For example, a 24 FPS movie at quarter speed has six original pictures
per second of playback. The workbench shows the current target and the reason.

For windows and displays, set **Content** to **Video**. With Apple low latency
and automatic interpolation detail, a 24 FPS movie can step from a target of
120 to 60 to 48 FPS under load. The app tries one step up after ten seconds of
smooth motion with spare processing time. Heat, missed frames and still pictures
interrupt the count. Repeated overloads extend the wait. Choosing 2×, 4× or a
fixed rate turns off display matching.

Black bars that are part of a movie stay black in generated pictures. The app finds the bars
on its own. In files, windows and displays, generated pictures take the bars and any subtitles
in them from the nearest original. Apple's engines also leave the bars out of their
calculation, which gives a cleaner picture along the edge.

For windows and displays, **Show FPS** also shows the delay from capture to display,
the share of missed pictures and the likely reason: this Mac can't keep up, it is
running hot, or Low Power Mode is on.

When **Show FPS** is on, the workbench can also report the 95th percentile
and the longest interval between distinct displayed frames in the past two
seconds. A held image extends the next interval. The readout needs at least
12 intervals spanning half a second and recent timing reports from a visible
output. A warning takes priority in the same space.

For live Apple low latency with Apple real-time super resolution, a full
upscaling queue can drop a waiting intermediate frame to keep a newer
original. With Efficient Duo at 4×, a short burst can borrow one more
waiting slot if the measured processing time and thermal state allow it.
The byte limit stays the same.

The engine selector also offers Apple's system processors. Low latency targets
real-time enhancement; FRC is designed for quality-oriented video processing.
FRC can be used during playback here, but its throughput and added delay depend
on the device, dimensions and content. Neither choice guarantees the target FPS.
These options process playback and capture. To save a file, see
[Exporting an enhanced copy](#exporting-an-enhanced-copy).

| Engine | Workbench support |
|---|---|
| ODF-VFI | Default when Apple low latency is unavailable; target FPS or X2 / X3 / X4; fast / balanced / hq |
| Apple low latency | macOS 26+ with runtime support. Match display or choose a multiplier. Files offer 2×, live video offers 2× or 4×, and games offer 2×, 3× or 4×. Games can also adapt up to 4×. |
| Apple FRC | macOS 15.4+ and runtime support; live target FPS or X2 / X3 / X4, standard / quality; local files standard only, fixed FPS up to 5× source rate |

Saved and named profiles retain the selected engine. Changing to low latency
follows this Mac's performance tier or keeps a compatible manual multiplier.
Changing to file input restricts low latency to Match display or 2× and FRC to standard.
Unsupported hardware or input is reported
when preparing the engine; the previous committed plan is retained on failure.
For live Apple low latency, inference fits the runtime dimension/pixel limits on
macOS 27+ (a 720p pixel budget on macOS 26). A session can start at a size its
inference then rejects, as 16:10 displays did on macOS 27.2, so preparation runs one
real inference per candidate: the fitted size, then the largest size of the same
aspect whose 32-pixel-aligned area fits the pixel limit, then the 720p budget. Each
check waits at most one second; a timeout fails preparation instead of trying the
next size.

Without upscaling, generated pictures return to the capture dimensions.
Where the formats and sizes match, Apple low latency and Apple real-time
super resolution can share a reduced input. This avoids converting or
resizing the same picture twice. Compatible NV12 frames can pass directly
between stages. The original timestamps still determine playback timing.
Using fewer input pixels can soften detail.

For live generated frames with matching dimensions, the app can restore
unchanged 16×16 regions from the source. In moving regions it also looks for
stable high-contrast strokes, such as white subtitles with a black outline.
Motion behind the letters can still affect their edges. A later scaling step can still affect static text
and edges. The Fast X2 window optimization path uses its own processing.

Apple low latency uses an adaptive buffer for enhanced windows and displays.
With **Content** set to **Other**, it requests a starting allowance of 80 ms,
subject to time and memory limits. **Game** has no such floor: the buffer follows
the measured time from capture to a finished picture. On a Mac that can't keep up,
the app can reduce the detail of generated frames unless the picture is enlarged.
If reducing detail is unavailable or insufficient, a game running at 3× or 4× can
drop to 2×. With fixed 4×, prediction on and **Auto** off, the workbench
can show **High load · Adding fewer frames** before that drop. When
a prediction is unavailable, the app can keep just the midpoint. When
scaling has used up the time budget, even at 100% prediction the app can
keep the predicted first frame and interpolate just the last one. Original
frames stay eligible for display. After 30 consecutive seconds of smooth
motion with spare processing time, the app tries the higher rate again.
Your saved choice stays the same.
If 2× also falls behind, the app can wait up to 120 ms. If most generated pictures
are still too late, it plays only the original frames without added delay and tries again
after a minute. Repeated failures can extend the break to 16 minutes.

If the display keeps missing originals across two timed samples, the
app can pause full-input MetalFX or FSR 1 and use the captured resolution.
Frame generation can continue. The workbench reports the pause. The app
first retries upscaling about 30 seconds after the last sustained shortfall.
If the same loss returns right away, the wait grows to a minute, then two.
An original-only break can postpone the retry further.
The app tracks how long frames take to process, how many are waiting and
the Mac's thermal state. A burst of slow frames can add a little delay. The buffer decreases
gradually after work settles. This affects newly arriving frames and leaves
already scheduled presentation times in place.

### Game prediction and mouse controls

Before capture, choose a window or display input and click **Test this Mac**.
The test uses synthetic 1080p pictures and needs no screen recording. It
compares the median and 95th percentile of local processing times for the
available combinations of prediction, interpolation and scaling. These
times exclude capture and display. **Use suggestion** fills in the settings
for you to review before starting.

Choose **Apple low latency**, then **Game** or **Game prediction (Beta)**
under **Content**. Choose **Game output → Fixed multiplier** to set the
**Frame rate** to 2×, 3× or 4×. For a fixed 3× or 4×, turn **Scale** off
or select a [spatial scaler](#scaling-and-super-resolution) with automatic
output size.

Choosing **Match display** or a frame-rate ceiling switches from a fixed
multiplier to adaptive output. These choices follow the game's input rate,
up to 4× and within the display refresh rate. For example, on a 120 Hz screen
with **Match display**, these are the intended rates when processing keeps up.

| Incoming FPS | Target | Added pictures |
|---|---|---|
| 30 | 120 FPS (4×) | One predicted or interpolated frame, then two interpolated frames |
| 40 | 120 FPS (3×) | One predicted or interpolated frame, then one interpolated frame |
| 60 | 120 FPS (2×) | One predicted or interpolated frame per pair |
| 90 | 120 FPS | Interpolation fills the remaining 30 slots per second |
| 120 | 120 FPS | Originals only |

**Game output → Custom limit…** accepts whole numbers from 30 to 240 FPS.
Choose **Set Limit** to save the value in this profile. To edit it again,
select the current custom limit in the menu. The target follows the lower
of the saved limit and the display refresh rate. An incoming game frame
can still appear above the limit. Near the original rate or a whole
multiple, the app can stay at that steady cadence. Lower input rates
may fall short of the target even at 4×. Higher multipliers can add
delay. For quick reactions, try fixed 2×. Performance limits can temporarily
reduce the multiplier or leave the original frames on screen.

**Game prediction (Beta)** can draw the first added frame before the next
capture arrives. It estimates motion from the two latest captures. At 2× it
looks half a frame ahead, at 3× a third and at 4× a quarter. Interpolation
fills the remaining slots after the next capture. At other ratios, such
as 90 to 120 FPS, all added frames use interpolation. For prediction, keep
scaling off or use a spatial scaler with automatic output size.

**Prediction target** applies to the first added frame of each eligible
pair. At 0% all added frames use interpolation. At 100% and 4×, the app
tries to predict one of the three added frames in every pair. With **Auto**
on, the slider sets a ceiling. A sudden change of direction, uncertain
motion or high processing cost can lower the share. The app can skip a forecast and return to predicting more often as
motion settles. If a new capture reveals a camera reversal, the app can
replace a queued prediction with interpolation. It checks several regions
when near and distant objects move at different speeds. It never waits
for the next capture to do this. The status line counts predictions and interpolated frames
that reached the screen in the last two seconds.

During fast camera pans, the predictor looks farther for matching scenery
and tries to keep stationary crosshairs and counters in place. This works
automatically. When both captures confirm a uniform pan, interpolation can
reuse the moving texture and keep fixed details in place. If the foreground
moves independently, the app can interpolate that region separately. Fast
turns, changing digits, translucent overlays and newly revealed edges can
still distort.

For 3× and 4×, the app times two ways to process eligible game captures.
It can combine an Apple midpoint with motion measured from both
full-size originals on the GPU. At 3× this can place the two interpolated
pictures one third and two thirds of the way through an interval.
Adaptive output can also use the exact display position between captures,
for example when filling 50 FPS from a 30 FPS game.
At 4× in enhanced view, if waiting for the full group would miss the
first slot, Metal can interpolate that first picture directly from both
captures while Apple calculates the midpoint. This works with prediction
off and leaves the original frames at capture size.
If this path runs too slowly in preparation or fails during playback,
Apple low latency can generate the group directly at supported positions.
The display schedule and the saved multiplier stay the same.

**Engine & quality → Core ML search (Beta)** is off by default. On a supported
Mac it can run the initial motion search through Core ML when its compute
plan prefers the Neural Engine. Metal handles refinement and drawing.
Unsupported inputs stay on Metal. If the search repeatedly takes too long,
the app uses Metal and retries later. Compare both settings on your Mac.

During game enhancement, press **⌃⌥⌘G** (US layout) with the game in front to
adjust prediction, toggle FPS or picture effects, or stop. Finish pending
workbench edits first. The panel closes after 12 seconds of inactivity.
Change the shortcut in **Settings → Game controls**. While fullscreen
mouse mapping is active, the panel stays closed. Use the menu bar for FPS,
effects or stopping.

Select the game window to use the following switches. Both start off. Enable
either independently. Each samples only while the selected game app is in
front. These options are unavailable for an entire display or a video file.

- **Mouse turn assist** compares relative mouse movement with visible camera
  motion. It learns sensitivity in memory for the selected game and can
  suppress an incorrect forecast when the mouse stops or changes direction.
  Repeated movement without matching camera motion, as in a menu, pauses
  assistance. Prediction must be active with a target above 0%.
- **Measure click delay** works in **Game** and **Game prediction (Beta)**,
  including at 0%. After each mouse button press, the app looks for the
  first original frame it receives that reaches the screen. The timer
  starts on button down and ends when that frame appears. The frame may
  already have been in transit when you clicked. Predicted frames,
  interpolated frames and redraws are excluded. A sample expires if the
  frame arrives more than 250 ms or appears more than 500 ms after the click.

**Click to next frame** reports the median over the last five seconds.
The next frame can still show the old picture. **No recent click** means
no valid sample is available. **Inactive** means sampling is unavailable,
for example when the game is in the background.

For **Click → visual change**, let the picture settle and click once.
The app looks for a clear change in a small grid of brightness samples.
It times the display of the first changed original whose source timestamp
falls within 250 ms after the click. The frame must reach the screen
within 500 ms. The readout gives the five-second median and sample count,
plus the 95th percentile with at least 20 samples. Continuous motion,
rapid clicks, a very small change or missing timing data can leave this
readout blank. A change may be unrelated to the click, so neither reading
establishes the game's actual response time.

In games, **Original to screen** measures the time from receipt of an
original capture to its actual presentation, including queueing. The FPS
overlay shows the median of the last five seconds. With at least 20 samples
the workbench also shows P95. Predictions, interpolated frames and repeated
pictures are excluded. The timer starts after the game draws the picture,
so it cannot measure the game's own input delay. Mouse sampling is optional.
If the recent loss rate is low but one interval takes at least 100 ms and
three times the recent 95th percentile, the live overlay shows **Longest gap**
in place of **Smooth**.

At an integer game multiplier that fits the display, **Missed originals**
means the screen has repeatedly shown fewer original pictures than the
app received. This can happen even with a high output FPS because that
number also includes generated pictures. Compare the same scene at a
lower multiplier. If upscaling is on, try turning it off separately.

The workbench also reports the median processing time of intermediate
pictures displayed in the last five seconds. Turn on **Measure click delay**
to see this value in the FPS overlay too. This includes preparing and
scaling each added picture. When MetalFX or FSR 1 scales during the final
draw, the estimate includes GPU time for that pass. Original frames and
time spent waiting for the display are excluded. Frames without the required
timings do not contribute to the median.

### Video timing

New and reset Apple low-latency profiles use **Content → Video** for window
and display capture. Saved settings are preserved. The detector compares changes in
several regions of the picture to estimate 24, 25 or 30 FPS. These are
approximate rates. For example, 23.976 and 29.97 FPS video fall into the
24 and 30 FPS groups. The option requests a 60 FPS capture ceiling and
preserves the saved capture limit for the other choices.

With **Match display**, steady motion near 48, 50 or 60 FPS also helps the app
estimate a target. Moving overlays in the window can affect that estimate.
The app keeps the capture timestamps and uses the original pictures if doubling
would exceed the display or performance tier limit. For example, 60 FPS video
needs no extra frames on a 60 Hz display. With upscaling off, the high tier can
target 120 FPS on a 120 Hz display.

If the rate is unknown, **Match display** can keep using capture timestamps and
show a multiplier. This can happen at a different playback speed, for example
when a 24 FPS video plays at 0.75× and shows 18 pictures per second.
With a manual multiplier, the global window shortcut can use capture timestamps
for up to 4.2 seconds or until the first lock. Other manual starts show source
pictures until detection locks. Once locked, the
processor selects the latest full capture for each video interval, or the only one
while nothing but the video changes, and
schedules intermediate frames at uniform phases. It keeps tracking when
the picture changes so timing can follow small shifts in the video.
When only parts of the picture are moving, the detector looks for repeated
changes in at least two regions. When a paused video resumes, the detector
checks the new pictures against the previous rate. It can keep that rate
when the timing still matches, or release it if a faster video takes over.
When capture slows toward 30 Hz, a 24 or 25 FPS movie can appear to run at
30 FPS. The detector checks the timing of changes across multiple regions
to reduce false switches, including when page controls keep updating.
If animations obscure most of the video or the app keeps detecting the wrong rate, try
choosing **Other**. Changing the source, dimensions, enhancement plan or
cadence can reset detection.

When generating several pictures per pair is too slow, the app can test
a full-size Apple midpoint with a Metal motion estimate. The check includes
input conversion and any output conversion. This option applies to video
with **Match display** and either spatial scaling or scaling off. Game
prediction has its own timing controls.

### Performance tiers

For windows and displays with Apple low latency, **Performance** sorts this Mac
into one of three tiers from its GPU and memory. Automatic uses the detected
tier. You can also pick one.

| Tier | Typical Macs | What it does |
|---|---|---|
| Low | MacBook Air and other Macs with a base M1 to M4 | Up to 60 FPS. When scaling is on, the number of extra frames can depend on the input and output sizes. |
| Medium | Base M5 and M6, most Pro chips, M1 Max | Up to 60 FPS at the largest size the system accepts |
| High | M2 Max and later Max chips, 20-core M5 Pro, every Ultra; at least 24 GB of memory | Up to 120 FPS on a 120 Hz display with scaling off, otherwise 60 |

For 24, 25 and 30 FPS video, **Match display** uses 2× or, on the high tier,
4× where no even rate fits. Choosing a rate yourself changes the control
to **Custom** and keeps that choice. The rate follows the display showing the picture.

On all three tiers, **Interpolation detail → Automatic** for video keeps
the largest processing size Apple low latency accepts. The
engine's dimension and pixel limits still apply. Enabling scaling or running
short on processing time leaves that size intact. **Match display** can
lower the target rate. You can choose the 720p processing limit yourself.
Games can reduce detail when busy. For [local movies](#local-movies),
only **Favor smoothness** allows this reduction under load.

Detection initially requests a 140 ms buffer within the 160 ms time cap and
the existing byte limit. At 2× in the enhanced view, and at 4× without
upscaling, the app can reduce that buffer to as little as 60 ms based on recent
processing times. At 2× this includes Apple real-time super resolution.
The buffer changes independently of the interpolation size.

A pending capture adds up to half a source-frame
interval of lookahead. After two seconds in which only the video changes, each
picture is used as soon as it arrives. When the enhanced window has been covered
for a second, the app stops generating frames until it is visible again. End-to-end latency also depends on processing and
presentation. Audio stays in the source app, so the picture may lag behind
the sound. File playback uses the file's own timestamps.

In the player, click **Motion+** next to the playback speed to double the frame rate of
the current video, and click it again to stop. It uses the choices last made in the
workbench. **Playback → Motion Boost → Quality Workbench…** opens the workbench for that
video, where you can choose the engine and start enhancement.
RIFE 4.26 and DistilDRBA remain hidden experimental backends.

On M3 MacBook Air (Mac15,12 and Mac15,13), live **window** capture with
ODF-VFI, Fast, X2 and scaling disabled automatically selects the optimized
pipeline. This uses fused conversion, texture reuse,
adaptive lower-resolution inference for generated pictures, and source-aware
presentation timing. Original pictures retain their capture resolution.
The supported envelope is SDR 420v BT.709, a 60 Hz display, and capture buffers
up to 2648×1668 pixels (1324×834 points at 2× scale). Unsupported inputs in this
path use original-picture passthrough and report a reason in the status area.
The active GPU keepalive work can affect power use. Performance measurements
from this device and envelope do not establish a target rate on every input.

For live target-FPS mode, original pictures fill nearby output slots and
only the remaining slots need model inference. Interpolation phases follow the
source timestamps rather than a rounded integer multiplier. Jobs that cannot
finish within their output budget are skipped; original-picture fallbacks keep
playback moving, and repeated pictures do not count as new motion in the FPS
overlay. Actual presentation remains limited by the Mac and display.

### Exporting an enhanced copy

**Export Enhanced Video** is on the **Input** page and in the **File** menu. It reads
every frame of an MP4, MOV, M4V, MKV or WebM and writes a new file, so nothing is skipped
to keep up with playback. Choose or drop several videos to give them the same settings.

Export uses its own settings. Changing the frame generator or scaler for
playback leaves the exported file unchanged. When you enable both effects,
the app adds frames at the source size, then enlarges the pictures.

- **Size.** Keep the original size or fit the picture inside 2560×1440 or
  3840×2160. Portrait movies fit the same box upright: 1080×1920 becomes 2160×3840 at 4K.
  The bundled ArtCNN C4F32 model enlarges each frame. The result is checked
  against the original, so texture and tone stay true to it. The source can be at
  most 1920×1080, or 1080×1920 in portrait.
- **Frame rate.** Keep it, double it, or choose 60 or 120 FPS. Apple frame-rate
  conversion (Normal) generates the intermediate pictures. The app sharpens
  those pictures slightly. In regular video, two identical inputs keep the
  original picture at the requested times, without interpolation or sharpening
  for that pair. At a cut it repeats a neighbouring picture. Black bars that are part of the
  movie stay out of the calculation: only the picture between them gets new frames, and the
  bars, with any subtitles in them, come from the nearest original.
  For 60 or 120 FPS exports, the app fills long gaps between source frames
  by repeating the last picture at the selected rate.
- **Speed.** 2× or 4× slow motion with new pictures in between. It is saved without sound
  or subtitles.
- **Content.** Choose **Animation** for cartoons and anime. A drawing that stays for two
  or three pictures no longer moves and stops in turn: the pictures in between are spread
  over the whole time until the next drawing. The app checks for changes in both
  brightness and color. A drawing that rests longer stays still.
- **Clean up.** On macOS 26 or later, **Remove noise** compares each picture with its
  neighbours in the same scene before anything else. It suits night footage and heavy
  film grain; a clean movie doesn't need it. **Remove some noise, keep grain** works the same
  way but leaves about half of the grain, along with more of the texture of skin and cloth.
  **Remove compression blocks** suits small
  or old downloads with visible squares and smeared edges. A model trained for this app
  looks at three pictures at a time and corrects the middle one. It takes a little
  fine detail out of a movie that already looks clean, so leave it off there.
- **Sharpness.** Adds contrast to fine detail after everything else, in the same way as the
  Sharpness control for windows and displays. Each pixel stays within the range of its
  neighbours, so edges get no bright or dark outline.
- **Format.** HEVC writes a 10-bit MP4, in three sizes. An export is often larger than the
  original because it has more pictures, and because **best quality** leaves room so that
  saving again costs next to nothing. At 4K and 59.94 fps that is about 120 Mb/s, or 50 GB an
  hour. **About half the size** is hard to tell apart on most movies; heavy film grain gets
  a little softer. **Smallest** takes about 40 Mb/s there, within HEVC level 5.1, which most
  TVs play. Fast scenes can show a loss. An enlarged web movie takes about half of these rates.
  ProRes 422 HQ writes a large MOV for editing.
  At normal speed, the app keeps compatible sound tracks and can convert others,
  such as MP3, to AAC. Check the warning for tracks the chosen format can't keep.
  Supported text subtitles go into the movie. Styled ASS subtitles are also saved next to it,
  and picture subtitles only there. If a player could pick up the wrong subtitles,
  the movie and its new subtitles get a shared number,
  such as `Trip 2.mp4` and `Trip 2.en.ass`. Existing subtitles stay in place.
  Chapters are kept as well.

In builds with **Export load**, the default is **High · 100%**. Choose **Medium · 60%**
or **Low · 30%** to leave more time for other apps. The setting carries over when
you choose another video in the same window.

**Try 10 Seconds** starts with a sample from the middle of the video. Use **Choose Clip**
to jump to the beginning, middle or end. Drag the slider, type a start time such as
`1:23` or `1:02:03`, or use the arrows to adjust by one second. The end time updates
with the start. For a video shorter than ten seconds, **Try Clip** uses the whole video.

Drag the divider to compare the looping sample with the original. **Enlarge**
keeps playback running in the same window. Press Esc or choose **Back to Settings**
to return. **Save Clip** saves the enhanced video with its embedded tracks and no
comparison line. It copies the finished trial without encoding it again. Save it
before changing the range or closing the window. **Export Full Video** still
processes the entire video.

The trial runs at full load. The estimate shows the whole video's size and time
at full load. For a batch, the estimate applies to the video named in the trial. For example, when resizing a 4K and a 720p video
to 4K with no other changes, the app previews the 720p video.

Some HEVC files use the `hev1` tag. The exporter can read the video track
even when macOS cannot decode it directly. It prepares a short temporary
copy for the original side of the comparison. The source stays untouched.
Movies joined from multiple edits still depend on the system decoder.

Exports run one after another in the background, together with those added by the
[`odf` command](command-line.md#background-jobs). They go on after you quit the app.
When **Pause** is available for a local file, it keeps finished segments and lets
the next job run. Click **Resume** to rejoin the queue. **Stop** cancels the job.
After a restart or a power cut, opening the app continues eligible work from the last
finished part, usually less than a minute back. Manually paused jobs stay paused.
If a saved fingerprint detects a changed source, check the file before choosing
**Try Again**. Segments without a matching fingerprint cannot be reused. The app works more slowly after an
interruption and gives up if the Mac goes down again. An export needs about 2 GB of memory, up
to 4 GB for a 4K movie, and pauses while the Mac has run out of it. Until it is done, it takes
over twice the new file's size on disk. macOS needs free space on the startup disk when memory
runs short, so a long export that would leave less than 4 GB there doesn't start.

**HDR exports** keep HDR10 (PQ) or HLG in 10-bit HEVC and ProRes 422 HQ,
including the source's static mastering and light-level metadata when available.
HEVC exports also keep the scene by scene data of Dolby Vision 8.1, Dolby Vision 8.4 and
HDR10+. A new picture takes it from the nearest original. Dolby Vision profile 5 has
no HDR10 picture of its own, so its colors are converted and the copy becomes Dolby Vision 8.1.
ProRes and movies joined from several parts lose this data and stay HDR10 or HLG; the
window says so before the export. All cleanup options work on HDR too. See the [HDR checks](command-line.md#hdr).

Dolby Vision with two video layers (profile 7), Dolby Vision 5 joined from several parts, linear HDR, HDR that cannot be decoded at 10 bits,
interlaced video and protected video cannot be exported. A file appears under
its name only when it is complete.

Scripts and AI assistants can export without the app window. See
[Exporting from the command line](command-line.md).

### Local movies

When you turn on frame generation partway through a compatible H.264 or
HEVC movie, the VideoToolbox decoder can check recently read video data
without moving the playhead. This works with stable avc1 and hvc1 streams
and some hev1 streams that repeat the complete file configuration at the
keyframe. The player keeps references to at most 192 compressed packets
with a combined buffer limit of 2 MiB. It starts checking the scan type
when you enable frame generation. No decoded pictures are cached for this check.

A seek clears the history. If the history is incomplete or the format
changes, the player can wait for the next keyframe. It uses the original
frame rate until it confirms progressive video. Interlaced pictures remain
ineligible.

On compatible 8-bit NV12 material, Apple low latency and ODF-VFI check for
abrupt changes in picture structure and color. At a high-confidence cut,
the player holds an original picture through the gap between shots. This
reduces the risk of generating a frame that mixes two scenes. The detector
can miss cuts, especially in very dark or nearly uniform shots.

Apple low latency needs uncropped BT.709 SDR frames with even dimensions.
It accepts 8-bit NV12 and compatible 10-bit sources tagged with BT.709
primaries, transfer function and matrix. The motion model works at 8 bits.
For 10-bit input, the player can use the originals to restore finer
color steps. It checks the two corresponding source samples, including
whether their low bits agree across a moving edge. HDR and Dolby Vision
are outside this path.

It tries the original size first. On macOS 27 or later,
if the device explicitly rejects that size for exceeding an edge length or
pixel count limit, the app tests smaller sizes, starting with the largest
candidate that fits. The test includes generating a midpoint and converting
it back to the source dimensions and color range. Other preparation
errors can still prevent interpolation.

If a pair of originals needs several intermediate frames, the player times
the whole group, including conversion and detail restoration. Choose how
the player handles heavier scenes under **Playback priority**, just below
**Frame rate**.

A 24 FPS movie on a 60 Hz display usually needs two intermediate pictures
for each pair of originals. At 120 Hz it can need four. When generating
the whole group directly leaves too little time for decoding and display,
the player tests GPU assistance. Apple low latency generates one midpoint.
Metal uses that midpoint and both full-size originals to estimate motion
and render each picture at the source dimensions. Each pair starts fresh.
The player uses this path only if it fits the time budget and is faster than
direct generation.

The midpoint used for motion estimation can be as small as half the source
width and height if the Mac limits inference size. In a 3840 × 2160 movie,
for example, the model may run at 1920 × 1080. The original pictures retain
their full detail. Fine moving textures can still soften. Check the inference
size and compare the same scene with enhancement stopped.

For example, when the display needs a picture 40% of the way to the next
original, Metal can render at 40%. The closest time Apple low latency can
generate directly is 37.5%. The timestamp stays on the display grid in both
cases. If Metal cannot complete a group, Apple retries the original pair.

For decoded movies, the player can prepare the next midpoint while it
finishes the current group. It checks both originals and their timestamps
again before using the result. A seek, a cut or a new movie can break the
sequence. After a precise seek, the player starts a new schedule at the
destination and leaves the earlier keyframe preview out of interpolation.
During video-only playback, the clock can wait up to 250 ms for the renderer
to submit the first picture at the new position. This keeps the playhead
from advancing while that picture is still being prepared.

**GPU-assisted** in the workbench refers to the most recently processed
group. Coverage describes the current playback rate, which can be lower
than the requested rate. Check **Output** for measured FPS. The workbench
hides the coverage percentage when playback returns to the original rate.

| Playback priority | Local playback with Apple low latency |
|---|---|
| **Balanced** (default) | Use the matched rate and keep the supported interpolation size when processing slows. |
| **Favor detail** | Keep the supported interpolation size. If matching the display would exceed 2×, target 2× instead. |
| **Favor smoothness** | Keep the rate target. The player can estimate motion at a smaller size to meet it. Minor details can soften. |

For example, a 25 FPS file on a 60 Hz display can target 60 FPS with
**Balanced** or **Favor smoothness**. **Favor detail** targets 50 FPS,
leaving more time for each picture. A manual 2× stays at 2×. The Mac's
hardware size limits still apply to all three choices.

With **Balanced** or **Favor detail**, if the measured group takes longer
than one source frame, playback at a higher fixed rate can start at 2×.
The player normally tests the requested rate again after about ten
seconds. A smaller moving region can allow an earlier check. For example,
if 24 to 120 FPS is too demanding, the player can test 60 FPS while
continuing to show 48 FPS. When the rest of the picture is unchanged, the player can process just the region
containing all movement, with space around it, at the original pixel size.
If a layer simply shifts across a flat background, the player can use
the original pixels directly when both pictures agree exactly and
every intermediate position falls on whole pixels. **Favor smoothness**
can also use original pixels for verified translations, even if the motion
model is running at a smaller size.

If the full frame queue would exceed the memory limit, it stays
at or below 2× while that limit applies. Neither adjustment changes your
saved rate.

When a smaller size passes, only the generated frames need resizing back to
the original dimensions. Moving edges may look softer. The decoded originals
keep their resolution through interpolation. Scaling remains a separate step
with its own input limits and output settings. The 720p interpolation budget
in **Efficient Duo** applies only to windows and displays.

The engine adapts buffers when required by the session. It checks for consistent
camera motion and stable edges, such as outlined subtitles burned into the
image. It can restore details at seven positions between two frames,
in steps of one eighth. Where part of a caption is obscured or its
contrast reverses, the player keeps the model output for that area.
Fast motion, occlusion and subsequent upscaling can still soften detail.

During enhanced playback, the player smooths small variations in display
timing when choosing which frame to present. The media clock and timestamps
stay unchanged. For Apple low latency and ODF-VFI, the player uses recent
processing times and queued frames to decide how long to wait for a generated
picture. Under sustained load at 2×, it may hold the original and skip an
intermediate frame to keep the next original on time. If the renderer needs
to retry the same pending frame, it can reuse the existing upscaled result.

## Scaling and super resolution

For windows and displays, **Picture effects** lets you adjust **Sharpness**
and combine **CRT**, **Scanlines** and **Grid** while watching. You can
use effects alone or with frame generation and scaling. **SDR to HDR**
expands highlights in an SDR picture when the display has available
brightness headroom. The output stays SDR when headroom or support is
missing. This option does not enable live enhancement of HDR input.
Local playback and exported files use their own settings.

Scaling is off by default. Under **Scale → Technology**, windows and
displays offer seven spatial scalers. Each uses the full capture, with or
without frame generation.

| Technology | When to try it |
|---|---|
| MetalFX Spatial | Default where supported on a new or reset profile |
| Lanczos | Fine texture or outlines |
| Bilinear | A simpler, softer enlargement |
| Catmull-Rom | Smooth curves with less ringing around strong edges |
| Edge-adaptive | Slanted edges and line work |
| AMD FSR 1 | Game textures and HUD text. Turn extra sharpening off first. |
| Integer (pixel art) | A 2× grid with crisp pixel boundaries |

**AMD FSR 1** runs on Metal. It follows the edges in each captured picture
(EASU) and sharpens the result according to local contrast (RCAS).
It also scales generated pictures. It needs no motion data from the game.

Automatic sizing keeps the aspect ratio and limits output to 2× within
3840 × 2160. For example, a 2560 × 1440 window can grow to 3840 × 2160
at 1.5×. **Integer (pixel art)** keeps the original size when a full 2×
step won't fit. Frame generation can continue independently.

On the low tier, matching
the display while upscaling also budgets the input and output of a full
burst. If the extra frames would exceed that budget, the app keeps the
output size and doubles the frame rate. For example, a 24 FPS video in
that window targets 48 FPS. At the size limit, the picture keeps its
original resolution. For spatial scalers, **SR input size** stays hidden.

For a movie file, **Scale → Technology** also offers **Lanczos** and, on
supported Macs, **MetalFX Spatial**. Automatic sizing preserves the aspect
ratio and caps the enlargement at 2× within 3840 × 2160. For a custom
MetalFX size, keep the aspect ratio and choose even dimensions between
1× and 2× within the same limit. Compare fine textures and outlines at the
same output size. A file and a captured window can use different spatial
scalers in the same profile.

At the automatic size limit, a file keeps its original size. For example,
a 3840 × 2160 movie can still use frame generation. The scaler stays idle.

With **MetalFX Spatial**, **Denoising** filters the picture before enlargement.
It starts at **Off**. Try **Low** first on visible noise. **Medium** and
**Strong** can smooth more of the noise and some fine texture. Compare at
the same output size, especially around subtitles, hair and film grain.
The setting applies to each picture independently. The profile remembers
one level for files and another for windows and displays. If the app skips
enlargement, it skips this filter too.

For supported SDR files, turn off **Compare side by side** to judge small
colored details. In enhanced view, the player can send the RGB output of
MetalFX directly to the display shader. This avoids an extra conversion
that would share color samples between neighboring pixels. Split view
and fallback rendering use video buffers. The source file stays untouched.

Both file scalers can read and return uncropped 10-bit P010 frames with
complete BT.709 SDR color tags, in either full or video range. Each stage
has its own precision limits. For 10-bit intermediate frames, try **Apple
frame-rate conversion** with **Lanczos**. [Apple low latency](#local-movies) still uses 8-bit
pictures for motion estimation.

The workbench also offers [Animation upscaling](#animation) and, on supported
macOS 26+ devices, Apple real-time and Apple video super resolution. Apple
video SR may require a system model download. Turn off frame generation
to use it on a window or display. For files, Apple video SR processes each
picture independently.

Automatic output chooses a supported factor within the current 3840×2160 output
budget. For **SR input size**, 720p limits the input to 1280 × 720.
Apple video SR may reduce the input further to fit the supported factor and
a 3200 × 1800 live output box. Apple video SR can also reduce file input
when needed.
Reducing an input can lose detail. Check the result against the original.

For a custom output size, enter even dimensions from 2×2 to 3840×2160. A particular
upscaler can have stricter limits. If the workbench flags a saved size, correct the
width and height or select **Automatic** before starting a window or display.
For a file with frame generation enabled, playback can continue without the scaler.

If upscaling fails at startup or stops during playback, frame generation
can continue. Check the status line for the reason. Input and output sizes
that Apple real-time super resolution can't handle are dimmed in their menus.

Apple video SR needs tens of milliseconds for a picture even on the fastest Macs. With automatic
output the app times it first. If it can't follow the source, added frames included, Apple
real-time super resolution takes over, and the status line names the one at work.
For file playback, Apple video SR processes a complete, uncropped NV12
working frame with supported 601 or 709 color metadata.

### Frame generation with real-time super resolution

Both profiles use Apple low latency where available, otherwise ODF-VFI fast
at 2×. The frame rate and the enlargement factor are separate settings.
For example, a 24 FPS movie in a window on a 60 Hz display can target 60 FPS
while MetalFX enlarges the picture from 2560 × 1440 to 3840 × 2160.

| Initial setting | Frames + Upscale | Efficient Duo |
|---|---|---|
| Windows and displays | MetalFX Spatial where supported, using the full capture | Apple real-time SR, up to 480p input |
| Local file playback | MetalFX Spatial where supported, using the full frame | Apple real-time SR, up to 480p input |
| Automatic enlargement | Up to 2× for MetalFX, largest supported factor that fits for Apple real-time SR | Smallest supported factor that fits |
| Apple low-latency interpolation for windows and displays | Automatic detail | 720p processing budget |
| Apple low-latency interpolation for files | [Original size first](#local-movies) | [Original size first](#local-movies) |

**Frames + Upscale** pairs MetalFX with **Match display** when using
Apple low latency for video. Without MetalFX, the preset uses Apple
real-time SR with automatic input and starts at a fixed 2× frame rate
for windows and displays. Saved manual settings take priority.
For files you can also select [Apple real-time SR](#1080p-input) manually.

Apple real-time SR requires a supported Mac with macOS 26 or later. It rounds
input dimensions down to multiples of four. Output dimensions must be even
and fit within 3840 × 2160.

#### Live video input

For video in a window or on a display, select **Apple low latency** and
leave **Interpolation detail** on **Automatic**. For **Apple real-time SR**,
set the output size to automatic. Under **SR input size**, choose the
automatic option or **Source size**.
Both try the captured dimensions rounded down to multiples of four. For
example, a 1920 × 1080 capture stays at 1920 × 1080 going into the upscaler.
You can still choose a 480p, 720p or 1080p input limit to reduce the work.

The app can process two overlapping halves when one session can't handle
the full width. With **Content → Video**, automatic SR input and fixed 2×
frame generation, it can use **MetalFX Spatial** on the full capture if
Apple real-time SR is too slow. Choosing **Match display** or a manual
input size disables this automatic switch. If enlargement is unavailable,
frame generation can continue at the original size. Check the status line
for the active scaler and **Show FPS** for actual performance.

#### 1080p input

For local movies, automatic Apple real-time SR preserves the input size
across all three [playback priorities](#local-movies). It tests the full
source up to 1920 × 1080 alongside frame generation at the requested rate,
even for a 24 FPS movie matched to 60 FPS. If the Mac can't handle the
combination, the player can keep adding frames at the original size. A
900p movie, for example, keeps all 900 lines even when upscaling is skipped.

On compatible BT.709 SDR movies, Apple real-time SR can accept and
return 10-bit P010 frames. The Apple model still processes 8-bit frames.
The player uses the original higher-precision input to restore fine
gradients after scaling. The automatic size check includes this work
when frame generation is active. The player requests a 10-bit SDR
output surface where supported and can fall back to 8-bit output.
This does not turn on HDR.

If the load stays high during playback, automatic Apple real-time SR can
return to the original size. It retries when normal playback is stable,
the Mac is cool enough and frame generation can keep up. Seeking or
switching settings can postpone the check. Repeated failures extend the
wait. To leave more time for upscaling, try **Favor detail**.

For regular **Automatic (supported factor)** output, Apple's upscalers
compare a valid target size with the dimensions of the original
file or captured frame. If neither dimension would increase, they skip
scaling and preserve the original dimensions. Frame generation can stay
active.

The **Efficient Duo** setting and manual sizes
keep their existing sizing rules. Efficient Duo can trade detail for a lower
processing load and may produce a smaller picture than the source. For 1080p
or higher, compare **Film** with the original first. To restore regular sizing,
select **Output size → Automatic (supported factor)**. The **Interpolation
detail** setting for live sources remains independent.

On supported Macs, a saved **Video File** profile with Apple real-time super
resolution and automatic output can load the models in the background
after the first picture appears. This applies to compatible SDR movies up
to 1920 × 1080, with frame generation off or set to Apple low latency.
Low Power Mode and **Efficient Duo** skip this step. You still start
enhancement yourself. Starting immediately can mean waiting for the models.

For local movies, Apple low-latency interpolation and Apple real-time super
resolution prepare in parallel, and the player switches to the new processing
plan once both have replied. If only upscaling fails, frame generation starts alone. Output buffers can be reused after release.
Scaled frames retain color information without inheriting the old crop or
display dimensions. For live sources, the app can skip stale frames or work
that cannot fit in the scaling queue before converting pixels.

### Animation

The **Animation** profile doubles the frame rate with Apple low latency and enlarges
with **Animation upscaling**, a bundled ArtCNN model that keeps outlines and flat
colors clean. It enlarges to 2×, from at most 1920×1080. Before it starts, the
app times the model on this Mac. If it would need more than half of the available time,
a window or display is first reduced to 720p. If that is still too slow, or a movie file
is, Apple real-time super resolution takes over, and the status line names the one at work.
That one needs macOS 26. On earlier systems the picture keeps its size and still gets the added frames.
So does a window or display that would end up no larger, such as a whole 4K or 5K display.

Animation is often drawn at 12 or 8 pictures a second and repeats each drawing. Live
enhancement adds pictures between the drawings it receives. An export with **Content**
set to **Animation** goes further and spreads the motion evenly, see
[Exporting](#exporting-an-enhanced-copy).

### Window sizing

Window inputs can optionally resize the selected source window before capture;
that requires Accessibility permission and a resizable window. The source video
must fill the captured window. The repository also retains Anime4K and
Real-CUGAN implementations outside the normal workbench.

## Local playback and subtitles

The player supports common video and audio formats, embedded and external text
subtitles, resume, speed control, multichannel audio on supported devices, and
Finder Quick Look. HDR depends on content and display capability. Recovery of
damaged or unfinished files is best-effort.

On-device subtitle generation and translation require macOS 26+ and supported
system languages. Apple may download language models before first use.

## Optional runtimes

The default build fetches pinned media dependencies and RIFE Metal. RIFE 4.26
weights, Real-CUGAN weights and the Anime4K shader are tracked under
`Apps/Mac/Resources/Models`; additional experimental runtime libraries and the
converted DistilDRBA model are not.

Maintainer recipes are provided in:

- `Scripts/build_anime4k_runtime.sh`
- `Scripts/build_realcugan_runtime.sh`
- `Scripts/build_distildrba_model.py` and `Scripts/build_distildrba_runtime.sh`

Read a recipe before running it. These development recipes have pinned source /
binary expectations; they are not portable installers for every Mac. Packaging
includes optional runtimes only when local inventories pass verification.
Attribution records live in `Apps/Mac/Resources/Notices` and
[THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md).

## Current limitations

- Only Apple silicon macOS is supported. The mobile directory contains plans.
- Higher requested rates do not guarantee matching physical presentation.
  Model output, scheduling and displayed frames are different measurements.
- Some engines can soften details or introduce artifacts. Compare engines at equal output sizes.
- Resizing, fullscreen transitions, occlusion and protected content can affect
  capture or output. Component tests do not establish compatibility with every application.
- Local Release builds are ad-hoc signed. A source build or successful CI job
  does not provide Developer ID signing, notarization or App Store approval.

The [development status](workbench-status.md) preserves the original evidence
and acceptance gaps behind these limitations.

## Usage statistics and error reports

Community builds packaged with this feature show two independent controls in
**Settings → Privacy Settings**. Usage statistics start on. The first report
requires the initial privacy notice to have been shown and dismissed, then
about 30 seconds of active use. Error reports are optional and require explicit
approval each time. Neither feature records or transmits video content. See
[Privacy](../PRIVACY.md) for the data fields and retention period.
