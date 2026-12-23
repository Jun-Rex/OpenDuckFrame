#if !SP_APP_STORE
import Foundation

// The usage and error encoders accept only the values below. In particular, a
// failure must never carry an NSError, a path, a window title, or a log.
enum ActivitySource: String, Codable, Sendable {
    case file, window, display
}

struct UsageSample: Equatable, Sendable {
    enum Mode: String, Codable, Sendable { case playback, interpolation, upscale, both }
    let source: ActivitySource
    let mode: Mode

    init(source: ActivitySource, interpolation: Bool, upscale: Bool) {
        self.source = source
        switch (interpolation, upscale) {
        case (true, true): mode = .both
        case (true, false): mode = .interpolation
        case (false, true): mode = .upscale
        case (false, false): mode = .playback
        }
    }
}

struct UsagePulse: Encodable, Sendable {
    let schema = 1
    let installation: String
    let version: String
    let source: ActivitySource
    let mode: UsageSample.Mode
    let seconds: Int
}

struct ProductIssue: Equatable, Sendable {
    enum Code: String, Encodable, Sendable {
        case filePlayback = "file_playback"
        case fileEnhancement = "file_enhancement"
        case capture
        case liveEnhancement = "live_enhancement"
    }
    let source: ActivitySource
    let code: Code
    var cause: EnhancementFailure.Cause?

    /// Refines the enhancement categories, such as live_size. Nothing else is added.
    var category: String {
        guard let cause, code == .liveEnhancement || code == .fileEnhancement else { return code.rawValue }
        return (code == .liveEnhancement ? "live_" : "file_") + cause.rawValue
    }

    static func playback(diagnosis: String?, terminal: Bool?) -> Self? {
        guard terminal == true, let diagnosis,
              ["openFailed", "decoderCreate", "decodeFailed"].contains(diagnosis) else { return nil }
        return Self(source: .file, code: .filePlayback)
    }

    static func captureFailure(source: ActivitySource, streamCode: Int) -> Self? {
        // ScreenCaptureKit may stop normally, on permission denial, or when
        // the source closes. Count only specific terminal capture failures.
        guard source != .file, [-3802, -3804, -3805, -3811, -3812].contains(streamCode) else { return nil }
        return Self(source: source, code: .capture)
    }
}

struct IssueReport: Encodable, Sendable {
    let schema = 1
    let version: String
    let source: ActivitySource
    let code: String
}

struct ActivityClock {
    private var last: TimeInterval?
    private var elapsed: TimeInterval = 0
    private var interval = 30

    mutating func tick(_ sample: UsageSample?, now: TimeInterval) -> Int? {
        guard sample != nil else { self = Self(); return nil }
        defer { last = now }
        guard let last else { return nil }
        // Never backfill sleep, app suspension or a blocked main run loop.
        let step = now - last
        guard step > 0, step <= 6 else { self = Self(); return nil }
        elapsed += step
        guard elapsed >= Double(interval) else { return nil }
        let seconds = interval
        elapsed -= Double(seconds)
        interval = 60
        return seconds
    }
}

@MainActor final class ActivityPreferences {
    private enum Key {
        static let enabled = "ODFActivitySharing"
        static let installation = "ODFActivityInstallation"
        static let notices = "ODFAskBeforeReportingErrors"
        static let disclosed = "ODFActivityNoticeV1"
        static let lastPrompt = "ODFLastIssuePrompt"
    }
    private let defaults: UserDefaults
    private var clock = ActivityClock()
    private var pending: ProductIssue?
    init(_ defaults: UserDefaults) { self.defaults = defaults }

    var disclosed: Bool {
        get { defaults.bool(forKey: Key.disclosed) }
        set { defaults.set(newValue, forKey: Key.disclosed) }
    }
    var enabled: Bool {
        get { defaults.object(forKey: Key.enabled) == nil || defaults.bool(forKey: Key.enabled) }
        set {
            defaults.set(newValue, forKey: Key.enabled)
            guard !newValue else { return }
            defaults.removeObject(forKey: Key.installation)
            clock = ActivityClock()
        }
    }
    var notices: Bool {
        get { defaults.object(forKey: Key.notices) == nil || defaults.bool(forKey: Key.notices) }
        set {
            defaults.set(newValue, forKey: Key.notices)
            if !newValue { pending = nil }
        }
    }

    func pulse(_ sample: UsageSample?, now: TimeInterval, version: String) -> UsagePulse? {
        guard disclosed, enabled, let seconds = clock.tick(sample, now: now), let sample else { return nil }
        let id: String
        if let stored = defaults.string(forKey: Key.installation), let uuid = UUID(uuidString: stored),
           (uuid.uuid.6 >> 4) == 4, (uuid.uuid.8 >> 6) == 2 {
            id = uuid.uuidString.lowercased()
        } else {
            id = UUID().uuidString.lowercased()
            defaults.set(id, forKey: Key.installation)
        }
        return UsagePulse(installation: id, version: version, source: sample.source, mode: sample.mode, seconds: seconds)
    }

    func note(_ issue: ProductIssue) {
        guard notices, pending == nil else { return }
        pending = issue
    }

    var hasPendingIssue: Bool { pending != nil }

    func takeIssueIfIdle(_ idle: Bool, at now: Date) -> ProductIssue? {
        guard idle, disclosed, notices, let issue = pending else { return nil }
        pending = nil
        return reservePrompt(at: now) ? issue : nil
    }

    func reservePrompt(at now: Date) -> Bool {
        guard disclosed, notices else { return false }
        if let last = defaults.object(forKey: Key.lastPrompt) as? Date,
           now >= last && now.timeIntervalSince(last) < 86400 { return false }
        defaults.set(now, forKey: Key.lastPrompt)
        return true
    }
}

private final class RejectReportRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor final class ActivitySender {
    private let session: URLSession
    private var currentPulse: URLSessionDataTask?

    init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 6
        configuration.timeoutIntervalForResource = 10
        configuration.httpAdditionalHeaders = ["User-Agent": "OpenDuckFrame", "Accept-Language": "*"]
        session = URLSession(configuration: configuration, delegate: RejectReportRedirects(), delegateQueue: nil)
    }

    private func post(_ payload: some Encodable, path: String,
                      completion: @escaping @MainActor @Sendable (Bool) -> Void) -> URLSessionDataTask? {
        transmit(try? JSONEncoder().encode(payload), path: path, completion: completion)
    }

    func sendPerformance(_ data: Data, completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        _ = transmit(data, path: "app-performance", completion: completion)
    }

    private func transmit(_ body: Data?, path: String,
                          completion: @escaping @MainActor @Sendable (Bool) -> Void) -> URLSessionDataTask? {
        guard let url = URL(string: "https://openduckframe.cn/api/" + path), let body else {
            completion(false)
            return nil
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let task = session.dataTask(with: request) { _, response, error in
            let ok = error == nil && (response as? HTTPURLResponse)?.statusCode == 204
            Task { @MainActor in completion(ok) }
        }
        task.priority = URLSessionTask.lowPriority
        task.resume()
        return task
    }

    func send(_ pulse: UsagePulse) {
        currentPulse = post(pulse, path: "app-activity") { _ in }
    }

    func stopSharing() {
        currentPulse?.cancel()
        currentPulse = nil
    }

    func sendApproved(_ report: IssueReport, completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        _ = post(report, path: "app-error", completion: completion)
    }
}
#endif
