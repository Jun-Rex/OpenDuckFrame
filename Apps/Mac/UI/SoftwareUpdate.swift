#if !SP_APP_STORE
import AppKit

// ── Software updates (Sparkle 2, configuration-gated and lazy-loaded) ──
//
// Distribution policy: without SUFeedURL and SUPublicEDKey every update path
// stays inactive. The framework is not loaded, no menu item is created, and
// there is no network request or resident updater. Direct-distribution builds
// enable the feature by injecting both keys. App Store builds compile it out.
//
// The framework is embedded but not linked, so first-frame startup does not
// load its dylib. It is loaded during an idle phase and invoked through the
// Objective-C runtime. Only initialization and manual checking use selectors.
//
// Supply-chain model: Sparkle is built from a checksum-pinned source tag.
// Update authenticity is anchored by the distributor's EdDSA private key and
// Developer ID signature, both of which remain outside the source repository.
@MainActor
enum SPSoftwareUpdater {
    static let availabilityChanged = Notification.Name("SPUpdateAvailabilityChanged")
    private static let availableUpdateKey = "SPAvailableUpdate"

    static var hasAvailableUpdate: Bool {
        guard isConfigured,
              let saved = UserDefaults.standard.dictionary(forKey: availableUpdateKey),
              let version = saved["version"] as? String,
              let feed = saved["feed"] as? String,
              feed == Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String,
              let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        else { return false }
        return version.compare(current, options: .numeric) == .orderedDescending
    }

    static func setAvailableUpdate(version: String?) {
        if let version,
           let feed = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String {
            UserDefaults.standard.set(["version": version, "feed": feed], forKey: availableUpdateKey)
        } else {
            UserDefaults.standard.removeObject(forKey: availableUpdateKey)
        }
        NotificationCenter.default.post(name: availabilityChanged, object: nil)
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

    private static var frameworkBundle: Bundle? {
        guard let fwDir = Bundle.main.privateFrameworksPath else { return nil }
        return Bundle(path: fwDir + "/Sparkle.framework")
    }

    /// Idle-phase start (+5s after launch): dyld-load the framework on a
    /// utility queue, then create the updater on the main thread only while
    /// nothing is playing. Both steps used to run on the main thread at t≈5s,
    /// exactly when a double-clicked file is in steady playback, and the pacing
    /// gate never sees it because internal builds are unconfigured.
    static func startIfConfigured() {
        guard isConfigured, controller == nil, !loadInFlight,
              let bundle = frameworkBundle else { return }
        loadInFlight = true
        DispatchQueue.global(qos: .utility).async {
            let loaded = bundle.load()
            DispatchQueue.main.async {
                loadInFlight = false
                guard loaded else {
                    NSLog("[Updater] Failed to load Sparkle.framework")
                    return
                }
                startControllerWhenIdle()
            }
        }
    }

    private static func startControllerWhenIdle() {
        guard controller == nil else { return }
        if OpenPanelWarmer.foregroundIOActive {
            // Playing: re-check later rather than initialise the updater in the
            // tick's run loop. Manual "Check for Updates" bypasses this wait.
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
                startControllerWhenIdle()
            }
            return
        }
        startController()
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
        guard let controller else { return }
        waitingToShow = false
        controller.perform(NSSelectorFromString("checkForUpdates:"),
                           with: nil)
    }

    /// Playing or enhancing something. An update window would cover it.
    private static var busy: Bool {
        OpenPanelWarmer.foregroundIOActive || EnhancementWorkbenchController.existing?.deferPrivacyPrompts == true
    }

    /// Sparkle opens the window by itself only within three seconds of its start. After that it
    /// waits until the viewer leaves the app and returns, so a slow feed could hide an update for days.
    fileprivate static func handled(byStandardWindow shown: Bool) {
        let first = !waitingToShow
        waitingToShow = !shown
        if waitingToShow && first { showWhenFree() }
    }

    private static func showWhenFree() {
        guard waitingToShow else { return }
        if NSApp.isActive && !busy { return checkForUpdates() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { showWhenFree() }
    }

    fileprivate static func opensNow(_ suggested: Bool) -> Bool { suggested && !busy }

    // ── Automatic-check toggle (menu item; cadence = Sparkle default 86400s) ──
    // Storage is Sparkle's own user-defaults key. When unset, fall back to the
    // Info.plist SUEnableAutomaticChecks (release builds inject YES so checks
    // are on by default without the second-launch permission prompt), then to
    // on. While the updater is running, write through KVC so it reschedules
    // immediately instead of reading the default at the next launch.
    nonisolated static var automaticChecksEnabled: Bool {
        if let v = UserDefaults.standard.object(forKey: "SUEnableAutomaticChecks")
            as? Bool { return v }
        if let v = Bundle.main.infoDictionary?["SUEnableAutomaticChecks"]
            as? Bool { return v }
        return true
    }

    static func setAutomaticChecks(_ on: Bool) {
        startIfConfigured()
        if let controller,
           let updater = controller.value(forKey: "updater") as? NSObject {
            updater.setValue(on, forKey: "automaticallyChecksForUpdates")
        } else {
            UserDefaults.standard.set(on, forKey: "SUEnableAutomaticChecks")
        }
    }
}

/// Sparkle finds these methods by name; the framework is not linked.
@MainActor
private final class UpdateDelegate: NSObject {
    @objc(updater:didFindValidUpdate:)
    func updater(_ updater: NSObject, didFindValidUpdate item: NSObject) {
        guard let version = item.value(forKey: "versionString") as? String else { return }
        SPSoftwareUpdater.setAvailableUpdate(version: version)
    }

    @objc(updaterDidNotFindUpdate:error:)
    func updaterDidNotFindUpdate(_ updater: NSObject, error: NSError) {
        SPSoftwareUpdater.setAvailableUpdate(version: nil)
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
