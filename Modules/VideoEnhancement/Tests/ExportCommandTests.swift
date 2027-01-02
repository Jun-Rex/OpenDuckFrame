import Foundation

private final class InterruptedMovie: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    nonisolated(unsafe) static var busy = 0, attempts = 0
    override func startLoading() {
        let url = request.url!
        if url.path == "/busy.mp4" || url.path == "/down.mp4", Self.busy > 0 || url.path == "/down.mp4" {
            Self.busy -= 1
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil, headerFields: [:])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let range = request.value(forHTTPHeaderField: "Range")
        if url.path == "/replaced.mp4" || url.path == "/unnamed.mp4" {
            // This server ignores If-Range and continues the new file.
            Self.attempts += 1
            let again = request.value(forHTTPHeaderField: "Range") != nil, first = Self.attempts == 1
            precondition(again == (Self.attempts == 2))
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: again ? 206 : 200, httpVersion: nil, headerFields:
                ["Content-Type": "video/mp4", url.path == "/unnamed.mp4" && !first ? "X-None" : "ETag": first ? "\"old\"" : "\"new\"", "Content-Length": again ? "3" : "6", "Content-Range": "bytes 3-5/6"])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data((first ? "abc" : again ? "XYZ" : "UVWXYZ").utf8))
            if !first { client?.urlProtocolDidFinishLoading(self); return }
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
                self.client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            }
            return
        }
        if url.path == "/changing.mp4" {
            // Another movie appears under the same link, and nothing in the answer says so.
            Self.attempts += 1
            precondition(range == nil, "Without a validator the download must begin again")
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Length": "6"])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data((Self.attempts == 1 ? "abc" : "UVWXYZ").utf8))
            if Self.attempts > 1 { client?.urlProtocolDidFinishLoading(self); return }
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
                self.client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            }
            return
        }
        let html = url.path == "/page"
        var headers = ["Content-Type": html ? "text/html" : "video/mp4", "Content-Length": range == nil ? "6" : "3", "ETag": "\"one\""]
        if let range {
            precondition(range == "bytes=3-" && request.value(forHTTPHeaderField: "If-Range") == "\"one\"")
            headers["Content-Range"] = "bytes 3-5/6"
        }
        let response = HTTPURLResponse(url: url, statusCode: range == nil ? 200 : 206, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data((range == nil ? "abc" : "def").utf8))
        if range == nil && !html {
            // Allow URLSession to deliver the first chunk before the connection breaks.
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
                self.client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            }
        }
        else { client?.urlProtocolDidFinishLoading(self) }
    }
}

@main struct ExportCommandTests {
    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let url = URL(string: "https://example.org/media/Trip.mp4?private=1#part")!
        precondition(displayInput(url) == "https://example.org/media/Trip.mp4")
        precondition(isMovieURL(url) && !isMovieURL(root))
        precondition(downloadName("../a\\b/c\n.mp4", url) == "c.mp4")
        precondition(downloadName("..", url) == "Trip.mp4")
        precondition(downloadName(nil, url) == "Trip.mp4")
        let share = "/Volumes/" + UUID().uuidString
        precondition(volumeRoot(share + "/Shows/a.mp4") == share)
        precondition(volumeRoot("/VolumesExtra/Films") == nil)
        precondition(!mounted(share + "/Shows", on: "/"))
        precondition(mounted(share + "/Shows", on: share))
        precondition(!mounted(share + "2/Shows", on: share))
        var retry = DestinationRetry(minutes: 1)
        precondition(!retry.waited)
        for i in 0..<6 { precondition(retry.delay(now: Double(i * 10)) == 10) }
        precondition(retry.waited)
        precondition(retry.delay(now: 60) == nil)
        var job = Job(input: "/trip.mp4", arguments: [])
        precondition(job.state == .queued)
        job.start()
        for i in 1...2 {
            job.start()
            precondition(job.state == .running && job.restarts == i)
        }
        job.start()
        precondition(job.state == .failed && job.error == "processing")
        job.retry()
        precondition(job.state == .queued && job.restarts == 0 && job.error == nil)
        // A restart of the Mac slows the job down once. The second one ends it.
        job.start()
        job.start()
        precondition(job.restarts == 1 && job.eased == nil)
        job.phase = "waiting"
        job.start(written: .distantPast)
        precondition(job.restarts == 2 && job.eased == nil, "Waiting for a share can't bring the Mac down")
        job.restarts = 0
        (job.phase, job.reason) = ("paused", "battery")
        job.start(written: .distantPast)
        precondition(job.restarts == 1 && job.eased == nil, "Waiting for the charger can't bring the Mac down")
        job.retry()
        job.start()
        job.start(written: .distantPast)
        precondition(job.state == .running && job.restarts == 1 && job.eased == true)
        job.start(written: .distantPast)
        precondition(job.state == .failed && job.error == "mac_restarted")
        // Asking again starts the count anew, but the load stays down.
        job.retry()
        job.start()
        job.start(written: .distantPast)
        precondition(job.state == .running && job.eased == true)
        job.retry()
        job.cancel()
        precondition(job.exitCode == 130)
        let store = JobStore(root: root)
        try store.save(job)
        let loaded = try store.load(job.id)
        precondition(loaded.exitCode == 130)
        let lock = try store.workerLock()
        precondition(lock != nil)
        let second = try store.workerLock()
        precondition(second == nil)
        try lock?.close()
        let third = try store.workerLock()
        precondition(third != nil)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [InterruptedMovie.self]
        let remote = MovieDownload(url, folder: root, pause: 0.01) { _ in }
        let movie = try await remote.run(configuration: config)
        let content = try String(contentsOf: movie, encoding: .utf8)
        precondition(content == "abcdef")
        for name in ["changing", "replaced", "unnamed"] {
            InterruptedMovie.attempts = 0
            let changed = try await MovieDownload(URL(string: "https://example.org/\(name).mp4")!, folder: root, pause: 0.01) { _ in }
                .run(configuration: config)
            precondition(FileManager.default.contents(atPath: changed.path) == Data("UVWXYZ".utf8), "Two movies must never be joined")
        }
        InterruptedMovie.busy = 2
        let recovered = try await MovieDownload(URL(string: "https://example.org/busy.mp4")!, folder: root, pause: 0.01) { _ in }
            .run(configuration: config)
        precondition(FileManager.default.contents(atPath: recovered.path) == Data("abcdef".utf8), "A busy server deserves another try")
        do {
            _ = try await MovieDownload(URL(string: "https://example.org/down.mp4")!, folder: root, pause: 0.01) { _ in }.run(configuration: config)
            preconditionFailure("A server that stays down must fail")
        } catch TransferError.download {}
        let waiting = Task { try await MovieDownload(URL(string: "https://example.org/down.mp4")!, folder: root, pause: 60) { _ in }.run(configuration: config) }
        try await Task.sleep(for: .milliseconds(300))
        waiting.cancel()
        let asked = ContinuousClock.now
        do { _ = try await waiting.value; preconditionFailure("Stopped download finished") } catch is CancellationError {}
        precondition(ContinuousClock.now - asked < .seconds(2), "Stop must not wait for the next try")
        try Data("{".utf8).write(to: store.path(UUID().uuidString))
        let readable = try store.list()
        precondition(readable.count == 1, "One damaged record must not hide the others")
        do {
            _ = try await MovieDownload(URL(string: "https://example.org/page")!, folder: root) { _ in }.run(configuration: config)
            preconditionFailure("HTML accepted")
        } catch TransferError.html {}
        let folder = try Destination(root.appendingPathComponent("out/nested", isDirectory: true))
        // A copy cut off by a lost share, a crash or a power failure is removed as soon as its folder is back.
        let work = root.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        func left(_ folder: URL) -> Int { (try? FileManager.default.contentsOfDirectory(atPath: folder.path).count) ?? -1 }
        let copying = try PartialCopy(in: folder.folder, work: work)
        try Data("half".utf8).write(to: copying.url)
        PartialCopy.sweep(work)
        precondition(FileManager.default.fileExists(atPath: copying.url.path), "A copy under way must stay")
        copying.close()
        let away = root.appendingPathComponent("away", isDirectory: true)
        try FileManager.default.moveItem(at: folder.folder, to: away)
        PartialCopy.sweep(work)
        precondition(left(work) == 1, "The record must outlive a lost share")
        try FileManager.default.moveItem(at: away, to: folder.folder)
        try Data("mine".utf8).write(to: folder.folder.appendingPathComponent(".odf-other"))
        PartialCopy.sweep(work)
        precondition(left(work) == 0 && left(folder.folder) == 1, "Only the recorded copy may go")
        let target = folder.folder.appendingPathComponent("verified.mp4")
        let partial = folder.folder.appendingPathComponent(".odf-partial")
        _ = try await folder.copy(movie, through: partial) { temp in
            precondition(temp == partial)
            return rename(temp.path, target.path) == 0 ? target : nil
        }
        precondition(!FileManager.default.fileExists(atPath: partial.path))
        let verified = try Data(contentsOf: target)
        precondition(verified == Data(content.utf8))
        func expectOrigin(_ expected: String?) throws {
            let actual = try Origin.read(target)
            precondition(actual == expected)
        }
        try expectOrigin(nil)
        try "previous\n6".write(to: Origin.record(target), atomically: true, encoding: .utf8)
        try expectOrigin("previous")
        try "previous\n7".write(to: Origin.record(target), atomically: true, encoding: .utf8)
        try expectOrigin(nil)
        try Origin.write("current", to: target)
        try expectOrigin("current")
        let base = "6 3840x2160 48 mp4"
        try Origin.write(base, to: target)
        let same = Origin.movie(base, rate: 2, slow: 1, start: 0, duration: 0, cleanup: 0)
        let sourceHash = try await Origin.fingerprint(movie)
        let copyHash = try await Origin.fingerprint(target)
        let result = Origin.result(same, source: sourceHash)
        let legacy = try Origin.read(target)
        precondition(legacy != result, "A legacy size-only record cannot prove it is the same source")
        precondition(copyHash == sourceHash, "A different path must not change the source fingerprint")
        let old = try await Origin.check(target, recipe: result)
        precondition(old == .other)
        try await receiptFailures(root, recipe: result)
        try await numberedReceipts(root, recipe: result)
        let captions = target.deletingPathExtension().appendingPathExtension("en.ass")
        let secondTrack = target.deletingPathExtension().appendingPathExtension("zh.mks")
        try Data("caption".utf8).write(to: captions)
        try Data("picture".utf8).write(to: secondTrack)
        try await Origin.finish(target, subtitles: [captions, secondTrack], recipe: result)
        func verify(_ match: Origin.Match) async throws {
            let actual = try await Origin.check(target, recipe: result)
            precondition(actual == match)
        }
        try await verify(.intact)
        try Data("edited!".utf8).write(to: captions)
        try await verify(.changed)
        try Data("caption".utf8).write(to: captions)
        try FileManager.default.removeItem(at: secondTrack)
        try await verify(.changed)
        try Data("picture".utf8).write(to: secondTrack)
        try await verify(.intact)
        let edit = try FileHandle(forWritingTo: target)
        try edit.write(contentsOf: Data("swap!!".utf8))
        try await verify(.changed)
        try edit.seek(toOffset: 0)
        try edit.write(contentsOf: verified)
        try edit.close()
        try await verify(.intact)
        let blockMovie = root.appendingPathComponent("blocks.mp4")
        var blocks = Data(count: 3 * 1024 * 1024)
        try blocks.write(to: blockMovie)
        let before = try await Origin.fingerprint(blockMovie)
        blocks[blocks.count / 2] = 1
        try blocks.write(to: blockMovie)
        let after = try await Origin.fingerprint(blockMovie)
        precondition(before != after, "Same-size edits in the middle of the original must invalidate a skip")
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await Origin.fingerprint(blockMovie)
        }
        do { _ = try await cancelled.value; preconditionFailure("Cancelled fingerprint completed") }
        catch is CancellationError {}
        let planned = folder.folder.appendingPathComponent("Trip.mp4")
        let actual = folder.folder.appendingPathComponent("Trip 2.mp4")
        let source = try StagedMovie.identity(movie)
        let path = StagedMovie.path(in: root, source: source, settings: same, target: planned)
        let subtitle = path.deletingPathExtension().appendingPathExtension("zh.ass")
        try Data("movie".utf8).write(to: path)
        try Data("words".utf8).write(to: subtitle)
        let stage = try await StagedMovie(movie: path, subtitles: [subtitle])
        try stage.save(path)
        precondition(StagedMovie.load(path)?.subtitles == [subtitle])
        precondition(StagedMovie.path(in: root, source: source, settings: same + " clip", target: planned) != path)
        try Data("change".utf8).write(to: movie, options: .atomic)
        let replacementHash = try await Origin.fingerprint(movie)
        let different = try await Origin.check(target, recipe: Origin.result(same, source: replacementHash))
        precondition(different == .other)
        let replaced = try StagedMovie.identity(movie)
        precondition(StagedMovie.path(in: root, source: replaced, settings: same, target: planned) != path)
        var order: [String] = []
        let (_, copies) = try await deliverMovie(path, subtitles: [subtitle], target: planned) { source, proposed in
            order.append(source.lastPathComponent)
            let final = source == path ? actual : proposed
            return try await folder.copy(source, through: root.appendingPathComponent(".odf-copy")) { temp in rename(temp.path, final.path) == 0 ? final : nil }
        }
        precondition(order == [path.lastPathComponent, subtitle.lastPathComponent] && copies.first?.lastPathComponent == "Trip 2.zh.ass")
        order = []
        do {
            _ = try await deliverMovie(path, subtitles: [subtitle], target: planned) { source, proposed in
                order.append(source.lastPathComponent)
                if source == path { throw TransferError.unavailable }
                return proposed
            }
            preconditionFailure("Movie transfer should fail")
        } catch TransferError.unavailable {}
        precondition(order == [path.lastPathComponent])
        precondition(Origin.movie(base, rate: 0, slow: 1, start: 0, duration: 0, cleanup: 0) == base)
        precondition(Origin.movie(base, rate: 60, slow: 1, start: 0, duration: 0, cleanup: 0) != base)
        precondition(Origin.movie(base, rate: 2, slow: 1, start: 0, duration: 0, cleanup: 1) != base)
        precondition(Origin.movie(base, rate: 2, slow: 1, start: 0, duration: 0, cleanup: 0, animation: true) != base)
        let choices = [(0, 0), (30, 0), (60, 0), (0, 1), (0, 2), (30, 1)].map { sharpness, bitrate in
            Origin.movie(base, rate: 2, slow: 1, start: 0, duration: 0, cleanup: 0, sharpness: sharpness, bitrate: bitrate)
        }
        precondition(choices[0] == base && Set(choices).count == choices.count)
        precondition(same == base, "Keep the staging keys of unfinished transfers stable")
        var interrupted = stage
        interrupted.deliver(path, as: actual)
        interrupted.deliver(subtitle, as: copies[0])
        try interrupted.save(path)
        precondition(StagedMovie.load(path)?.delivered[path] == actual)
        if geteuid() != 0 {
            let original = try FileManager.default.attributesOfItem(atPath: folder.folder.path)
            let mode = original[.posixPermissions] as! NSNumber
            precondition(chmod(folder.folder.path, 0) == 0)
            let inaccessible = StagedMovie.load(path)
            precondition(chmod(folder.folder.path, mode.uint16Value) == 0)
            precondition(inaccessible?.delivered[path] == actual, "A lookup failure must not forget a delivered movie")
            try await inaccessible!.verify()
        }
        try await interrupted.verify()
        let stamp = try actual.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate!
        try Data("wrong".utf8).write(to: actual)
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: actual.path)
        do {
            try await StagedMovie.load(path)!.verify()
            preconditionFailure("The delivered movie was edited without changing its size or timestamp")
        } catch TransferError.resultChanged {}
        try Data("movie".utf8).write(to: actual)
        let stale = actual.deletingLastPathComponent().appendingPathComponent("Trip 2.en 2.ass")
        try Data("other".utf8).write(to: stale)
        do {
            try await interrupted.verify()
            preconditionFailure("An unrelated subtitle arrived while the transfer was suspended")
        } catch TransferError.resultChanged {}
        try FileManager.default.removeItem(at: stale)
        try await interrupted.verify()
        let late = actual.deletingLastPathComponent().appendingPathComponent("Trip 2.zh 2.ass")
        try Data("new caption".utf8).write(to: late)
        do {
            try await Origin.finish(actual, subtitles: [late], recipe: result, staged: stage)
            preconditionFailure("A competing subtitle must prevent a successful receipt")
        } catch TransferError.resultChanged {}
        let competing = try Data(contentsOf: copies[0]), incoming = try Data(contentsOf: late)
        let rejected = try Origin.read(actual)
        precondition(rejected == nil && competing == Data("words".utf8) && incoming == Data("new caption".utf8))
        try FileManager.default.removeItem(at: late)
        try await Origin.finish(actual, subtitles: copies, recipe: result, staged: stage)
        let confirmed = try await Origin.check(actual, recipe: result)
        precondition(confirmed == .intact)
        try Data("another movie".utf8).write(to: actual)
        precondition(StagedMovie.load(path)?.delivered.isEmpty == true, "A file put in the movie's place is not the delivered one")
        interrupted.deliver(path, as: actual)
        try interrupted.save(path)
        try Data("other".utf8).write(to: subtitle)
        try FileManager.default.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: subtitle.path)
        precondition(StagedMovie.load(path) == nil, "A changed stage must be rendered again")
        try await StagedMovie(movie: path, subtitles: [subtitle]).save(path)
        try FileManager.default.removeItem(at: actual)
        precondition(StagedMovie.load(path)?.delivered.isEmpty == true, "Missing movie must be copied before its subtitles")
        try await StagedMovie(movie: movie, subtitles: []).save(path)
        precondition(StagedMovie.load(path) == nil, "A stage must not claim the original movie")
        stage.remove(path)
        precondition(StagedMovie.load(path) == nil && !FileManager.default.fileExists(atPath: path.path))
        print("Export command logic passed.")
    }

    private static func numberedReceipts(_ root: URL, recipe: String) async throws {
        let folder = root.appendingPathComponent("Numbered", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
        let target = file("Trip.mp4"), requested = file("Trip 2.mp4")
        let movie = file("Trip 3.mp4"), sub = file("Trip 3.en.ass")
        for name in ["Trip.zh.srt", "Trip 2.mp4", "Trip 3.mp4", "Trip 3.en.ass",
                     "Trip 3 Extended.mkv", "Trip 3 Extended.fr.vtt"] {
            try Data(name.utf8).write(to: file(name))
        }
        // Same source and options are insufficient: the numbered path can
        // itself be a user's explicit request.
        try await Origin.finish(requested, subtitles: [], recipe: recipe, requested: requested)
        let absent = try await Origin.numberedTarget(for: target, recipe: recipe)
        precondition(absent?.verified == false && absent?.file == file("Trip 4.mp4"))
        try await Origin.finish(movie, subtitles: [sub], recipe: recipe, requested: target)
        let match = try await Origin.numberedTarget(for: target, recipe: recipe)
        precondition(match?.file == movie && match?.verified == true)
        try FileManager.default.removeItem(at: file("Trip.zh.srt"))
        try Data("other".utf8).write(to: file("Trip.en.mkv"))
        let shadow = try await Origin.numberedTarget(for: target, recipe: recipe)
        precondition(shadow?.file == movie && shadow?.verified == true)
        try FileManager.default.removeItem(at: file("Trip.en.mkv"))
        try Data("old".utf8).write(to: file("Trip.zh.srt"))
        try Data("other".utf8).write(to: file("Trip 3.en.mkv"))
        let stolen = try await Origin.check(movie, recipe: recipe)
        precondition(stolen == .changed)
        try FileManager.default.removeItem(at: file("Trip 3.en.mkv"))
        try Data("other".utf8).write(to: file("Trip 3.mkv"))
        let shared = try await Origin.check(movie, recipe: recipe)
        precondition(shared == .changed)
        try FileManager.default.removeItem(at: file("Trip 3.mkv"))
        let different = try await Origin.numberedTarget(for: target, recipe: recipe + " other")
        precondition(different?.verified == false)
        for name in ["Trip 3.srt", "Trip 3【粤语】.ssa", "Trip 3.zh.forced.ass", "Trip 3.fr.vtt", "Trip 3.zh.mks"] {
            try Data("stray".utf8).write(to: file(name))
            let result = try await Origin.check(movie, recipe: recipe)
            precondition(result == .changed, name)
            try FileManager.default.removeItem(at: file(name))
        }
        try Data("changed".utf8).write(to: sub)
        do {
            _ = try await Origin.numberedTarget(for: target, recipe: recipe)
            preconditionFailure("A numbered result needs all of its original tracks")
        } catch TransferError.resultChanged {}
        try FileManager.default.removeItem(at: file("Trip.zh.srt"))
        let available = try await Origin.numberedTarget(for: target, recipe: recipe)
        precondition(available == nil, "A free explicit target should be used")
    }

    private static func receiptFailures(_ root: URL, recipe: String) async throws {
        let disconnected = POSIXError(.ENOTCONN)
        let wrapped = NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError,
                              userInfo: [NSUnderlyingErrorKey: disconnected])
        precondition(TransferError.receipt(disconnected) == .unavailable)
        precondition(TransferError.receipt(wrapped) == .unavailable)
        precondition(TransferError.receipt(POSIXError(.EACCES)) == .writing)
        precondition(TransferError.receipt(POSIXError(.ENOENT)) == .resultChanged)
        guard geteuid() != 0 else { return } // root can write read-only test files

        let folder = root.appendingPathComponent("receipts")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let movie = folder.appendingPathComponent("video.mp4")
        let subtitle = folder.appendingPathComponent("video.en.ass")
        try Data("movie".utf8).write(to: movie)
        try Data("subtitle".utf8).write(to: subtitle)
        defer { _ = chmod(folder.path, 0o700); _ = chmod(movie.path, 0o600); _ = chmod(subtitle.path, 0o600) }
        precondition(chmod(movie.path, 0o400) == 0 && chmod(folder.path, 0o500) == 0)
        do {
            try await Origin.finish(movie, subtitles: [subtitle], recipe: recipe)
            preconditionFailure("Both receipt locations are read-only")
        } catch TransferError.writing {}
        precondition(chmod(folder.path, 0o700) == 0)
        try await Origin.finish(movie, subtitles: [subtitle], recipe: recipe)
        precondition(FileManager.default.fileExists(atPath: Origin.record(movie).path))
        precondition(chmod(subtitle.path, 0) == 0)
        do {
            _ = try await Origin.check(movie, recipe: recipe)
            preconditionFailure("A permission failure is not a changed result")
        } catch TransferError.writing {}
        precondition(chmod(subtitle.path, 0o600) == 0)
        let recovered = try await Origin.check(movie, recipe: recipe)
        precondition(recovered == .intact)
    }
}
