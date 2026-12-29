import Foundation

func isMovieURL(_ url: URL) -> Bool {
    ["http", "https"].contains(url.scheme?.lowercased()) && url.host?.isEmpty == false
}

func displayInput(_ url: URL) -> String {
    if url.isFileURL { return url.path }
    var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
    parts?.user = nil
    parts?.password = nil
    parts?.query = nil
    parts?.fragment = nil
    return parts?.string ?? ""
}

func downloadName(_ suggested: String?, _ url: URL) -> String {
    for candidate in [suggested, url.lastPathComponent].compactMap({ $0 }) {
        let name = candidate.components(separatedBy: CharacterSet(charactersIn: "/\\:")).last!
            .components(separatedBy: .controlCharacters).joined().trimmingCharacters(in: .whitespaces)
        if !name.isEmpty && name != "." && name != ".." { return name }
    }
    return "movie.mp4"
}

/// Delegate callbacks run serially. Keep the partial file in the requested workspace
/// and resume only at the byte offset acknowledged by the server.
final class MovieDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let source: URL
    private let folder: URL
    private let progress: @Sendable (Double?) -> Void
    private var file: FileHandle?
    private var received: Int64 = 0, expected: Int64 = -1
    private var validator: String?, filename: String?
    private var retries = 0
    private var furthest: Int64 = 0, responseLimit: Int64 = -1
    private var busy = false, pausing = false, stopped = false
    private let pause: Double
    private var last = Date.distantPast
    private var result: CheckedContinuation<Void, Error>?
    private var failure: Error?

    init(_ source: URL, folder: URL, pause: Double = 5, progress: @escaping @Sendable (Double?) -> Void) {
        self.source = source
        self.pause = pause
        self.folder = folder
        self.progress = progress
    }

    func run(configuration: URLSessionConfiguration = .ephemeral) async throws -> URL {
        let partial = folder.appendingPathComponent(".download-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: partial.path, contents: nil) else { throw TransferError.writing }
        file = try FileHandle(forWritingTo: partial)
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        defer {
            session.finishTasksAndInvalidate()
            try? file?.close()
            unlink(partial.path)
        }
        progress(nil)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                // Serialize the first request with cancellation, just like retries.
                session.delegateQueue.addOperation { [self] in
                    guard !stopped else { continuation.resume(throwing: CancellationError()); return }
                    result = continuation
                    start(session)
                }
            }
            try Task.checkCancellation()
            try file?.close()
            file = nil
            let saved = folder.appendingPathComponent(downloadName(filename, source))
            try FileManager.default.moveItem(at: partial, to: saved)
            return saved
        } onCancel: {
            // On the delegate queue, so no attempt can start on an invalidated session.
            session.delegateQueue.addOperation { [self] in
                stopped = true
                session.invalidateAndCancel()
                if pausing { pausing = false; result?.resume(throwing: CancellationError()) }
            }
        }
    }

    private static func validator(_ http: HTTPURLResponse) -> String? {
        if let tag = http.value(forHTTPHeaderField: "ETag") {
            // A weak ETag can stay the same across byte-different encodings.
            guard tag.first == "\"", tag.last == "\"", tag.count >= 2,
                  !tag.dropFirst().dropLast().contains("\"") else { return nil }
            return tag
        }
        return http.value(forHTTPHeaderField: "Last-Modified")
    }

    private static func part(_ http: HTTPURLResponse, from offset: Int64) throws -> (limit: Int64, total: Int64) {
        let prefix = "bytes \(offset)-"
        guard let range = http.value(forHTTPHeaderField: "Content-Range"),
              range.lowercased().hasPrefix(prefix) else { throw TransferError.download }
        let parts = range.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let end = Int64(parts[0]), let total = Int64(parts[1]), offset <= end, end < total,
              http.expectedContentLength < 0 || http.expectedContentLength == end + 1 - offset else {
            throw TransferError.download
        }
        return (end + 1, total)
    }

    private func start(_ session: URLSession) {
        var request = URLRequest(url: source)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if received > 0, let validator {
            request.setValue("bytes=\(received)-", forHTTPHeaderField: "Range")
            request.setValue(validator, forHTTPHeaderField: "If-Range")
        } else {
            // Nothing proves that the server still has the same file, so begin again.
            received = 0
        }
        session.dataTask(with: request).resume()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let url = request.url, isMovieURL(url) else {
            failure = TransferError.download
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        do {
            guard let http = response as? HTTPURLResponse, let url = http.url, isMovieURL(url) else { throw TransferError.download }
            if http.mimeType?.lowercased() == "text/html" { throw TransferError.html }
            if http.statusCode == 206 {
                guard received > 0, let validator else { throw TransferError.download }
                let (limit, total) = try Self.part(http, from: received)
                // Some servers ignore If-Range and continue a different file. Unless this is surely the same one, begin again.
                if (expected > 0 && total != expected) || Self.validator(http) != validator {
                    self.validator = nil
                    busy = true
                    completionHandler(.cancel)
                    return
                }
                expected = total
                responseLimit = limit
            } else {
                if http.statusCode >= 500 || http.statusCode == 429 { busy = true; completionHandler(.cancel); return }
                guard http.statusCode == 200 else { throw TransferError.download }
                try file?.truncate(atOffset: 0)
                received = 0
                filename = nil
                expected = http.expectedContentLength
                responseLimit = expected
                validator = Self.validator(http)
            }
            if http.value(forHTTPHeaderField: "Content-Disposition") != nil { filename = http.suggestedFilename }
            if expected > 0 { try Destination(folder).check(expected - received) }
            completionHandler(.allow)
        } catch {
            failure = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        // A chunked 206 may have no Content-Length. Never write bytes past its declared range.
        if responseLimit >= 0 && Int64(data.count) > responseLimit - received {
            failure = TransferError.download
            dataTask.cancel()
            return
        }
        do {
            try file?.write(contentsOf: data)
            received += Int64(data.count)
            if Date.now.timeIntervalSince(last) >= 10 {
                last = .now
                progress(expected > 0 ? min(1, Double(received) / Double(expected)) : nil)
            }
        } catch {
            failure = (error as? CocoaError)?.code == .fileWriteOutOfSpace ? TransferError.space : TransferError.writing
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let failure { result?.resume(throwing: failure) }
        else if stopped || (!busy && (error as? URLError)?.code == .cancelled) { result?.resume(throwing: CancellationError()) }
        else if error != nil || (expected >= 0 && received != expected) {
            busy = false
            // Three tries in a row without any new data. A long movie may drop more often than that.
            if received > furthest { furthest = received; retries = 0 }
            guard retries < 3 else { result?.resume(throwing: TransferError.download); return }
            retries += 1
            pausing = true
            DispatchQueue.global().asyncAfter(deadline: .now() + pause * Double(retries)) {
                session.delegateQueue.addOperation { [self] in
                    guard pausing else { return }
                    pausing = false
                    start(session)
                }
            }
        } else {
            result?.resume()
        }
    }
}
