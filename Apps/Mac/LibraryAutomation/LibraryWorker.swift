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

    private static func discard(_ id: String?) {
        guard let id, id.count == 64, id.allSatisfy(\.isHexDigit) else { return }
        try? FileManager.default.removeItem(at: work.appendingPathComponent(id))
    }

    private struct Job {
        let item: LibraryInput
        let key: String
        let id: String
    }

    /// launchd won't start another tick while this one is running. Keep discovering
    /// new downloads during long exports, with only one renderer and one queue writer.
    static func run(now fixedTime: Date? = nil, poll: DispatchTimeInterval = .seconds(60)) throws {
        guard let settings = try LibraryService.settings(), settings.config.enabled else { return }
        let store = JobStore(root: LibraryService.directory)
        guard let lock = try store.workerLock() else { return }
        defer { try? lock.close() }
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
                guard try config.check() == settings.volumes else { throw LibraryIssue.offline }
                let inbox = URL(fileURLWithPath: config.inbox, isDirectory: true)
                let input = try LibraryIntake.scan(inbox)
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
            if record.workID != job.id { discard(record.workID) }
            record.workID = job.id
            record.phase = "running"
            record.detail = job.item.folders.joined(separator: "/")
            record.updated = fixedTime ?? .now
            record.next = nil
            state.records[job.key] = record
            try save()

            let finished = DispatchSemaphore(value: 0)
            let result = OSAllocatedUnfairLock<LibraryRecord?>(initialState: nil)
            DispatchQueue.global(qos: .utility).async { [record] in
                let completed = process(job, record: record, settings: settings)
                result.withLock { $0 = completed }
                finished.signal()
            }
            while finished.wait(timeout: deadline) == .timedOut {
                deadline = DispatchTime.now() + poll
                guard (try? LibraryService.settings()) == settings else { continue }
                // An offline or partial scan must not interrupt the renderer or
                // run a stale batch. launchd will retry on the next tick.
                pending = (try? scan(whileRunning: job.key)) ?? []
                deadline = DispatchTime.now() + poll
            }
            guard let completed = result.withLock({ $0 }) else { throw LibraryIssue.agent }
            state.records[job.key] = completed
            try save()
            if completed.workID == nil { discard(job.id) }
        }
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
                    record.failures += 1
                    record.phase = record.failures >= 3 ? "review" : "retry"
                    record.detail = "interrupted"
                    state.records[key] = record
                }
                guard let ready = record.readyAt, ready <= now else { continue }
                pending.append(Job(item: item, key: key, id: LibraryService.key([key, stamp, config.mode])))
            } else {
                discard(prior?.workID)
                var record = LibraryRecord(name: item.video.lastPathComponent, stamp: stamp, updated: now)
                record.relativeSource = item.video.pathComponents.dropFirst(depth).joined(separator: "/")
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
                discard(missing.workID)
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
                    guard saved.folders == item.folders,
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
                let files = companions(item, reserving: [receipt.movie] + receipt.generated)
                try LibraryPublisher.supplement(files, root: root, folders: item.folders, id: job.id,
                                                videoName: receipt.movie, videoSHA256: receipt.movieHash,
                                                beforeCommit: beforeCommit)
                record.receipt = receipt
                record.legacy = nil
                record.detail = files.isEmpty ? (receipt.folders + [receipt.movie]).joined(separator: "/") : "supplemented"
            } else {
                let started = record.updated
                defer { try? FileManager.default.removeItem(at: LibraryProgress.url) }
                let output = try LibraryRender.prepare(video: item.video, scratch: work.appendingPathComponent(job.id),
                                                       odf: LibraryService.executable, mode: config.mode, load: load,
                                                       shouldYield: LibraryPlayback.busy) { fraction, remaining in
                    LibraryProgress(workID: job.id, started: started, fraction: fraction, remaining: remaining).save()
                }
                try beforeCommit()
                let movie = LibraryAsset(source: output.video, name: item.title + "." + output.video.pathExtension)
                let external = companions(item, reserving: [movie.name])
                let generated = assets(output.sidecars, for: output.video, title: item.title,
                                       reserving: [movie.name] + external.map(\.name))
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
            record.detail = "playback"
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
        if record.phase == "done" || record.phase == "review" { record.workID = nil }
        return record
    }

    private static func companions(_ input: LibraryInput, reserving names: [String]) -> [LibraryAsset] {
        assets(input.sidecars, for: input.video, title: input.title, reserving: names)
    }

    private static func assets(_ files: [URL], for source: URL, title: String, reserving names: [String]) -> [LibraryAsset] {
        var reserved = Set(names.map { $0.lowercased() })
        let stem = source.deletingPathExtension().lastPathComponent
        return files.map { file in
            let suffix = file.lastPathComponent.dropFirst(stem.count)
            var name = title + suffix
            var number = 2
            while !reserved.insert(name.lowercased()).inserted {
                name = "\(title).\(number)\(suffix)"
                number += 1
            }
            return LibraryAsset(source: file, name: name)
        }
    }
}
