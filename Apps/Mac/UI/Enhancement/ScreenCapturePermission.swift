import AppKit

/// One permission request per app session, shared by all custom window-list entry points.
@MainActor
final class ScreenCapturePermission {
    static let shared = ScreenCapturePermission()

    private let preflight: () -> Bool
    private let request: () -> Bool
    private var requested = false
    private let defaults: UserDefaults
    private let openSettings: @MainActor () -> Void
    private static let askedKey = "OpenDuckFrameAskedForScreenRecording"

    init(preflight: @escaping () -> Bool = CGPreflightScreenCaptureAccess,
         request: @escaping () -> Bool = CGRequestScreenCaptureAccess,
         defaults: UserDefaults = .standard,
         openSettings: @escaping @MainActor () -> Void = ScreenCapturePermission.openSystemSettings) {
        self.preflight = preflight
        self.request = request
        self.defaults = defaults
        self.openSettings = openSettings
    }

    var hasAccess: Bool { preflight() }

    func ensureAccess() -> Bool {
        if preflight() { return true }
        if !requested {
            // Mark before showing the system prompt: AppKit can re-enter while it is open.
            requested = true
            defaults.set(true, forKey: Self.askedKey)
            _ = request()
        }
        return preflight()
    }

    /// macOS shows its own prompt only once. After that, take the user to the setting.
    func guide() {
        if defaults.bool(forKey: Self.askedKey) { openSettings() } else { _ = ensureAccess() }
    }

    static func openSystemSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") else { return }
        NSWorkspace.shared.open(url)
    }
}
