import AppKit
import ServiceManagement

/// Menu bar entry for the life of the app. The window shortcut works without
/// any open window, so there has to be a visible way back in and out.
@MainActor final class StatusMenu: NSObject, NSMenuDelegate {
    static let shared = StatusMenu()
    private var item: NSStatusItem?

    func install() {
        guard item == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.autosaveName = "OpenDuckFrame"
        item.button?.image = Self.duck
        item.button?.toolTip = "OpenDuckFrame"
        item.button?.setAccessibilityLabel("OpenDuckFrame")
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        self.item = item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        EnhancementWorkbenchController.shared.fillStatusMenu(menu)
    }

    /// The app's duck in profile, drawn as a template for light and dark menu bars.
    static let duck: NSImage = {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            NSColor.black.setFill()
            let body = NSBezierPath()
            body.move(to: NSPoint(x: 1.6, y: 9.4))
            body.curve(to: NSPoint(x: 7.4, y: 8.6), controlPoint1: NSPoint(x: 3.4, y: 7.6), controlPoint2: NSPoint(x: 5.6, y: 7.9))
            body.line(to: NSPoint(x: 13.2, y: 9.2))
            body.curve(to: NSPoint(x: 9.2, y: 1.8), controlPoint1: NSPoint(x: 15.8, y: 6), controlPoint2: NSPoint(x: 13.6, y: 1.8))
            body.curve(to: NSPoint(x: 1.6, y: 9.4), controlPoint1: NSPoint(x: 3.8, y: 1.8), controlPoint2: NSPoint(x: 1.2, y: 5))
            body.close()
            body.fill()
            NSBezierPath(ovalIn: NSRect(x: 6.7, y: 7.2, width: 8, height: 8)).fill()
            let beak = NSBezierPath()
            beak.move(to: NSPoint(x: 13.9, y: 12.6))
            beak.curve(to: NSPoint(x: 17.3, y: 10.9), controlPoint1: NSPoint(x: 15.3, y: 12.5), controlPoint2: NSPoint(x: 17.1, y: 12))
            beak.curve(to: NSPoint(x: 13.7, y: 9.5), controlPoint1: NSPoint(x: 17.3, y: 9.8), controlPoint2: NSPoint(x: 15.2, y: 9.3))
            beak.close()
            beak.fill()
            NSGraphicsContext.current?.compositingOperation = .clear
            NSBezierPath(ovalIn: NSRect(x: 10.9, y: 11.3, width: 1.7, height: 1.7)).fill()
            return true
        }
        image.isTemplate = true
        return image
    }()
}

/// Opening at login keeps the shortcut and IINA enhancement ready after a restart.
@MainActor enum LoginLaunch {
    static var enabled: Bool { SMAppService.mainApp.status == .enabled }

    /// Returns false when macOS still needs the user's approval in System Settings.
    static func set(_ on: Bool) throws -> Bool {
        if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        guard SMAppService.mainApp.status == .requiresApproval else { return true }
        SMAppService.openSystemSettingsLoginItems()
        return false
    }

    /// Valid only while the app finishes launching.
    static var isCurrentLaunch: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent, event.eventID == kAEOpenApplication else { return false }
        return event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }
}

/// With the option on, the Dock icon and main menu are present only while a window is open.
@MainActor enum DockIcon {
    private static let key = "OpenDuckFrameHideDockIcon"
    private static var observing = false

    static var hidesWithoutWindows: Bool {
        get { UserDefaults.standard.bool(forKey: key) }
        set { UserDefaults.standard.set(newValue, forKey: key); start() }
    }

    static func start() {
        if !observing {
            observing = true
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.willCloseNotification] {
                // A closing window is still visible while the notification is delivered.
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                    DispatchQueue.main.async { MainActor.assumeIsolated { refresh() } }
                }
            }
        }
        refresh()
    }

    static func policy(hides: Bool, windowOpen: Bool) -> NSApplication.ActivationPolicy {
        hides && !windowOpen ? .accessory : .regular
    }

    private static func refresh() {
        guard !NSApp.isHidden else { return }
        let open = NSApp.windows.contains { ($0.isVisible || $0.isMiniaturized) && $0.canBecomeMain && !($0 is NSPanel) }
        let wanted = policy(hides: hidesWithoutWindows, windowOpen: open)
        guard NSApp.activationPolicy() != wanted else { return }
        NSApp.setActivationPolicy(wanted)
        if wanted == .regular { NSApp.activate(ignoringOtherApps: true) }
    }
}
