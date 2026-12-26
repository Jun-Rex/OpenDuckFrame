import Foundation

/// Runs the bundled command in the job's private workspace. A retry of the same
/// job asks odf to verify its existing result, including the subtitle hashes.
enum LibraryRender {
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
        let droppedTracks: [Track]?
        let dropsDynamicMetadata: Bool?
        let subtitles: [String]?
    }

    static func prepare(video: URL, scratch: URL, odf: URL, mode: String, load: String) throws
        -> (video: URL, sidecars: [URL], reason: String) {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        func inspect(_ file: URL) throws -> Info {
            try checkContainer(file)
            let data = try run(odf, ["info", file.path], scratch)
            guard try decoder.decode(Event.self, from: data).event == "info",
                  let info = try? decoder.decode(Info.self, from: data),
                  info.duration > 0, info.size.count == 2, info.size.allSatisfy({ $0 > 0 }) else {
                throw Failure("unreadable")
            }
            return info
        }

        let source = try inspect(video)
        if mode == "original" { return (video, [], "original") }
        let scale = mode == "auto" && source.upscaledSizes["4k"] != nil
        let double = source.fps > 0 && source.fps <= 30.5 && source.availableFps.contains("2x")
        guard scale || double else { return (video, [], "nothing_to_do") }
        if source.dropsDynamicMetadata { return (video, [], "preserve_hdr") }
        if source.tracks.contains(where: { $0.export == "drop" || ($0.type == "audio" && $0.export != "keep") }) {
            return (video, [], "preserve_tracks")
        }

        let target = scratch.appendingPathComponent("render.mp4")
        let proof = scratch.appendingPathComponent("render.json")
        let data: Data
        do {
            data = try run(odf, ["export", video.path, "--out", target.path,
                                 "--size", scale ? "4k" : "original", "--fps", double ? "2x" : "original",
                                 "--load", load, "--work-dir", scratch.path, "--wait-for-destination", "0",
                                 "--pause-when-hot", "--pause-on-battery"], scratch)
        } catch let failure as Failure where mode == "auto" && failure.code == "disk_space" {
            return (video, [], "preserve_space")
        }
        var result = try decoder.decode(Event.self, from: data)
        if result.event == "skipped" {
            if result.reason == "nothing_to_do" { return (video, [], "nothing_to_do") }
            // The CLI verifies all the bytes on "exists". Its summary omits
            // late HDR losses and sidecar names, so retain the original event.
            guard result.reason == "exists", result.output == target.path,
                  let saved = try? Data(contentsOf: proof) else { return (video, [], "preserve_tracks") }
            result = try decoder.decode(Event.self, from: saved)
        } else if result.event == "done" {
            try data.write(to: proof, options: .atomic)
        }
        guard result.event == "done", let path = result.output, let files = result.subtitles,
              let dropped = result.droppedTracks, let lost = result.dropsDynamicMetadata else {
            throw Failure("invalid_export")
        }
        if lost { return (video, [], "preserve_hdr") }
        if !dropped.isEmpty { return (video, [], "preserve_tracks") }

        let movie = URL(fileURLWithPath: path)
        let sidecars = files.map { URL(fileURLWithPath: $0) }
        let folder = scratch.resolvingSymlinksInPath().path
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
        let expectedSize = scale ? source.upscaledSizes["4k"] : source.size
        guard output.size == expectedSize, abs(output.duration - source.duration) < 0.25 else {
            throw Failure("incomplete_export")
        }
        if output.dynamicRange != source.dynamicRange { return (video, [], "preserve_hdr") }
        guard source.audio == output.audio, source.subtitles == output.subtitles,
              source.tracks.compactMap(\.sidecar).sorted() == sidecars.map(\.pathExtension).sorted(),
              Set(sidecars).count == sidecars.count else { return (video, [], "preserve_tracks") }
        return (movie, sidecars, "enhanced")
    }

    /// A long export writes periodic progress events. Check for an unresponsive
    /// command without imposing a maximum movie length or blocking a pipe.
    private static func run(_ odf: URL, _ arguments: [String], _ scratch: URL) throws -> Data {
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
        try process.run()
        var last: UInt64 = 0
        let limit: TimeInterval = arguments.first == "info" ? 300 : 1800
        var progress = ProcessInfo.processInfo.systemUptime
        while finished.wait(timeout: .now() + 2) == .timedOut {
            let offset = (try? stream.offset()) ?? 0
            let now = ProcessInfo.processInfo.systemUptime
            if offset != last { last = offset; progress = now }
            if !Task.isCancelled && now - progress < limit { continue }
            if process.isRunning { process.terminate() }
            if finished.wait(timeout: .now() + 10) == .timedOut && process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                _ = finished.wait(timeout: .now() + 2)
            }
            try Task.checkCancellation()
            throw Failure("render_timeout")
        }
        let length = try stream.seekToEnd()
        try stream.seek(toOffset: length - min(length, 1_048_576))
        guard let line = try stream.readToEnd()?.split(separator: 10).last,
              let event = try? JSONDecoder().decode(Event.self, from: line) else {
            throw Failure("odf_exit_\(process.terminationStatus)")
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
