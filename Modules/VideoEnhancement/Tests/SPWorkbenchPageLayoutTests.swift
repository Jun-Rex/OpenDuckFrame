enum AppLanguage { static var current: String? { nil }; static func effectiveLanguage(for code: String?) -> String? { "en" } }
enum VTLowLatencyFrameInterpolationConfiguration { static var isSupported = false }
enum SPFRCEngine { static var supported = true; static func availabilityIfResolved() -> Int32 { supported ? -1 : 0 } }
enum SPRifeExperiments { static var airBeta = false }
enum SPAppleVideoSR { static var supported = true; static func isSupported() -> Bool { supported } }
enum SPAppleLowLatencySR { static var supported = true; static func isSupported() -> Bool { supported } }
enum SPArtCNNSR { static func isPackagedForThisSystem() -> Bool { true } }

// Lays out the production Input and Library pages in an offscreen window.
// Nothing is shown, captured or written to preferences.
@MainActor private final class WorkbenchPages: NSObject {
 // Test the production button handlers against two indistinguishable titles,
 // with local identities instead of requesting real screen capture access.
 struct App { let applicationName: String }
 struct SCWindow { let windowID: UInt32; let owningApplication: App? = App(applicationName: "Safari") }
 struct SCDisplay { let displayID: UInt32 }
 struct SCWindowBox { var title: String; var bundle = "app.example"; let window: Any }
 struct SCDisplayBox { var title: String; let display: Any }
 struct SCContentFilter {
  let id: UInt32
  init(desktopIndependentWindow: SCWindow) { id = desktopIndependentWindow.windowID }
  init(display: SCDisplay, excludingApplications: [Int], exceptingWindows: [SCWindow]) { id = display.displayID }
 }
 struct CaptureSelection {
  let id: UInt32
  var target: UInt32 { id }
  let bundle = "app.example"
  init(window: SCWindow) { id = window.windowID }
  init(display: SCDisplay) { id = display.displayID }
 }
 final class Processor {
  var revocations = 0
  func disableGameInput() { revocations += 1 }
 }
 struct Capture {
  let processor: Processor
  var started: [UInt32] = []
  var target: UInt32? { started.last }
  mutating func start(filter: SCContentFilter, selection: CaptureSelection) {
   precondition(processor.revocations == started.count + 1, "Revoke mouse input before retargeting")
   precondition(filter.id == selection.id)
   started.append(filter.id)
  }
 }
 // ACTUAL_PAGE_STATE
 let sourceHost = NSView()
 let libraryHost = NSView()
 var profile = EnhancementProfile()
 var shareableWindows: [SCWindowBox] = []
 var shareableDisplays: [SCDisplayBox] = []
 var ownCaptureApplications = [Int]()
 let processor = Processor()
 lazy var capture = Capture(processor: processor)
 var applied = EnhancementProfile()
 var pendingApply: EnhancementProfile?
 var unbundledMouseOwner: Int32 = 0
 var quickWindow: (restore: Bool?, active: Bool)?
 var quickReturn: Int?, autoPrevious: EnhancementProfile?
 var activeSourceBundle = ""
 var gameSourceChanging = false
 func cancelCountdown() {}
 func switchToLiveSource(_ kind: String) { profile.sourceKind = kind }
 func showSourceTitle(_ title: String) {}
 func showPage(_ value: Int) {}
 func persist() {}
 @objc func start() {}
 @objc func chooseWindow() {}
 @objc func chooseDisplay() {}
 @objc func chooseExportVideo() {}
 @objc func chooseFile() {}
 @objc func captureCapChanged() {}
 @objc func refreshShareable() {}
 @objc func useLibrary(_ sender: NSButton) {}

 func testSourceIdentity() {
  shareableWindows = [11, 22].map { SCWindowBox(title: "Same title", window: SCWindow(windowID: $0)) }
  shareableDisplays = [33, 44].map { SCDisplayBox(title: "Same title", display: SCDisplay(displayID: $0)) }
  rebuildShareList()
  let buttons = shareStack.arrangedSubviews.compactMap { $0 as? NSButton }
  precondition(buttons.count == 4)
  precondition(buttons[0].title != buttons[1].title && buttons[2].title != buttons[3].title,
               "Duplicate window and display entries must be distinguishable")
  applied.mouseWarpEnabled = true; applied.measureMouseLatency = true
  pendingApply = applied
  pickShareable(buttons[1])
  precondition(gameSourceChanging && applied.mouseWarpEnabled == nil && applied.measureMouseLatency == nil)
  precondition(pendingApply != nil && pendingApply?.mouseWarpEnabled == nil && pendingApply?.measureMouseLatency == nil)
  precondition(capture.started == [22] && profile.sourceKind == "window", "Second same-title window must select window 22")
  shareableWindows.reverse()
  shareableDisplays.reverse()
  pickShareable(buttons[0])
  pickShareable(buttons[2])
  precondition(capture.started == [22, 11, 33] && profile.sourceKind == "display", "Reordering must not retarget buttons")
  precondition(profile.sourceBundleIdentifier.isEmpty, "Picking a display must clear the old window's app")
  rebuildShareList()
  pickShareable(buttons[1])
  precondition(capture.started.count == 3, "An old, removed button must not start a new capture")
 }

 func build() -> NSView {
  let root = NSView()
  for view in [sourceHost, libraryHost] {
   view.translatesAutoresizingMaskIntoConstraints = false
   root.addSubview(view)
  }
  // ACTUAL_PAGE_SCROLLS
  NSLayoutConstraint.activate([
   // ACTUAL_PAGE_CONSTRAINTS
  ])
  return root
 }

 // ACTUAL_PAGE_LAYOUT
}

@main struct TestRunner {
 @MainActor static func main() {
  _ = NSApplication.shared
  let long = String(repeating: "A very long window title that never fits the workbench – ", count: 6)
  var checked = 0
  // The registration domain is in memory only; no preference file is written.
  for (language, airBeta, supported) in [("zh", false, false), ("en", false, false),
                                       ("zh", false, true), ("en", false, true),
                                       ("zh", true, false), ("en", true, false)] {
   UserDefaults.standard.register(defaults: [EnhancementText.languageKey: language])
   SPRifeExperiments.airBeta = airBeta
   VTLowLatencyFrameInterpolationConfiguration.isSupported = supported
   SPFRCEngine.supported = supported
   SPAppleVideoSR.supported = supported
   SPAppleLowLatencySR.supported = supported
   let pages = WorkbenchPages()
   let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 700),
                         styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: true)
   let root = pages.build()
   window.contentView = root
   if !airBeta { pages.testSourceIdentity() }
   // The Air beta has a single source choice and no Library page.
   for (name, host) in [("Input", pages.sourceHost), ("Library", pages.libraryHost)] where !(airBeta && host === pages.libraryHost) {
    pages.sourceHost.isHidden = host !== pages.sourceHost
    pages.libraryHost.isHidden = host !== pages.libraryHost
    for stressed in [false, true] {
     window.appearance = NSAppearance(named: stressed ? .darkAqua : .aqua)
     let title = stressed ? long : "Window"
     pages.sourceLabel.stringValue = title
     pages.fileLimitLabel.stringValue = stressed ? long : ""
     pages.fileLimitLabel.isHidden = pages.fileLimitLabel.stringValue.isEmpty
     pages.profile.recents = [RecentEnhancementSource(kind: "window", title: title, bundleIdentifier: "app.example")]
     pages.shareableWindows = [.init(title: title, window: WorkbenchPages.SCWindow(windowID: 11))]
     pages.shareableDisplays = [.init(title: title, display: WorkbenchPages.SCDisplay(displayID: 33))]
     pages.reloadRecents()
     pages.rebuildShareList()
     // The fine sweep crosses every width at which a line of text wraps.
     for width in Array(stride(from: 540, through: 760, by: 2)) + [904, 1100, 1728] as [CGFloat] {
      let context = "\(name) page, \(language)\(airBeta ? ", Air beta" : ""), engine support \(supported), width \(Int(width))\(stressed ? ", long titles" : "")"
      window.setContentSize(NSSize(width: width, height: width == 540 ? 620 : width == 904 ? 646 : 700))
      // Wrapping labels settle their height one pass after their width.
      for _ in 0..<3 { root.needsLayout = true; window.layoutIfNeeded() }
      precondition(abs(root.bounds.width - width) < 0.5,
                   "\(context): content forces the window to \(root.bounds.width). Let the widest view shrink or wrap below priority 500 instead of fixing its width.")
      func visit(_ view: NSView) {
       guard !view.isHidden else { return }
       let frame = view.convert(view.bounds, to: root)
       // Everything drawn has one position and size. A leading-aligned container may still be wider than its content.
       precondition(!(view is NSControl || view is WorkbenchPages.FormGroup || view is WorkbenchPages.FormRow) || !view.hasAmbiguousLayout,
                    "\(context): \(type(of: view)) \(describe(view)) has an ambiguous layout. Give it a preferred size below priority 500 so one solution remains.")
       precondition(frame.minX > -0.5 && frame.maxX < width + 0.5,
                    "\(context): \(type(of: view)) \(describe(view)) spans x \(frame.minX)...\(frame.maxX), outside the window. Constrain it to the page column so it shrinks, wraps or truncates.")
       if let label = view as? NSTextField, label.lineBreakMode == .byWordWrapping, let cell = label.cell, let font = label.font {
        var needed = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: label.bounds.width, height: 10_000)).height
        if label.maximumNumberOfLines > 0 {
         needed = min(needed, CGFloat(label.maximumNumberOfLines) * NSLayoutManager().defaultLineHeight(for: font))
        }
        precondition(needed < label.bounds.height + 0.5,
                     "\(context): \(describe(label)) needs \(needed) pt of height at this width but has \(label.bounds.height). Use FittingLabel and give it the column width.")
       }
       view.subviews.forEach(visit)
      }
      visit(host)
      let column = (host.subviews[0] as! NSScrollView).documentView!.subviews[0].subviews[0]
      let frame = column.convert(column.bounds, to: root)
      precondition(abs(frame.midX - width / 2) < 0.5, "\(context): the page column is not centered: \(frame)")
      // The column fills the window inside the Workbench page's margins, up to its own maximum width.
      let maximum = column.constraints.first { $0.firstItem === column && $0.firstAttribute == .width && $0.relation == .lessThanOrEqual }!.constant
      let expected = min(width - 2 * WorkbenchStyle.stageMargin, maximum)
      precondition(abs(frame.width - expected) < 0.5,
                   "\(context): the page column is \(frame.width) wide, expected \(expected). Keep the Workbench margins, and keep width preferences inside the column below its fill priority.")
      // Preserve both groups, native actions, and the insets between the rows and their edges.
      func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }
      let groups = descendants(host).compactMap { $0 as? WorkbenchPages.FormGroup }
      let input = host === pages.sourceHost
      let counts = airBeta ? [1, 1] : (input ? [4, 2] : [3, 10])
      precondition(groups.count == counts.count, "\(context): expected two groups")
      for (index, group) in groups.enumerated() {
       let box = group.convert(group.bounds, to: root)
       let rows = descendants(group).compactMap { $0 as? WorkbenchPages.FormRow }
       precondition(rows.count == counts[index] && abs(box.width - frame.width) < 0.5,
                    "\(context): wrong number of rows or group width")
       var previous = box.maxY
       for row in rows {
        let bounds = row.convert(row.bounds, to: root)
        precondition(bounds.maxY <= previous + 0.5 && bounds.minY >= box.minY && bounds.height >= WorkbenchStyle.rowHeight,
                     "\(context): rows overlap or lie outside the group")
        previous = bounds.minY
        if input && index == 1 { continue }
        let controls = descendants(row)
        let actions = controls.compactMap { $0 as? NSButton }
        let labels = controls.compactMap { $0 as? NSTextField }
        precondition(actions.count == 1 && labels.count == 2, "\(context): missing choice or explanation")
        let action = actions[0]
        let button = action.convert(action.bounds, to: root)
        precondition(abs(box.maxX - button.maxX - WorkbenchStyle.rowInset) < 1 && abs(button.midY - bounds.midY) < 1,
                     "\(context): \(action.title) doesn't align with the trailing edge of its row")
        for label in labels {
         precondition(label.convert(label.bounds, to: root).maxX < button.minX, "\(context): \(action.title) covers the text")
        }
       }
      }
      let actions = descendants(groups[0]).compactMap { $0 as? NSButton }
      if input {
       let selectors = [#selector(WorkbenchPages.chooseWindow), #selector(WorkbenchPages.chooseFile), #selector(WorkbenchPages.chooseDisplay), #selector(WorkbenchPages.chooseExportVideo)]
       precondition(actions.compactMap(\.action) == Array(selectors.prefix(airBeta ? 1 : 4)),
                    "\(context): incorrect source actions")
       precondition(actions.allSatisfy { abs($0.bounds.width - actions[0].bounds.width) < 0.5 },
                    "\(context): misaligned source actions")
       precondition(descendants(groups[1]).contains { ($0 as? NSButton)?.action == #selector(WorkbenchPages.refreshShareable) },
                    "\(context): missing refresh action")
       precondition((pages.captureCapPopup.superview != nil) == !airBeta, "\(context): capture limit visibility")
      } else {
       let scalers = descendants(groups[1]).compactMap { $0 as? NSButton }
       precondition((actions + scalers).allSatisfy { $0.action == #selector(WorkbenchPages.useLibrary(_:)) })
       precondition(actions.map { $0.identifier?.rawValue } == ["apple.lowlatency|vt.llfi.temporal.1", "rife.metal|rife-v4.25", "apple.frc|vt.frc.normal"])
       precondition(actions[0].isEnabled == (LiveEngineSelection.defaultSelection.engine == "apple.lowlatency"))
       if #available(macOS 15.4, *) { precondition(actions[2].isEnabled == supported) }
       precondition(scalers[0].isEnabled == supported && scalers[1].isEnabled == supported && scalers[2].isEnabled)
       precondition(scalers[0] === pages.srLibraryButtons["apple.low-sr"] && scalers[1] === pages.srLibraryButtons["apple.video-sr"] &&
                    scalers[2] === pages.srLibraryButtons["artcnn.c4f16"])
       precondition(scalers[3] === pages.srLibraryButtons["metalfx.spatial"] && scalers[4] === pages.srLibraryButtons["lanczos"])
       precondition(scalers[3].isEnabled == ScalerSelection.supportsMetalFX && scalers[4].isEnabled)
       for (index, id) in ["integer", "bilinear", "edge-adaptive", "catmull-rom", "fsr1"].enumerated() {
        precondition(scalers[index+5] === pages.srLibraryButtons[id] && scalers[index+5].isEnabled)
       }
      }
      checked += 1
     }
    }
   }
  }
  print("Input and Library pages fit the window in Chinese and English at \(checked) size and content combinations")
 }

 @MainActor static func describe(_ view: NSView) -> String {
  if let field = view as? NSTextField { return "\"\(field.stringValue.prefix(40))\"" }
  if let button = view as? NSButton { return "\"\(button.title.prefix(40))\"" }
  return ""
 }
}
