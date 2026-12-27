import Foundation

/// The same executable plays the part of the CLI in a child process.
@main
enum LibraryRenderTests {
    private static let mp4 = Data([0, 0, 0, 9, 0x6D, 0x64, 0x61, 0x74, 1])

    private static func mock(_ args: [String]) throws {
        let input = URL(fileURLWithPath: args[2])
        let name = input.lastPathComponent
        let output = name == "render.mp4"
        let folder = input.deletingLastPathComponent()
        let fallback = output && folder.lastPathComponent == "frames"
        let job = fallback ? folder.deletingLastPathComponent() : folder
        let test = output ? try String(contentsOf: job.appendingPathComponent("fixture"), encoding: .utf8) : name
        func emit(_ json: [String: Any]) throws {
            print(String(decoding: try JSONSerialization.data(withJSONObject: json), as: UTF8.self))
        }
        precondition(args.contains("--json"))
        if args[1] == "info" {
            let audio = ["type": "audio", "export": test == "audio.mp4" ? "convert" : "keep"]
            let subtitle = ["type": "subtitle", "export": test == "loss.mp4" ? "drop" : "convert", "sidecar": "ass"]
            var tracks = output ? [audio, ["type": "subtitle", "export": "keep"]] : [audio, subtitle]
            if test == "fallback.mp4" || (test == "missing-audio.mp4" && !output) { tracks.append(audio) }
            let canScale = !output && !["ready.mp4", "wide.mp4"].contains(test)
            let size = test == "wide.mp4" ? [2560, 1440] :
                fallback || canScale || (output && test == "frames.mp4") ? [1280, 720] : [3840, 2160]
            var info: [String: Any] = ["event": "info", "fps": ["ready.mp4", "fast.mp4"].contains(test) ? 60 : 24,
                      "size": size, "duration": 1,
                      "upscaled_sizes": canScale ? ["4k": [3840, 2160]] : [:], "available_fps": ["original", "2x"],
                      "dynamic_range": "sdr", "drops_dynamic_metadata": test == "hdr.mp4", "tracks": tracks]
            if ["budget.mp4", "no-room.mp4", "resume.mp4"].contains(test) {
                info["estimated_output_bytes"] = ["4k/2x": Int64.max, "original/2x": test == "budget.mp4" ? 1 : Int64.max]
            }
            try emit(info)
            return
        }
        precondition(args[1] == "export" && args.contains("--pause-when-hot"))
        func option(_ flag: String) -> String { args[args.firstIndex(of: flag)! + 1] }
        precondition(option("--fps") == (test == "fast.mp4" ? "original" : "2x") && option("--load") == "low")
        let movie = URL(fileURLWithPath: option("--out"))
        precondition(ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] == movie.deletingLastPathComponent().path)
        let size = option("--size")
        let trace = input.appendingPathExtension("attempts")
        let previous = (try? String(contentsOf: trace, encoding: .utf8)) ?? ""
        try (previous + size + " ").write(to: trace, atomically: true, encoding: .utf8)
        func fail(_ code: String) throws -> Never {
            try emit(["event": "failed", "error": code])
            exit(1)
        }
        if test == "progress.mp4" {
            // Let each poll acknowledge an update before finishing the split
            // line. A skipped poll or damaged final event must fail the test.
            func send(_ text: String, waitFor marker: String) throws {
                try FileHandle.standardOutput.write(contentsOf: Data(text.utf8))
                let reply = movie.deletingLastPathComponent().appendingPathComponent(marker)
                for _ in 0..<500 {
                    if FileManager.default.fileExists(atPath: reply.path) { return }
                    usleep(20_000)
                }
                try fail("missing_progress")
            }
            let long = String(repeating: "x", count: 140_000)
            try send("""
            {"event":"progress","fraction":0.99,"input":"\(long)"}
            {"event":"progress","fraction":1.1}
            {"event":"progress","seconds_remaining":1}
            {"event":"progress","fraction":0.35,"seconds_remaining":84}
            {"event":"progress","fraction":0.12,"seconds_remaining":80}
            {"event":"progress","fraction":0.7,"seconds_re
            """, waitFor: "first")
            try send(#"maining":null}"# + "\n", waitFor: "second")
        }
        if test == "stopped.mp4" {
            try emit(["event": "failed", "error": "stopped"])
            exit(130)
        }
        if ["yield.mp4", "finish.mp4", "error.mp4"].contains(test) {
            signal(SIGTERM, SIG_IGN)
            let stopped = DispatchSemaphore(value: 0)
            let handler = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
            handler.setEventHandler { stopped.signal() }
            handler.resume()
            let part = movie.deletingLastPathComponent().appendingPathComponent(".odf-test.progress")
            try FileManager.default.createDirectory(at: part, withIntermediateDirectories: true)
            try mp4.write(to: part.appendingPathComponent("0.mov"))
            guard stopped.wait(timeout: .now() + 10) == .success else { try fail("missing_signal") }
            handler.cancel()
            if test == "yield.mp4" {
                try emit(["event": "failed", "error": "stopped"])
                exit(130)
            }
            if test == "error.mp4" { try fail("writing") }
            // The movie won the race with suspension.
        }
        if ["failed.mp4", "fast.mp4", "explicit.mp4"].contains(test) ||
            (size == "4k" && ["fallback.mp4", "missing-audio.mp4", "io.mp4"].contains(test)) {
            try fail("disk_space")
        }
        if test == "io.mp4" { try fail("writing") }
        if test == "twice.mp4" {
            if !FileManager.default.fileExists(atPath: movie.path) { try mp4.write(to: movie) }
            try fail("name_taken")
        }
        if FileManager.default.fileExists(atPath: movie.path) {
            if ["orphan.mp4", "linked.mp4", "aliased.mp4", "outside.mp4"].contains(test) { try fail("name_taken") }
            if test == "changed.mp4" { try fail("result_changed") }
        }
        if test == "skip.mp4" {
            try emit(["event": "skipped", "reason": "nothing_to_do"])
            return
        }
        if FileManager.default.fileExists(atPath: movie.path) {
            try emit(["event": "skipped", "reason": "exists", "output": movie.path])
            return
        }
        try emit(["event": "progress", "fraction": 0.25])
        try mp4.write(to: movie)
        let ass = movie.deletingPathExtension().appendingPathExtension("en.ass")
        try Data("test".utf8).write(to: ass)
        try emit(["event": "done", "output": movie.path, "source_sha256": String(repeating: "a", count: 64), "subtitles": [ass.path],
                  "drops_dynamic_metadata": test == "late.mp4", "dropped_tracks": []])
    }

    static func main() throws {
        if CommandLine.arguments.count > 1 { try mock(CommandLine.arguments); return }
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let odf = URL(fileURLWithPath: CommandLine.arguments[0])
        let fm = FileManager.default
        func workspace(_ name: String) -> URL {
            if name == "outside.mp4" { return base.appendingPathComponent("unrelated") }
            return base.appendingPathComponent(name + "-cache/Work/" + String(repeating: "f", count: 64))
        }
        func calls(_ name: String) -> String {
            (try? String(contentsOf: base.appendingPathComponent(name + ".attempts"), encoding: .utf8)) ?? ""
        }
        @discardableResult
        func check(_ name: String, _ reason: String, mode: String = "auto", data: Data = mp4,
                   shouldYield: () -> Bool = { false },
                   progress: (Double?, Int?) -> Void = { _, _ in }) throws -> [URL] {
            let source = base.appendingPathComponent(name)
            try data.write(to: source)
            let scratch = workspace(name)
            try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
            try Data(name.utf8).write(to: scratch.appendingPathComponent("fixture"))
            if ["orphan.mp4", "changed.mp4", "twice.mp4", "outside.mp4"].contains(name) {
                try mp4.write(to: scratch.appendingPathComponent("render.mp4"))
                try Data("stale".utf8).write(to: scratch.appendingPathComponent("render.de.ass"))
                try Data("stale".utf8).write(to: scratch.appendingPathComponent(".render.mp4.odf-origin"))
            } else if name == "resume.mp4" {
                try fm.createDirectory(at: scratch.appendingPathComponent(".odf-test.progress"), withIntermediateDirectories: false)
            } else if name == "linked.mp4" {
                try fm.createSymbolicLink(at: scratch.appendingPathComponent("render.mp4"), withDestinationURL: source)
            } else if name == "aliased.mp4" {
                try fm.linkItem(at: source, to: scratch.appendingPathComponent("render.mp4"))
            }
            do {
                let result = try LibraryRender.prepare(video: source, scratch: scratch, odf: odf, mode: mode, load: "low",
                                                       shouldYield: shouldYield, progress: progress)
                precondition(result.reason == reason, "\(name) returned \(result.reason)")
                let input = try Data(contentsOf: source)
                precondition(input == data)
                if reason == "enhanced" {
                    precondition(result.sourceSHA256 == String(repeating: "a", count: 64))
                    precondition(result.video.lastPathComponent == "render.mp4")
                    precondition(result.sidecars.map(\.lastPathComponent) == ["render.en.ass"])
                } else {
                    precondition(result.video == source && result.sidecars.isEmpty && result.sourceSHA256 == nil)
                }
                return result.sidecars
            } catch is LibraryRender.Yielded {
                precondition(reason == "yielded")
                return []
            } catch {
                guard error.localizedDescription == reason else { throw error }
                return []
            }
        }

        try check("ready.mp4", "nothing_to_do") { true }
        try check("as-is.mp4", "original", mode: "original") { true }
        try check("busy.mp4", "yielded") { true }
        precondition(calls("busy.mp4").isEmpty)
        try check("stopped.mp4", "stopped")
        var updates: [(Double?, Int?)] = []
        try check("progress.mp4", "enhanced", progress: { fraction, left in
            updates.append((fraction, left))
            let ack = workspace("progress.mp4").appendingPathComponent(updates.count == 1 ? "first" : "second")
            precondition(fm.createFile(atPath: ack.path, contents: nil))
        })
        precondition(updates.count == 2 && updates[0] == (0.35, 84) && updates[1] == (0.7, nil))
        for (name, expected) in [("yield.mp4", "yielded"), ("finish.mp4", "enhanced"), ("error.mp4", "writing")] {
            let part = workspace(name).appendingPathComponent(".odf-test.progress/0.mov")
            try check(name, expected) { fm.fileExists(atPath: part.path) }
            let bytes = try Data(contentsOf: part)
            precondition(bytes == mp4 && calls(name) == "4k ")
        }
        try check("skip.mp4", "nothing_to_do")
        try check("audio.mp4", "preserve_tracks")
        try check("loss.mp4", "preserve_tracks")
        try check("hdr.mp4", "preserve_hdr")
        try check("late.mp4", "preserve_hdr")
        try check("failed.mp4", "preserve_space")
        precondition(calls("failed.mp4") == "4k original ")
        let initial = try check("fallback.mp4", "enhanced")
        let resumed = try check("fallback.mp4", "enhanced")
        precondition(initial == resumed && calls("fallback.mp4") == "4k original original ")
        try check("budget.mp4", "enhanced")
        precondition(calls("budget.mp4") == "original ")
        try check("no-room.mp4", "preserve_space")
        precondition(calls("no-room.mp4").isEmpty)
        try check("resume.mp4", "enhanced")
        precondition(calls("resume.mp4") == "4k ")
        try check("missing-audio.mp4", "preserve_tracks")
        try check("fast.mp4", "preserve_space")
        precondition(calls("fast.mp4") == "4k ")
        try check("explicit.mp4", "disk_space", mode: "frames")
        precondition(calls("explicit.mp4") == "original ")
        try check("io.mp4", "writing")
        for name in ["orphan.mp4", "changed.mp4"] {
            try check(name, "enhanced")
            precondition(calls(name) == "4k 4k ")
            precondition(!fm.fileExists(atPath: workspace(name).appendingPathComponent("render.de.ass").path))
            precondition(!fm.fileExists(atPath: workspace(name).appendingPathComponent(".render.mp4.odf-origin").path))
        }
        try check("twice.mp4", "name_taken")
        precondition(calls("twice.mp4") == "4k 4k ")
        for name in ["linked.mp4", "aliased.mp4", "outside.mp4"] {
            try check(name, "name_taken")
            precondition(calls(name) == "4k " && fm.fileExists(atPath: workspace(name).appendingPathComponent("render.mp4").path))
            let data = try Data(contentsOf: base.appendingPathComponent(name))
            precondition(data == mp4)
        }
        try check("short.mp4", "incomplete_source", data: mp4.dropLast())
        try check("short.mkv", "incomplete_source", data: Data([0x18, 0x53, 0x80, 0x67, 0x82, 1]))
        try check("frames.mp4", "enhanced", mode: "frames")
        try check("wide.mp4", "enhanced")
        let first = try check("auto.mp4", "enhanced")
        let retry = try check("auto.mp4", "enhanced")
        precondition(first == retry && calls("auto.mp4") == "4k 4k ")
        precondition(calls("frames.mp4") == "original " && calls("wide.mp4") == "original ")
        print("Library render checks passed.")
    }
}
