import CoreGraphics
import Foundation
import os

enum LibraryWorker {
    private static var load: String {
        let events: [CGEventType] = [.mouseMoved, .keyDown, .leftMouseDown, .scrollWheel]
        let active = events.contains { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) < 120 }
        return active ? "low" : "medium"
    }

    private static var work: URL { LibraryService.directory.appendingPathComponent("Work") }

    private static func discard(_ record: LibraryRecord?, for key: String) {
        // Only remove the private workspace belonging to this exact record.
        // Older queues computed its name from the full group stamp.
        guard let record, let id = record.workID, ["auto", "frames", "original"].contains(where: {
            LibraryService.key([key, record.legacyWorkGroup ?? record.workSource ?? record.stamp, $0]) == id
        }) else { return }
        try? FileManager.default.removeItem(at: work.appendingPathComponent(id))
    }

    private struct Job {
        let item: LibraryInput
        let key: String
        let id: String
        let workID: String
    }

    /// launchd won't start another tick while this one is running. Keep discovering
    /// new downloads during long exports, with only one renderer and one queue writer.
    static func run(now fixedTime: Date? = nil, poll: DispatchTimeInterval = .seconds(60)) throws {
        guard let settings = try LibraryService.settings(), settings.config.enabled else { return }
        let store = JobStore(root: LibraryService.directory)
        guard let lock = try store.workerLock() else { return }
        defer { try? lock.close() }
        // The agent stays loaded when its folders change. Drain the replacement
        // queue under the same single-writer lock after suspending the old job.
        var current = settings
        while true {
            try drain(current, now: fixedTime, poll: poll)
            guard let next = try LibraryService.settings(), next.config.enabled, next != current else { return }
            current = next
        }
    }

    private static func drain(_ settings: LibraryService.Settings, now fixedTime: Date?, poll: DispatchTimeInterval) throws {
        let config = settings.config
        var state = try LibraryService.state(config)
        var stored = state
        func save() throws {
            if let checked = state.checked, stored.checked != nil, stored.offline == state.offline,
               stored.inaccessible == state.inaccessible, stored.records == state.records {
                if checked != stored.checked {
                    try JSONEncoder().encode(checked).write(to: LibraryService.heartbeat(config), options: .atomic)
                }
            } else {
                try JSONEncoder().encode(state).write(to: LibraryService.queue(config), options: .atomic)
            }
            stored = state
        }
        func scan(whileRunning active: String? = nil) throws -> [Job] {
            // launchd's next minute can arrive a fraction early. Wait out that
            // fraction before rechecking the files, never shorten the settling period.
            if fixedTime == nil {
                let start = Date.now
                let near = state.records.values.compactMap(\.readyAt).filter {
                    (0...1).contains($0.timeIntervalSince(start))
                }
                if let last = near.max() { Thread.sleep(until: last) }
            }
            state.checked = fixedTime ?? .now
            do {
                try LibraryService.checkVolumes(settings)
                let inbox = URL(fileURLWithPath: config.inbox, isDirectory: true)
                let input = try LibraryIntake.scan(inbox) { video, stamp in
                    let key = LibraryService.key([config.scope, video.path])
                    guard let receipt = state.records[key]?.receipt,
                          receipt.sourceStamp == LibraryService.key([stamp]),
                          receipt.folders.first == "Movies" || receipt.folders.first == "TV",
                          receipt.folders.allSatisfy(LibraryPublisher.valid), LibraryPublisher.valid(receipt.movie),
                          [receipt.sourceHash, receipt.movieHash].allSatisfy({ $0.count == 64 && $0.allSatisfy(\.isHexDigit) })
                    else { return nil }
                    return (receipt.folders, (receipt.movie as NSString).deletingPathExtension)
                }
                state.offline = false
                let jobs = discover(input, in: &state, for: config, now: fixedTime ?? .now, active: active)
                try save()
                return jobs
            } catch {
                state.offline = true
                try save()
                throw error
            }
        }

        var pending = try scan()
        var deadline = DispatchTime.now() + poll
        while !pending.isEmpty {
            guard try LibraryService.settings() == settings else { break }
            if DispatchTime.now() >= deadline {
                pending = try scan()
                deadline = DispatchTime.now() + poll
            }
            guard let job = pending.popLast(), var record = state.records[job.key] else { break }
            record.workID = job.workID
            record.workSource = LibraryService.key([job.item.videoStamp])
            record.phase = "running"
            record.detail = job.item.folders.joined(separator: "/")
            record.updated = fixedTime ?? .now
            record.next = nil
            state.records[job.key] = record
            try save()

            let finished = DispatchSemaphore(value: 0)
            let result = OSAllocatedUnfairLock<LibraryRecord?>(initialState: nil)
            let task = Task.detached(priority: .utility) { [record] in
                defer { finished.signal() }
                let completed = process(job, record: record, settings: settings)
                result.withLock { $0 = completed }
            }
            while finished.wait(timeout: deadline) == .timedOut {
                deadline = DispatchTime.now() + poll
                guard (try? LibraryService.settings()) == settings else {
                    // Copying and hashing check cancellation between chunks.
                    // Keep the lock until the old job has closed its files.
                    task.cancel()
                    pending = []
                    continue
                }
                // An offline or partial scan must not interrupt the renderer or
                // run a stale batch. launchd will retry on the next tick.
                pending = (try? scan(whileRunning: job.key)) ?? []
                deadline = DispatchTime.now() + poll
            }
            guard let completed = result.withLock({ $0 }) else { throw LibraryIssue.agent }
            state.records[job.key] = completed
            try save()
            if completed.workID == nil { discard(record, for: job.key) }
        }
    }

    private static func interrupted(_ prior: LibraryRecord) -> LibraryRecord {
        var record = prior
        record.failures += 1
        record.phase = record.failures >= 3 ? "review" : "retry"
        record.detail = "interrupted"
        return record
    }

    private static func discover(_ input: [LibraryInput], in state: inout LibraryState,
                                 for config: LibraryConfiguration, now: Date, active: String?) -> [Job] {
        let scope = config.scope
        var pending: [Job] = []
        var present = Set<String>()
        var inaccessible: [String: String] = [:]
        let depth = URL(fileURLWithPath: config.inbox, isDirectory: true).pathComponents.count
        for item in input {
            let key = LibraryService.key([scope, item.video.path])
            present.insert(key)
            if key == active { continue }
            if item.issue == "unreadable" {
                // Keep the last verified receipt or private render through a temporary ACL failure.
                inaccessible[key] = item.video.lastPathComponent
                continue
            }
            let stamp = LibraryService.key([item.stamp])
            // A competing download can hide a track without removing it.
            // Don't replace a hold or discard a grouped checkpoint on that
            // evidence alone. Unchanged groups still use their normal deadlines.
            if item.deferredTracks, let prior = state.records[key], prior.stamp != stamp,
               prior.phase == "review" || prior.phase == "retry" || prior.workID != nil {
                let source = prior.receipt?.sourceStamp ?? prior.workSource
                if source == nil || source == LibraryService.key([item.videoStamp]) {
                    if prior.phase == "running" { state.records[key] = interrupted(prior) }
                    continue
                }
            }
            // Learn the source of an old grouped checkpoint as soon as it
            // matches, even before retry is due. A changed group alone cannot
            // prove the old source unless the old stamp was the video alone.
            if var saved = state.records[key], let id = saved.workID {
                let video = LibraryService.key([item.videoStamp])
                let basis = saved.legacyWorkGroup ?? saved.workSource ?? saved.stamp
                let sameSource = saved.workSource.map { $0 == video } ?? (saved.stamp == stamp || saved.stamp == video)
                if sameSource && id == LibraryService.key([key, basis, config.mode]) {
                    if saved.workSource == nil {
                        saved.workSource = video
                        saved.legacyWorkGroup = basis == video ? nil : basis
                        state.records[key] = saved
                    }
                } else {
                    discard(saved, for: key)
                    saved.workID = nil
                    saved.workSource = nil
                    saved.legacyWorkGroup = nil
                    state.records[key] = saved
                }
            }
            let prior = state.records[key]
            if var record = prior, record.stamp == stamp {
                if record.relativeSource == nil {
                    record.relativeSource = item.video.pathComponents.dropFirst(depth).joined(separator: "/")
                    state.records[key] = record
                }
                if let issue = item.issue {
                    record.phase = "review"
                    record.detail = issue == "unsupported_format" ? issue : "identify"
                    state.records[key] = record
                    continue
                }
                if record.phase == "running" {
                    record = interrupted(record)
                    state.records[key] = record
                }
                guard let ready = record.readyAt, ready <= now else { continue }
                // Publication includes every companion. Rendering only depends
                // on the movie and mode. Reuse an older matching workspace in place.
                let id = LibraryService.key([key, stamp, config.mode])
                let render = record.workID ?? LibraryService.key([key, LibraryService.key([item.videoStamp]), config.mode])
                pending.append(Job(item: item, key: key, id: id, workID: render))
            } else {
                var record = LibraryRecord(name: item.video.lastPathComponent, stamp: stamp, updated: now)
                record.relativeSource = item.video.pathComponents.dropFirst(depth).joined(separator: "/")
                record.workID = prior?.workID
                record.workSource = prior?.workSource
                record.legacyWorkGroup = prior?.legacyWorkGroup
                if let receipt = prior?.receipt, receipt.sourceStamp == LibraryService.key([item.videoStamp]) {
                    record.receipt = receipt
                } else if let prior, prior.receipt == nil {
                    record.legacy = prior.phase == "done"
                        ? .init(stamp: prior.stamp, destination: prior.detail) : prior.legacy
                }
                if let issue = item.issue {
                    record.phase = "review"
                    record.detail = issue == "unsupported_format" ? issue : "identify"
                }
                state.records[key] = record
            }
        }
        state.inaccessible = inaccessible.isEmpty ? nil : inaccessible
        if inaccessible.isEmpty {
            for (key, missing) in state.records where key != active && !present.contains(key) && missing.phase != "done" {
                // A partial subtitle temporarily hides its video from intake.
                // Keep checkpoints and pending supplements, including their
                // review or retry state, until the original actually leaves.
                let onHold = missing.phase == "review" || missing.phase == "retry"
                if onHold || missing.workID != nil || missing.receipt != nil || missing.legacy != nil {
                    let input = URL(fileURLWithPath: config.inbox, isDirectory: true)
                        .appendingPathComponent(missing.relativeSource ?? missing.name)
                    // Old records only stored a basename. A different key means
                    // the original was nested and we cannot tell if it left.
                    let matches = LibraryService.key([scope, input.path]) == key
                    if matches ? FileManager.default.fileExists(atPath: input.path) : missing.relativeSource == nil {
                        if missing.phase == "running" {
                            state.records[key] = interrupted(missing)
                            continue
                        }
                        // A temporary marker cannot lift a manual hold or
                        // shorten a scheduled retry for the same group.
                        if onHold { continue }
                        if missing.phase != "waiting" || missing.detail != "settling" {
                            var waiting = missing
                            waiting.phase = "waiting"
                            waiting.detail = "settling"
                            waiting.updated = now
                            waiting.next = nil
                            state.records[key] = waiting
                        }
                        continue
                    }
                }
                discard(missing, for: key)
                if let receipt = missing.receipt {
                    // The inbox copy was moved away while new companions were pending.
                    // The last successful import still belongs to this video.
                    var completed = LibraryRecord(name: missing.name, stamp: receipt.acceptedStamp ?? missing.stamp,
                                                  updated: missing.updated)
                    completed.phase = "done"
                    completed.receipt = receipt
                    completed.relativeSource = missing.relativeSource
                    completed.detail = (receipt.folders + [receipt.movie]).joined(separator: "/")
                    state.records[key] = completed
                } else if let legacy = missing.legacy {
                    var completed = LibraryRecord(name: missing.name, stamp: legacy.stamp, updated: missing.updated)
                    completed.phase = "done"
                    completed.detail = legacy.destination
                    completed.relativeSource = missing.relativeSource
                    state.records[key] = completed
                } else {
                    state.records.removeValue(forKey: key)
                }
            }
        }
        // popLast takes supplements first, then videos in scan order.
        return pending.reversed().sorted { state.records[$0.key]?.receipt == nil && state.records[$1.key]?.receipt != nil }
    }

    private static func process(_ job: Job, record: LibraryRecord, settings: LibraryService.Settings) -> LibraryRecord {
        let config = settings.config
        let item = job.item
        let root = URL(fileURLWithPath: config.root, isDirectory: true)
        var record = record
        func unchanged(allowingAdditions: Bool = false) throws {
            try Task.checkCancellation()
            guard try LibraryService.settings() == settings, try config.check() == settings.volumes,
                  try LibraryIntake.current(item, allowingAdditions: allowingAdditions) else { throw CancellationError() }
        }
        func beforeCommit() throws { try unchanged(allowingAdditions: true) }
        do {
            try unchanged()
            if record.receipt != nil || record.legacy != nil {
                // Old imports have no hashes. The only provable match is an
                // exact copy at the recorded path. supplement verifies the
                // destination bytes before writing any missing tracks.
                let receipt: LibraryReceipt
                if let saved = record.receipt {
                    // A newer classifier may give this episode a different name.
                    // Follow the verified import, never a new destination guess.
                    guard saved.folders.first == "Movies" || saved.folders.first == "TV",
                          saved.sourceStamp == LibraryService.key([item.videoStamp]),
                          try LibraryPublisher.fingerprint(item.video) == saved.sourceHash else {
                        throw LibraryPublishError.conflict
                    }
                    receipt = saved
                } else {
                    let movie = item.title + "." + item.video.pathExtension
                    guard record.legacy?.destination == (item.folders + [movie]).joined(separator: "/") else {
                        throw LibraryPublishError.conflict
                    }
                    let digest = try LibraryPublisher.fingerprint(item.video)
                    receipt = LibraryReceipt(sourceStamp: LibraryService.key([item.videoStamp]), sourceHash: digest,
                                             folders: item.folders, movie: movie, movieHash: digest, generated: [])
                }
                let files = assets(item.sidecars, for: item.video, movie: receipt.movie, reserving: receipt.generated)
                try LibraryPublisher.supplement(files, root: root, folders: receipt.folders, id: job.id,
                                                videoName: receipt.movie, videoSHA256: receipt.movieHash,
                                                beforeCommit: beforeCommit)
                record.receipt = receipt
                record.legacy = nil
                record.detail = files.isEmpty ? (receipt.folders + [receipt.movie]).joined(separator: "/") : "supplemented"
            } else {
                let started = record.updated
                defer { try? FileManager.default.removeItem(at: LibraryProgress.url) }
                let output = try LibraryRender.prepare(video: item.video, scratch: work.appendingPathComponent(job.workID),
                                                       odf: LibraryService.executable, mode: config.mode, load: load,
                                                       isCurrent: { (try? LibraryService.settings()) == settings },
                                                       shouldYield: LibraryPlayback.busy) { fraction, remaining in
                    LibraryProgress(workID: job.workID, started: started, fraction: fraction, remaining: remaining).save()
                }
                try beforeCommit()
                let movie = LibraryAsset(source: output.video, name: item.title + "." + output.video.pathExtension)
                let external = assets(item.sidecars, for: item.video, movie: movie.name)
                let generated = assets(output.sidecars, for: output.video, movie: movie.name,
                                       reserving: external.map(\.name))
                // A fresh encode can have different bytes even for the same source.
                var stageID = job.id
                var sourceHash = output.sourceSHA256
                if output.video != item.video {
                    let meta = try FileManager.default.attributesOfItem(atPath: output.video.path)
                    guard let inode = meta[.systemFileNumber] as? UInt64,
                          let date = meta[.modificationDate] as? Date else { throw LibraryPublishError.verification }
                    stageID = LibraryService.key([job.id, String(inode), String(date.timeIntervalSinceReferenceDate)])
                    if sourceHash == nil { sourceHash = try LibraryPublisher.fingerprint(item.video) }
                }
                var movieHash: String?
                _ = try LibraryPublisher.publish([movie] + external + generated, root: root, folders: item.folders,
                                                 id: stageID, videoDigest: { movieHash = $0 }, beforeCommit: beforeCommit)
                guard let movieHash else { throw LibraryPublishError.verification }
                record.receipt = LibraryReceipt(sourceStamp: LibraryService.key([item.videoStamp]),
                                                sourceHash: sourceHash ?? movieHash, folders: item.folders,
                                                movie: movie.name, movieHash: movieHash, generated: generated.map(\.name))
                record.detail = output.reason.hasPrefix("preserve_") ? output.reason :
                    (item.folders + [movie.name]).joined(separator: "/")
            }
            record.phase = "done"
            let accepted = record.stamp
            record.receipt?.acceptedStamp = accepted
            record.failures = 0
        } catch is LibraryRender.Yielded {
            record.phase = "waiting"
            record.detail = (try? LibraryService.settings()) == settings ? "playback" : "settling"
        } catch is CancellationError {
            record.phase = "waiting"
            record.detail = "settling"
        } catch let error as LibraryPublishError {
            record.phase = "review"
            switch error {
            case .conflict: record.detail = "conflict"
            case .unsafePath: record.detail = "identify"
            case .verification: record.detail = "verification"
            }
        } catch {
            record.failures += 1
            record.phase = "retry"
            record.detail = error.localizedDescription
            record.next = max(record.updated, .now).addingTimeInterval(60 * pow(2, Double(min(record.failures - 1, 6))))
        }
        record.updated = max(.now, record.updated)
        if record.phase == "done" || record.phase == "review" {
            record.workID = nil
            record.workSource = nil
            record.legacyWorkGroup = nil
        }
        return record
    }

    private static func assets(_ files: [URL], for source: URL, movie: String,
                               reserving names: [String] = []) -> [LibraryAsset] {
        var reserved = Set(([movie] + names).map { $0.lowercased() })
        let title = (movie as NSString).deletingPathExtension
        let stem = source.deletingPathExtension().lastPathComponent
        let captionPrefix = source.lastPathComponent.lowercased() + ".ai."
        return files.map { file in
            // Generated SRTs bind to the full video name, including its
            // extension. Keep language tags intact when MKV becomes MP4.
            let caption = file.pathExtension.lowercased() == "srt" &&
                file.lastPathComponent.lowercased().hasPrefix(captionPrefix)
            let suffix = file.lastPathComponent.dropFirst(caption ? source.lastPathComponent.count : stem.count)
            let base = caption ? movie : title
            var name = base + suffix
            var number = 2
            while !reserved.insert(name.lowercased()).inserted {
                name = "\(base).\(number)\(suffix)"
                number += 1
            }
            return LibraryAsset(source: file, name: name)
        }
    }
}
