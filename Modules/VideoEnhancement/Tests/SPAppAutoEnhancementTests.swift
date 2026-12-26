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
    var frontApp: (bundleIdentifier: String?, processIdentifier: pid_t)?
    var windows: [TargetOverlayPolicy.WindowMetadata]?
    var clock = 10.0, autoNextCheck = 0.0
    var autoPrevious: Int? = 1, autoStarting: Double?
    var playing = true, isEnhancing = true, delayedWindowSelection = false
    var selectedAppWindow: AppWindow?
    var appWatch = AppWatch(), appRules = AppRules()
    var activeSourceTitle = "video.mkv", liveApplyFailure = ""
    var profile = 1
    var availableForApps: Bool { !capture.running }
    var requested: AppWindow?

    init(_ target: AppWindow) {
        selectedAppWindow = target
        frontApp = (target.bundle, target.pid)
        windows = [AppAutoTests.window(activeSourceTitle, id: target.id, pid: target.pid)]
        appRules.set(AppRule(bundle: target.bundle, name: "test", profile: EnhancementProfile()))
    }
    func foreground(_ bundle: String) -> AppWindow.Match {
        guard let app = frontApp, app.bundleIdentifier == bundle else { return .none }
        guard playing else { return .idle }
        return AppWindow.match(windows ?? [], pid: app.processIdentifier, bundle: bundle)
    }
    func isActive(_ target: AppWindow) -> Bool { playing }
    func applyAfterCountdown(snapshot: Int) {}
    func showSourceTitle(_ title: String) { activeSourceTitle = title }
    func clearAutomaticSource() { selectedAppWindow = nil }
    func finishAutomaticSource() { stopImmediately(); clearAutomaticSource() }
    func stopImmediately(suppressAuto: Bool = false) {
        appWatch.cancel(stopping: suppressAuto ? selectedAppWindow : nil)
        if autoPrevious != nil { clearAutomaticSource() }
        capture.running = false
        autoPrevious = nil
    }
    func poll(_ times: Int) {
        for _ in 0..<times { clock += 0.7; tick() }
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
        precondition(see(.none) == nil && see(.none, now: 20) == nil && watch.stopped == page)
        precondition(see(.idle, now: 21) == nil && see(.idle, now: 23.9) == nil)
        precondition(see(.single(page), now: 24) == nil && see(.single(page), now: 25) == nil)
        precondition(see(.idle, now: 26) == nil && see(.idle, now: 29) == nil && watch.stopped == nil)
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
        var game = source
        game.scaleEnabled = false
        rules.set(AppRule(bundle: browser, name: "Safari", profile: game))
        try AppRules.save(rules)
        let decoded = AppRules.load()
        precondition(decoded == rules && !decoded.paused && decoded.apps.count == 2)
        precondition(decoded.rule(for: browser)?.quality.scaleEnabled == false && decoded.rule(for: "other") == nil)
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
        print("App selection, focus loss, pause, manual stop, handoff, persistence and migration passed.")
    }
}
