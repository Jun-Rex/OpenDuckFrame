#if !SP_APP_STORE
import AppKit

// ── Software updates (Sparkle 2, configuration-gated and lazy-loaded) ──
//
// Distribution policy: without SUFeedURL and SUPublicEDKey every update path
// stays inactive. The framework is not loaded, no menu item is created, and
// there is no network request or resident updater. Direct-distribution builds
// enable the feature by injecting both keys. App Store builds compile it out.
//
// Keep Sparkle out of the first-frame path. After launch only the
// check runs in the background. Scheduled UI waits for a quiet foreground
// window. The framework owns feed validation, downloads and installation.
@MainActor
enum SPSoftwareUpdater {
    static let availabilityChanged = Notification.Name("SPUpdateAvailabilityChanged")
    private static let availableUpdateKey = "SPAvailableUpdate"

    private static let failureFeedKey = "SPUpdateCheckFailureFeed"
    private static var feed: String? { Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String }
    private static var build: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "" }

    private static func versionLabel(_ name: String?, _ number: String) -> String {
        guard let name, !name.isEmpty, name != number else { return "#\(number)" }
        return "\(name) (\(number))"
    }

    static var currentVersion: String {
        versionLabel(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String, build)
    }

    // Older builds recorded only the build number and feed. Never compare
    // marketing versions to build numbers, or advertise a different feed.
    private static var saved: [String: String]? {
        guard isConfigured, !build.isEmpty,
              let result = UserDefaults.standard.dictionary(forKey: availableUpdateKey) as? [String: String],
              result["feed"] == feed, let number = result["version"], !number.isEmpty,
              number.compare(build, options: .numeric) != .orderedAscending else { return nil }
        return result
    }

    static var hasAvailableUpdate: Bool {
        guard let number = saved?["version"] else { return false }
        return number.compare(build, options: .numeric) == .orderedDescending
    }

    static var latestVersion: String? {
        guard let result = saved, let number = result["version"] else { return nil }
        return number == build ? currentVersion : versionLabel(result["displayVersion"], number)
    }

    static var lastCheckDate: Date? {
        UserDefaults.standard.object(forKey: "SULastCheckTime") as? Date
    }

    private(set) static var isChecking = false
    static var canCheckForUpdates: Bool {
        guard isConfigured, !isChecking else { return false }
        guard let updater else { return true }
        return updater.value(forKey: "canCheckForUpdates") as? Bool == true
    }

    static var lastCheckFailed: Bool {
        guard let feed, !isChecking else { return false }
        return UserDefaults.standard.string(forKey: failureFeedKey) == feed
    }

    private static func changed() {
        NotificationCenter.default.post(name: availabilityChanged, object: nil)
    }

    fileprivate static func beganChecking() {
        isChecking = true
        changed()
    }

    fileprivate static func found(_ item: NSObject) {
        guard let version = item.value(forKey: "versionString") as? String, !version.isEmpty else { return }
        record(version, display: item.value(forKey: "displayVersionString") as? String)
    }

    fileprivate static func noUpdate(_ error: NSError) {
        // Sparkle also sends this callback for incompatible OS/hardware.
        // Only the explicit 'on latest version' result confirms our build.
        let current = (error.userInfo["SUNoUpdateFoundReason"] as? Int) == 1
        record(current ? build : nil)
    }

    fileprivate static func record(_ number: String?, display: String? = nil) {
        if let number, let feed {
            var result = ["version": number, "feed": feed]
            result["displayVersion"] = display
            UserDefaults.standard.set(result, forKey: availableUpdateKey)
        } else {
            UserDefaults.standard.removeObject(forKey: availableUpdateKey)
            waitingToShow = false
        }
        isChecking = false
        UserDefaults.standard.removeObject(forKey: failureFeedKey)
        changed()
    }

    fileprivate static func finished(_ error: NSError?) {
        waitingToShow = false
        // A decision about an already-found download is not a failed check.
        // Retain the last verified result across transport/signature errors.
        if isChecking, let error,
           !(error.domain == "SUSparkleErrorDomain" && [1001, 4007, 4008].contains(error.code)) {
            UserDefaults.standard.set(feed, forKey: failureFeedKey)
        }
        isChecking = false
        changed()
    }

    /// Enable only when both the appcast URL and EdDSA public key are present.
    /// This reads Info.plist only, so menu construction can call it safely.
    nonisolated static var isConfigured: Bool {
        let info = Bundle.main.infoDictionary
        return (info?["SUFeedURL"] as? String)?.isEmpty == false
            && (info?["SUPublicEDKey"] as? String)?.isEmpty == false
    }

    private static var controller: NSObject?
    private static var loadInFlight = false
    private static let delegate = UpdateDelegate()
    /// A found update that Sparkle has not put on screen yet.
    private static var waitingToShow = false
    private static var reminderQueued = false

    private static var frameworkBundle: Bundle? {
        guard let fwDir = Bundle.main.privateFrameworksPath else { return nil }
        return Bundle(path: fwDir + "/Sparkle.framework")
    }

    private static var updater: NSObject? { controller?.value(forKey: "updater") as? NSObject }

    static func shouldCheckAtLaunch(last: Date?, now: Date) -> Bool {
        guard let last else { return true }
        let elapsed = now.timeIntervalSince(last)
        return elapsed < 0 || elapsed >= 15 * 60
    }

    // AppDelegate calls this five seconds after launch. Playback can last
    // hours, so it delays the prompt but never the availability check.
    static func startIfConfigured() {
        guard isConfigured, automaticChecksEnabled, controller == nil, !loadInFlight,
              let bundle = frameworkBundle else { return }
        loadInFlight = true
        DispatchQueue.global(qos: .utility).async {
            let loaded = bundle.load()
            DispatchQueue.main.async {
                loadInFlight = false
                guard controller == nil, automaticChecksEnabled else { return }
                guard loaded else {
                    NSLog("[Updater] Failed to load Sparkle.framework")
                    return
                }
                startController()
                // Sparkle schedules on the next main queue turn. Starting
                // here lets it notice the session without a second timer.
                guard let updater,
                      updater.value(forKey: "automaticallyChecksForUpdates") as? Bool == true,
                      updater.value(forKey: "canCheckForUpdates") as? Bool == true,
                      updater.value(forKey: "sessionInProgress") as? Bool == false,
                      shouldCheckAtLaunch(last: lastCheckDate, now: Date()) else { return }
                updater.perform(NSSelectorFromString("checkForUpdatesInBackground"))
            }
        }
    }

    /// Synchronous start (framework already loaded, or user-initiated).
    private static func startController() {
        guard controller == nil,
              let cls = NSClassFromString("SPUStandardUpdaterController")
                  as? NSObject.Type else {
            NSLog("[Updater] Failed to load Sparkle.framework")
            return
        }
        let sel = NSSelectorFromString(
            "initWithStartingUpdater:updaterDelegate:userDriverDelegate:")
        // Swift does not expose alloc() here, so initialize through the
        // Objective-C runtime and retain the singleton for the process lifetime.
        guard let allocated = (cls as AnyObject)
                  .perform(NSSelectorFromString("alloc"))?
                  .takeUnretainedValue() as? NSObject,
              allocated.responds(to: sel),
              let imp = allocated.method(for: sel) else {
            NSLog("[Updater] SPUStandardUpdaterController API mismatch")
            return
        }
        typealias InitFn = @convention(c)
            (NSObject, Selector, ObjCBool, AnyObject?, AnyObject?) -> NSObject
        let initFn = unsafeBitCast(imp, to: InitFn.self)
        controller = initFn(allocated, sel, true, delegate, delegate)
        if spDebugEnabled {
            NSLog("[Updater] Sparkle update scheduling started")
        }
    }

    /// Handle Check for Updates, starting Sparkle first if idle setup has not run.
    static func checkForUpdates() {
        if controller == nil, isConfigured, let bundle = frameworkBundle, bundle.load() {
            startController() // user action: synchronous, regardless of playback
        }
        guard let controller, canCheckForUpdates else { return }
        waitingToShow = false
        controller.perform(NSSelectorFromString("checkForUpdates:"),
                           with: nil)
    }

    /// Playing or enhancing something. An update window would cover it.
    private static var busy: Bool {
        OpenPanelWarmer.foregroundIOActive || EnhancementWorkbenchController.existing?.deferPrivacyPrompts == true
    }

    /// When we defer a scheduled alert, Sparkle keeps a live session until
    /// the user responds. Bring that very alert into focus when appropriate.
    fileprivate static func handled(byStandardWindow shown: Bool) {
        waitingToShow = !shown
        // Sparkle marks a pending alert as focusable just after this callback.
        DispatchQueue.main.async {
            changed()
            showWhenFree()
        }
    }

    private static func showWhenFree() {
        // Disabling checks pauses this reminder without discarding the
        // session. Re-enabling can resume it without another feed request.
        guard waitingToShow, automaticChecksEnabled else { return }
        guard updater?.value(forKey: "sessionInProgress") as? Bool == true else {
            waitingToShow = false
            return
        }
        if NSApp.isActive && !busy && canCheckForUpdates {
            return checkForUpdates()
        }
        guard !reminderQueued else { return }
        reminderQueued = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            reminderQueued = false
            showWhenFree()
        }
    }

    fileprivate static func opensNow(_ suggested: Bool) -> Bool {
        suggested && NSApp.isActive && !busy && automaticChecksEnabled
    }

    // Keep the menu and settings in sync with Sparkle, including the
    // legacy zero interval meaning that automatic checks are disabled.
    nonisolated static var automaticChecksEnabled: Bool {
        let defaults = UserDefaults.standard
        if (defaults.object(forKey: "SUScheduledCheckInterval") as? NSNumber)?.intValue == 0 { return false }
        return defaults.object(forKey: "SUEnableAutomaticChecks") as? Bool
            ?? Bundle.main.object(forInfoDictionaryKey: "SUEnableAutomaticChecks") as? Bool
            ?? false
    }

    static func setAutomaticChecks(_ on: Bool) {
        guard isConfigured else { return }
        let defaults = UserDefaults.standard
        if on, (defaults.object(forKey: "SUScheduledCheckInterval") as? NSNumber)?.intValue == 0 {
            // Let the packaged interval apply even if a prior manual check
            // already started Sparkle with the legacy zero interval.
            defaults.removeObject(forKey: "SUScheduledCheckInterval")
        }
        if let updater {
            updater.setValue(on, forKey: "automaticallyChecksForUpdates")
            if on { showWhenFree() }
        } else {
            defaults.set(on, forKey: "SUEnableAutomaticChecks")
            if on { startIfConfigured() }
        }
        changed()
    }
}

/// Sparkle finds these methods by name; the framework is not linked.
@MainActor
private final class UpdateDelegate: NSObject {
    @objc(updater:mayPerformUpdateCheck:error:)
    func mayCheck(_ updater: NSObject, kind: Int, error: AutoreleasingUnsafeMutablePointer<NSError?>?) -> Bool {
        // SPUUpdateCheckUpdatesInBackground. A settings change may race the timer.
        if kind == 1 && !SPSoftwareUpdater.automaticChecksEnabled { return false }
        SPSoftwareUpdater.beganChecking()
        return true
    }

    @objc(updater:didFindValidUpdate:)
    func updater(_ updater: NSObject, didFindValidUpdate item: NSObject) {
        SPSoftwareUpdater.found(item)
    }

    @objc(updaterDidNotFindUpdate:error:)
    func updaterDidNotFindUpdate(_ updater: NSObject, error: NSError) {
        SPSoftwareUpdater.noUpdate(error)
    }

    @objc(updater:didFinishUpdateCycleForUpdateCheck:error:)
    func finished(_ updater: NSObject, check: Int, error: NSError?) {
        SPSoftwareUpdater.finished(error)
    }

    @objc(updater:userDidMakeChoice:forUpdate:state:)
    func chose(_ updater: NSObject, choice: Int, item: NSObject, state: NSObject) {
        if choice == 0 { SPSoftwareUpdater.record(nil) } // SPUUserUpdateChoiceSkip
    }

    @objc var supportsGentleScheduledUpdateReminders: Bool { true }

    @objc(standardUserDriverShouldHandleShowingScheduledUpdate:andInImmediateFocus:)
    func shouldShow(_ item: NSObject, inImmediateFocus: Bool) -> Bool {
        SPSoftwareUpdater.opensNow(inImmediateFocus)
    }

    @objc(standardUserDriverWillHandleShowingUpdate:forUpdate:state:)
    func willShow(_ byStandardWindow: Bool, forUpdate item: NSObject, state: NSObject) {
        SPSoftwareUpdater.handled(byStandardWindow: byStandardWindow)
    }
}
#endif
