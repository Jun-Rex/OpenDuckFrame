import Foundation

/// Runs the bundled command in the job's private workspace. A retry of the same
/// job asks odf to verify its existing result, including the subtitle hashes.
enum LibraryRender {
    struct Yielded: Error {}

    private struct Failure: LocalizedError {
        let code: String
        init(_ code: String) { self.code = code }
        var errorDescription: String? { code }
    }

    private struct Track: Decodable {
        let type: String
        let export: String
        let sidecar: String?
    }

    private struct Info: Decodable {
        let size: [Int]
        let fps: Double
        let duration: Double
        let upscaledSizes: [String: [Int]]
        let availableFps: [String]
        let estimatedOutputBytes: [String: UInt64]?
        let dropsDynamicMetadata: Bool
        let dynamicRange: String
        let tracks: [Track]
        var audio: Int { tracks.filter { $0.type == "audio" }.count }
        var subtitles: Int { tracks.filter { $0.type == "subtitle" && $0.export != "separate_file" }.count }
    }

    private struct Event: Decodable {
        let event: String
        let reason: String?
        let error: String?
        let output: String?
        let sourceSha256: String?
        let droppedTracks: [Track]?
        let dropsDynamicMetadata: Bool?
        let subtitles: [String]?
    }

    static func prepare(video: URL, scratch: URL, odf: URL, mode: String, load: String,
                        isCurrent: () -> Bool = { true },
                        shouldYield: () -> Bool = { false }, progress: (Double?, Int?) -> Void = { _, _ in }) throws
        -> (video: URL, sidecars: [URL], reason: String, sourceSHA256: String?) {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        guard try scratch.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw Failure("invalid_export")
        }
        func inspect(_ file: URL) throws -> Info {
            try checkContainer(file)
            let data = try run(odf, ["info", file.path], scratch, shouldYield: { !isCurrent() })
            guard try decoder.decode(Event.self, from: data).event == "info",
                  let info = try? decoder.decode(Info.self, from: data),
                  info.duration > 0, info.size.count == 2, info.size.allSatisfy({ $0 > 0 }) else {
                throw Failure("unreadable")
            }
            return info
        }

        let source = try inspect(video)
        if mode == "original" { return (video, [], "original", nil) }
        let scale = mode == "auto" && source.upscaledSizes["4k"] != nil
        let double = source.fps > 0 && source.fps <= 30.5 && source.availableFps.contains("2x")
        guard scale || double else { return (video, [], "nothing_to_do", nil) }
        if source.dropsDynamicMetadata { return (video, [], "preserve_hdr", nil) }
        if source.tracks.contains(where: { $0.export == "drop" || ($0.type == "audio" && $0.export != "keep") }) {
            return (video, [], "preserve_tracks", nil)
        }

        let fm = FileManager.default
        let rate = double ? "2x" : "original"
        let fallback = scratch.appendingPathComponent("frames", isDirectory: true)
        func hasWork(_ folder: URL) throws -> Bool {
            guard fm.fileExists(atPath: folder.path) else { return false }
            let files = try fm.contentsOfDirectory(atPath: folder.path)
            return files.contains { $0 == "render.mp4" || ($0.hasPrefix(".odf-") && $0.hasSuffix(".progress")) }
        }
        var repaired = false
        var reported = 0.0
        func attempt(_ size: String, in folder: URL) throws -> Data? {
            if folder == fallback {
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                guard try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                    throw Failure("invalid_export")
                }
            }
            let target = folder.appendingPathComponent("render.mp4")
            // A fresh export needs both its segments and the joined movie.
            // Only skip definite failures before odf hashes the entire source.
            // Let odf account for resumed segments, verified results and swap.
            var fs = statfs()
            if mode == "auto", let bytes = source.estimatedOutputBytes?[size + "/" + rate],
               statfs(folder.path, &fs) == 0, bytes > fs.f_bavail * UInt64(fs.f_bsize) / 2, try !hasWork(folder) {
                return nil
            }
            while true {
                do {
                    return try run(odf, ["export", video.path, "--out", target.path,
                                         "--size", size, "--fps", rate, "--load", load,
                                         "--work-dir", folder.path, "--wait-for-destination", "0",
                                         "--pause-when-hot", "--pause-on-battery"], folder,
                                   shouldYield: { !isCurrent() || shouldYield() }) { fraction, left in
                        guard fraction >= reported, fraction <= 1 else { return }
                        reported = fraction
                        progress(fraction, left)
                    }
                } catch let failure as Failure where failure.code == "disk_space" && mode == "auto"
                    && !fm.fileExists(atPath: target.path) {
                    return nil
                } catch let failure as Failure where !repaired && ["name_taken", "result_changed"].contains(failure.code) {
                    guard try discardInterrupted(in: folder, job: scratch, source: video) else { throw failure }
                    repaired = true
                }
            }
        }

        let canReduce = scale && double
        // Retry the same rendition after an interrupted transfer, even if the
        // startup volume has gained space since the original 4K attempt.
        let resumeFrames = try canReduce && hasWork(fallback)
            && !fm.fileExists(atPath: scratch.appendingPathComponent("render.mp4").path)
        let directory: URL, data: Data
        if !resumeFrames, let full = try attempt(scale ? "4k" : "original", in: scratch) {
            directory = scratch
            data = full
        } else if canReduce, let frames = try attempt("original", in: fallback) {
            directory = fallback
            data = frames
        } else {
            return (video, [], "preserve_space", nil)
        }
        let target = directory.appendingPathComponent("render.mp4")
        let proof = directory.appendingPathComponent("render.json")
        var result = try decoder.decode(Event.self, from: data)
        let digest = result.sourceSha256
        if result.event == "skipped" {
            if result.reason == "nothing_to_do" { return (video, [], "nothing_to_do", nil) }
            // The CLI verifies all the bytes on "exists". Its summary omits
            // late HDR losses and sidecar names, so retain the original event.
            guard result.reason == "exists", result.output == target.path,
                  let saved = try? Data(contentsOf: proof) else { return (video, [], "preserve_tracks", nil) }
            result = try decoder.decode(Event.self, from: saved)
            guard result.output == target.path else { throw Failure("result_changed") }
        } else if result.event == "done" {
            try data.write(to: proof, options: .atomic)
        }
        guard result.event == "done", let path = result.output, let files = result.subtitles,
              let dropped = result.droppedTracks, let lost = result.dropsDynamicMetadata else {
            throw Failure("invalid_export")
        }
        if lost { return (video, [], "preserve_hdr", nil) }
        if !dropped.isEmpty { return (video, [], "preserve_tracks", nil) }

        let movie = URL(fileURLWithPath: path)
        let sidecars = files.map { URL(fileURLWithPath: $0) }
        let folder = directory.resolvingSymlinksInPath().path
        let prefix = movie.deletingPathExtension().lastPathComponent + "."
        for file in [movie] + sidecars {
            guard file.deletingLastPathComponent().resolvingSymlinksInPath().path == folder,
                  file.lastPathComponent.hasPrefix(prefix) else { throw Failure("invalid_export") }
            let meta = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard meta.isRegularFile == true, meta.isSymbolicLink != true, (meta.fileSize ?? 0) > 0 else {
                throw Failure("result_changed")
            }
        }
        let output = try inspect(movie)
        let expectedSize = scale && directory == scratch ? source.upscaledSizes["4k"] : source.size
        guard output.size == expectedSize, abs(output.duration - source.duration) < 0.25 else {
            throw Failure("incomplete_export")
        }
        if output.dynamicRange != source.dynamicRange { return (video, [], "preserve_hdr", nil) }
        guard source.audio == output.audio, source.subtitles == output.subtitles,
              source.tracks.compactMap(\.sidecar).sorted() == sidecars.map(\.pathExtension).sorted(),
              Set(sidecars).count == sidecars.count else { return (video, [], "preserve_tracks", nil) }
        return (movie, sidecars, "enhanced", result.sourceSha256 ?? digest)
    }

    /// odf may have placed a movie before a power loss prevented the receipt.
    /// Only clean the named intermediates in the worker's private job directory.
    private static func discardInterrupted(in folder: URL, job: URL, source: URL) throws -> Bool {
        let key = job.lastPathComponent
        guard job.deletingLastPathComponent().lastPathComponent == "Work",
              try job.deletingLastPathComponent().resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true,
              key.count == 64, key.allSatisfy(\.isHexDigit),
              !source.resolvingSymlinksInPath().path.hasPrefix(job.resolvingSymlinksInPath().path + "/") else { return false }
        let fd = open(folder.path, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var original = stat()
        guard stat(source.path, &original) == 0 else { return false }
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter {
            $0 == "render.mp4" || $0 == "render.json" || $0 == ".render.mp4.odf-origin" ||
            $0.range(of: #"^render(?:\.[^.]+)?\.(?:ass|mks)$"#, options: .regularExpression) != nil
        }
        guard files.contains("render.mp4") else { return false }
        for name in files {
            var item = stat()
            guard fstatat(fd, name, &item, AT_SYMLINK_NOFOLLOW) == 0, item.st_mode & S_IFMT == S_IFREG,
                  item.st_nlink == 1, item.st_dev != original.st_dev || item.st_ino != original.st_ino else { return false }
        }
        for name in files {
            guard unlinkat(fd, name, 0) == 0 else { throw Failure("writing") }
        }
        return true
    }

    /// The writer shares our file offset. Read only newly appended bytes without
    /// moving it, and retain an incomplete JSON line until the next poll.
    private struct ProgressReader {
        private struct Update: Decodable {
            let event: String
            let fraction: Double
            let secondsRemaining: Int?
        }
        private var pending = Data()
        private var discarding = false

        mutating func read(_ fd: Int32, from start: UInt64, to end: UInt64, report: (Double, Int?) -> Void) {
            let limit = 64 * 1024
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            var offset = start
            while offset < end {
                let size = Int(min(UInt64(limit), end - offset))
                var bytes = Data(count: size)
                let count = bytes.withUnsafeMutableBytes { pread(fd, $0.baseAddress, size, off_t(offset)) }
                guard count > 0 else { pending.removeAll(); discarding = true; return }
                offset += UInt64(count)
                pending.append(bytes.prefix(count))
                while let newline = pending.firstIndex(of: 10) {
                    let line = pending[..<newline]
                    if !discarding, line.count <= limit, let update = try? decoder.decode(Update.self, from: line),
                       update.event == "progress" {
                        report(update.fraction, update.secondsRemaining.flatMap { $0 >= 0 ? $0 : nil })
                    }
                    pending.removeSubrange(...newline)
                    discarding = false
                }
                if pending.count > limit { pending.removeAll(); discarding = true }
            }
        }
    }

    /// A long export writes periodic progress events. Check for an unresponsive
    /// command without imposing a maximum movie length or blocking a pipe.
    private static func run(_ odf: URL, _ arguments: [String], _ scratch: URL,
                            shouldYield: () -> Bool = { false }, report: (Double, Int?) -> Void = { _, _ in }) throws -> Data {
        let log = scratch.appendingPathComponent(UUID().uuidString)
        try Data().write(to: log, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: log) }
        let stream = try FileHandle(forUpdating: log)
        defer { try? stream.close() }
        let process = Process()
        process.executableURL = odf
        process.arguments = arguments + ["--json"]
        var env = ProcessInfo.processInfo.environment
        for key in ["HOME", "CFFIXED_USER_HOME", "TMPDIR"] { env[key] = scratch.path }
        process.environment = env
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stream
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try Task.checkCancellation()
        if shouldYield() { throw Yielded() }
        try process.run()
        var last: UInt64 = 0
        var updates = ProgressReader()
        var yielding = false
        let limit: TimeInterval = arguments.first == "info" ? 300 : 1800
        var lastActivity = ProcessInfo.processInfo.systemUptime
        while finished.wait(timeout: .now() + 2) == .timedOut {
            let offset = (try? stream.offset()) ?? last
            let now = ProcessInfo.processInfo.systemUptime
            if offset > last {
                if arguments.first == "export" { updates.read(stream.fileDescriptor, from: last, to: offset, report: report) }
                last = offset
                lastActivity = now
            }
            if !Task.isCancelled && now - lastActivity < limit {
                guard shouldYield() else { continue }
                yielding = true
            }
            // odf suspends on SIGTERM, committing the current segment. It may
            // already have finished, so always check the child's final event.
            if process.isRunning { process.terminate() }
            if finished.wait(timeout: .now() + 10) == .timedOut && process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                _ = finished.wait(timeout: .now() + 2)
                yielding = false
            }
            try Task.checkCancellation()
            guard yielding else { throw Failure("render_timeout") }
            break
        }
        let length = try stream.seekToEnd()
        try stream.seek(toOffset: length - min(length, 1_048_576))
        let interrupted = yielding && (process.terminationStatus == 130 ||
            (process.terminationReason == .uncaughtSignal && process.terminationStatus == SIGTERM))
        guard let line = try stream.readToEnd()?.split(separator: 10).last,
              let event = try? JSONDecoder().decode(Event.self, from: line) else {
            if interrupted { throw Yielded() }
            throw Failure("odf_exit_\(process.terminationStatus)")
        }
        if yielding && event.error == "stopped" { throw Yielded() }
        if interrupted && event.error == nil {
            guard event.event == "done" || event.event == "skipped" else { throw Yielded() }
            return line
        }
        guard process.terminationStatus == 0, event.event != "failed" else {
            throw Failure(event.error ?? "odf_exit_\(process.terminationStatus)")
        }
        return line
    }

    /// A valid fast-start header is enough for "info", even when the downloader
    /// stopped halfway through the payload. Check declared box/segment lengths
    /// on the passthrough path where the renderer doesn't read every packet.
    private static func checkContainer(_ file: URL) throws {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Failure("unreadable") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        let length = try handle.seekToEnd()
        let matroska = ["mkv", "webm"].contains(file.pathExtension.lowercased())
        var position: UInt64 = 0
        var payload = false
        let incomplete = Failure("incomplete_source")
        while position < length {
            try Task.checkCancellation()
            try handle.seek(toOffset: position)
            guard let header = try handle.read(upToCount: 16), !header.isEmpty else { throw incomplete }
            func value(_ index: Int, _ count: Int) throws -> UInt64 {
                guard header.count >= index + count else { throw incomplete }
                return header[index..<(index + count)].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            }
            let remaining = length - position
            if matroska {
                let width = header[0].leadingZeroBitCount + 1
                guard width <= 4, header.count > width else { throw incomplete }
                let bytes = header[width].leadingZeroBitCount + 1
                guard bytes <= 8 else { throw incomplete }
                let mask = (UInt64(1) << (7 * bytes)) - 1
                let size = try value(width, bytes) & mask
                position += UInt64(width + bytes)
                if try value(0, width) == 0x18538067 {
                    guard size == mask || size <= length - position, position < length else { throw incomplete }
                    return
                }
                guard size < mask, size <= length - position else { throw incomplete }
                position += size
            } else {
                var size = try value(0, 4)
                let kind = try value(4, 4)
                let extended = size == 1
                if extended { size = try value(8, 8) }
                else if size == 0 { size = remaining }
                guard size >= (extended ? 16 : 8), size <= remaining else { throw incomplete }
                if kind == 0x6d646174 { payload = true } // mdat
                position += size
            }
        }
        if !payload { throw incomplete }
    }
}
