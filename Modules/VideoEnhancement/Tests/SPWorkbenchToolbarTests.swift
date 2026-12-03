enum AppLanguage { static var current: String? { nil }; static func effectiveLanguage(for code: String?) -> String? { "en" } }
enum VTLowLatencyFrameInterpolationConfiguration { static var isSupported = false }
enum SPRifeExperiments { static var airBeta = false; static var available = false }
enum SPSoftwareUpdater { static var hasAvailableUpdate = false }

// Lays out the production workbench toolbar in an offscreen window.
// Nothing is shown, captured or written to preferences.
@MainActor private final class WorkbenchToolbar: NSObject, NSToolbarDelegate {
 let pageControl = NSSegmentedControl()
 var page = 0
 @objc func pageControlChanged(_ sender: Any?) {}
 @objc func showExperimentComparison() {}
 @objc func checkForUpdates() {}
 @objc func showSettings() {}

 // ACTUAL_TOOLBAR

 static let decoration = [ToolbarID.brand]
 static let optional = [ToolbarID.compare]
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

@main struct TestRunner {
 @MainActor static func main() {
  _ = NSApplication.shared
  var checked = 0
  for language in ["zh", "en"] {
   for (airBeta, experiments) in [(false, false), (true, false), (false, true)] {
    for update in [false, true] {
     // The registration domain is in memory only; no preference file is written.
     UserDefaults.standard.register(defaults: [EnhancementText.languageKey: language])
     SPRifeExperiments.airBeta = airBeta
     SPRifeExperiments.available = experiments
     SPSoftwareUpdater.hasAvailableUpdate = update
     let owner = WorkbenchToolbar()
     // The workbench window is created wide, gets its toolbar, then takes its 560-point default frame.
     let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 700),
                           styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
     window.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 1180, height: 700))
     owner.installToolbar(on: window)
     let setup = "\(language)\(airBeta ? ", Air beta" : "")\(experiments ? ", experiment comparison" : "")\(update ? ", update available" : "")"

     func resize(_ width: CGFloat) {
      var frame = window.frame
      // The minimum window is 540 by 620; the default is 560 by 700.
      frame.size = NSSize(width: width, height: width == 540 ? 620 : 700)
      window.setFrame(frame, display: true)
      window.layoutIfNeeded()
      window.displayIfNeeded()
      RunLoop.current.run(until: Date().addingTimeInterval(0.01))
     }
     func check(_ step: String) {
      guard let toolbar = window.toolbar else { preconditionFailure("\(setup): the toolbar is missing") }
      let context = "\(setup), \(step), window width \(Int(window.frame.width))"
      let visible = Set((toolbar.visibleItems ?? []).map(\.itemIdentifier))
      let expected = owner.toolbarDefaultItemIdentifiers(toolbar).filter { $0.rawValue.hasPrefix("odf.") }
      for identifier in expected where !WorkbenchToolbar.decoration.contains(identifier) && !WorkbenchToolbar.optional.contains(identifier) {
       precondition(visible.contains(identifier),
                    "\(context): \(identifier.rawValue) left the toolbar for the overflow menu. Keep the page switcher at its fitting width and let only the brand give way; do not add fixed-width or equal-width toolbar items.")
      }
      precondition(overflowIndicatorVisible(in: window) != true,
                   "\(context): the toolbar shows its overflow chevron. Every item except the brand must fit at 540 points; the brand must leave without an overflow entry.")
      // The ordinary toolbar keeps its brand at every supported width.
      if !experiments && !update {
       precondition(visible.contains(WorkbenchToolbar.decoration[0]),
                    "\(context): the brand no longer fits beside the page switcher and Settings. Reduce the width of the other items instead of dropping it.")
      }
      checked += 1
     }

     resize(560); check("default size")
     resize(540); check("minimum size")
     resize(560); check("back to the default size")
     // Every width a user can drag through, narrowing and then widening: AppKit restores a dropped item later than it drops it.
     for width in Array(stride(from: 760, through: 540, by: -2)) + Array(stride(from: 540, through: 760, by: 2)) as [CGFloat] {
      resize(width); check("dragging")
     }
     // Switching the interface language reinstalls the toolbar at the current width.
     for width in [540, 560] as [CGFloat] {
      resize(width)
      for other in [language == "zh" ? "en" : "zh", language] {
       UserDefaults.standard.register(defaults: [EnhancementText.languageKey: other])
       owner.installToolbar(on: window)
       resize(width); check("after switching to \(other)")
      }
     }
     window.close()
    }
   }
  }

  // The chevron check above relies on an AppKit view name; prove it still detects a toolbar that really overflows.
  UserDefaults.standard.register(defaults: [EnhancementText.languageKey: "en"])
  SPRifeExperiments.airBeta = false; SPRifeExperiments.available = false; SPSoftwareUpdater.hasAvailableUpdate = false
  let owner = WorkbenchToolbar()
  let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 700),
                        styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
  window.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 1180, height: 700))
  owner.installToolbar(on: window)
  var frame = window.frame
  frame.size.width = 260
  window.setFrame(frame, display: true)
  window.layoutIfNeeded(); window.displayIfNeeded()
  RunLoop.current.run(until: Date().addingTimeInterval(0.05))
  precondition(overflowIndicatorVisible(in: window) == true,
               "A 260-point toolbar must overflow, but no overflow chevron was found. AppKit renamed its indicator view; update overflowIndicatorVisible(in:).")
  window.close()
  print("workbench toolbar: \(checked) layouts checked")
 }
}
