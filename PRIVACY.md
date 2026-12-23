# Privacy policy

Updated December 13, 2026. Community builds introduced optional usage statistics
and error reports in 0.13.0 and optional frame rate reports in 0.14.0.

OpenDuckFrame processes media locally. There are no advertising SDKs or accounts.
The optional reports below do not record or upload video, screen content or audio.

## Optional activity statistics

Starting with 0.13.0, community packages built with activity reporting show a
privacy notice before the first report. **Share Usage Statistics** starts on.
To turn it off, open **Settings → Privacy Settings** in the workbench or
**OpenDuckFrame → Privacy Policy**. The app stops sending usage reports,
cancels any in-flight usage request and removes the local random identifier.
A report that has already reached the service cannot be recalled. If you
turn sharing back on, your Mac generates a new random identifier when needed.

To measure active installations and improve playback and enhancement, the app
sends a small report to `https://openduckframe.cn/api/app-activity` after
about 30 seconds of continuous local playback or visible live enhancement,
then about once per active minute. A report contains a format number, a random
installation ID, app version, source category (file, window, or display),
current mode (playback, interpolation, scaling, or both), and an approximate
time increment. Changing modes can attribute part of an interval to the new
mode. Offline reports are not queued. No hardware identifier, file name, title,
URL, screen pixels, media, subtitle text or audio is included.

The service converts the ID to a keyed digest before storage. It keeps daily
totals by installation and category, the last report time and the first
active date within the last 90 calendar days (UTC+8). Reports from one
installation can be linked across days. The dashboard counts active
installations, not people. It treats a report in the past three minutes as
an indication of recent activity.

## Optional diagnostic reports

**Prompt Me to Report Issues** is on by default in Privacy Settings.
It controls suggestions to report errors and frame rate problems once playback
or enhancement has stopped. You can turn off these suggestions independently
of **Share Usage Statistics**. Each diagnostic report requires your approval,
even if you share usage statistics.

### Errors

If playback, enhancement or capture fails, the app may ask you to send an
error report. It keeps the pending error category and source type in memory
and limits automatic error prompts to one per 24 hours. Select
**Send Report** to send the displayed information to
`https://openduckframe.cn/api/app-error`. No report is sent if you decline.
If sending fails, you can retry manually. Reports contain a format number,
app version, source category and error category. For enhancement errors, the
category says whether the Mac, picture size, video format, memory, settings or
engine was the cause. They do not include the
installation ID, diagnostic logs, exception text, screenshots or file paths.
The server counts these reports by day and category for up to 90 calendar days.
It does not associate errors with usage records. The app does not upload crash
dumps in the background.

### Frame rate and picture quality

In community builds with reporting enabled, the app uses existing performance
measurements to check frame generation for windows and displays. It can offer
to send a summary after enhancement stops. You can also choose **Report Quality…**
in the workbench, select a symptom and review the summary, even with usage
statistics off. If you approve during enhancement, the app holds the report
in memory until idle. You can cancel it before sending.

The app sends the summary to `https://openduckframe.cn/api/app-performance`.
It includes the report format, app version and build, macOS major version,
chip family, source type, engine and scaling modes, approximate size ranges,
frame rates, display refresh rate, timing and frame counts, the type of issue
detected and your symptom selection. It excludes your installation ID, hardware
serial number, media, window titles, file paths, URLs and system logs.

Each report has a new random ID. Retries reuse that ID to avoid duplicates.
The service keeps the report for up to 14 calendar days (UTC+8). If you need
help, you can share the first eight characters of the ID with support to help
locate the report.

### Network access

Network providers see normal connection information, including an IP address.
The application server excludes all three app reporting routes from its access
logs and does not save IP addresses in the activity database. App Store builds
and packages without this feature do not use these endpoints.

## Screen capture

OpenDuckFrame captures only the window or display you select, after macOS asks
for Screen Recording permission. Captured frames are processed in memory on this
Mac to generate in-between frames or upscale the picture, then shown in the
output window. Frames are not saved to disk or uploaded. Diagnostic logs written
on this Mac record timing, sizes and the selected window title, not picture
content, and stay on this Mac.

## Media files and playback

Media files are opened only after an explicit user action, such as selecting a
file, dropping a file onto the app, or opening it from Finder. Playback resume
positions and language preference are stored locally in macOS user defaults.
Screenshots are written only to a location explicitly selected in the system
Save panel. **Export Enhanced Video** reads the video you pick, processes it on
this Mac and writes a new file where you choose. The original isn't changed.

The `odf` command can also download a movie from a link you give it. It connects
to that server directly, and the link is never sent to us. Queued jobs keep their
records and `worker.log` in `~/Library/Application Support/OpenDuckFrame/Jobs`.
They contain file paths and links without user names, passwords or query strings.
The rest of a link stays readable, including an account name or key in its path.
When a link needs the removed details, the full link stays in a separate file only
your account can read. `odf clear` removes records and those files once every movie
added by the same command has finished. It leaves `worker.log`, which you can delete
yourself.

The **Clear All History** command removes playback positions and
recent-file history managed by the app and the system.

## Subtitles

On supported macOS versions, subtitle generation and translation use Apple's
on-device speech and translation services. OpenDuckFrame does not upload the
selected media or subtitle text. macOS may download required language models
through its system services; those downloads follow Apple's prompts and system
settings. No microphone recording is used.

## Software updates

Starting with 0.13.1, community downloads check the signed update feed
at `https://openduckframe.cn/updates/appcast.xml` and obtain signed archives
from `https://openduckframe.cn/downloads/`. Previous builds configured for
GitHub Pages still check that feed for the migration release. The website,
its network providers and, for older clients, GitHub receive normal connection
information such as IP address and an updater User-Agent.
System profiling and update-feed installation statistics are disabled; no media, screen
content, subtitles, playback history or persistent installation identifier is sent in an update check.

Automatic checking can be disabled in **OpenDuckFrame → Automatically Check for
Updates**. **Check for Updates** remains available for a manual check. Checking
does not force installation. Custom source builds can disable update networking
by explicitly setting both `ODF_SPARKLE_FEED_URL` and
`ODF_SPARKLE_PUBLIC_ED_KEY` to empty strings at build time. App Store builds do
not include this updater.

## Build-time downloads

The build scripts download checksum-pinned open-source dependencies when a
developer compiles the app. That build-time activity is separate from the
running application.

## Optional feedback

The Feedback link opens `https://openduckframe.cn/feedback/` in your browser.
When opened from the workbench, the form receives the app and macOS versions
locally through a URL fragment, which is not sent in the page request, and
displays the versions that will be included. Only pressing **Send feedback** submits your message,
optional contact email, the screenshot you explicitly attach, and those versions.
These are stored in the developer's private Feishu table for troubleshooting,
product improvements, license requests and necessary replies. They are not published to GitHub.
The form never takes a screenshot automatically or reads media files, browsing
content or application logs. Hide sensitive information before attaching an image.
The website and its network providers receive normal connection information;
the feedback service briefly uses the source address in memory to limit frequent
submissions and does not add it to the feedback table.

## Changes

If a future version adds purchases, network playback, crash reporting, update
statistics, or any other data processing, this policy must be updated before
that version is distributed.
