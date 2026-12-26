import Foundation

/// The test executable also handles "odf info" in a subprocess. No real login
/// item or hardware encoder is required.
@main
struct LibraryWorkerTests {
    static func main() throws {
        if CommandLine.arguments.dropFirst().first == "info" {
            print(#"{"event":"info","fps":60,"size":[3840,2160],"duration":1,"upscaled_sizes":{},"available_fps":[],"drops_dynamic_metadata":false,"dynamic_range":"sdr","tracks":[]}"#)
            return
        }
        let fm = FileManager.default
        guard let base = ProcessInfo.processInfo.environment["ODF_LIBRARY_TEST_HOME"],
              URL(fileURLWithPath: base).standardizedFileURL.path == LibraryService.home.path,
              URL(fileURLWithPath: base).lastPathComponent == "home",
              !fm.fileExists(atPath: LibraryService.directory.path) else { fatalError("Expected a fresh test home") }
        let root = URL(fileURLWithPath: base).appendingPathComponent("Media")
        let inbox = root.appendingPathComponent(".downloads/video")
        try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
        try fm.createDirectory(at: LibraryService.directory, withIntermediateDirectories: true)
        let config = LibraryConfiguration(inbox: inbox.path, root: root.path, mode: "auto", enabled: true)
        let settings = LibraryService.Settings(config: config, volumes: try config.check())
        try JSONEncoder().encode(settings).write(to: LibraryService.preferences)
        for path in [root, root.appendingPathComponent("Movies"), root.appendingPathComponent("TV/Season")] {
            try fm.createDirectory(at: path, withIntermediateDirectories: true)
            do {
                _ = try LibraryConfiguration(inbox: path.path, root: root.path, mode: "auto", enabled: true).check()
                fatalError("Accepted a recursive inbox")
            } catch LibraryIssue.path { }
        }
        let start = Date()
        func tick(_ offset: Double) throws -> [String: String] {
            try LibraryWorker.run(now: start.addingTimeInterval(offset))
            return Dictionary(uniqueKeysWithValues: try LibraryService.rows().map { ($0.name, $0.phase) })
        }
        let movie = inbox.appendingPathComponent("Harbor.2025.2160p.mp4")
        let bytes = Data([0, 0, 0, 9, 0x6D, 0x64, 0x61, 0x74, 1])
        try bytes.write(to: movie)
        try bytes.dropLast().write(to: inbox.appendingPathComponent("Broken.mp4"))
        try bytes.write(to: inbox.appendingPathComponent("Later.mp4"))
        try Data().write(to: inbox.appendingPathComponent("Later.mp4.aria2"))
        try bytes.write(to: inbox.appendingPathComponent("Show.S02E03.mp4"))
        let first = try tick(0)
        precondition(first.count == 3 && Set(first.values) == ["waiting"])
        let early = try tick(45)
        precondition(first == early)
        let subtitle = movie.deletingPathExtension().appendingPathExtension("en.srt")
        try Data("subtitles".utf8).write(to: subtitle)
        let second = try tick(61)
        precondition(second[movie.lastPathComponent] == "waiting" && second["Broken.mp4"] == "retry")
        precondition(second["Show.S02E03.mp4"] == "done")
        try bytes.write(to: inbox.appendingPathComponent("Broken.mp4"))
        let third = try tick(122)
        precondition(third[movie.lastPathComponent] == "done" && third["Broken.mp4"] == "waiting")
        let target = root.appendingPathComponent("Movies/Harbor (2025)/Harbor (2025).mp4")
        let saved = try Data(contentsOf: target), source = try Data(contentsOf: movie)
        let sub = try Data(contentsOf: target.deletingPathExtension().appendingPathExtension("en.srt"))
        precondition(saved == source && sub == Data("subtitles".utf8))
        let away = root.deletingLastPathComponent().appendingPathComponent("Offline")
        try fm.moveItem(at: root, to: away)
        do { _ = try tick(183); fatalError("Unexpectedly created a missing share") } catch { }
        let disconnected = try LibraryService.state(config)
        precondition(disconnected.offline && !fm.fileExists(atPath: root.path))
        try fm.moveItem(at: away, to: root)
        let last = try tick(244)
        precondition(last.count == 3 && Set(last.values) == ["done"])
        let copy = try tick(305)
        precondition(copy == last)
        print("Library worker checks passed.")
    }
}
