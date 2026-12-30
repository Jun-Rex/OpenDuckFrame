import Foundation

/// The test executable also handles "odf info" in a subprocess. No real login
/// item or hardware encoder is required.
@main
struct LibraryWorkerTests {
    static func main() throws {
        if CommandLine.arguments.dropFirst().first == "export" {
            let input = URL(fileURLWithPath: CommandLine.arguments[2])
            let scratch = LibraryService.home
            let checkpoint = scratch.appendingPathComponent(".odf-test.progress/0.mov")
            let fm = FileManager.default
            if input.lastPathComponent == "Switch.mp4" {
                // Simulate a suspended renderer committing one segment on SIGTERM.
                signal(SIGTERM, SIG_IGN)
                let stopped = DispatchSemaphore(value: 0)
                let signalSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
                signalSource.setEventHandler { @Sendable in stopped.signal() }
                signalSource.resume()
                try Data().write(to: input.appendingPathExtension("started"))
                let result = stopped.wait(timeout: .now() + 8)
                signalSource.cancel()
                guard result == .success else { exit(1) }
                try fm.createDirectory(at: checkpoint.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("saved".utf8).write(to: checkpoint)
                print(#"{"event":"failed","error":"stopped"}"#)
                exit(130)
            }
            precondition(input.lastPathComponent == "Checkpoint.mp4")
            if fm.fileExists(atPath: checkpoint.path) {
                print(#"{"event":"failed","error":"resumed"}"#)
            } else {
                try fm.createDirectory(at: checkpoint.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("saved".utf8).write(to: checkpoint)
                print(#"{"event":"failed","error":"writing"}"#)
            }
            exit(1)
        }
        if CommandLine.arguments.dropFirst().first == "info" {
            let video = URL(fileURLWithPath: CommandLine.arguments[2])
            if ["Checkpoint.mp4", "Switch.mp4"].contains(video.lastPathComponent) {
                print(#"{"event":"info","fps":24,"size":[1280,720],"duration":1,"upscaled_sizes":{},"available_fps":["2x"],"drops_dynamic_metadata":false,"dynamic_range":"sdr","tracks":[]}"#)
                return
            }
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
        // A temporary second track must not hide a conflict on the first
        // track or restart a supplement when the download is cancelled.
        let imported = LibraryService.key([config.scope, legacy.path])
        let oldImport = LibraryService.key([config.scope, changed.path])
        let firstImport = inbox.appendingPathComponent("Collision.mp4")
        let firstKey = LibraryService.key([config.scope, firstImport.path])
        let occupied = root.appendingPathComponent("Movies/Collision/Collision.mp4")
        try fm.createDirectory(at: occupied.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("other movie".utf8).write(to: occupied)
        try bytes.write(to: firstImport)
        let otherCut = firstImport.deletingPathExtension().appendingPathExtension("mkv.part")
        let otherTrack = firstImport.deletingPathExtension().appendingPathExtension("fr.srt")
        try Data().write(to: otherCut)
        try Data("other".utf8).write(to: otherTrack)
        let revised = legacy.deletingPathExtension().appendingPathExtension("fr.srt")
        try Data("different words".utf8).write(to: revised)
        _ = try tick(930)
        _ = try tick(991)
        var held = try LibraryService.state(config)
        precondition(held.records[imported]?.phase == "review" && held.records[imported]?.detail == "conflict")
        precondition(held.records[imported]?.receipt != nil && held.records[oldImport]?.legacy != nil)
        precondition(held.records[firstKey]?.phase == "review" && held.records[firstKey]?.detail == "conflict")
        precondition(held.records[firstKey]?.receipt == nil && held.records[firstKey]?.workID == nil)
        try fm.removeItem(at: otherTrack)
        try fm.removeItem(at: otherCut)
        let partial = [legacy, changed, firstImport].map { $0.deletingPathExtension().appendingPathExtension("zh.srt.part") }
        for url in partial { try Data().write(to: url) }
        _ = try tick(992)
        let hiddenHolds = try LibraryService.state(config)
        precondition(hiddenHolds.records[firstKey] == held.records[firstKey], "Temporary track cleared a first import conflict")
        precondition(hiddenHolds.records[imported] == held.records[imported] &&
                     hiddenHolds.records[oldImport] == held.records[oldImport], "Temporary track cleared a conflict")
        for url in partial { try fm.removeItem(at: url) }
        _ = try tick(1053)
        let afterHold = try LibraryService.state(config)
        precondition(afterHold.records[firstKey] == held.records[firstKey])
        precondition(afterHold.records[imported] == held.records[imported] &&
                     afterHold.records[oldImport] == held.records[oldImport])
        // A second video being downloaded can temporarily claim a completed
        // track. That smaller group must not replace the one awaiting review.
        let competing = legacy.deletingPathExtension().appendingPathExtension("mkv.part")
        try Data().write(to: competing)
        _ = try tick(1054)
        let obscured = try LibraryService.state(config)
        precondition(obscured.records[imported] == held.records[imported], "Competing download cleared a conflict")
        let inProgress = revised.appendingPathExtension("part")
        try fm.moveItem(at: revised, to: inProgress)
        _ = try tick(1055)
        let overlap = try LibraryService.state(config)
        precondition(overlap.records[imported] == held.records[imported], "Two temporary files cleared a conflict")
        try fm.moveItem(at: inProgress, to: revised)
        try fm.removeItem(at: competing)
        _ = try tick(1115)
        let retained = try LibraryService.state(config)
        precondition(retained.records[imported] == held.records[imported])
        held.records[imported]?.phase = "retry"
        held.records[imported]?.next = start.addingTimeInterval(1300)
        // A deferred track that was never in a job must not block its retry.
        try Data().write(to: otherCut)
        try Data("other".utf8).write(to: otherTrack)
        held.records[firstKey]?.phase = "retry"
        held.records[firstKey]?.next = start.addingTimeInterval(1178)
        try JSONEncoder().encode(held).write(to: queue, options: .atomic)
        try Data().write(to: partial[0])
        _ = try tick(1116)
        try fm.removeItem(at: partial[0])
        try Data().write(to: competing)
        _ = try tick(1117)
        try fm.moveItem(at: revised, to: inProgress)
        _ = try tick(1118)
        try fm.moveItem(at: inProgress, to: revised)
        try fm.removeItem(at: competing)
        _ = try tick(1178)
        let delayed = try LibraryService.state(config)
        precondition(delayed.records[imported] == held.records[imported], "Temporary track shortened a supplement retry")
        precondition(delayed.records[firstKey]?.phase == "review" && delayed.records[firstKey]?.updated == start.addingTimeInterval(1178))
        for source in [legacy, changed, firstImport] { try fm.removeItem(at: source) }
        _ = try tick(1179)
        var current = try LibraryService.state(config)
        precondition(current.records[firstKey] == nil)
        precondition(current.records[imported]?.phase == "done" && current.records[imported]?.detail == previous["Old.mp4"])
        precondition(current.records[oldImport]?.phase == "done" && current.records[oldImport]?.detail == previous["Changed.mp4"])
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
        try checkpointAndHandoff(root: root, bytes: bytes)
        print("Library worker checks passed.")
    }

    static func checkpointAndHandoff(root: URL, bytes: Data) throws {
        let fm = FileManager.default
        let inbox = root.appendingPathComponent(".downloads/long")
        let next = root.appendingPathComponent(".downloads/other")
        for path in [inbox, next] { try fm.createDirectory(at: path, withIntermediateDirectories: true) }
        let old = LibraryConfiguration(inbox: inbox.path, root: root.path, mode: "auto", enabled: true)
        let new = LibraryConfiguration(inbox: next.path, root: root.path, mode: "auto", enabled: true)
        func preferences(_ config: LibraryConfiguration) throws -> Data {
            try JSONEncoder().encode(LibraryService.Settings(config: config, volumes: config.check()))
        }
        try preferences(old).write(to: LibraryService.preferences, options: .atomic)
        let start = Date()
        func run(_ seconds: Double) throws -> LibraryRecord {
            try LibraryWorker.run(now: start.addingTimeInterval(seconds), poll: .milliseconds(100))
            return try LibraryService.state(old).records.values.first!
        }
        func saved(_ id: String) -> Bool {
            fm.fileExists(atPath: LibraryService.directory.appendingPathComponent("Work/\(id)/.odf-test.progress/0.mov").path)
        }
        let nested = inbox.appendingPathComponent("Show")
        try fm.createDirectory(at: nested, withIntermediateDirectories: false)
        let video = nested.appendingPathComponent("Checkpoint.mp4")
        try bytes.write(to: video)
        try Data("original".utf8).write(to: nested.appendingPathComponent("Checkpoint.en.srt"))
        _ = try run(0)
        let failed = try run(61)
        let work = failed.workID!
        precondition(failed.phase == "retry" && saved(work))
        let partial = nested.appendingPathComponent("Checkpoint.zh.srt.part")
        try Data("late".utf8).write(to: partial)
        try LibraryWorker.run(now: start.addingTimeInterval(64))
        precondition(saved(work), "A partial track must not discard the movie checkpoint")
        try fm.moveItem(at: partial, to: partial.deletingPathExtension())
        let settling = try run(66)
        precondition(settling.phase == "waiting" && settling.workID == work && saved(work))
        let resumed = try run(127)
        precondition(resumed.workID == work && resumed.detail == "resumed")
        let downloading = video.deletingPathExtension().appendingPathExtension("mkv.part")
        try Data().write(to: downloading)
        try bytes.write(to: video, options: .atomic)
        let replacement = try run(129)
        precondition(replacement.workID == nil && !saved(work))
        try fm.removeItem(at: downloading)

        // Before the worker separated rendering from publication, a workspace
        // was named after the video and every accompanying track.
        let key = LibraryService.key([old.scope, video.path])
        func oldWorkspace() throws -> String {
            let stamp = LibraryService.key([try LibraryIntake.scan(inbox).first!.stamp])
            let id = LibraryService.key([key, stamp, old.mode])
            var previous = LibraryRecord(name: video.lastPathComponent, stamp: stamp, updated: start)
            previous.phase = "retry"
            previous.workID = id
            let queue = LibraryState(records: [key: previous])
            try JSONEncoder().encode(queue).write(to: LibraryService.queue(old), options: .atomic)
            let segment = LibraryService.directory.appendingPathComponent("Work/\(id)/.odf-test.progress/0.mov")
            try fm.createDirectory(at: segment.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: segment, options: .withoutOverwriting)
            return id
        }
        let upgraded = try oldWorkspace()
        try Data().write(to: downloading)
        let deferred = try run(129)
        precondition(deferred.workID == upgraded && saved(upgraded),
                     "A temporarily unassigned track erased a grouped checkpoint")
        try fm.removeItem(at: downloading)
        // The first scan after upgrading cannot recover a nested path from
        // an old record's basename while an unfinished track hides the video.
        let late = nested.appendingPathComponent("Checkpoint.fr.srt")
        let blocked = late.appendingPathExtension("part")
        try Data("another track".utf8).write(to: blocked)
        try LibraryWorker.run(now: start.addingTimeInterval(130))
        precondition(saved(upgraded), "Missing path evidence must not erase a nested checkpoint")
        try fm.removeItem(at: blocked)
        let continuing = try run(191)
        precondition(continuing.workID == upgraded && continuing.detail == "resumed")
        try Data("another track".utf8).write(to: late)
        let tracksChanged = try run(192)
        precondition(tracksChanged.workID == upgraded && saved(upgraded),
                     "Upgrading a grouped checkpoint must retain the original workspace across later additions")
        let resumedAgain = try run(253)
        precondition(resumedAgain.workID == upgraded && resumedAgain.detail == "resumed")
        // A temporary track that disappears without changing the group must
        // not count as a manual retry, even after a full settling interval.
        let backedOff = try run(314)
        precondition(backedOff.phase == "retry" && backedOff.failures == 2 && backedOff.next! > start.addingTimeInterval(376))
        try Data().write(to: blocked)
        let hiddenRetry = try run(315)
        try fm.removeItem(at: blocked)
        let stillBackedOff = try run(376)
        precondition(hiddenRetry == backedOff && stillBackedOff == backedOff,
                     "A temporary track must not shorten retry backoff")

        var crashed = backedOff
        crashed.phase = "running"
        crashed.next = nil
        try JSONEncoder().encode(LibraryState(records: [key: crashed])).write(to: LibraryService.queue(old), options: .atomic)
        // The temporary track may already exist when the worker first
        // recovers the interrupted job. Count that interruption exactly once.
        try Data().write(to: blocked)
        let recovered = try run(377)
        precondition(recovered.phase == "review" && recovered.failures == 3 && recovered.workID == upgraded)
        try fm.removeItem(at: blocked)
        let review = try run(377)
        precondition(review.phase == "review" && review.failures == 3 && review.workID == upgraded)
        try Data().write(to: blocked)
        let hiddenReview = try run(378)
        try fm.removeItem(at: blocked)
        let stillHeld = try run(439)
        precondition(hiddenReview == review && stillHeld == review && saved(upgraded),
                     "A temporary track must not restart a job awaiting review")
        try LibraryService.requestScan(retrying: key) {}
        let alternate = LibraryConfiguration(inbox: inbox.path, root: root.path, mode: "frames", enabled: true)
        try preferences(alternate).write(to: LibraryService.preferences, options: .atomic)
        let modeChanged = try run(440)
        precondition(modeChanged.workID != upgraded && modeChanged.detail == "writing" && !saved(upgraded))
        try bytes.write(to: video, options: .atomic)
        _ = try run(441)
        try preferences(old).write(to: LibraryService.preferences, options: .atomic)
        let unverified = try oldWorkspace()
        try bytes.write(to: video, options: .atomic)
        let changedBeforeUpgrade = try run(442)
        precondition(changedBeforeUpgrade.workID == nil && !saved(unverified))
        try fm.removeItem(at: video)

        let slow = inbox.appendingPathComponent("Switch.mp4")
        try bytes.write(to: slow)
        try bytes.write(to: next.appendingPathComponent("New.mp4"))
        _ = try run(443)
        let change = try preferences(new)
        DispatchQueue.global().async {
            for _ in 0..<400 {
                if FileManager.default.fileExists(atPath: slow.appendingPathExtension("started").path) {
                    try! change.write(to: LibraryService.preferences, options: .atomic)
                    return
                }
                usleep(20_000)
            }
        }
        let suspended = try run(504)
        let discovered = try LibraryService.state(new).records.values.first
        precondition(suspended.phase == "waiting" && suspended.failures == 0 && saved(suspended.workID!))
        precondition(discovered?.name == "New.mp4" && discovered?.phase == "waiting")
        precondition(!fm.fileExists(atPath: root.appendingPathComponent("Movies/Switch").path))
    }
}
