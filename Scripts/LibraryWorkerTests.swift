import Foundation

/// The test executable also handles "odf info" in a subprocess. No real login
/// item or hardware encoder is required.
@main
struct LibraryWorkerTests {
    static func main() throws {
        if CommandLine.arguments.dropFirst().first == "info" {
            let video = URL(fileURLWithPath: CommandLine.arguments[2])
            if video.lastPathComponent == "DuringExport.mp4" {
                let subtitle = video.deletingPathExtension().appendingPathExtension("zh.srt")
                try Data("new".utf8).write(to: subtitle, options: .withoutOverwriting)
            }
            if video.lastPathComponent == "Slow.mp4" {
                // A new download completes while the only renderer is busy.
                let next = video.deletingLastPathComponent().appendingPathComponent("During.mp4")
                try Data(contentsOf: video).write(to: next, options: .withoutOverwriting)
                Thread.sleep(forTimeInterval: 0.4)
            }
            if video.lastPathComponent.hasPrefix("Batch") {
                if video.lastPathComponent == "Batch0.mp4" {
                    let next = video.deletingLastPathComponent().appendingPathComponent("Between.mp4")
                    try Data(contentsOf: video).write(to: next, options: .withoutOverwriting)
                }
                Thread.sleep(forTimeInterval: 0.15)
            }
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
        precondition(!LibraryPlayback.busy())
        let firstWindow = LibraryPlayback.hold()!
        let secondWindow = LibraryPlayback.hold()!
        precondition(LibraryPlayback.busy())
        try firstWindow.close()
        precondition(LibraryPlayback.busy())
        try secondWindow.close()
        precondition(!LibraryPlayback.busy())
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
        let originalPaths = try LibraryService.snapshot().rows.compactMap(\.relativeSource)
        precondition(Set(originalPaths) == Set(first.keys))
        let cli = try LibraryService.rows()
        precondition(cli.allSatisfy { $0.relativeSource == nil })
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
        let videoID = try fm.attributesOfItem(atPath: target.path)[.systemFileNumber] as! UInt64
        let queue = LibraryService.queue(config)
        let queueID = try fm.attributesOfItem(atPath: queue.path)[.systemFileNumber] as! UInt64
        _ = try tick(306)
        let nextQueueID = try fm.attributesOfItem(atPath: queue.path)[.systemFileNumber] as! UInt64
        let checked = try LibraryService.snapshot().checked!
        precondition(queueID == nextQueueID && abs(checked.timeIntervalSince(start) - 306) < 0.01)

        let late = movie.deletingPathExtension().appendingPathExtension("fr.srt")
        let companion = target.deletingPathExtension().appendingPathExtension("fr.srt")
        try Data("arrived later".utf8).write(to: late)
        _ = try tick(310)
        let addingTrack = try LibraryService.snapshot().rows.first { $0.name == movie.lastPathComponent }
        precondition(addingTrack?.phase == "waiting" && addingTrack?.destination == target.path,
                     "The verified library movie must stay playable while a new track settles")
        _ = try tick(369.99)
        precondition(!fm.fileExists(atPath: companion.path))
        let supplemented = try tick(370)
        let sameVideo = try fm.attributesOfItem(atPath: target.path)[.systemFileNumber] as! UInt64
        let added = try Data(contentsOf: companion)
        precondition(supplemented[movie.lastPathComponent] == "done" && sameVideo == videoID)
        precondition(added == Data("arrived later".utf8))
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: movie.path)
        let hidden = try tick(371)
        precondition(hidden[movie.lastPathComponent] == "review")
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: movie.path)
        let restored = try tick(372)
        precondition(restored[movie.lastPathComponent] == "done")

        // Replacing the library movie must block additions even if the folder still matches.
        try Data("another cut".utf8).write(to: target)
        try Data("late audio".utf8).write(to: movie.deletingPathExtension().appendingPathExtension("fr.mka"))
        _ = try tick(390)
        let rejected = try tick(451)
        let blocked = try LibraryService.snapshot().rows.first { $0.name == movie.lastPathComponent }
        precondition(blocked?.destination == nil)
        let audio = target.deletingPathExtension().appendingPathExtension("fr.mka")
        precondition(rejected[movie.lastPathComponent] == "review" && !fm.fileExists(atPath: audio.path))
        try saved.write(to: target)
        let id = try LibraryService.rows().first { $0.name == movie.lastPathComponent }!.id!
        let lock = try JobStore(root: LibraryService.directory).workerLock()!
        do {
            try LibraryService.requestScan(retrying: id) { fatalError("Interrupted a running export") }
            fatalError("Expected busy")
        } catch LibraryIssue.busy { }
        try lock.close()
        var launches = 0
        try LibraryService.requestScan(retrying: id) { launches += 1 }
        let recovered = try tick(452)
        let received = try Data(contentsOf: audio)
        precondition(launches == 1 && recovered[movie.lastPathComponent] == "done" && received == Data("late audio".utf8))
        let path = try LibraryService.rows().first { $0.id == id }?.destination
        precondition(path == target.path)

        try bytes.write(to: inbox.appendingPathComponent("Slow.mp4"))
        _ = try tick(460)
        try LibraryWorker.run(now: start.addingTimeInterval(521), poll: .milliseconds(30))
        let whileRunning = try LibraryService.rows()
        precondition(whileRunning.contains { $0.name == "During.mp4" && $0.phase == "waiting" })
        let complete = try tick(583)
        precondition(complete["During.mp4"] == "done" && complete["Slow.mp4"] == "done")
        for number in 0..<5 {
            try bytes.write(to: inbox.appendingPathComponent("Batch\(number).mp4"))
        }
        _ = try tick(600)
        try LibraryWorker.run(now: start.addingTimeInterval(661), poll: .milliseconds(500))
        let between = try LibraryService.rows()
        precondition(between.contains { $0.name == "Between.mp4" && $0.phase == "waiting" },
                     "The scan deadline must span multiple short jobs")
        let midExport = inbox.appendingPathComponent("DuringExport.mp4")
        try bytes.write(to: midExport)
        _ = try tick(700)
        let published = try tick(761)
        let extra = root.appendingPathComponent("Movies/DuringExport/DuringExport.zh.srt")
        precondition(published["DuringExport.mp4"] == "done" && !fm.fileExists(atPath: extra.path),
                     "A new track during export should not discard the completed movie")
        let pending = try tick(762)
        precondition(pending["DuringExport.mp4"] == "waiting" && !fm.fileExists(atPath: extra.path))
        let attached = try tick(823)
        let track = try Data(contentsOf: extra)
        precondition(attached["DuringExport.mp4"] == "done" && track == Data("new".utf8))

        // Before receipts were introduced, the queue only stored the relative path.
        let legacy = inbox.appendingPathComponent("Old.mp4")
        let range = inbox.appendingPathComponent("Past.S01E01-03.mp4")
        let changed = inbox.appendingPathComponent("Changed.mp4")
        let previous = ["Old.mp4": "Movies/Old/Old.mp4", "Changed.mp4": "Movies/Changed/Changed.mp4",
                        "Past.S01E01-03.mp4": "TV/Past/Season 01/Past S01E01/Past S01E01.mp4"]
        var old = try LibraryService.state(config)
        for source in [legacy, range, changed] {
            let name = source.lastPathComponent
            let path = previous[name]!
            let file = root.appendingPathComponent(path)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: source)
            try (source == changed ? Data("enhanced".utf8) : bytes).write(to: file)
            try Data("later".utf8).write(to: source.deletingPathExtension().appendingPathExtension("fr.srt"))
            let key = LibraryService.key([config.scope, source.path])
            var record = LibraryRecord(name: name, stamp: "old", updated: start)
            record.phase = "done"
            record.detail = path
            old.records[key] = record
        }
        try JSONEncoder().encode(old).write(to: queue, options: .atomic)
        _ = try tick(830)
        let marker = range.deletingPathExtension().appendingPathExtension("zh.srt.part")
        try Data().write(to: marker)
        _ = try tick(850)
        try fm.removeItem(at: marker)
        _ = try tick(860)
        let migrated = try tick(921)
        let savedTrack = try Data(contentsOf: root.appendingPathComponent("Movies/Old/Old.fr.srt"))
        precondition(migrated["Old.mp4"] == "done" && savedTrack == Data("later".utf8))
        precondition(migrated["Changed.mp4"] == "review" && migrated[range.lastPathComponent] == "review")
        precondition(!fm.fileExists(atPath: root.appendingPathComponent("Movies/Changed/Changed.fr.srt").path))
        precondition(!fm.fileExists(atPath: root.appendingPathComponent("TV/Past/Season 01/Past S01E01-E03").path))
        var current = try LibraryService.state(config)
        var preview = current.records[id]!
        preview.workID = "sample"
        preview.phase = "running"
        current.records[id] = preview
        try JSONEncoder().encode(current).write(to: queue, options: .atomic)
        LibraryProgress(workID: "sample", started: preview.updated, fraction: 0.25, remaining: 90).save()
        let live = try LibraryService.snapshot().rows.first { $0.id == id }
        precondition(live?.fraction == 0.25 && live?.remaining == 90)
        LibraryProgress(workID: "sample", started: start, fraction: 0.75, remaining: 4).save()
        let stale = try LibraryService.snapshot().rows.first { $0.id == id }
        precondition(stale?.fraction == nil && stale?.remaining == nil)
        print("Library worker checks passed.")
    }
}
