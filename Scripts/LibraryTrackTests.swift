import Foundation

/// Exercise the queue, the actual publisher and player matching together.
@main enum LibraryTrackTests {
    static func main() throws {
        let fm = FileManager.default
        let args = CommandLine.arguments
        let mp4 = Data([0, 0, 0, 9, 0x6D, 0x64, 0x61, 0x74, 1])
        if args.dropFirst().first == "info" {
            print(#"{"event":"info","fps":24,"size":[640,360],"duration":1,"upscaled_sizes":{},"available_fps":["2x"],"drops_dynamic_metadata":false,"dynamic_range":"sdr","tracks":[]}"#)
            return
        }
        if args.dropFirst().first == "export" {
            let target = URL(fileURLWithPath: args[args.firstIndex(of: "--out")! + 1])
            precondition(target.lastPathComponent == "render.mp4" &&
                         target.deletingLastPathComponent().standardizedFileURL.path == LibraryService.home.path)
            try mp4.write(to: target, options: .withoutOverwriting)
            let event: [String: Any] = ["event": "done", "output": target.path, "dropped_tracks": [],
                                        "drops_dynamic_metadata": false, "subtitles": []]
            print(String(decoding: try JSONSerialization.data(withJSONObject: event), as: UTF8.self))
            return
        }

        guard let path = ProcessInfo.processInfo.environment["ODF_LIBRARY_TEST_HOME"],
              URL(fileURLWithPath: path).standardizedFileURL.path == LibraryService.home.path,
              LibraryService.home.lastPathComponent == "home",
              !fm.fileExists(atPath: LibraryService.directory.path) else { fatalError("Expected a fresh test home") }
        let root = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent("Media")
        let inbox = root.appendingPathComponent(".downloads/video")
        let old = inbox.appendingPathComponent("桥第二季/03.1080p.mkv")
        let previous = root.appendingPathComponent("Movies/03/03.mp4")
        let video = inbox.appendingPathComponent("古镇.2026.1080p.mkv")
        let movie = root.appendingPathComponent("Movies/古镇 (2026)/古镇 (2026).mp4")
        for folder in [LibraryService.directory, old.deletingLastPathComponent(), previous.deletingLastPathComponent()] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let config = LibraryConfiguration(inbox: inbox.path, root: root.path, mode: "auto", enabled: true)
        let settings = LibraryService.Settings(config: config, volumes: try config.check())
        try JSONEncoder().encode(settings).write(to: LibraryService.preferences)
        let mkv = Data([0x18, 0x53, 0x80, 0x67, 0x81, 1])
        try mkv.write(to: old)
        try mp4.write(to: previous)

        // A release used to file this as Movies/03; today it is recognized as TV.
        let input = try LibraryIntake.scan(inbox).first!
        precondition(input.folders.first == "TV")
        let start = Date()
        var state = LibraryState()
        var record = LibraryRecord(name: old.lastPathComponent, stamp: LibraryService.key([input.stamp]), updated: start)
        record.phase = "done"
        record.receipt = LibraryReceipt(sourceStamp: LibraryService.key([input.videoStamp]),
                                        sourceHash: try LibraryPublisher.fingerprint(old),
                                        folders: ["Movies", "03"], movie: "03.mp4",
                                        movieHash: try LibraryPublisher.fingerprint(previous), generated: [])
        state.records[LibraryService.key([config.scope, input.video.path])] = record
        try JSONEncoder().encode(state).write(to: LibraryService.queue(config))
        try mkv.write(to: video)

        func caption(_ owner: URL, _ target: String?) -> URL {
            CaptionSRT.sidecarURL(for: owner, sourceTag: "en", targetTag: target)
        }
        func run(_ offset: Double) throws {
            try LibraryWorker.run(now: start.addingTimeInterval(offset))
            try LibraryWorker.run(now: start.addingTimeInterval(offset + 61))
        }
        let unrelated = video.deletingPathExtension().appendingPathExtension("mp4")
        try Data("other cut".utf8).write(to: caption(unrelated, "fr"))
        let original = old.deletingPathExtension().appendingPathExtension("zh.mka")
        try Data("audio".utf8).write(to: original)
        let originalID = try fm.attributesOfItem(atPath: previous.path)[.systemFileNumber] as! UInt64
        for (step, lang) in [nil, "zh-Hans"].enumerated() {
            let text = Data("subtitle \(step)".utf8)
            for source in [old, video] { try text.write(to: caption(source, lang)) }
            try run(Double(step * 125))
            let rows = try LibraryService.rows()
            precondition(rows.count == 2 && rows.allSatisfy { $0.phase == "done" }, "\(rows)")
            for output in [previous, movie] {
                let file = caption(output, lang)
                let data = try Data(contentsOf: file)
                precondition(data == text)
                let candidates = try fm.contentsOfDirectory(atPath: output.deletingLastPathComponent().path)
                let matches = SPSubtitleAutoload.rankedMatches(videoFileName: output.lastPathComponent,
                    candidates: candidates, uiLanguage: "zh-Hans", mediaFiles: [output])
                precondition(matches.count == step + 1 && matches.contains(file.lastPathComponent))
            }
            precondition(!fm.fileExists(atPath: root.appendingPathComponent("TV").path))
        }
        let audio = try Data(contentsOf: previous.deletingPathExtension().appendingPathExtension("zh.mka"))
        let currentID = try fm.attributesOfItem(atPath: previous.path)[.systemFileNumber] as! UInt64
        precondition(audio == Data("audio".utf8) && currentID == originalID)
        try Data("different video".utf8).write(to: previous)
        try Data("late".utf8).write(to: caption(old, "ja"))
        try run(250)
        let conflict = try LibraryService.rows().first { $0.name == old.lastPathComponent }
        precondition(conflict?.phase == "review" && !fm.fileExists(atPath: caption(previous, "ja").path))

        // The old classifier ignored a season followed by release tags. A new
        // conflicting season blocks fresh imports, but cannot erase a verified import.
        let folder = inbox.appendingPathComponent("桥第二季.1080p.WEB-DL")
        let known = folder.appendingPathComponent("桥.S01E03.mp4")
        let fresh = folder.appendingPathComponent("桥.S01E04.mp4")
        let originalPath = root.appendingPathComponent("TV/桥/Season 01/桥 S01E03/桥 S01E03.mp4")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try fm.createDirectory(at: originalPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        for url in [known, fresh, originalPath] { try mp4.write(to: url) }
        let found = try LibraryIntake.scan(inbox).first { $0.video.lastPathComponent == known.lastPathComponent }!
        precondition(found.issue == "ambiguous_episode")
        let stamp = LibraryService.key([found.videoStamp])
        var saved = LibraryRecord(name: known.lastPathComponent, stamp: stamp, updated: start)
        saved.phase = "done"
        let hash = try LibraryPublisher.fingerprint(known)
        saved.receipt = LibraryReceipt(sourceStamp: stamp, sourceHash: hash,
            folders: ["TV", "桥", "Season 01", "桥 S01E03"], movie: originalPath.lastPathComponent,
            movieHash: hash, generated: [], acceptedStamp: stamp)
        var seeded = try LibraryService.state(config)
        seeded.records[LibraryService.key([config.scope, found.video.path])] = saved
        try JSONEncoder().encode(seeded).write(to: LibraryService.queue(config), options: .atomic)
        func row(_ source: URL) throws -> LibraryRow {
            try LibraryService.rows().first { $0.name == source.lastPathComponent }!
        }
        try LibraryWorker.run(now: start.addingTimeInterval(400))
        let retained = try row(known)
        let held = try row(fresh)
        precondition(retained.phase == "done" && retained.destination == originalPath.path)
        precondition(held.phase == "review" && held.destination == nil)
        try Data("old episode".utf8).write(to: caption(known, "fr"))
        try run(410)
        let added = try Data(contentsOf: caption(originalPath, "fr"))
        precondition(added == Data("old episode".utf8))
        try mkv.write(to: known.deletingPathExtension().appendingPathExtension("mkv"))
        try Data("ambiguous".utf8).write(to: known.deletingPathExtension().appendingPathExtension("zh.srt"))
        try run(490)
        let ambiguous = try row(known)
        precondition(ambiguous.phase == "review" && !fm.fileExists(atPath:
            originalPath.deletingPathExtension().appendingPathExtension("zh.srt").path))
        print("Library AI subtitle ownership, reclassified episodes and changed target checks passed.")
    }
}
