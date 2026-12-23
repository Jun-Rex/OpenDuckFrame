import Foundation

@main
struct ScreenCapturePermissionTests {
    @MainActor static func main() {
        let suite = "odf.permission.tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var allowed = false
        var requests = 0
        var gate: ScreenCapturePermission!
        gate = ScreenCapturePermission(preflight: { allowed }, request: {
            requests += 1
            // The system dialog can run a nested event loop and re-enter the caller.
            precondition(!gate.ensureAccess())
            return false
        }, defaults: defaults)

        precondition(!gate.hasAccess)
        precondition(requests == 0, "Checking status alone must not request access")
        precondition(!gate.ensureAccess())
        for _ in 0..<20 { precondition(!gate.ensureAccess()) }
        precondition(requests == 1, "Repeated refreshes must not repeat the request")
        allowed = true
        precondition(gate.ensureAccess(), "A later system grant must be noticed")
        allowed = false
        precondition(!gate.ensureAccess())
        precondition(requests == 1, "Revocation must not restart the request loop")

        var alreadyAllowedRequests = 0
        let alreadyAllowed = ScreenCapturePermission(preflight: { true }, request: {
            alreadyAllowedRequests += 1
            return true
        }, defaults: defaults)
        precondition(alreadyAllowed.ensureAccess())
        precondition(alreadyAllowedRequests == 0, "An authorized app must not request again")

        // The shortcut has no list to show guidance in: prompt once, then open the setting.
        var prompts = 0, opened = 0
        defaults.removePersistentDomain(forName: suite)
        func launch() -> ScreenCapturePermission {
            ScreenCapturePermission(preflight: { false }, request: { prompts += 1; return false },
                                    defaults: defaults, openSettings: { opened += 1 })
        }
        launch().guide()
        precondition(prompts == 1 && opened == 0)
        let relaunched = launch()
        relaunched.guide()
        relaunched.guide()
        precondition(prompts == 1 && opened == 2)
        print("Screen capture permission tests passed")
    }
}
