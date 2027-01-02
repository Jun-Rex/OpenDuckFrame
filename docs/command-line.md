# Exporting from the command line

`odf` upscales a movie from a local file or a direct download link and
can interpolate frames, slow playback or save a short clip without opening the
app window. Scripts and AI assistants can use it. It comes with the app from the
website, starting with 0.19.0. Download links, network folders, load limits and
background jobs need 0.20.0. HDR movies and `--content` need 0.22.0. `--bitrate`, `--sharpen`
and `--clean light-noise` need 0.32.0:

```bash
/Applications/OpenDuckFrame.app/Contents/MacOS/odf --help
```

## Export

This command turns a 720p, 24 fps movie into 4K at 48 fps and
saves it in a folder of your choice, which is created when missing:

```bash
/Applications/OpenDuckFrame.app/Contents/MacOS/odf export ~/Downloads/trip.mp4 --out-dir ~/Movies/Enhanced --json
```

| Option | Values | Default |
| --- | --- | --- |
| `--size` | `4k`, `1440p`, `original`. Portrait movies get the same size upright, such as 2160×3840 | `4k`; a movie already that large keeps its size |
| `--fps` | `60`, `120`, `2x`, `original` | `2x` up to 30.5 fps, otherwise `original` |
| `--slow` | `2` or `4`, without sound or subtitles | Normal speed |
| `--content` | `animation` spreads the motion of cartoons and anime evenly when one drawing stays for two or three pictures | `video` |
| `--clean` | `noise`, to remove noise and film grain first, `light-noise`, to leave about half of the grain, or `compression`, to remove the blocks and smears of strong compression | Off |
| `--sharpen` | `0` to `100`, applied to the finished picture without adding outlines | `0` |
| `--start` | Nonnegative source seconds, including fractions | 0 |
| `--duration` | Nonnegative source seconds, including fractions | 0, through the end |
| `--format` | `hevc` (MP4), `prores` (MOV) | `hevc` |
| `--bitrate` | For `hevc`: `high`, `medium` (about half the size) or `low` (about a third) | `high` |
| `--out FILE` | Path for one movie, ending in `.mp4` or `.mov` to match the format | |
| `--out-dir DIR` | Folder for any number of movies | Next to a local movie, in the work folder for a URL |
| `--overwrite` | Allow replacement of the movie. Existing subtitle files are kept | Skip only a verified result of the same movie and settings |
| `--load` | `low` (30%), `medium` (60%), `high` (100%) or an integer from 10 to 100 | `high` for `export`, `medium` for `add` |
| `--threads N` | Most stages that may work at the same time | No limit |
| `--pause-on-battery` | Pause rendering on battery power and resume on external power | Off |
| `--pause-when-hot` | Pause at serious or critical thermal state and resume at fair or nominal | Off |
| `--work-dir DIR` | Local folder for downloads and finished movies awaiting transfer | `~/Library/Caches/OpenDuckFrame/Exports` |
| `--wait-for-destination MINUTES` | Whole minutes to wait for an unavailable volume, 0 to fail immediately | 30 |
| `--keep-download` | Save the downloaded original alongside the result | Delete the download when the movie is done or failed |
| `--json` | One JSON object per line | Plain text |

The data rate follows the size and frame rate of the result, not the size of the source file. At 4K and 59.94
fps, `high` takes about 120 Mb/s, `medium` 60 and `low` 40, and the encoder labels them HEVC level 6.1, 5.2 and
5.1. Many TVs stop at 5.1. An enlarged web movie takes about half of these rates. A lower `--bitrate` alone
is not a reason to export: a movie that already has the size and frame rate is skipped. In our tests on short live action
clips, `medium` scored up to 1.3 VMAF points below `high`, and about 3 with added grain. `low` lost 2 to 5
points, most of it in fast scenes.

An export needs about 2 GB of memory, up to 4 GB for a 4K movie. Rendering always pauses while
the Mac has run out of it (`reason` is `memory`), so close other apps if that lasts.

Until it is done, an export takes over twice the new file's size on disk: the finished parts and
the movie joined from them. macOS also needs free space on the startup disk when memory runs
short. A long export that would leave less than 4 GB there doesn't start (`disk_space`), and
rendering pauses while memory is short and less than 2 GB are left (`disk`).

Several movies can follow `export`. They run one at a time, and a failed movie does
not stop the next one. Running the same command again skips what it already saved.
Files are named like the app's own exports, for example `trip 4K 48fps.mp4`. Before
rendering or skipping, `odf` reads the entire source once to calculate its SHA-256
fingerprint. It also reads the saved movie and any separate subtitles to record or
verify their fingerprints. This can take time on a network share.

- `skipped` with reason `exists` means the source, settings and saved files match.
- `name_taken` means the name belongs to a different export or an older result
  without enough information to check all files.
- `result_changed` means a saved movie or subtitle failed verification. For example,
  the movie was truncated or a separate subtitle was removed.

Both errors leave the files in place. Choose another name to keep your edits.
Even with `--overwrite`, the exporter avoids names that could mix up subtitles
with another movie. It checks ASS, SSA, SRT, VTT and MKS files.
The new movie and its subtitles take a free name together, such as `trip 2.mp4`
and `trip 2.en.ass`. Read the actual paths from `done`. While the original name
is blocked, a repeat export can reuse that numbered copy if its receipt links
it to the requested name and the source, settings and saved files still match.
The command never replaces any of its inputs or another result from the same run.
A result appears in the folder only when it is complete. Some network volumes show its
name as an empty file for an instant before that. If another program saves a file
under the same name during the export, both are kept and `done` reports the new name.

## HDR

Run `odf info MOVIE --json` before exporting. `dynamic_range` describes the
output as `sdr`, `hdr10` (PQ) or `hlg`. `dolby_vision` is `5`, `8.1`, `8.4` or empty, and
`hdr10_plus` tells whether the movie has HDR10+ data.

Since 0.32.0 HEVC exports keep this dynamic metadata, also in Dolby Vision 8.4 from an iPhone.
Every picture carries the data of its source picture, and a generated one that of the
nearest. Dolby Vision 5 is converted to 8.1, whose base layer plays as HDR10 elsewhere.
`drops_dynamic_metadata` is true when an HEVC export can't keep it, which is so for movies joined
from several parts. `--format prores` never keeps it. Dolby Vision 8.1 and HDR10+ then become
HDR10, and 8.4 becomes HLG. A Dolby Vision 5 movie joined from several parts is refused. Earlier versions always dropped it and refused Dolby Vision 5.
Export such a movie again with `--overwrite` or another name.

Both HEVC Main 10 MP4 and ProRes 422 HQ MOV retain the BT.2020 primaries,
PQ or HLG transfer function and BT.2020 non-constant luminance matrix. The
export copies mastering display metadata and MaxCLL/MaxFALL when present.
HDR is enlarged and cleaned up by the same models as other movies. Cleanup for
HDR needs 0.31.0. Check `supports_denoise` before selecting `--clean noise`,
which needs macOS 26, as does `--clean light-noise`.

A 10-bit movie can describe its HDR10 mastering display (wide gamut, 400 nits or
more) and still name no transfer function. It is exported as HDR10 since 0.31.0. Earlier versions
exported it as SDR. Run such an export again with `--overwrite` or another name.

Many movies name only some of their colors. An SDR export fills in what is missing: BT.709, or BT.601 for
pictures up to 576 lines high. The colors a movie does name are kept, except for a few old ones macOS has no
name for, such as the gamma of 2.8 in PAL recordings, which becomes BT.709. `unsupported_output` means that macOS
can't write the picture, sound or subtitles of this movie to a new file. Another folder won't change that.

The command refuses Dolby Vision with two video layers, such as profile 7
(`dolby_vision`), linear HDR (`linear_hdr`), or a decoder that cannot supply
10-bit samples (`hdr_bit_depth`). `hdr_metadata` means color information is missing,
changes during decoding or could not be preserved in the finished movie.

## Frame rate, slow motion and previews

`odf info MOVIE --json` lists the normal-speed `--fps` choices in
`available_fps`, alongside the source rate, duration and available sizes.
For example, preview 10 seconds starting 90.5 seconds into a movie, then
make a silent 20-second slow-motion copy of that section:

```bash
odf export trip.mp4 --size original --fps 60 --start 90.5 --duration 10 --out preview.mp4
odf export trip.mp4 --size original --fps original --slow 2 --start 90.5 --duration 10 --out slow.mp4
```

The range applies to video, audio and subtitles before slowing down. A range
past the end is shortened. At normal speed, `2x` inserts a frame between each pair of source pictures.
At `--slow 2`, `--fps original` keeps the playback frame rate and makes two
pictures per source frame. A fixed rate uses a regular timeline, including
59.94 or 119.88 fps for sources such as 23.976 or 29.97 fps. Fixed rates need
at least 1.98 output pictures per source frame, counting slowdown. The combined
limit is 20. Across cuts the nearest picture is repeated. Long gaps are held.

## Resuming an export

Both `export` and `add` keep completed video segments in a hidden
`.odf-….progress` folder beside the local output, or in the work folder
for a network destination. Allow room for the result and one more copy.
After an interruption run the same command with the same output path.
Control-C and SIGTERM leave the checkpoints in place and exit with 130.
Changing the source contents, file number, size, modification time, output size,
codec, data rate, frame rate, slowdown, cleanup, sharpness or time range starts a new render. Older segments
without a source fingerprint cannot be reused. A fresh download has a
new file identity. Successful publication removes the working files.
Cancelling an active render discards its unfinished copy. Cancelling an already
paused job can leave saved segments on disk. The next export in the folder
removes inactive checkpoints that have gone untouched for seven days.

The encoder closes a segment after about 50 seconds of work or 60 seconds
of output, whichever comes first. AVAssetWriter can make interrupted
fragmented movies readable, but cannot reopen one for appending. Separate
closed video segments can be joined without encoding again while rendering
continues. The final writer reads audio and subtitles once from the original.
If interrupted during final assembly, it can rebuild the container from
the saved video without processing the pictures again.

## Downloads and network folders

Pass a direct HTTP or HTTPS link in place of a movie path. Quote links in the shell.
Other URL schemes, including `file:`, are rejected. For a local file use its path.
A web page gives `not_a_movie`. Download the video with another tool first in that case.
The command retries an interrupted download up to three times. It resumes when the
server can confirm that the file is unchanged, and otherwise starts the download again. It checks the downloaded movie before exporting.
The name comes from Content-Disposition or the last part of the URL. Without
`--out` or `--out-dir`, results from URLs go in the work folder.

For a network folder, mount the share first. The command checks space on the
destination and in the local work folder. It renders locally, copies to a hidden
file in the destination folder, syncs it, then reads it back to compare the byte
count and SHA-256 before renaming it. On a volume without writable extended
attributes, keep the hidden `.NAME.odf-origin` receipt beside the movie so the
next run can recognize it. In this source build, `odf` also reads the receipt
back after saving it. A permission failure can report `writing` even if the movie
is visible. Check access before retrying.

A missing volume under `/Volumes` is never created as a local folder. If a share
is unavailable or a copy breaks, the command tries again every 10 seconds.
In this build the same wait applies when checking an existing result or saving
its receipt. After reconnecting, the command rechecks delivered files before
finishing a pending receipt. A verified mismatch reports `result_changed`.
The next export removes what a broken copy left on a share, also after a crash or a power cut.
On timeout it reports `destination_unavailable`. If rendering finished, `kept`
gives the path of the local movie. Run the same command again with the same
source and work folder to resume delivery. The command checks the local and
already delivered files before reusing a transfer. The movie
is saved first. Subtitle files use its final name, including any collision suffix.

## NAS library

This requires a direct build with **File → NAS Library…**. Website releases
through 0.22.5 lack this menu and the `odf library status` command.

1. Mount the NAS share. Select its folder containing `Movies` and `TV` as **NAS folder**.
2. Choose a dedicated **Watch folder** outside both library folders. The first scan
   includes existing videos and subfolders. Start with an empty folder for new downloads only.
3. Choose a processing mode, check **Watch in the background after login** and click **Save**.
   The Mac checks about once a minute while you are logged in. To stop watching,
   clear the checkbox and save again.

Move each **finished** video and any matching subtitles or audio into the watch folder.
A paused download can look complete after a minute without changes. For example,
`Harbor (2025).mkv` and `Harbor (2025).en.srt` go together under `Movies/Harbor (2025)/`.
For a series, use `Harbor S01E02.mkv` or `Harbor 1x02.mkv` to file the episode
under `TV/Harbor/Season 01/Harbor S01E02/`. Originals stay in the watch folder.
In a season folder, `Harbor Season 2/03.1080p.mp4` is episode 3 and
`Harbor Season 2/E04-E05.mkv` covers episodes 4 and 5. Chinese names such as
`海边日记第二季.1080p.WEB-DL/03.mp4` and `海边日记第2季第04-05集.mkv` also work. If the folder
and filename disagree about the season, the queue asks you to check the name.
The worker accepts MP4, MOV, M4V, MKV and WebM. Other recognized video formats
appear in the queue for review.

To add a track later, place a matching file such as `Harbor (2025).fr.mka`
beside the unchanged original. The Mac needs its record of the import and
checks the SHA-256 of both the source and the library video. It adds missing
files without rendering again. To resolve a conflicting track name, give
the new file a distinct suffix such as `.fr.commentary.mka`. Removing a
source track leaves the library copy intact.

The worker holds back tracks that could belong to a download in progress. For
example, while `Harbor.en.mp4.part` is present, `Harbor.en.fr.srt` waits for
`Harbor.en.mp4` instead of being attached to `Harbor.mp4`.

If a new track arrives during an export, the movie can finish first. The
worker adds the track once it has stopped changing. Adding a track also
keeps an interrupted video export's checkpoint when the video and mode
are unchanged. Generated captions follow the saved movie's full filename.
For example, `03.mkv.ai.en.srt` becomes `Harbor S02E03.mp4.ai.en.srt` if
the episode is saved as `Harbor S02E03.mp4`. For imports made before
the worker saved hashes, it can add tracks only when the recorded path still
matches and the library video is a byte-for-byte copy of the original.
Other older imports with new tracks are flagged for review.

**Auto** can upscale to 4K and double frame rates up to 30.5 fps when supported.
The Mac starts exports at low load after recent keyboard or mouse activity.
If the Mac lacks space for a new 4K export, Auto tries frame doubling at the
original size when eligible, then copies the original if that also needs too
much space or is unavailable. Other export errors stay in the queue.
Auto also copies the original when no enhancement is needed (such as 4K at
60 fps) or enhancement would lose tracks or dynamic HDR metadata.
**Copy original** skips enhancement for every video.

During video playback or live enhancement in this app, the NAS worker yields
the encoder and retries after playback ends. It can still copy originals or add
matching tracks. A manual export runs independently.

The folder button beside **Watch folder** opens the saved location in Finder.
Search by filename or folder across the full import history and filter by status.
In the queue window, **⌘F** focuses search. Use **Return** or **Down Arrow**
to enter the results, then **Return** to open the selected item.
**Needs attention** includes scheduled retries. Select a pending job and use
**Show Original in Finder** to locate the source. For completed imports, double-click
the row or click **Play** to watch the saved copy. If the same video is already
paused in the player, it resumes in that window.
Opening the original or the library copy requires only its own verified volume.
Older network configurations need one check with both locations online first.
Changing folders stops the previous worker at a cancellation check. Switch
back to the original folders to resume eligible work.
The window refreshes every three seconds and shows the last scan or an offline
warning. During rendering, the queue shows progress and estimated time left
when available. Reconnect the share and click **Scan Now** to check for files. Select
a job and use **Retry** after resolving a problem, or **Show in Finder** to
locate a completed video. If the worker is busy, try again after the job ends.

`odf library status` prints this queue separately from `odf jobs` as a JSON
array. It lists unfinished jobs first and fills up to 200 rows with the most
recent completed jobs. Rows have `name`, `phase` and `detail`. Job rows include `id` and may
include `destination` for completed imports or `retryAt` for scheduled retries
(Unix time in seconds). During rendering, `fraction` runs from 0 to 1 and
`remaining` gives the estimated seconds left when available. Use `phase` for scripts. Possible values
are `waiting`, `running`, `retry`, `review` and `done`.

## Background jobs

`odf add MOVIE...` takes all the export options and prints one ID per movie
immediately. A detached worker handles one job at a time. To follow it, use:

```bash
odf jobs --json
odf pause ID
odf jobs ID --json
odf resume ID
odf jobs ID --wait --json
odf cancel ID
odf retry ID
odf clear
```

`jobs` lists all jobs or just the ID you give it. With `--wait` it prints the
final record and exits with the export status. `cancel` and `retry` take one
or more IDs. Cancellation is recorded as a failure with `stopped`. Retry
requeues failed jobs. Clear removes finished records and leaves movies alone. Movies
added by one command are cleared together, after the last of them.

Check `odf --help` for `pause` and `resume` in your build. Both take one or more
local file job IDs. Pause a queued or running job before it publishes a file.
URL jobs cannot be paused. While an older worker is processing a URL, wait for
it to finish before pausing local jobs. Other queued jobs can run during a pause.

Use `odf jobs ID --json` without `--wait` to check a pause. An active job may
still be closing a segment when `pause_requested` becomes true. A job already
committing its output may finish. Resume only after `state` is `queued`,
`phase` is `paused` and `reason` is `user`. Automatic pauses lift on their own.

On resume, the worker checks any saved source fingerprint. If you see
`source_changed`, verify the input before using `odf retry ID`. A paused render
reserves its output path to protect saved segments. Another job or direct
export targeting that path gets `name_taken`, even with `--overwrite`.
Choose another name, let the paused job finish or cancel it.

Job commands also take `--json`. Each line has `event` (`added` or `job`), `id`,
`input`, `state` (`queued`, `running`, `completed` or `failed`), `fraction`,
`seconds_remaining`, `output`, `error`, `phase`, `reason`, `pause_requested`, `download`, `kept`,
`dynamic_range` and `drops_dynamic_metadata`.
Unavailable values are null. Download and render progress each run from 0 to 1.
The worker stores records and `worker.log` in
`~/Library/Application Support/OpenDuckFrame/Jobs`. If it exits unexpectedly,
the next export or job command restarts eligible work from its saved segments.
Manual pauses persist until you resume or cancel the job.
A running job can restart twice. After that, use `odf retry ID`.
If the Mac itself went down during a job, the job goes on at a lower load: medium instead
of high, otherwise half of what you set. The second time it ends with `mac_restarted`. After
`odf retry ID` the lower load stays and the count starts again.
After an update, the next `odf` command or opening the app hands unfinished work to the new
version, which goes on from the saved segments. An export of a link goes on in the old version
until you add another job.

URLs in JSON and logs omit user names, passwords and query strings. The rest of the
link stays readable, including an account name or key that is part of its path. For a
queued link that needs those details, the worker keeps the full link in a separate
owner-only file until you clear the job. Shell history may still contain the link.

## A complete example for AI assistants

With the NAS mounted as `Cinema`, queue a direct download, limit the work, then
check the queue and wait for this movie. The example uses the command inside
the app and Python 3 to read its ID:

```bash
odf=/Applications/OpenDuckFrame.app/Contents/MacOS/odf
nas=/Volumes/Cinema
id=$("$odf" add 'https://example.org/movies/trip.mp4' \
  --out-dir "$nas/Enhanced" --size 4k --fps 2x \
  --load low --threads 1 --pause-on-battery --pause-when-hot \
  --wait-for-destination 30 --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])')
"$odf" jobs --json
"$odf" jobs "$id" --wait --json
```

The load covers all work on the pictures, including what the GPU and the Neural
Engine do. At low load the export works for a moment and then rests more than twice
as long, so other apps have the machine 70% of the time. Copying to a network folder is not
limited. `--threads 1` runs one stage at a time, which lowers the peak and takes longer.

## Results for scripts

With `--json`, every line has `event` and `input`:

| `event` | Other fields |
| --- | --- |
| `downloading` | `fraction` from 0 to 1, or `null` if unknown |
| `paused` | `reason`: `battery`, `hot`, `memory` or `disk` |
| `resumed` | Rendering has resumed |
| `waiting` | `output` folder being retried |
| `started` | `output`, `size`, `fps`, `dynamic_range`, `drops_dynamic_metadata` |
| `progress` | `fraction` from 0 to 1, `seconds_remaining` or `null`; about every 10 seconds |
| `done` | `output`, `source_sha256`, `size`, `fps`, `seconds`, `subtitles`, `dropped_tracks`, `dynamic_range`, `drops_dynamic_metadata` |
| `skipped` | `reason`: `exists` (with `output`) or `nothing_to_do` |
| `failed` | `error`, `message`, `kept` if a local result is available, and `output` if the movie was saved before a later step failed |
| `info` | `size`, `fps`, `duration`, `has_audio`, `upscaled_sizes`, `estimated_output_bytes`, `can_double_fps`, `available_fps`, `tracks`, `dynamic_range`, `dolby_vision`, `hdr10_plus`, `drops_dynamic_metadata`, `supports_denoise`, `supports_decompress` |

Two fields in this source build may be absent in older downloads. The
`estimated_output_bytes` object estimates a single finished HEVC movie for
supported combinations of `4k/2x`, `4k/original` and `original/2x`. Allow extra
room for checkpoints and swap. `source_sha256` in `done` identifies the input
file, including the downloaded original for a URL.

`error` is one of `not_found`, `name_taken`, `result_changed`, `unreadable`, `protected`, `hdr`, `interlaced`,
`dolby_vision`, `linear_hdr`, `hdr_bit_depth`, `hdr_metadata`, `cleanup`,
`unsupported_size`, `unsupported_rate`, `unsupported_system`, `unsupported_output`, `disk_space`, `writing`,
`source_changed`, `incomplete_source`, `processing`, `mac_restarted`, `stopped`, `not_a_movie`, `download` or `destination_unavailable`.
With `--keep-download`, `done` or `skipped` also gives the original's path in `download`.

The exit status is 0 when everything was exported or skipped, 1 when something
failed, 2 for wrong usage and 130 when stopped before everything was finished.
Movies not reached yet get no line.

## What it can read

The limits are the same as in the app: MP4, MOV, M4V, MKV and WebM in SDR, HDR10 or HLG, up to 1920×1080 when
upscaling, or 1080×1920 in portrait. A larger movie that is still below the requested size fails with
`unsupported_size`; use `--size original` to change its frame rate only. Frame interpolation,
including slow motion, needs macOS 15.4 on a real Apple silicon Mac, and `--clean noise` and
`--clean light-noise` need macOS 26; `--clean compression` has no such limit. Virtual machines do not offer that system video processing; there, add
`--fps original` to upscale only.

`odf info MOVIE --json` lists sound tracks, subtitles and the chapters of MP4 and MOV files in `tracks`.
The `sidecar` field gives the extension for a separate subtitle file.
Unsupported tracks are skipped and listed in `done.dropped_tracks`, which also
includes sound tracks and subtitles omitted for slow motion. The `export` field
in `info` describes normal-speed handling: `keep`, `convert`, `separate_file` or `drop`. Text subtitles
go into the movie. ASS subtitles are also saved next to it, such as `trip 4K 48fps.en.ass`, and
picture subtitles only there, as MKS. `done` lists these files in `subtitles`.

Upscaling can take longer than the movie itself, depending on the Mac.
