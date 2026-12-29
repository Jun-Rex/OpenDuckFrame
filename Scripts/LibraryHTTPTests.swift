import Foundation
import os

/// All requests are intercepted, including retries. Each path is a separate scripted transfer.
private final class MediaStub: URLProtocol, @unchecked Sendable {
    struct Request: Equatable {
        let range: String?
        let validator: String?
        init(_ range: String? = nil, _ validator: String? = nil) {
            self.range = range
            self.validator = validator
        }
    }
    private static let requests = OSAllocatedUnfairLock(initialState: [String: [Request]]())

    static func history(_ key: String) -> [Request] { requests.withLock { $0[key] ?? [] } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!, key = url.lastPathComponent
        let record = Request(request.value(forHTTPHeaderField: "Range"), request.value(forHTTPHeaderField: "If-Range"))
        let n = Self.requests.withLock {
            $0[key, default: []].append(record)
            return $0[key]!.count
        }
        precondition(request.value(forHTTPHeaderField: "Accept-Encoding") == "identity")
        func reply(_ status: Int, _ body: String, _ length: Int?, _ range: String? = nil,
                   tag: String? = "\"one\"", interrupted: Bool = false) {
            var headers = ["Content-Type": "video/mp4"]
            headers["Content-Length"] = length.map(String.init)
            headers["Content-Range"] = range
            headers["ETag"] = tag
            if key == "restart" && n == 1 { headers["Content-Disposition"] = "attachment; filename=old.mp4" }
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !body.isEmpty { client?.urlProtocol(self, didLoad: Data(body.utf8)) }
            if interrupted {
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
                    self.client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                }
            } else { client?.urlProtocolDidFinishLoading(self) }
        }
        if key.hasPrefix("cancel") { return }
        if key == "backoff" { reply(503, "", 0); return }
        if n > 9 { reply(404, "", 0); return } // Keep the broken retry loop observable and finite.
        if key == "oscillating" {
            reply(200, n.isMultiple(of: 2) ? "a" : "abc", 6, tag: nil)
            return
        }
        if key == "weak" {
            let tag = "W/\"one\""
            if n == 1 { reply(200, "abc", 6, tag: tag, interrupted: true) }
            else if record.range != nil { reply(206, "XYZ", 3, "bytes 3-5/6", tag: tag) }
            else { reply(200, "UVWXYZ", 6, tag: tag) }
            return
        }
        if n == 1 { reply(200, "abc", 6, interrupted: true); return }
        switch key {
        case "reverse": reply(206, "XYZ", 3, "bytes 3-2/6")
        case "long": reply(206, "XYZ", 3, "bytes 3-6/6")
        case "syntax": reply(206, "XYZ", 3, "bytes 3-one/6")
        case "length": reply(206, "XYZ", 3, "bytes 3-3/6")
        case "overrun": reply(206, "XYZ", nil, "bytes 3-3/6")
        case "wrongOffset": reply(206, "XYZ", 3, "bytes 2-4/6")
        case "restart": reply(200, "UVWXYZ", 6, tag: "\"two\"")
        case "short" where n == 2: reply(206, "de", 3, "bytes 3-5/6")
        case "segment" where n == 2: reply(206, "de", 2, "bytes 3-4/6")
        case "segment", "short": reply(206, "f", 1, "bytes 5-5/6")
        default: reply(206, "def", 3, "bytes 3-5/6")
        }
    }
}

@main struct LibraryHTTPTests {
    static func main() async throws {
        // Fail the test instead of stalling the entire suite on a lost continuation.
        DispatchQueue.global().asyncAfter(deadline: .now() + 20) {
            print("Timed out waiting for the simulated download or its cancellation")
            exit(1)
        }
        if try await !verify() { exit(1) }
        print("HTTP resume, validation, retry bounds and cancellation passed.")
    }

    private static func verify() async throws -> Bool {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        func run(_ key: String, pause: Double = 0.001) async throws -> String {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [MediaStub.self]
            let remote = URL(string: "https://download.invalid/\(key)")!
            let result = try await MovieDownload(remote, folder: root, pause: pause) { _ in }.run(configuration: config)
            let content = try String(contentsOf: result, encoding: .utf8)
            return result.lastPathComponent == key ? content : "\(result.lastPathComponent) \(content)"
        }
        var failures = 0
        func check(_ ok: Bool, _ description: String) {
            if !ok { failures += 1; print("FAIL \(description)") }
        }
        let resume = MediaStub.Request("bytes=3-", "\"one\"")
        let next = MediaStub.Request("bytes=5-", "\"one\"")
        for (key, result, requests) in [
            ("weak", "UVWXYZ", [MediaStub.Request(), MediaStub.Request()]),
            ("valid", "abcdef", [.init(), resume]),
            ("segment", "abcdef", [.init(), resume, next]),
            ("short", "abcdef", [.init(), resume, next]),
            ("restart", "UVWXYZ", [.init(), resume])
        ] {
            let content = try await run(key)
            let history = MediaStub.history(key)
            check(content == result && requests == history, "\(key) returned \(content), requests \(history)")
        }
        for key in ["reverse", "long", "syntax", "length", "overrun", "wrongOffset", "oscillating"] {
            do {
                let body = try await run(key)
                check(false, "\(key) published \(body)")
            } catch TransferError.download {}
            check(!fm.fileExists(atPath: root.appendingPathComponent(key).path), "\(key) output survived")
        }
        let attempts = MediaStub.history("oscillating").count
        check(attempts == 4, "restarted without advancing \(attempts) times")
        for key in ["cancelRequest", "backoff"] {
            let task = Task { try await run(key, pause: 60) }
            while MediaStub.history(key).isEmpty { try await Task.sleep(for: .milliseconds(2)) }
            try await Task.sleep(for: .milliseconds(30))
            task.cancel()
            do { _ = try await task.value; check(false, "\(key) saved despite cancellation") }
            catch is CancellationError {}
        }
        for index in 0..<20 {
            let task = Task { try await run("cancelStart\(index)") }
            await Task.yield()
            task.cancel()
            do { _ = try await task.value; check(false, "published while stopping at startup") }
            catch is CancellationError {}
        }
        let partials = try fm.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix(".download-") }
        check(partials.isEmpty, "partial files remained after cancellation")
        return failures == 0
    }
}
