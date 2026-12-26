import Foundation

/// The same executable plays the part of the CLI in a child process.
@main
enum LibraryRenderTests {
    private static let mp4 = Data([0, 0, 0, 9, 0x6D, 0x64, 0x61, 0x74, 1])

    private static func mock(_ args: [String]) throws {
        let input = URL(fileURLWithPath: args[2])
        let name = input.lastPathComponent
        let output = name == "render.mp4"
        let test = output ? input.deletingLastPathComponent().lastPathComponent : name
        func emit(_ json: [String: Any]) throws {
            print(String(decoding: try JSONSerialization.data(withJSONObject: json), as: UTF8.self))
        }
        precondition(args.contains("--json"))
        if args[1] == "info" {
            let audio = ["type": "audio", "export": test == "audio.mp4" ? "convert" : "keep"]
            let subtitle = ["type": "subtitle", "export": test == "loss.mp4" ? "drop" : "convert", "sidecar": "ass"]
            let tracks = output ? [audio, ["type": "subtitle", "export": "keep"]] : [audio, subtitle]
            let canScale = !output && !["ready.mp4", "wide.mp4"].contains(test)
            let size = test == "wide.mp4" ? [2560, 1440] :
                canScale || (output && test == "frames.mp4") ? [1280, 720] : [3840, 2160]
            try emit(["event": "info", "fps": test == "ready.mp4" ? 60 : 24, "size": size, "duration": 1,
                      "upscaled_sizes": canScale ? ["4k": [3840, 2160]] : [:], "available_fps": ["original", "2x"],
                      "dynamic_range": "sdr", "drops_dynamic_metadata": test == "hdr.mp4", "tracks": tracks])
            return
        }
        precondition(args[1] == "export" && args.contains("--pause-when-hot"))
        func option(_ flag: String) -> String { args[args.firstIndex(of: flag)! + 1] }
        precondition(option("--fps") == "2x" && option("--load") == "low")
        precondition(option("--size") == (["wide.mp4", "frames.mp4"].contains(test) ? "original" : "4k"))
        let movie = URL(fileURLWithPath: option("--out"))
        precondition(ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] == movie.deletingLastPathComponent().path)
        if test == "failed.mp4" {
            try emit(["event": "failed", "error": "disk_space"])
            exit(1)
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
        try emit(["event": "done", "output": movie.path, "subtitles": [ass.path],
                  "drops_dynamic_metadata": test == "late.mp4", "dropped_tracks": []])
    }

    static func main() throws {
        if CommandLine.arguments.count > 1 { try mock(CommandLine.arguments); return }
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let odf = URL(fileURLWithPath: CommandLine.arguments[0])
        @discardableResult
        func check(_ name: String, _ reason: String, mode: String = "auto", data: Data = mp4) throws -> [URL] {
            let source = base.appendingPathComponent(name)
            try data.write(to: source)
            let scratch = base.appendingPathComponent("jobs").appendingPathComponent(name)
            do {
                let result = try LibraryRender.prepare(video: source, scratch: scratch, odf: odf, mode: mode, load: "low")
                precondition(result.reason == reason, "\(name) returned \(result.reason)")
                let input = try Data(contentsOf: source)
                precondition(input == data)
                if reason == "enhanced" {
                    precondition(result.video.lastPathComponent == "render.mp4")
                    precondition(result.sidecars.map(\.lastPathComponent) == ["render.en.ass"])
                } else {
                    precondition(result.video == source && result.sidecars.isEmpty)
                }
                return result.sidecars
            } catch {
                guard error.localizedDescription == reason else { throw error }
                return []
            }
        }

        try check("ready.mp4", "nothing_to_do")
        try check("as-is.mp4", "original", mode: "original")
        try check("skip.mp4", "nothing_to_do")
        try check("audio.mp4", "preserve_tracks")
        try check("loss.mp4", "preserve_tracks")
        try check("hdr.mp4", "preserve_hdr")
        try check("late.mp4", "preserve_hdr")
        try check("failed.mp4", "preserve_space")
        try check("short.mp4", "incomplete_source", data: mp4.dropLast())
        try check("short.mkv", "incomplete_source", data: Data([0x18, 0x53, 0x80, 0x67, 0x82, 1]))
        try check("frames.mp4", "enhanced", mode: "frames")
        try check("wide.mp4", "enhanced")
        let first = try check("auto.mp4", "enhanced")
        let retry = try check("auto.mp4", "enhanced")
        precondition(first == retry)
        print("Library render checks passed.")
    }
}
