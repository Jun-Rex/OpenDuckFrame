enum AppLanguage { static var current: String? { nil }; static func effectiveLanguage(for code: String?) -> String? { "en" } }
enum VTLowLatencyFrameInterpolationConfiguration { static var isSupported = false }
enum SPRifeExperiments { static var airBeta = false }
enum SPAppleVideoSR { static func isSupported() -> Bool { true } }
enum SPAppleLowLatencySR { static func isSupported() -> Bool { true } }

// Lays out the production Input and Library pages in an offscreen window.
// Nothing is shown, captured or written to preferences.
@MainActor private final class WorkbenchPages: NSObject {
 struct Shareable { var title: String; var bundle = "app.example" }
 // ACTUAL_PAGE_STATE
 let sourceHost = NSView()
 let libraryHost = NSView()
 var profile = EnhancementProfile()
 var shareableWindows: [Shareable] = []
 var shareableDisplays: [Shareable] = []
 @objc func start() {}
 @objc func chooseWindow() {}
 @objc func chooseDisplay() {}
 @objc func chooseFile() {}
 @objc func captureCapChanged() {}
 @objc func refreshShareable() {}
 @objc func useLibrary(_ sender: NSButton) {}
 @objc func pickShareable(_ sender: NSButton) {}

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
  for language in ["zh", "en"] {
   UserDefaults.standard.register(defaults: [EnhancementText.languageKey: language])
   let pages = WorkbenchPages()
   let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 700),
                         styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: true)
   let root = pages.build()
   window.contentView = root
   for (name, host) in [("Input", pages.sourceHost), ("Library", pages.libraryHost)] {
    pages.sourceHost.isHidden = host !== pages.sourceHost
    pages.libraryHost.isHidden = host !== pages.libraryHost
    for stressed in [false, true] {
     let title = stressed ? long : "Window"
     pages.sourceLabel.stringValue = title
     pages.fileLimitLabel.stringValue = stressed ? long : ""
     pages.profile.recents = [RecentEnhancementSource(kind: "window", title: title, bundleIdentifier: "app.example")]
     pages.shareableWindows = [WorkbenchPages.Shareable(title: title)]
     pages.shareableDisplays = [WorkbenchPages.Shareable(title: title)]
     pages.reloadRecents()
     pages.rebuildShareList()
     // 540 is the minimum content width the workbench window declares; 560 is its default.
     // The fine sweep crosses every width at which a line of text wraps.
     for width in Array(stride(from: 540, through: 760, by: 2)) + [1100, 1728] as [CGFloat] {
      let context = "\(name) page, \(language), width \(Int(width))\(stressed ? ", long titles" : "")"
      window.setContentSize(NSSize(width: width, height: 700))
      // Wrapping labels settle their height one pass after their width.
      for _ in 0..<3 { root.needsLayout = true; window.layoutIfNeeded() }
      precondition(abs(root.bounds.width - width) < 0.5,
                   "\(context): content forces the window to \(root.bounds.width). Let the widest view shrink or wrap below priority 500 instead of fixing its width.")
      func visit(_ view: NSView) {
       guard !view.isHidden else { return }
       let frame = view.convert(view.bounds, to: root)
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
