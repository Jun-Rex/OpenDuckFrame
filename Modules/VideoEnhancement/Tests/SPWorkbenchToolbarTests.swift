enum AppLanguage { static var current: String? { nil }; static func effectiveLanguage(for code: String?) -> String? { "en" } }
enum VTLowLatencyFrameInterpolationConfiguration { static var isSupported = false }
enum SPRifeExperiments { static var airBeta = false; static var available = false }
@MainActor enum SPSoftwareUpdater {
 static var isConfigured = true
 static var hasAvailableUpdate = false
 static var automaticChecksEnabled = true
 static var currentVersion = "0.1.0 (1)"
 static var latestVersion: String?
 static var lastCheckDate: Date?
 static var isChecking = false
 static var canCheckForUpdates = true
 static var lastCheckFailed = false
 static var checks = 0
 static func checkForUpdates() { checks += 1 }
 static func setAutomaticChecks(_ enabled: Bool) { automaticChecksEnabled = enabled }
}

// Lays out the production workbench toolbar in an offscreen window.
// Nothing is shown, captured or written to preferences.
@MainActor private final class WorkbenchToolbar: NSObject, NSToolbarDelegate {
 let pageControl = NSSegmentedControl()
 var page = 0
 var window: NSWindow?
 @objc func pageControlChanged(_ sender: Any?) {}
 @objc func showExperimentComparison() {}
 @objc func showSettings() {}

 // ACTUAL_TOOLBAR
}
private typealias ToolbarID = WorkbenchToolbar.ToolbarID

// The app's run loop drains its autorelease pool after every event. Each step here does the same,
// or replaced toolbars and closed windows stay alive.
@MainActor private func drained(_ body: @MainActor () -> Void) {
 autoreleasepool { MainActor.assumeIsolated { body() } }
}

@MainActor private func offscreenWindow() -> NSWindow {
 let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 700),
                       styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
 // ARC owns this window; without a window controller AppKit would release it once more on close.
 window.isReleasedWhenClosed = false
 window.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 1180, height: 700))
 return window
}

@MainActor private func overflowIndicatorVisible(in window: NSWindow) -> Bool? {
 var found: Bool?
 func visit(_ view: NSView) {
  if String(describing: type(of: view)).contains("ClippedItemsIndicator") {
   found = (found ?? false) || !view.isHiddenOrHasHiddenAncestor
  }
  view.subviews.forEach(visit)
 }
 if let frame = window.contentView?.superview { visit(frame) }
 return found
}

@MainActor private var checked = 0

@MainActor private func checkToolbar(language: String, airBeta: Bool, experiments: Bool, update: Bool) {
 // The registration domain is in memory only; no preference file is written.
 UserDefaults.standard.register(defaults: [EnhancementText.languageKey: language])
 SPRifeExperiments.airBeta = airBeta
 SPRifeExperiments.available = experiments
 SPSoftwareUpdater.hasAvailableUpdate = update
 let owner = WorkbenchToolbar()
 // The workbench window is created wide, gets its toolbar, then takes its 560-point default frame.
 let window = offscreenWindow()
 owner.window = window
 drained { owner.installToolbar(on: window) }
 let setup = "\(language)\(airBeta ? ", Air beta" : "")\(experiments ? ", experiment trial" : "")"

 func resize(_ width: CGFloat) { drained {
  var frame = window.frame
  // The minimum window is 540 by 620; the default is 560 by 700.
  frame.size = NSSize(width: width, height: width == 540 ? 620 : 700)
  window.setFrame(frame, display: true)
  owner.fitUpdateToolbar()
  window.layoutIfNeeded()
  window.displayIfNeeded()
  RunLoop.current.run(until: Date().addingTimeInterval(0.01))
 } }
 func check(_ step: String) { drained {
  guard let toolbar = window.toolbar else { preconditionFailure("\(setup): the toolbar is missing") }
  let updateShown = SPSoftwareUpdater.hasAvailableUpdate
  let context = "\(setup)\(updateShown ? ", update available" : ""), \(step), window width \(Int(window.frame.width))"
  let installed = toolbar.items.map(\.itemIdentifier)
  let visible = Set((toolbar.visibleItems ?? []).map(\.itemIdentifier))
  // Stated here rather than read from the production list, so a button the app forgets to install fails too.
  let compareShown = experiments && !airBeta
  var required = [ToolbarID.pages, ToolbarID.settings]
  if compareShown { required.append(ToolbarID.compare) }
  if SPSoftwareUpdater.isConfigured { required.append(ToolbarID.update) }
  for identifier in required {
   precondition(installed.contains(identifier),
                "\(context): \(identifier.rawValue) is not in the toolbar. Install it from toolbarDefaultItemIdentifiers.")
   precondition(visible.contains(identifier),
                "\(context): \(identifier.rawValue) left the toolbar for the overflow menu. Keep the page switcher at its fitting width and let only the brand give way; do not add fixed-width or equal-width toolbar items.")
  }
  if SPSoftwareUpdater.isConfigured {
   guard let item = toolbar.items.first(where: { $0.itemIdentifier == ToolbarID.update }),
         let button = item.view as? NSButton else { preconditionFailure(context) }
   precondition(button.image != nil && button.title.isEmpty != updateShown, context)
   precondition(button.toolTip == item.label && item.toolTip == item.label, context)
  } else {
   precondition(!installed.contains(ToolbarID.update), context)
  }
  precondition(compareShown || !installed.contains(ToolbarID.compare), "\(context): the comparison button is shown outside the experiment trial.")
  precondition(owner.pageControl.segmentCount == (airBeta ? 2 : 3), "\(context): the page switcher has \(owner.pageControl.segmentCount) pages.")
  precondition(overflowIndicatorVisible(in: window) != true,
               "\(context): the toolbar shows its overflow chevron. Every item except the brand must fit at 540 points; the brand must leave without an overflow entry.")
  // Released builds keep their brand at every supported width; only the experiment trial's extra button may displace it.
  if !compareShown {
   precondition(visible.contains(ToolbarID.brand),
                "\(context): the brand no longer fits beside the page switcher and Settings. Reduce the width of the other items instead of dropping it.")
  }
  checked += 1
 } }

 resize(560); check("default size")
 resize(540); check("minimum size")
 resize(560); check("back to the default size")
 // Every width a user can drag through, narrowing and then widening: AppKit restores a dropped item later than it drops it.
 for width in Array(stride(from: 760, through: 540, by: -2)) + Array(stride(from: 540, through: 760, by: 2)) as [CGFloat] {
  resize(width); check("dragging")
 }
 for width in [540, 560] as [CGFloat] {
  resize(width)
  // Switching the interface language reinstalls the toolbar at the current width.
  for other in [language == "zh" ? "en" : "zh", language] {
   UserDefaults.standard.register(defaults: [EnhancementText.languageKey: other])
   weak var replaced: NSToolbar?
   drained { replaced = window.toolbar; owner.installToolbar(on: window) }
   resize(width)
   // Toolbars that share an identifier mirror each other's insertions and removals, so the old one must be gone.
   precondition(replaced == nil, "\(setup): the toolbar replaced by a language switch is still alive; changing the update button would also edit it.")
   resize(width); check("after switching to \(other)")
  }
  // An update found or installed while the workbench is open changes the existing button in place.
  for available in [!update, update] {
   SPSoftwareUpdater.hasAvailableUpdate = available
   drained { owner.updateAvailabilityChanged() }
   resize(width); check(available ? "after an update was found" : "after the update went away")
  }
 }
 drained { window.toolbar = nil; window.close() }
}

@MainActor private func checkUpdateControls(language: String) {
 UserDefaults.standard.register(defaults: [EnhancementText.languageKey: language])
 let owner = WorkbenchToolbar()
 let window = offscreenWindow()
 owner.window = window
 SPSoftwareUpdater.isConfigured = false
 owner.installToolbar(on: window)
 precondition(!window.toolbar!.items.contains { $0.itemIdentifier == ToolbarID.update })
 SPSoftwareUpdater.isConfigured = true
 SPSoftwareUpdater.hasAvailableUpdate = false
 SPSoftwareUpdater.latestVersion = nil
 SPSoftwareUpdater.lastCheckDate = nil
 owner.installToolbar(on: window)
 guard let item = window.toolbar?.items.first(where: { $0.itemIdentifier == ToolbarID.update }),
       let toolbarButton = item.view as? NSButton else { preconditionFailure("Missing update action") }
 let settings = owner.updateSettingsGroup()
 settings.translatesAutoresizingMaskIntoConstraints = false
 let panel = offscreenWindow()
 let content = panel.contentView!
 content.addSubview(settings)
 NSLayoutConstraint.activate([
  settings.widthAnchor.constraint(equalToConstant: 444),
  settings.topAnchor.constraint(equalTo: content.topAnchor),
  settings.leadingAnchor.constraint(equalTo: content.leadingAnchor),
 ])
 func refresh() {
  owner.updateAvailabilityChanged()
  content.layoutSubtreeIfNeeded()
  precondition(owner.automaticUpdateControl.state == (SPSoftwareUpdater.automaticChecksEnabled ? .on : .off))
  precondition(toolbarButton.isEnabled == SPSoftwareUpdater.canCheckForUpdates)
  precondition(owner.checkUpdateButton.isEnabled == SPSoftwareUpdater.canCheckForUpdates)
  for field in [owner.installedVersionLabel, owner.latestVersionLabel, owner.lastCheckLabel] {
   precondition(!field.isHiddenOrHasHiddenAncestor && field.cell!.cellSize.width <= field.bounds.width + 1, field.stringValue)
  }
 }
 refresh()
 precondition(owner.installedVersionLabel.stringValue.contains(SPSoftwareUpdater.currentVersion))
 precondition(owner.lastCheckLabel.stringValue == EnhancementText.t("Never checked", "尚未检查"))
 let count = SPSoftwareUpdater.checks
 toolbarButton.performClick(nil)
 owner.checkUpdateButton.performClick(nil)
 precondition(SPSoftwareUpdater.checks == count + 2)
 SPSoftwareUpdater.canCheckForUpdates = false
 SPSoftwareUpdater.isChecking = true
 refresh()
 precondition(owner.lastCheckLabel.stringValue == EnhancementText.t("Checking for updates…", "正在检查更新…"))
 owner.checkUpdateButton.performClick(nil)
 precondition(SPSoftwareUpdater.checks == count + 2)
 SPSoftwareUpdater.canCheckForUpdates = true
 SPSoftwareUpdater.isChecking = false
 SPSoftwareUpdater.lastCheckDate = Date()
 SPSoftwareUpdater.hasAvailableUpdate = true
 SPSoftwareUpdater.latestVersion = "0.2.0 (2)"
 refresh()
 precondition(owner.latestVersionLabel.stringValue.contains("0.2.0 (2)"))
 precondition(owner.lastCheckLabel.stringValue.contains(EnhancementText.t("Last checked", "上次检查")))
 precondition(toolbarButton.title == EnhancementText.t("Update", "有新版本"))
 SPSoftwareUpdater.lastCheckFailed = true
 refresh()
 precondition(owner.lastCheckLabel.stringValue.contains(EnhancementText.t("Check failed", "检查失败")))
 precondition(owner.latestVersionLabel.stringValue.contains("0.2.0 (2)"))
 SPSoftwareUpdater.lastCheckFailed = false
 owner.automaticUpdateControl.state = .off
 owner.automaticChecksChanged()
 precondition(!SPSoftwareUpdater.automaticChecksEnabled)
 SPSoftwareUpdater.automaticChecksEnabled = true
 refresh()
 window.toolbar = nil
 panel.close()
 window.close()
}

@main struct TestRunner {
 @MainActor static func main() {
  _ = NSApplication.shared
  for language in ["zh", "en"] {
   drained { checkUpdateControls(language: language) }
   for (airBeta, experiments) in [(false, false), (true, false), (false, true), (true, true)] {
    for update in [false, true] {
     drained { checkToolbar(language: language, airBeta: airBeta, experiments: experiments, update: update) }
    }
   }
  }

  // The chevron check above relies on an AppKit view name; prove it still detects a toolbar that really overflows.
  drained {
   UserDefaults.standard.register(defaults: [EnhancementText.languageKey: "en"])
   SPRifeExperiments.airBeta = false; SPRifeExperiments.available = false; SPSoftwareUpdater.hasAvailableUpdate = false
   let owner = WorkbenchToolbar()
   let window = offscreenWindow()
   owner.window = window
   owner.installToolbar(on: window)
   var frame = window.frame
   frame.size.width = 260
   window.setFrame(frame, display: true)
   window.layoutIfNeeded(); window.displayIfNeeded()
   RunLoop.current.run(until: Date().addingTimeInterval(0.05))
   precondition(overflowIndicatorVisible(in: window) == true,
                "A 260-point toolbar must overflow, but no overflow chevron was found. AppKit renamed its indicator view; update overflowIndicatorVisible(in:).")
   window.toolbar = nil
   window.close()
  }
  print("workbench toolbar: \(checked) layouts checked")
 }
}
