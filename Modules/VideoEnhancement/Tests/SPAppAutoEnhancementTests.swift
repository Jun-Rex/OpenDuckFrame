enum AppLanguage {
    static var current: String? { nil }
    static func effectiveLanguage(for code: String?) -> String? { "en" }
}
enum VTLowLatencyFrameInterpolationConfiguration { static let isSupported = false }

// Exercise the workbench handoff without an actual delayed capture.
private struct DelayedSelection {
    let restoredTab: String
    var tab = "window"
    var selected = ""
    var delayedWindowSelection = false
    var appRules: AppRules = {
        var rules = AppRules()
        rules.set(AppRule(bundle: AppWindow.iina, name: "IINA", profile: EnhancementProfile()))
        return rules
    }()
    var polledOldTarget = false
    enum SPRifeExperiments { static let airBeta = false }

    mutating func poll() {
        // ACTUAL_WATCH_GATE
        polledOldTarget = true
    }

    mutating func stop() { tab = restoredTab }
    mutating func switchToLiveSource(_ kind: String) { tab = kind }
    mutating func readControls() { selected = tab }
    mutating func prepare() {
        // ACTUAL_DELAY_HANDOFF
    }
}

// No real frontmost app, permission checks or capture. Stop at the shareable-content lookup.
@MainActor private final class AppPoll {
    enum SPRifeExperiments { static let airBeta = false }
    struct Capture {
        var running = true
        func latestFrameGeometrySnapshot() -> Int? { 1 }
    }
    var capture = Capture()
    var competingWindow: CGWindowID?
    var frontApp: (bundleIdentifier: String?, processIdentifier: pid_t)?
    var windows: [TargetOverlayPolicy.WindowMetadata]?
    var clock = 10.0, autoNextCheck = 0.0
    var autoPrevious: Int? = 1, autoStarting: Double?
    var playing: Bool? = true
    var isEnhancing = true, delayedWindowSelection = false
    var selectedAppWindow: AppWindow?
    var appWatch = AppWatch(), appRules = AppRules()
    var activeSourceTitle = "video.mkv", liveApplyFailure = ""
    var profile = 1
    var availableForApps: Bool { !capture.running }
    var requested: AppWindow?

    init(_ target: AppWindow) {
        selectedAppWindow = target
        if target.bundle == "com.apple.Safari" { appWatch.bindBrowser(target) }
        frontApp = (target.bundle, target.pid)
        windows = [AppAutoTests.window(activeSourceTitle, id: target.id, pid: target.pid)]
        appRules.set(AppRule(bundle: target.bundle, name: "test", profile: EnhancementProfile()))
    }
    func foreground(_ bundle: String) -> AppWindow.Match {
        guard let app = frontApp, app.bundleIdentifier == bundle else { return .none }
        guard let playing else { return .none }
        guard playing else { return .idle }
        return AppWindow.match(windows ?? [], pid: app.processIdentifier, bundle: bundle)
    }
    func isActive(_ target: AppWindow) -> Bool? { playing }
    func applyAfterCountdown(snapshot: Int) {}
    func showSourceTitle(_ title: String) { activeSourceTitle = title }
    func clearAutomaticSource() { selectedAppWindow = nil }
    func finishAutomaticSource() { stopImmediately(); clearAutomaticSource() }
    func stopImmediately(suppressAuto: Bool = false) {
        let target = suppressAuto ? selectedAppWindow : nil
        appWatch.cancel(stopping: target, browser: target?.bundle == "com.apple.Safari")
        if autoPrevious != nil { clearAutomaticSource() }
        capture.running = false
        autoPrevious = nil
    }
    func poll(_ times: Int) {
        for _ in 0..<times { clock += 0.7; tick() }
    }
    func changeRules(_ new: AppRules) {
        // ACTUAL_RULES_UPDATED
        appRules = new
    }
    private func tick() {
        // ACTUAL_POLL
        _ = ticket
        requested = target
    }
}

@main struct AppAutoTests {
    typealias Window = TargetOverlayPolicy.WindowMetadata

    static func window(_ title: String?, id: CGWindowID = 1, pid: pid_t = 20, level: Int = 0,
                       visible: Bool = true, alpha: Double = 1, width: Int = 800, height: Int = 450) -> Window {
        Window(id: id, owner: pid, layer: level, onscreen: visible, alpha: alpha,
               bounds: CGRect(x: 0, y: 0, width: width, height: height), name: title)
    }

    @MainActor static func main() throws {
        for tab in ["file", "display", "window"] {
            var delay = DelayedSelection(restoredTab: tab)
            delay.prepare()
            precondition(delay.tab == "window" && delay.selected == "window")
            delay.delayedWindowSelection = true
            delay.poll()
            precondition(!delay.polledOldTarget)
            delay.delayedWindowSelection = false
            delay.poll()
            precondition(delay.polledOldTarget)
        }
        let first = window("Episode 01.MKV")
        let second = window("Episode 02.mp4", id: 2)
        let target = AppWindow(id: 1, pid: 20, bundle: AppWindow.iina)
        func match(_ windows: [Window]) -> AppWindow.Match { AppWindow.match(windows, pid: 20, bundle: AppWindow.iina) }
        precondition(match([first]) == .single(target))
        precondition(match([window("Movie.mov", pid: 21), first]) == .single(target))
        precondition(match([window("Window", id: 3, width: 66, height: 20), first]) == .single(target))
        precondition(match([window("Scripts", id: 3, visible: false), first]) == .single(target))
        precondition(match([first, second]) == .ambiguous)
        let floating = window("Floating.mov", id: 3, level: 3)
        precondition(match([floating, first]) == .ambiguous)
        precondition(match([floating]) == .none)
        precondition(match([window("hidden.avi", id: 3, visible: false), first]) == .ambiguous)
        precondition(match([window("Settings", id: 3), first]) == .none)
        for invalid in [window(nil), window(""), window("IINA"), window("Audio.mp3"), window("file:///private/movie.mp4"),
                        window("Clip.mp4", id: 0), window("Clip.mp4", alpha: 0), window("Clip.mp4", visible: false),
                        window("Clip.mp4", level: 3), window("Clip.mp4", pid: 21)] {
            precondition(match([invalid]) == .none)
        }

        precondition(target.isMovieWindow(in: [first]))
        precondition(!target.isMovieWindow(in: [window("Settings"), second]))
        precondition(!target.isMovieWindow(in: [window("Music.mp3")]))
        precondition(!target.isMovieWindow(in: [window("Same ID.mov", pid: 21)]))

        var watch = AppWatch()
        func observe(_ value: AppWindow.Match) -> AppWindow? { watch.observe(value, frontPID: 20, bundle: AppWindow.iina, now: 10) }
        precondition(observe(.single(target)) == nil)
        precondition(observe(.none) == nil)
        precondition(observe(.single(target)) == nil)
        precondition(observe(.single(target)) == target)
        let old = watch.ticket
        precondition(old != nil && observe(.single(target)) == nil)
        watch.cancel()
        precondition(watch.ticket == nil && observe(.single(target)) == nil)
        precondition(observe(.single(target)) == target && watch.ticket != old)
        watch.cancel(stopping: target)
        precondition(observe(.single(target)) == nil && observe(.single(target)) == nil)
        precondition(observe(.ambiguous) == nil && watch.needsChoice(20))
        precondition(observe(match([second])) == nil && observe(match([second])) == nil)
        let reopened = AppWindow(id: 1, pid: 42, bundle: AppWindow.iina)
        precondition(observe(.single(reopened)) == nil && observe(.single(reopened)) == reopened)
        watch = AppWatch()
        precondition(observe(match([second])) == nil && observe(match([second]))?.id == 2)

        // An existing session also sees the second player, including when
        // the first is hidden by IINA instead of being destroyed.
        watch.cancel()
        precondition(watch.track(target, in: [first, second])?.id == first.id)
        let hidden = window("Episode 01.MKV", visible: false)
        precondition(watch.track(target, in: [hidden, second])?.onscreen == false)
        watch.cancel()
        precondition(watch.needsChoice(20))
        precondition(observe(match([second])) == nil && observe(match([second])) == nil)
        watch = AppWatch()
        precondition(watch.track(target, in: [first, floating])?.id == first.id && watch.needsChoice(20))
        watch = AppWatch()
        precondition(watch.track(target, in: [first])?.name == first.name)
        precondition(watch.track(target, in: [window("IINA")])?.name == "IINA")
        precondition(watch.track(target, in: []) == nil)
        let next = window("Episode 03.MP4")
        precondition(watch.track(target, in: [next])?.name == next.name)
        watch.cancel()
        precondition(observe(match([next])) == nil && observe(match([next])) == target)
        watch.cancel(stopping: target)
        precondition(observe(match([next])) == nil && observe(match([next])) == nil)

        // Everywhere else the app itself says whether it is playing, and its front window is the picture.
        let browser = "com.apple.Safari"
        func other(_ windows: [Window]) -> AppWindow.Match { AppWindow.match(windows, pid: 20, bundle: browser) }
        let page = AppWindow(id: 1, pid: 20, bundle: browser)
        let background = AppPoll(page)
        background.frontApp = ("com.apple.finder", 22)
        background.poll(1)
        precondition(!background.capture.running, "An onscreen but background window is still being captured")
        let newPage = window("Any page", id: 2)
        // Stop a manually chosen browser video before the first automatic
        // session. Minimizing it does not transfer its display assertion.
        let manualBrowser = AppPoll(page)
        manualBrowser.autoPrevious = nil
        manualBrowser.appWatch = AppWatch()
        manualBrowser.stopImmediately(suppressAuto: true)
        manualBrowser.windows = [hidden, newPage]
        manualBrowser.poll(3)
        precondition(manualBrowser.requested == nil && manualBrowser.appWatch.needsChoice(20),
                     "A second browser window inherited playback after a manual stop")
        manualBrowser.playing = false
        manualBrowser.poll(6)
        manualBrowser.playing = true
        manualBrowser.poll(2)
        precondition(manualBrowser.requested?.id == 2, "A new play did not release the stopped browser")

        // Looking at another remembered app must not pick an IINA movie.
        var independent = AppWatch()
        let otherPID: pid_t = 32
        _ = independent.observe(.ambiguous, frontPID: target.pid, bundle: target.bundle, now: 1)
        _ = independent.observe(.ambiguous, frontPID: otherPID, bundle: browser, now: 2)
        _ = independent.observe(.idle, frontPID: otherPID, bundle: browser, now: 3)
        let remaining = AppWindow(id: 2, pid: target.pid, bundle: target.bundle)
        for time in [4.0, 4.7] {
            let picked = independent.observe(.single(remaining), frontPID: remaining.pid, bundle: remaining.bundle, now: time)
            precondition(picked == nil, "Another browser cleared the explicit movie choice")
        }
        precondition(independent.needsChoice(target.pid) && !independent.needsChoice(otherPID))
        independent.processEnded(target.pid)
        precondition(!independent.needsChoice(target.pid))
        let competing = AppPoll(page)
        let browserOnly = competing.appRules
        competing.appRules.set(AppRule(bundle: AppWindow.iina, name: "IINA", profile: EnhancementProfile()))
        competing.changeRules(browserOnly)
        competing.windows = [newPage, first]
        competing.competingWindow = newPage.id
        competing.poll(1)
        precondition(competing.capture.running, "A single observation is not a stable window change")
        competing.poll(1)
        precondition(!competing.capture.running && competing.selectedAppWindow == nil,
                     "An automatic session kept capturing a background browser window")
        competing.windows = [newPage, hidden]
        competing.poll(4)
        precondition(competing.requested == nil && competing.appWatch.needsChoice(20),
                     "The background video's display assertion moved to a different browser window")
        competing.playing = false
        competing.poll(3)
        competing.playing = nil
        competing.poll(5)
        competing.playing = false
        competing.poll(3)
        competing.playing = true
        competing.poll(3)
        precondition(competing.requested == nil, "Unknown activity counted towards a sustained pause")
        competing.playing = false
        competing.poll(6)
        competing.playing = true
        competing.poll(2)
        precondition(competing.requested == AppWindow(id: 2, pid: 20, bundle: browser))

        let back = AppPoll(page)
        back.windows = [hidden, newPage]
        back.poll(4)
        precondition(!back.capture.running && back.requested == nil)
        back.windows = [first]
        back.poll(2)
        precondition(back.requested == page)

        let starting = AppPoll(page)
        starting.autoStarting = starting.clock
        starting.windows = [newPage, first]
        starting.competingWindow = newPage.id
        starting.poll(1)
        starting.windows = [hidden, newPage]
        starting.poll(3)
        precondition(starting.requested == nil, "The browser handed playback to another window during startup")

        for switchApp in [false, true] {
            let departed = AppPoll(page)
            if switchApp { departed.frontApp = ("com.apple.finder", 22) } else { departed.windows = [hidden] }
            departed.poll(3)
            departed.frontApp = (page.bundle, page.pid)
            departed.windows = [hidden, newPage]
            departed.poll(3)
            precondition(departed.requested == nil, "A later window inherited an ongoing background video")
        }

        let newPlayback = AppPoll(page)
        newPlayback.playing = false
        newPlayback.poll(6)
        newPlayback.playing = true
        newPlayback.windows = [hidden, newPage]
        newPlayback.poll(2)
        precondition(newPlayback.requested?.id == 2, "A confirmed pause failed to release the old browser window")

        var relaunch = AppWatch()
        relaunch.bindBrowser(page)
        let fresh = AppWindow(id: 2, pid: 44, bundle: browser)
        precondition(relaunch.observe(.single(fresh), frontPID: 44, bundle: browser, now: 10) == nil)
        precondition(relaunch.observe(.single(fresh), frontPID: 44, bundle: browser, now: 11) == fresh)

        let separate = AppPoll(page)
        separate.windows = [hidden, newPage]
        separate.poll(1)
        let secondBrowser = AppWindow(id: 3, pid: 21, bundle: "example.other.browser")
        var twoStops = AppWatch()
        twoStops.cancel(stopping: page)
        twoStops.cancel(stopping: secondBrowser)
        for source in [page, secondBrowser] {
            for time in [30.0, 30.7] {
                let picked = twoStops.observe(.single(source), frontPID: source.pid, bundle: source.bundle, now: time)
                precondition(picked == nil, "Stopping a second app restarted the first one")
            }
        }
        let secondPage = AppWindow(id: 2, pid: page.pid, bundle: page.bundle)
        var shortcutStop = AppWatch()
        shortcutStop.bindBrowser(page)
        shortcutStop.cancel(stopping: secondPage, browser: true)
        _ = shortcutStop.observe(.single(page), frontPID: page.pid, bundle: browser, now: 1)
        precondition(shortcutStop.observe(.single(page), frontPID: page.pid, bundle: browser, now: 2) == page,
                     "Cancelling a shortcut in another window displaced the original video")
        twoStops.cancel(stopping: secondPage)
        precondition(twoStops.stopped == [page, secondPage, secondBrowser])
        for time in [35.0, 37.9] {
            _ = twoStops.observe(.idle, frontPID: page.pid, bundle: page.bundle, now: time)
        }
        precondition(twoStops.stopped == [page, secondPage, secondBrowser])
        _ = twoStops.observe(.idle, frontPID: page.pid, bundle: page.bundle, now: 38)
        precondition(twoStops.stopped == [secondBrowser], "A confirmed pause also released another app")
        _ = twoStops.observe(.single(page), frontPID: page.pid, bundle: page.bundle, now: 39)
        precondition(twoStops.observe(.single(page), frontPID: page.pid, bundle: page.bundle, now: 40) == page)
        let currentTicket = twoStops.ticket
        twoStops.processEnded(secondBrowser.pid)
        precondition(twoStops.stopped.isEmpty && currentTicket != nil && twoStops.ticket == currentTicket)
        twoStops.processEnded(page.pid)
        precondition(twoStops.ticket == nil)

        var exited = AppWatch()
        exited.bindBrowser(page)
        exited.cancel(stopping: page)
        exited.cancel(stopping: secondBrowser)
        exited.processEnded(page.pid)
        precondition(exited.stopped == [secondBrowser])
        _ = exited.observe(.single(secondPage), frontPID: page.pid, bundle: page.bundle, now: 50)
        precondition(exited.observe(.single(secondPage), frontPID: page.pid, bundle: page.bundle, now: 51) == secondPage)
        exited.cancel(stopping: page)
        exited.retainRules(browserOnly)
        precondition(exited.stopped == [page])
        exited.processEnded(page.pid)
        for pid: pid_t in 100...199 {
            exited.cancel(stopping: AppWindow(id: 3, pid: pid, bundle: browser))
            exited.processEnded(pid)
        }
        precondition(exited.stopped.isEmpty, "Manual stop records survived process exits")

        var interruptedChoice = AppWatch()
        interruptedChoice.cancel(stopping: page)
        for (index, observed) in [secondPage, page, secondPage].enumerated() {
            precondition(interruptedChoice.observe(.single(observed), frontPID: page.pid,
                                                   bundle: page.bundle, now: Double(index)) == nil)
        }
        precondition(interruptedChoice.observe(.single(secondPage), frontPID: page.pid,
                                               bundle: page.bundle, now: 3) == secondPage)
        separate.appWatch.cancel(stopping: secondBrowser)
        for time in [10.0, 11, 12, 12.8] {
            _ = separate.appWatch.observe(.idle, frontPID: page.pid, bundle: page.bundle, now: time)
        }
        _ = separate.appWatch.observe(.idle, frontPID: secondBrowser.pid, bundle: secondBrowser.bundle, now: 13.5)
        precondition(separate.appWatch.stopped == [secondBrowser], "Idle time leaked between different browsers")

        let temporary = AppPoll(page)
        temporary.competingWindow = newPage.id
        temporary.windows = [newPage, first]
        temporary.poll(1)
        temporary.competingWindow = nil
        temporary.poll(2)
        temporary.competingWindow = newPage.id
        temporary.poll(1)
        precondition(temporary.capture.running, "Nonconsecutive changes stopped the original")
        for ignored in [window("", id: 2, width: 1440, height: 88), window("Menu", id: 2, level: 3),
                        window("Overlay", id: 2, alpha: 0), window("Other app", id: 2, pid: 21),
                        window("Offscreen", id: 2, visible: false)] {
            temporary.windows = [ignored, first]
            temporary.poll(3)
            precondition(temporary.capture.running)
        }

        for test in [AppPoll(page), AppPoll(AppWindow(id: 1, pid: 20, bundle: "example.game"))] {
            if test.selectedAppWindow == page { test.autoPrevious = nil }
            test.windows = [newPage, first]
            test.competingWindow = newPage.id
            test.poll(4)
            precondition(test.capture.running, "Competition affected a manual session or an unrelated app")
        }
        precondition(AppActivity.handlesWebLinks([["CFBundleURLSchemes": ["HTTP"]], ["CFBundleURLSchemes": ["https"]]]))
        precondition(!AppActivity.handlesWebLinks([["CFBundleURLSchemes": ["example-player"]]]))
        precondition(AppActivity.playback(in: nil, pid: 20) == nil)
        precondition(AppActivity.playback(in: ["bad": "snapshot"] as CFDictionary, pid: 20) == nil)
        precondition(AppActivity.playback(in: [:] as CFDictionary, pid: 20) == false)
        let unknown = AppPoll(page)
        unknown.playing = false
        unknown.poll(4)
        unknown.playing = nil
        unknown.poll(6)
        unknown.playing = false
        unknown.poll(3)
        precondition(unknown.capture.running, "An unknown power assertion ended a running session")
        unknown.stopImmediately(suppressAuto: true)
        unknown.playing = nil
        unknown.poll(7)
        unknown.playing = true
        unknown.poll(3)
        precondition(unknown.appWatch.stopped == [page] && unknown.requested == nil)
        let paused = AppPoll(target)
        paused.playing = false
        paused.poll(3)
        precondition(paused.capture.running)
        paused.playing = true
        paused.poll(1)
        paused.playing = false
        paused.poll(6)
        precondition(!paused.capture.running, "An IINA movie title survived a sustained pause")
        paused.poll(6)
        precondition(paused.requested == nil)
        paused.playing = true
        paused.poll(2)
        precondition(paused.requested == target)
        let stopped = AppPoll(page)
        stopped.stopImmediately(suppressAuto: true)
        stopped.appRules.set(AppRule(bundle: AppWindow.iina, name: "IINA", profile: EnhancementProfile()))
        stopped.changeRules(browserOnly)
        precondition(stopped.appWatch.stopped == [page])
        stopped.playing = false
        stopped.poll(1)
        stopped.playing = true
        stopped.poll(3)
        precondition(stopped.requested == nil, "A brief signal gap cancelled a manual stop")
        stopped.playing = false
        stopped.poll(6)
        stopped.playing = true
        stopped.poll(2)
        precondition(stopped.requested == page)
        let manualIINA = AppPoll(target)
        manualIINA.autoPrevious = nil
        manualIINA.frontApp = (browser, 22)
        manualIINA.appRules.set(AppRule(bundle: browser, name: "test", profile: EnhancementProfile()))
        manualIINA.windows?.append(window("Browser", id: 2, pid: 22))
        manualIINA.poll(6)
        precondition(manualIINA.capture.running && manualIINA.requested == nil)
        manualIINA.stopImmediately(suppressAuto: true)
        manualIINA.poll(2)
        precondition(manualIINA.requested?.pid == 22, "Stopped IINA must not block a remembered browser")
        precondition(other([window("Any page")]) == .single(page))
        precondition(other([window("", id: 9, width: 1440, height: 88), window(nil)]) == .single(page))
        precondition(other([window("Page"), window("Other Space", id: 2, visible: false)]) == .single(page))
        precondition(other([window("Page"), window("Second", id: 2)]) == .ambiguous)
        precondition(other([window("Tiny", width: 300, height: 200)]) == .none && other([]) == .none)
        watch = AppWatch()
        func see(_ value: AppWindow.Match, now: TimeInterval = 10) -> AppWindow? {
            watch.observe(value, frontPID: 20, bundle: browser, now: now)
        }
        precondition(see(.single(page)) == nil && see(.single(page)) == page)
        watch.cancel(stopping: page)
        precondition(see(.single(page)) == nil && see(.single(page)) == nil) // stopped by hand while it plays
        precondition(see(.none) == nil && see(.none, now: 20) == nil && watch.stopped == [page])
        precondition(see(.idle, now: 21) == nil && see(.idle, now: 23.9) == nil)
        precondition(see(.single(page), now: 24) == nil && see(.single(page), now: 25) == nil)
        precondition(see(.idle, now: 26) == nil && see(.idle, now: 29) == nil && watch.stopped.isEmpty)
        precondition(see(.single(page)) == nil && see(.single(page)) == page)
        watch.cancel()
        precondition(see(.ambiguous) == nil && watch.needsChoice(20))
        precondition(see(.single(page)) == nil && see(.single(page)) == page && !watch.needsChoice(20))
        watch.cancel()
        precondition(!watch.ended(playing: false, now: 10) && !watch.ended(playing: false, now: 12))
        precondition(!watch.ended(playing: true, now: 12.5) && !watch.ended(playing: false, now: 13))
        precondition(!watch.ended(playing: false, now: 15.9) && watch.ended(playing: false, now: 16))

        func assertion(_ type: String, level: Int = 255, behalf: Int? = nil) -> [String: Any] {
            var entry: [String: Any] = ["AssertType": type, "AssertLevel": level]
            entry["AssertionOnBehalfOfPID"] = behalf
            return entry
        }
        // Types as reported by Safari's engine and by Chrome.
        precondition(AppActivity.holdsDisplay([20: [assertion("PreventUserIdleDisplaySleep")]], pid: 20))
        precondition(AppActivity.holdsDisplay([20: [assertion("NoIdleSleepAssertion"), assertion("NoDisplaySleepAssertion")]], pid: 20))
        precondition(AppActivity.holdsDisplay([7: [assertion("PreventUserIdleDisplaySleep", behalf: 20)]], pid: 20))
        precondition(!AppActivity.holdsDisplay([20: [assertion("PreventUserIdleSystemSleep")]], pid: 20)) // audio only
        precondition(!AppActivity.holdsDisplay([20: [assertion("PreventUserIdleDisplaySleep", level: 0)]], pid: 20))
        precondition(!AppActivity.holdsDisplay([21: [assertion("PreventUserIdleDisplaySleep")]], pid: 20))

        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        EnhancementProfileStore.testDirectory = directory
        precondition(AppRules.load() == AppRules())
        var source = EnhancementProfile()
        source.configID = "custom:private"
        source.configName = "private"
        source.sourceTitle = "/private/Movie.mp4"
        source.recents = [.init(kind: "window", title: "private", bundleIdentifier: "private")]
        source.sourceWindowPreset = 720
        source.windowOutputMode = "relative"
        source.outputDisplayID = 9
        source.outputFullscreen = true
        source.rate = .multiplier(3)
        source.scaleEnabled = true
        source.srInputPreset = 480
        source.captureLimit = "30"
        source.lowLatencyProcessingPreset = 720
        try EnhancementProfileStore.saveCurrent(source)
        let original = try Data(contentsOf: EnhancementProfileStore.fileURL())
        var rules = AppRules()
        rules.set(AppRule(bundle: AppWindow.iina, name: "IINA", profile: source))
        var effects = source
        effects.interpolationEnabled = false
        effects.scaleEnabled = false
        effects.liveLook = LiveLook(enabled: true, scanlines: true, grid: true, sharpness: 15, hdr: true)
        rules.set(AppRule(bundle: browser, name: "Safari", profile: effects))
        try AppRules.save(rules)
        let effectsRule = AppRules.load().rule(for: browser)?.quality
        precondition(effectsRule?.liveLook == effects.liveLook && effectsRule?.hasEnhancement == true)
        precondition(effectsRule?.scaleEnabled == false && effectsRule?.interpolationEnabled == false)
        var game = source
        game.scaleEnabled = false
        game.liveContent = .predictiveGame
        game.predictionPercent = 65
        game.chooseGameOutput(48)
        game.mouseWarpEnabled = true
        game.measureMouseLatency = true
        let unbound = AppRule(bundle: browser, name: "Safari", profile: game)
        precondition(unbound.quality.mouseWarpEnabled == nil && unbound.quality.measureMouseLatency == nil)
        game.mouseSettingsBundle = browser
        let differentApp = AppRule(bundle: AppWindow.iina, name: "IINA", profile: game)
        precondition(differentApp.quality.mouseWarpEnabled == nil && differentApp.quality.measureMouseLatency == nil)
        precondition(differentApp.quality.mouseSettingsBundle == nil)
        game.liveSpatialScaler = ScalerSelection.metalFX
        game.liveMetalFXDenoising = "light"
        game.fileMetalFXDenoising = "strong"
        rules.set(AppRule(bundle: browser, name: "Safari", profile: game))
        try AppRules.save(rules)
        let decoded = AppRules.load()
        precondition(decoded == rules && !decoded.paused && decoded.apps.count == 2)
        precondition(decoded.rule(for: browser)?.quality.scaleEnabled == false && decoded.rule(for: "other") == nil)
        precondition(decoded.rule(for: browser)?.quality.liveSpatialScaler == ScalerSelection.metalFX)
        precondition(decoded.rule(for: browser)?.quality.liveMetalFXDenoising == "light")
        precondition(decoded.rule(for: browser)?.quality.fileMetalFXDenoising == nil)
        precondition(decoded.rule(for: browser)?.quality.liveContent == .predictiveGame)
        precondition(decoded.rule(for: browser)?.quality.predictionPercent == 65)
        precondition(decoded.rule(for: browser)?.quality.gameAdaptiveRate == true)
        precondition(decoded.rule(for: browser)?.quality.gameTargetFPS == 48)
        precondition(decoded.rule(for: browser)?.quality.mouseWarpEnabled == true)
        precondition(decoded.rule(for: browser)?.quality.measureMouseLatency == true)
        let saved = decoded.rule(for: AppWindow.iina)!.quality
        precondition(saved.rate == source.rate && saved.scaleEnabled && saved.srInputPreset == 480)
        precondition(saved.captureLimit == "30" && saved.lowLatencyProcessingPreset == 720)
        precondition(saved.outputDisplayID == 0 && !saved.outputFullscreen && saved.windowOutputMode == "follow")
        precondition(saved.sourceWindowPreset == 0 && saved.sourceTitle.isEmpty && saved.recents.isEmpty)
        let file = directory.appendingPathComponent("AppAutoEnhancement.json")
        let encoded = try String(contentsOf: file, encoding: .utf8)
        precondition(!encoded.contains("private"))
        rules.paused = true
        rules.remove(browser)
        try AppRules.save(rules)
        precondition(AppRules.load() == rules && rules.paused)
        try Data("invalid".utf8).write(to: file)
        precondition(AppRules.load() == AppRules())
        rules.remove(AppWindow.iina)
        try AppRules.save(rules)
        precondition(!rules.paused && !FileManager.default.fileExists(atPath: file.path))

        // The rule saved by 0.20.0 keeps working and moves into the new file.
        let legacy = directory.appendingPathComponent("IINAAutoEnhancement.json")
        let picture = try JSONSerialization.jsonObject(with: JSONEncoder().encode(source))
        try JSONSerialization.data(withJSONObject: ["paused": true, "quality": picture]).write(to: legacy)
        let migrated = AppRules.load()
        precondition(migrated.paused && migrated.apps.map(\.name) == ["IINA"] && migrated.apps[0].quality.srInputPreset == 480)
        try AppRules.save(migrated)
        precondition(!FileManager.default.fileExists(atPath: legacy.path) && AppRules.load() == migrated)
        try AppRules.save(AppRules())
        let after = try Data(contentsOf: EnhancementProfileStore.fileURL())
        precondition(original == after)

        var previous: EnhancementProfile? = source
        try AppRules.saveAppearance("dark", in: &previous)
        source.appearance = "dark"
        precondition(previous == source)
        let manual = try JSONDecoder().decode(EnhancementProfile.self, from: Data(contentsOf: EnhancementProfileStore.fileURL()))
        precondition(manual == source)
        print("App selection, browser ownership, focus loss, pause, manual stops, process exit, handoff, persistence and migration passed.")
    }
}
