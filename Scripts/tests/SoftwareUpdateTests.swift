
// Compiled in the same file as SoftwareUpdate.swift to drive its private delegate.
let spDebugEnabled = false
@MainActor enum OpenPanelWarmer { static var foregroundIOActive = false }
@MainActor final class EnhancementWorkbenchController {
    static var existing: EnhancementWorkbenchController?
    var deferPrivacyPrompts = false
}
private final class Item: NSObject {
    @objc let versionString = "105"
    @objc let displayVersionString = "2.0.0"
}

@main @MainActor private struct UpdateTests {
    static func main() {
        typealias App = SPSoftwareUpdater
        let domain = Bundle.main.bundleIdentifier!
        precondition(domain.hasPrefix("org.openduckframe.update-tests."))
        let store = UserDefaults.standard
        defer { store.removePersistentDomain(forName: domain) }
        let cached = "SPAvailableUpdate"
        if CommandLine.arguments.last == "unconfigured" {
            precondition(!App.isConfigured && !App.canCheckForUpdates && !App.hasAvailableUpdate)
            App.setAutomaticChecks(false)
            precondition(store.object(forKey: "SUEnableAutomaticChecks") == nil)
            print("Unconfigured updater inactive")
            return
        }
        let now = Date()
        precondition(App.isConfigured && App.currentVersion == "1.2.3 (51)")
        precondition(App.lastCheckDate == nil && App.latestVersion == nil && App.canCheckForUpdates)
        precondition(App.shouldCheckAtLaunch(last: nil, now: now))
        for seconds in [0, 1, 899, 900, 3600, 14400] {
            precondition(App.shouldCheckAtLaunch(last: now.addingTimeInterval(-Double(seconds)), now: now) == (seconds >= 900))
        }
        let feed = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as! String
        store.set(["version": "99", "feed": "another feed"], forKey: cached)
        precondition(!App.hasAvailableUpdate && App.latestVersion == nil)
        store.set(["version": "5", "feed": feed], forKey: cached)
        precondition(!App.hasAvailableUpdate && App.latestVersion == nil)
        store.set(["version": "105", "feed": feed], forKey: cached)
        precondition(App.hasAvailableUpdate && App.latestVersion == "#105")

        let delegate = UpdateDelegate(), updater = NSObject(), item = Item()
        store.set(true, forKey: "SUAutomaticallyUpdate")
        store.set(0, forKey: "SUScheduledCheckInterval")
        precondition(!App.automaticChecksEnabled)
        App.setAutomaticChecks(true)
        precondition(App.automaticChecksEnabled && store.bool(forKey: "SUAutomaticallyUpdate"))
        App.setAutomaticChecks(false)
        precondition(!delegate.mayCheck(updater, kind: 1, error: nil))
        precondition(!App.isChecking && App.canCheckForUpdates)
        precondition(delegate.mayCheck(updater, kind: 0, error: nil))
        precondition(App.isChecking && !App.canCheckForUpdates)
        delegate.updater(updater, didFindValidUpdate: item)
        precondition(App.latestVersion == "2.0.0 (105)" && App.hasAvailableUpdate && !App.isChecking)
        delegate.finished(updater, check: 0, error: nil)
        precondition(!App.automaticChecksEnabled && store.bool(forKey: "SUAutomaticallyUpdate"))
        App.setAutomaticChecks(true)
        store.set(now, forKey: "SULastCheckTime")
        precondition(App.lastCheckDate == now)
        precondition(delegate.mayCheck(updater, kind: 1, error: nil))
        delegate.finished(updater, check: 1, error: NSError(domain: NSURLErrorDomain, code: -1009))
        precondition(!App.isChecking && App.lastCheckFailed && App.hasAvailableUpdate)
        delegate.updater(updater, didFindValidUpdate: item)
        delegate.chose(updater, choice: 2, item: item, state: NSObject())
        precondition(App.hasAvailableUpdate && !App.lastCheckFailed)
        delegate.chose(updater, choice: 0, item: item, state: NSObject())
        precondition(!App.hasAvailableUpdate)
        for reason in [1, 2, 3, 4, 5] {
            precondition(delegate.mayCheck(updater, kind: 1, error: nil))
            let error = NSError(domain: "SUSparkleErrorDomain", code: 1001, userInfo: ["SUNoUpdateFoundReason": reason])
            delegate.updaterDidNotFindUpdate(updater, error: error)
            delegate.finished(updater, check: 1, error: error)
            precondition(!App.lastCheckFailed && !App.hasAvailableUpdate)
            precondition(App.latestVersion == (reason == 1 ? App.currentVersion : nil))
        }
        print("Update timing, preferences, discovery, skipped versions, incompatibility and failure passed")
    }
}
