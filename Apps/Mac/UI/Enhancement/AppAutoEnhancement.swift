import AppKit
import IOKit.pwr_mgt
@preconcurrency import ScreenCaptureKit

/// Picture settings remembered for one app. The selected movie, its window and the
/// user's other profiles belong to the original, manual session.
struct AppRule: Codable, Equatable {
    let bundle: String
    let name: String
    private(set) var quality: EnhancementProfile

    static func isTemporary(_ configID: String?) -> Bool { configID?.hasPrefix("auto:") == true }

    init(bundle: String, name: String, profile: EnhancementProfile) {
        self.bundle = bundle
        self.name = name
        var copy = EnhancementProfile()
        copy.configID = "auto:" + bundle
        copy.configName = name
        copy.interpolationEnabled = profile.interpolationEnabled
        copy.interpolationEngineID = profile.interpolationEngineID
        copy.interpolationQuality = profile.interpolationQuality
        copy.modelID = profile.modelID
        copy.rate = profile.rate
        copy.liveContent = profile.liveContent
        copy.predictionPercent = profile.predictionPercent
        copy.automaticPrediction = profile.automaticPrediction
        copy.neuralMotion = profile.neuralMotion
        copy.gameAdaptiveRate = profile.gameAdaptiveRate
        copy.gameTargetFPS = profile.gameTargetFPS
        if !bundle.isEmpty && profile.mouseSettingsBundle == bundle {
            copy.mouseSettingsBundle = bundle
            copy.mouseWarpEnabled = profile.mouseWarpEnabled
            copy.measureMouseLatency = profile.measureMouseLatency
        }
        copy.lowLatencyProcessingPreset = profile.lowLatencyProcessingPreset
        copy.tierID = profile.tierID
        copy.captureLimit = profile.captureLimit
        copy.scaleEnabled = profile.scaleEnabled
        copy.scaleEngineID = profile.scaleEngineID
        copy.liveSpatialScaler = profile.liveSpatialScaler
        copy.liveMetalFXDenoising = profile.liveMetalFXDenoising
        copy.scaleQualityID = profile.scaleQualityID
        copy.liveLook = profile.liveLook
        copy.srInputPreset = profile.srInputPreset
        copy.efficientScaling = profile.efficientScaling
        copy.outputWidth = profile.outputWidth
        copy.outputHeight = profile.outputHeight
        quality = copy
    }
}

struct AppRules: Equatable {
    var paused = false
    private(set) var apps: [AppRule] = []

    func rule(for bundle: String?) -> AppRule? { apps.first { $0.bundle == bundle } }

    mutating func set(_ rule: AppRule) {
        if let index = apps.firstIndex(where: { $0.bundle == rule.bundle }) { apps[index] = rule } else { apps.append(rule) }
    }

    mutating func remove(_ bundle: String) {
        apps.removeAll { $0.bundle == bundle }
        if apps.isEmpty { paused = false }
    }

    /// Changes to global appearance also apply after the temporary
    /// session ends. Never copy the temporary source or picture settings back.
    static func saveAppearance(_ appearance: String, in previous: inout EnhancementProfile?) throws {
        guard var manual = previous, manual.appearance != appearance else { return }
        manual.appearance = appearance
        try EnhancementProfileStore.save(manual)
        previous = manual
    }

    private static var folder: URL { EnhancementProfileStore.fileURL().deletingLastPathComponent() }
    private static var url: URL { folder.appendingPathComponent("AppAutoEnhancement.json") }
    /// Written before 0.21.0, when IINA was the only app. Read once, then replaced.
    private static var iinaURL: URL { folder.appendingPathComponent("IINAAutoEnhancement.json") }

    private static func object(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    // Read the picture settings through the store, which also updates rules saved by older versions.
    private static func rule(bundle: String, name: String, picture: Any?) -> AppRule? {
        guard let picture, let body = try? JSONSerialization.data(withJSONObject: picture),
              let quality = EnhancementProfileStore.decode(body, fallbackName: name),
              quality.hasEnhancement else { return nil }
        return AppRule(bundle: bundle, name: name, profile: quality)
    }

    static func load() -> Self {
        var rules = Self()
        if let saved = object(url) {
            rules.paused = saved["paused"] as? Bool ?? false
            for app in saved["apps"] as? [[String: Any]] ?? [] {
                guard let bundle = app["bundle"] as? String, !bundle.isEmpty, let name = app["name"] as? String,
                      let rule = rule(bundle: bundle, name: name, picture: app["quality"]) else { continue }
                rules.set(rule)
            }
        } else if let saved = object(iinaURL),
                  let rule = rule(bundle: AppWindow.iina, name: "IINA", picture: saved["quality"]) {
            rules.paused = saved["paused"] as? Bool ?? false
            rules.set(rule)
        }
        return rules
    }

    static func save(_ rules: Self) throws {
        struct File: Encodable { let paused: Bool; let apps: [AppRule] }
        let files = FileManager.default
        if rules.apps.isEmpty {
            for old in [url, iinaURL] where files.fileExists(atPath: old.path) { try files.removeItem(at: old) }
            return
        }
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(File(paused: rules.paused, apps: rules.apps)).write(to: url, options: .atomic)
        if files.fileExists(atPath: iinaURL.path) { try files.removeItem(at: iinaURL) }
    }
}

/// Whether an app is showing video or running a game right now.
enum AppActivity {
    /// The assertion belongs to a process, not to a particular window or tab.
    /// An unavailable snapshot cannot confirm a pause.
    static func playsVideo(_ pid: pid_t) -> Bool? {
        var result: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&result) == kIOReturnSuccess else { return nil }
        return playback(in: result?.takeRetainedValue(), pid: pid)
    }

    static func playback(in snapshot: CFDictionary?, pid: pid_t) -> Bool? {
        guard let all = snapshot as? [NSNumber: [[String: Any]]] else { return nil }
        return holdsDisplay(all, pid: pid)
    }

    @MainActor static func active(_ app: NSRunningApplication) -> Bool? {
        let video = playsVideo(app.processIdentifier)
        if video == true || isGame(app) { return true }
        return video
    }

    /// Use the app's declared URL handlers, without inspecting page titles or browsing history.
    static func handlesWebLinks(_ types: [[String: Any]]) -> Bool {
        let schemes = types.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }.map { $0.lowercased() }
        return schemes.contains("http") && schemes.contains("https")
    }

    @MainActor static func isBrowser(_ app: NSRunningApplication) -> Bool {
        guard let url = app.bundleURL,
              let types = Bundle(url: url)?.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]]
        else { return false }
        return handlesWebLinks(types) && !isGame(app)
    }

    static func holdsDisplay(_ all: [NSNumber: [[String: Any]]], pid: pid_t) -> Bool {
        let types = [kIOPMAssertionTypePreventUserIdleDisplaySleep, kIOPMAssertionTypeNoDisplaySleep]
        return all.contains { owner, assertions in
            assertions.contains {
                let holder = ($0["AssertionOnBehalfOfPID"] as? NSNumber) ?? owner
                return holder.int32Value == pid && ($0[kIOPMAssertionLevelKey] as? NSNumber)?.intValue ?? 0 > 0 &&
                    types.contains($0[kIOPMAssertionTypeKey] as? String ?? "")
            }
        }
    }

    /// Games rarely say anything about the display. Their category does.
    @MainActor static func isGame(_ app: NSRunningApplication) -> Bool {
        guard let url = app.bundleURL, let info = Bundle(url: url)?.infoDictionary else { return false }
        return (info["LSApplicationCategoryType"] as? String)?.hasSuffix("games") == true || info["GCSupportsGameMode"] as? Bool == true
    }
}

struct AppWindow: Hashable {
    static let iina = "com.colliderli.iina"
    private static let extensions = Set(SPDefaultPlayer.formats.filter(\.isVideo).flatMap(\.exts))
    let id: CGWindowID
    let pid: pid_t
    let bundle: String

    enum Match: Equatable {
        case none, idle, ambiguous, single(AppWindow)
    }

    static func isMovie(_ title: String?) -> Bool {
        guard let title, !title.contains("/") else { return false }
        return extensions.contains((title as NSString).pathExtension.lowercased())
    }

    /// IINA's title identifies its movie window, but does not tell us whether playback is paused.
    var namesMovies: Bool { bundle == Self.iina }

    /// A floating, minimized or off-Space movie still makes the choice
    /// ambiguous, even though it cannot itself be picked automatically.
    static func movies(_ windows: [TargetOverlayPolicy.WindowMetadata], pid: pid_t) -> [TargetOverlayPolicy.WindowMetadata] {
        windows.filter { $0.owner == pid && $0.id != 0 && ($0.alpha ?? 1) > 0 && isMovie($0.name) }
    }

    // Fullscreen browsers keep their toolbar in a second, short window.
    fileprivate static func picture(_ window: TargetOverlayPolicy.WindowMetadata) -> Bool {
        window.bounds.width >= 320 && window.bounds.height > 160
    }

    static func match(_ windows: [TargetOverlayPolicy.WindowMetadata], pid: pid_t, bundle: String) -> Match {
        // Same minimum as the manual picker. Screen sharing itself can add
        // a small level-zero indicator in front of the movie.
        let visible = windows.filter {
            $0.owner == pid && $0.id != 0 && $0.layer == 0 && $0.onscreen && ($0.alpha ?? 1) > 0 &&
                $0.bounds.width >= 100 && $0.bounds.height >= 80
        }
        guard bundle == iina else {
            let pictures = visible.filter(picture)
            guard let first = pictures.first else { return .none }
            return pictures.count == 1 ? .single(.init(id: first.id, pid: pid, bundle: bundle)) : .ambiguous
        }
        let candidates = movies(windows, pid: pid)
        guard let movie = candidates.first else { return .none }
        guard candidates.count == 1 else { return .ambiguous }
        guard visible.count == 1, visible.first?.id == movie.id else { return .none }
        return .single(.init(id: movie.id, pid: pid, bundle: bundle))
    }

    @MainActor static func windows(pid: pid_t) -> [TargetOverlayPolicy.WindowMetadata]? {
        guard ScreenCapturePermission.shared.hasAccess,
              let records = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] else { return nil }
        return records.compactMap {
            guard ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid else { return nil }
            return TargetOverlayPolicy.normalizeWindow($0)
        }
    }

    /// Nothing to pick while a remembered app shows neither a movie nor a game.
    @MainActor static func foreground(_ bundle: String) -> Match {
        guard let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier == bundle else { return .none }
        guard let playing = AppActivity.active(app) else { return .none }
        guard playing else { return .idle }
        guard let windows = windows(pid: app.processIdentifier) else { return .none }
        guard NSRunningApplication.runningApplications(withBundleIdentifier: bundle).count == 1 else { return .ambiguous }
        return match(windows, pid: app.processIdentifier, bundle: bundle)
    }

    func isMovieWindow(in windows: [TargetOverlayPolicy.WindowMetadata]) -> Bool {
        windows.contains { $0.id == id && $0.owner == pid && $0.layer == 0 && Self.isMovie($0.name) }
    }

    func verifies(_ window: SCWindow) -> Bool {
        window.windowID == id && window.owningApplication?.processID == pid &&
            window.owningApplication?.bundleIdentifier == bundle && window.windowLayer == 0 &&
            window.isOnScreen && (!namesMovies || Self.isMovie(window.title))
    }
}

/// Keep one lookup in flight. A manual stop applies to this window only, while
/// a menu pause is saved with the rules and survives relaunch.
struct AppWatch {
    private(set) var ticket: UUID?
    private(set) var stopped = Set<AppWindow>()
    private var candidate: AppWindow?
    private var choices: [String: pid_t] = [:]
    private var quietSince: (pid: pid_t?, start: TimeInterval)?
    private var competingID: CGWindowID?
    private var browserChoices: [String: AppWindow] = [:]

    /// Keep the selected browser window through minimization and app switches.
    /// The process can keep its display assertion even with no visible window.
    mutating func bindBrowser(_ target: AppWindow) {
        browserChoices[target.bundle] = target
    }

    /// Forgetting an unrelated app must not release a running browser's
    /// binding or cancel a manual stop in a still-remembered app.
    mutating func retainRules(_ rules: AppRules) {
        cancel()
        browserChoices = browserChoices.filter { rules.rule(for: $0.key) != nil }
        stopped = stopped.filter { rules.rule(for: $0.bundle) != nil }
        choices = choices.filter { rules.rule(for: $0.key) != nil }
    }

    /// A later launch of the same app may reuse both process and window IDs.
    mutating func processEnded(_ pid: pid_t) {
        stopped = stopped.filter { $0.pid != pid }
        browserChoices = browserChoices.filter { $0.value.pid != pid }
        if quietSince?.pid == pid { quietSince = nil }
        choices = choices.filter { $0.value != pid }
        if candidate?.pid == pid {
            candidate = nil
            ticket = nil
        }
    }

    /// IINA may keep a closed window offscreen. Remember other movies even
    /// while one is selected, so closing it never authorizes the next one.
    mutating func track(_ target: AppWindow, in windows: [TargetOverlayPolicy.WindowMetadata],
                        competing: CGWindowID? = nil) -> TargetOverlayPolicy.WindowMetadata? {
        if target.namesMovies, AppWindow.movies(windows, pid: target.pid).contains(where: { $0.id != target.id }) {
            choices[target.bundle] = target.pid
        }
        let current = windows.first { $0.id == target.id && $0.owner == target.pid }
        guard browserChoices[target.bundle] == target else { return current }
        // The full window list confirms identity and visibility, but is not ordered.
        // Startup already requires a single candidate. Once running, only the
        // front-to-back observation can displace a still-visible source.
        guard let competing, competing != 0, competing != target.id, windows.contains(where: {
            $0.id == competing && $0.owner == target.pid && $0.layer == 0 &&
                $0.onscreen && ($0.alpha ?? 1) > 0.01 && AppWindow.picture($0)
        }) else {
            competingID = nil
            return current
        }
        guard competingID == competing else { competingID = competing; return current }
        choices[target.bundle] = target.pid
        return nil
    }

    private func pausedWindow(_ bundle: String, pid: pid_t?) -> AppWindow? {
        if let bound = browserChoices[bundle], bound.pid == pid { return bound }
        return stopped.first { !$0.namesMovies && $0.pid == pid && $0.bundle == bundle }
    }

    mutating func observe(_ match: AppWindow.Match, frontPID: pid_t?, bundle: String, now: TimeInterval) -> AppWindow? {
        guard ticket == nil else { return nil }
        // Ambiguity before a browser starts is temporary. After a confirmed
        // displacement its old playback assertion must not transfer to another window.
        if bundle != AppWindow.iina { choices[bundle] = nil }
        // A missing window or a short seek does not undo a manual stop. Wait for the
        // same sustained pause as an active session before accepting another play.
        if match == .idle, let previous = pausedWindow(bundle, pid: frontPID) {
            _ = ended(playing: false, now: now, target: previous)
        } else {
            quietSince = nil
        }
        switch match {
        case .none, .idle:
            candidate = nil
        case .ambiguous:
            candidate = nil
            choices[bundle] = frontPID
        case .single(let window):
            // A single match also confirms just one running instance of this bundle.
            if browserChoices[bundle]?.pid != window.pid { browserChoices[bundle] = nil }
            if let original = browserChoices[bundle], window != original {
                candidate = nil
                choices[bundle] = frontPID
                return nil
            }
            guard !stopped.contains(window), choices[bundle] != window.pid else {
                candidate = nil
                return nil
            }
            // Wait for the same window in two observations across player startup.
            guard candidate == window else { candidate = window; return nil }
            ticket = UUID()
            return window
        }
        return nil
    }

    func needsChoice(_ pid: pid_t?) -> Bool {
        guard let pid else { return false }
        return choices.values.contains(pid)
    }

    /// Seeking and changing quality drop the signal for a moment, so wait before stopping.
    mutating func ended(playing: Bool?, now: TimeInterval, target: AppWindow? = nil) -> Bool {
        guard playing == false else { quietSince = nil; return false }
        guard let quiet = quietSince, quiet.pid == target?.pid else {
            quietSince = (target?.pid, now)
            return false
        }
        guard now - quiet.start >= 3 else { return false }
        if let target {
            stopped = stopped.filter { $0.pid != target.pid || $0.bundle != target.bundle }
            if browserChoices[target.bundle]?.pid == target.pid { browserChoices[target.bundle] = nil }
        }
        return true
    }

    mutating func cancel(stopping window: AppWindow? = nil, browser: Bool = false) {
        ticket = nil
        candidate = nil
        competingID = nil
        quietSince = nil
        if let window {
            stopped.insert(window)
            // Manual and shortcut sessions may never have started automatically.
            // The browser may still be playing this video in the background.
            if browser, browserChoices[window.bundle]?.pid != window.pid { bindBrowser(window) }
        }
    }
}
