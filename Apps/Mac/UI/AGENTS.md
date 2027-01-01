# Mac interface

Own native windows, menus, player interaction and enhancement configuration here.
[AppDelegate.swift](AppDelegate.swift) handles app lifecycle and open actions.
[PlayerViewController.swift](PlayerViewController.swift) connects playback, chrome and file enhancement.
[PlayerWindowController.swift](PlayerWindowController.swift), [MainMenu.swift](MainMenu.swift) and [SPChrome.swift](SPChrome.swift) own their native presentation.

## Enhancement workbench

[Enhancement/EnhancementWorkbench.swift](Enhancement/EnhancementWorkbench.swift) owns profiles, migration, configuration actions, source/output controls and the workbench window.
[Enhancement/LiveFPSOverlay.swift](Enhancement/LiveFPSOverlay.swift) formats live FPS observations. `LiveOutcome` there turns frames that reached the screen into the note shown after a manual start; never feed it a requested or target rate.
A window shortcut session stops as soon as its window leaves the front and continues by itself when the same window returns. Only the user, a closed window, a failed start or another source chosen by hand ends it for good. It follows a video into a fullscreen window of its own only when the app shows no other window; when in doubt it stays off.
The engine selector offers ODF-VFI, Apple low latency and Apple FRC. New/default-reset profiles use Apple low latency at the tier's multiplier where the runtime supports it; unsupported devices retain ODF-VFI fast X2. Preserve explicit saved engines and legacy migration when loading profiles. ODF-VFI has fast/balanced/hq tiers; persisted `rife-v4.25` identifiers remain for compatibility. Apple low latency uses Match display, X2/X4 for live capture and X2 for files, without other fixed FPS or X3. FRC has standard/quality tiers for live capture and standard for files. Keep rate controls and quality choices consistent with the selected source and engine.
The workbench offers Apple low-latency and Apple video super resolution, and Animation upscaling with the bundled ArtCNN model; preserve the disabled-by-default scale switch and migrate legacy scaler profiles without altering frame-generation settings.
Output is enhanced unless **Compare side by side** is on; that switch is for the session, is never saved, and is off for automatic starts. Legacy original/compare view settings migrate to enhanced. The divider above another app is two small panels: only the handle takes the pointer.
**Match display** is the rate for automatic tiers. A rate picked by hand becomes Custom and stays.
A chosen area belongs to its source and is cleared with it. Remembered apps live in [AppAutoEnhancement.swift](Enhancement/AppAutoEnhancement.swift); run `./Scripts/test_app_auto_enhancement.sh` when their rules change.
Keep continuous stream caching enabled by default and window output fixed to follow with mouse passthrough.
The normal countdown defaults to 3 seconds; keep saved countdown and custom settings working.
The Performance control offers Automatic, Low, Medium and High for live Apple low latency. A tier only limits the matched rate, picks the multiplier used where no even rate fits (4× needs the high tier, unscaled output and a 95 Hz display) and decides whether playback begins with smaller generated frames. Keep scores and measurements out of ordinary controls.
Preserve configuration add/rename/delete, preset metadata and saved-profile migration.
The three-step first-use coach marks are implemented in [WorkbenchOnboarding.swift](Enhancement/WorkbenchOnboarding.swift); keep them skippable, source-specific and replayable from Help.
Keep delayed window selection available beside the selected-window start action, including before a source is chosen. The selected-window action must offer Cancel throughout its countdown and initial engine preparation. During enhancement, show Stop Enhancement in the start action's position; preserve restart after Stop and pending Apply Changes actions.
The window list requires Screen Recording access. Automatic refresh does not prompt; an explicit refresh requests access once per process session and, if it remains denied, shows inline recovery guidance and a System Settings button. Do not stack an app-owned permission alert over the system prompt or repeat it on subsequent refreshes. Refresh must not open the system window picker. After returning from Settings, refresh the list if access is available.
Live source preview and failed initial preparation also retain a Stop action while capture runs. Label this action Stop Capture when no enhancement is active, and Stop Enhancement while enhancement is active; preserve the existing preparation/countdown Cancel actions. Show unapplied enhancement settings in the visible status. Optional window-optimization eligibility is not the interpolation state; never present its ineligibility reason as source-only playback when the ordinary engine is active.
Periodic preview status must preserve existing errors and warnings. Pending settings name only enabled features; a scale-only preview must not advertise a disabled interpolation engine or frame multiplier.
The player's own Motion+ button starts the saved plan and ends all of it, and never moves the player to another display or out of fullscreen.
Choosing a preset saves a copy of it. When you change what a preset contains, let `isReplacedPreset` drop untouched copies from before, or people who once chose it never see the change.
File output retains its fullscreen control; display and window output follow their source without a fullscreen preview option.
The workbench is a compact controls-only window. Keep its preview endpoint disconnected; file video stays in the player and live enhancement uses its actual output view.
Apple low latency in live window/display mode offers Content: Video / Game / Other. Old profiles keep their timing as Video or Other. Game waits as briefly as it can and doubles, or shows originals where the Mac can't keep up. Video requests a 60 FPS capture ceiling without replacing the saved cap, reports estimated 24/25/30 FPS or detection in progress, and leaves audio in the source app. Keep this choice hidden for files and other engines; preserve it when saving configurations.
Live Apple low latency also offers an interpolation detail budget: Automatic retains the existing API-limited sizing; 720p limits intermediate processing to a 720p pixel budget and 1280-pixel edge, preserving aspect ratio and original/output dimensions. Preserve this choice in profiles and hide it for files and other engines. Reduced intermediate detail is a quality/performance choice, not a promise of stable FPS.

## UI validation

Run `./Scripts/test_workbench_store.sh` for profile, countdown or workbench action changes.
Run `./Scripts/test_workbench_guide.sh` for coach-mark preferences, navigation and source-specific guidance.
Run `./Scripts/test_workbench_page_layout.sh` for Input or Library page layout changes; it lays both pages out offscreen in Chinese and English from the minimum width up.
Run `./Scripts/test_enhancement_failure.sh` when an engine message or the advice for a failed start changes; status text shows the next step and keeps the engine detail in the tooltip.
The menu bar entry in [StatusMenu.swift](Enhancement/StatusMenu.swift) stays for the life of the app. A launch at login opens no window. [OfflineExport.swift](Enhancement/OfflineExport.swift) runs only the ten-second trial. Real exports go through the bundled `odf` command and its job folder ([ExportQueue.swift](Enhancement/ExportQueue.swift)), so they outlive the app.
Run `./Scripts/test_screen_capture_permission.sh` and `./Scripts/test_window_permission_prompt.sh` for window selection permission changes; the latter does not replace native permission and capture validation.
Use the existing localization catalog and EnhancementText flow according to the current surface.
Verify actual English/Chinese, light/dark, source types, long names and keyboard actions when affected.
Check default 560×700, minimum 540×620, native fullscreen and ordinary window resizing for layout changes.
Run `./Scripts/test_workbench_toolbar.sh` for toolbar item, page title or window width changes; it keeps every item except the brand out of the overflow menu at 540 and 560 points in Chinese and English.
Keep the controls usable when parameters scroll.
Preferred fill constraints must yield to window resizing; AppKit's window size priority is 500.
Native rendering and real controls are the UI acceptance evidence. Parse or store tests cover a narrower layer.
Coordinate live pipeline changes with [Capture](../Capture/AGENTS.md) and shared file playback with [Modules](../../../Modules/AGENTS.md).
