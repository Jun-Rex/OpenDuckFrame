import CoreGraphics
import Foundation

enum LibraryWorker {
    private static var load: String {
        let events: [CGEventType] = [.mouseMoved, .keyDown, .leftMouseDown, .scrollWheel]
        let active = events.contains { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) < 120 }
        return active ? "low" : "medium"
    }

    /// launchd calls once per minute. Keep one owner even if a scan is started manually.
    static func run(now: Date = .now) throws {
        guard let settings = try LibraryService.settings(), settings.config.enabled else { return }
        let store = JobStore(root: LibraryService.directory)
        guard let lock = try store.workerLock() else { return }
        defer { try? lock.close() }
        let config = settings.config
        var state = try LibraryService.state(config)
        func save() throws {
            try JSONEncoder().encode(state).write(to: LibraryService.queue(config), options: .atomic)
        }
        let input: [LibraryInput]
        do {
            guard try config.check() == settings.volumes else { throw LibraryIssue.offline }
            input = try LibraryIntake.scan(URL(fileURLWithPath: config.inbox, isDirectory: true))
        } catch {
            state.offline = true
            state.checked = now
            try save()
            throw error
        }
        state.checked = now
        state.offline = false
        let work = store.root.appendingPathComponent("Work")
        func discard(_ id: String?) {
            guard let id, id.count == 64, id.allSatisfy(\.isHexDigit) else { return }
            try? FileManager.default.removeItem(at: work.appendingPathComponent(id))
        }
        var pending: [(LibraryInput, String)] = []
        var present = Set<String>()
        for item in input {
            let key = LibraryService.key([config.scope, item.video.path])
            present.insert(key)
            let stamp = LibraryService.key([item.stamp])
            if var record = state.records[key], record.stamp == stamp {
                if record.phase == "running" {
                    // The previous process stopped while rendering or publishing.
                    record.failures += 1
                    record.phase = record.failures >= 3 ? "review" : "retry"
                    record.detail = "interrupted"
                    state.records[key] = record
                }
                guard record.phase == "waiting" || record.phase == "retry",
                      now.timeIntervalSince(record.updated) >= 60,
                      record.next.map({ $0 <= now }) ?? true else { continue }
                pending.append((item, key))
            } else {
                discard(state.records[key]?.workID)
                var record = LibraryRecord(name: item.video.lastPathComponent, stamp: stamp, updated: now)
                if let issue = item.issue {
                    record.phase = "review"
                    record.detail = ["unsupported_format", "unreadable"].contains(issue) ? issue : "identify"
                }
                state.records[key] = record
            }
        }
        state.records = state.records.filter {
            if present.contains($0.key) || $0.value.phase == "done" { return true }
            discard($0.value.workID)
            return false
        }
        try save()

        for (item, key) in pending {
            guard try LibraryService.settings() == settings, var record = state.records[key] else { break }
            let id = LibraryService.key([key, record.stamp, config.mode])
            if record.workID != id { discard(record.workID) }
            record.workID = id
            let scratch = work.appendingPathComponent(id)
            let folder = item.folders.joined(separator: "/")
            record.phase = "running"
            record.detail = folder
            record.updated = now
            record.next = nil
            state.records[key] = record
            try save()
            do {
                func unchanged() throws {
                    guard try LibraryService.settings() == settings, try config.check() == settings.volumes,
                          try LibraryIntake.current(item) else { throw CancellationError() }
                }
                try unchanged()
                let output = try LibraryRender.prepare(video: item.video, scratch: scratch,
                                                       odf: LibraryService.executable, mode: config.mode, load: load)
                try unchanged()
                let assets = assets(for: item, video: output.video, subtitles: output.sidecars)
                // A fresh encode can have different bytes even for the same source.
                // Resume only the exact render that created this staging directory.
                var stageID = id
                if output.video != item.video {
                    let meta = try FileManager.default.attributesOfItem(atPath: output.video.path)
                    guard let inode = meta[.systemFileNumber] as? UInt64,
                          let date = meta[.modificationDate] as? Date else { throw LibraryPublishError.verification }
                    stageID = LibraryService.key([id, String(inode), String(date.timeIntervalSinceReferenceDate)])
                }
                _ = try LibraryPublisher.publish(assets, root: URL(fileURLWithPath: config.root),
                                                 folders: item.folders, id: stageID, beforeCommit: unchanged)
                record.phase = "done"
                record.detail = output.reason.hasPrefix("preserve_") ? output.reason : folder + "/" + assets[0].name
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
                record.next = now.addingTimeInterval(60 * pow(2, Double(min(record.failures - 1, 6))))
            }
            record.updated = max(.now, now)
            if record.phase == "done" || record.phase == "review" { record.workID = nil }
            state.records[key] = record
            try save()
            if record.phase == "done" || record.phase == "review" {
                // Private intermediates only. The inbox and any existing library entry stay intact.
                discard(id)
            }
        }
    }

    private static func assets(for item: LibraryInput, video: URL, subtitles: [URL]) -> [LibraryAsset] {
        var files = [LibraryAsset(source: video, name: item.title + "." + video.pathExtension)]
        var names = Set(files.map { $0.name.lowercased() })
        for (source, companions) in [(item.video, item.sidecars), (video, subtitles)] {
            let stem = source.deletingPathExtension().lastPathComponent
            for file in companions {
                let suffix = file.lastPathComponent.dropFirst(stem.count)
                var name = item.title + suffix
                var number = 2
                while !names.insert(name.lowercased()).inserted {
                    name = "\(item.title).\(number)\(suffix)"
                    number += 1
                }
                files.append(LibraryAsset(source: file, name: name))
            }
        }
        return files
    }
}
