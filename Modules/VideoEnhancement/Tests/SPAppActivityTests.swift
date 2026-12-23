import Foundation
import os

// Every test request, including a cancelled heartbeat, stops here on this Mac.
private final class Sink: URLProtocol, @unchecked Sendable {
    private static let observations = OSAllocatedUnfairLock(initialState: ([URLRequest](), false))
    static var requests: [URLRequest] { observations.withLock { $0.0 } }
    static var cancelled: Bool { observations.withLock { $0.1 } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.observations.withLock { $0.0.append(request) }
        guard request.url?.path == "/api/app-error" else { return }
        let response = HTTPURLResponse(url: request.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!
        client!.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client!.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {
        if request.url?.path == "/api/app-activity" { Self.observations.withLock { $0.1 = true } }
    }
}

@main struct ActivityTests {
    static func payload(_ value: some Encodable) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as! [String: Any]
    }

    @MainActor static func main() async throws {
        let suite = "odf.activity.tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        // Textual preferences (including command-line defaults) must never
        // silently re-enable sharing. The settings UI stores real Booleans.
        for value: Any in ["NO", "false", "0", 0, false] {
            defaults.set(value, forKey: "ODFActivitySharing")
            defaults.set(value, forKey: "ODFAskBeforeReportingErrors")
            let saved = ActivityPreferences(defaults)
            precondition(!saved.enabled && !saved.notices, "Disabled value was ignored")
        }
        defaults.removePersistentDomain(forName: suite)
        let prefs = ActivityPreferences(defaults)
        let sample = UsageSample(source: .file, interpolation: true, upscale: true)
        let other = UsageSample(source: .window, interpolation: true, upscale: false)
        func tick(_ t: Int, _ value: UsageSample? = nil) -> UsagePulse? {
            prefs.pulse(value, now: TimeInterval(t), version: "0.13.0")
        }
        precondition(prefs.enabled && prefs.notices && !prefs.disclosed)
        for i in 0...35 { precondition(tick(i, sample) == nil) }
        precondition(defaults.persistentDomain(forName: suite)?.isEmpty != false)
        prefs.disclosed = true
        for i in 36...64 { precondition(tick(i, sample) == nil) }
        precondition(tick(65) == nil)
        for i in 66...95 { precondition(tick(i, sample) == nil) }
        let first = tick(96, sample)!
        precondition(first.seconds == 30 && first.mode == .both)
        let original = try payload(first)
        precondition(Set(original.keys) == ["schema","installation","source","mode","version","seconds"])
        precondition(UUID(uuidString: first.installation) != nil)
        for i in 97...155 { precondition(tick(i, other) == nil) }
        let second = tick(156, other)!
        precondition(second.source == .window && second.mode == .interpolation && second.seconds == 60)
        precondition(second.installation == first.installation)
        for i in 200...229 { precondition(tick(i, sample) == nil) }
        precondition(tick(230, sample)?.seconds == 30)
        prefs.enabled = false
        let reopened = ActivityPreferences(defaults)
        precondition(!reopened.enabled && reopened.disclosed)
        precondition(!defaults.dictionaryRepresentation().values.contains { ($0 as? String) == first.installation })
        for i in 231...301 { precondition(tick(i, sample) == nil) }
        prefs.enabled = true
        for i in 302...331 { precondition(tick(i, sample) == nil) }
        precondition(tick(332, sample)!.installation != first.installation)
        prefs.enabled = false

        let now = Date()
        for code in [-3801, -3815, -3817, -3821] {
            precondition(ProductIssue.captureFailure(source: .window, streamCode: code) == nil)
        }
        precondition(ProductIssue.playback(diagnosis: "indexAtTailDownloading", terminal: true) == nil)
        precondition(ProductIssue.playback(diagnosis: "decodeFailed", terminal: false) == nil)
        let issue = ProductIssue.playback(diagnosis: "decodeFailed", terminal: true)!
        prefs.note(issue)
        precondition(prefs.takeIssueIfIdle(false, at: now) == nil && prefs.hasPendingIssue)
        prefs.notices = false
        precondition(!prefs.hasPendingIssue)
        prefs.notices = true
        prefs.note(issue)
        prefs.note(ProductIssue.captureFailure(source: .display, streamCode: -3811)!)
        precondition(prefs.takeIssueIfIdle(true, at: now) == issue)
        prefs.note(issue)
        precondition(prefs.takeIssueIfIdle(true, at: now.addingTimeInterval(100)) == nil)
        reopened.note(issue)
        precondition(reopened.takeIssueIfIdle(true, at: now.addingTimeInterval(86400)) == issue)
        let report = IssueReport(version: "0.13.0", source: issue.source, code: issue.category)
        let data = try payload(report)
        precondition(Set(data.keys) == ["schema","version","source","code"])
        precondition(data["code"] as? String == "file_playback")
        precondition(ProductIssue(source: .window, code: .liveEnhancement, cause: .size).category == "live_size")
        precondition(ProductIssue(source: .file, code: .fileEnhancement, cause: .format).category == "file_format")
        precondition(ProductIssue(source: .window, code: .capture, cause: .engine).category == "capture")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Sink.self]
        let sender = ActivitySender(configuration: config)
        sender.send(first)
        for _ in 0..<100 where Sink.requests.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        sender.stopSharing()
        for _ in 0..<100 where !Sink.cancelled { try await Task.sleep(for: .milliseconds(10)) }
        precondition(Sink.cancelled)
        let ok = await withCheckedContinuation { cont in
            sender.sendApproved(report) { success in cont.resume(returning: success) }
        }
        precondition(ok && Sink.requests.count == 2)
        for (request,path) in zip(Sink.requests, ["app-activity","app-error"]) {
            precondition(request.url?.absoluteString == "https://openduckframe.cn/api/" + path)
            precondition(request.httpMethod == "POST" && request.value(forHTTPHeaderField: "Cookie") == nil)
            precondition(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        }
        print("Passed disclosure, active time, pause, sleep, stop, reset, opt-out, issue eligibility, cooldown, payload and isolated transport checks")
    }
}
