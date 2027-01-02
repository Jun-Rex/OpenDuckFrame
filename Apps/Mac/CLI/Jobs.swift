import Foundation

extension Options {
    // Persist absolute paths. A later invocation may restart the worker in a different directory.
    var jobArguments: [String] {
        var args = ["--load", String(load), "--wait-for-destination", String(wait), "--work-dir", work.path,
                    "--size", size == .upscaleNone ? "original" : "\(size.rawValue)p",
                    "--format", codec == .HEVC10 ? "hevc" : "prores"]
        if let rate, let name = frameRates.first(where: { $0.1 == rate })?.0 { args += ["--fps", name] }
        if slowdown > 1 { args += ["--slow", String(slowdown)] }
        if let name = cleanups.first(where: { $0.1 == cleanup })?.0 { args += ["--clean", name] }
        if animation { args += ["--content", "animation"] }
        if sharpness > 0 { args += ["--sharpen", String(sharpness)] }
        if bitrate != .high, let name = bitrates.first(where: { $0.1 == bitrate })?.0 { args += ["--bitrate", name] }
        if start > 0 { args += ["--start", String(start)] }
        if duration > 0 { args += ["--duration", String(duration)] }
        if let out { args += ["--out", out.path] }
        if let folder { args += ["--out-dir", folder.path] }
        if overwrite { args.append("--overwrite") }
        if let replacing { args += ["--replacing", replacing] }
        if battery { args.append("--pause-on-battery") }
        if hot { args.append("--pause-when-hot") }
        if keepDownload { args.append("--keep-download") }
        if threads > 0 { args += ["--threads", String(threads)] }
        return args
    }
}

extension JobStore {
    /// Checkpoints share a path across batches and direct exports. Starting
    /// another recipe there can discard segments before a movie even exists.
    func reservesCheckpoint(at target: URL, except owner: String?) throws -> Bool {
        guard FileManager.default.fileExists(atPath: root.path) else { return false }
        let path = target.path.lowercased()
        return try transaction {
            try list().contains { job in
                guard job.id != owner else { return false }
                let held = job.checkpointTarget ?? (job.pauseRequested == true ? job.output : nil)
                return held?.lowercased() == path
            }
        }
    }

    // Called under the store lock. Pass the locked open file description to the new
    // session so two simultaneous add commands cannot both launch a worker.
    func launchIfNeeded() throws {
        guard try list().contains(where: { $0.exitCode == nil && !$0.isPaused }),
              let lock = try workerLock() ?? replaceOlderWorker() else { return }
        defer { try? lock.close() }
        guard let executable = Bundle.main.executablePath else { throw CocoaError(.executableNotLoadable) }
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        func check(_ code: Int32) throws {
            if code != 0 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
        }
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        try check(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT)))
        try check(posix_spawn_file_actions_adddup2(&actions, lock.fileDescriptor, 3))
        try check(posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0))
        let log = root.appendingPathComponent("worker.log").path
        try check(posix_spawn_file_actions_addopen(&actions, 1, log, O_CREAT | O_APPEND | O_WRONLY, 0o600))
        try check(posix_spawn_file_actions_adddup2(&actions, 1, 2))
        try check(posix_spawn_file_actions_addchdir_np(&actions, "/"))
        var argv = [strdup(executable), strdup("--worker"), nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        try check(posix_spawn(&pid, executable, &actions, &attributes, &argv, environ))
    }

    /// A worker outlives the app, so after an update an older one may still be busy. It doesn't know every kind of
    /// export this version adds. Its own export goes on from the last saved part. One of a link would have to start
    /// over with a new download, so that one is left alone until this version has a job waiting behind it.
    private func replaceOlderWorker() throws -> FileHandle? {
        let jobs = try list()
        guard var job = jobs.first(where: { $0.state == .running }), job.build ?? 0 < Job.build,
              job.input.hasPrefix("/") || jobs.contains(where: { $0.state == .queued && $0.build == Job.build }) else { return nil }
        var users = [pid_t](repeating: 0, count: 16)
        let size = MemoryLayout<pid_t>.stride
        let found = proc_listpidspath(UInt32(PROC_ALL_PIDS), 0, root.appendingPathComponent(".worker").path, 0, &users, Int32(size * users.count))
        for pid in users.prefix(max(0, Int(found)) / size) where pid != getpid() {
            var name = [CChar](repeating: 0, count: 64)
            if proc_name(pid, &name, 64) > 0, String(cString: name) == "odf" { kill(pid, SIGTERM) }
        }
        for _ in 0..<100 {
            if let lock = try workerLock() {
                if job.pauseRequested == true && !job.cancelRequested { job.hold() }
                else { job.state = .queued }
                try save(job)
                return lock
            }
            usleep(50_000)
        }
        return nil
    }

    func enqueue(_ options: Options) throws -> [Job] {
        let batch = UUID()
        var jobs: [Job] = []
        // All or none: nobody learns the ID of a job left behind by a failed command.
        var complete = false
        defer { if !complete { jobs.forEach { try? remove($0) } } }
        for movie in options.movies {
            var job = Job(input: displayInput(movie), arguments: options.jobArguments)
            job.build = Job.build
            job.batch = batch
            job.originals = options.originals.map(\.path)
            jobs.append(job)
            if !movie.isFileURL && job.input != movie.absoluteString {
                // Signed links are needed after restart but never belong in a JSON record or log.
                guard FileManager.default.createFile(atPath: source(job.id).path, contents: Data(movie.absoluteString.utf8),
                                                     attributes: [.posixPermissions: 0o600]) else { throw TransferError.writing }
            }
            try save(job)
        }
        complete = true
        return jobs
    }

    func next() throws -> (Job, Options)? {
        let jobs = try list()
        for var job in jobs where job.exitCode == nil && !job.isPaused {
            // A worker can exit after a pause was requested but before it
            // acknowledged it. Holding the worker lock proves it is gone.
            if job.pauseRequested == true && !job.cancelRequested {
                job.hold()
                try save(job)
                continue
            }
            job.start(written: written(job))
            try save(job)
            if job.exitCode != nil { continue }
            let path = source(job.id)
            let input = FileManager.default.fileExists(atPath: path.path) ? try String(contentsOf: path, encoding: .utf8) : job.input
            var options = parse("add", job.arguments + ["--", input])
            options.jobID = job.id
            options.checkpointFingerprint = job.checkpointFingerprint
            if job.eased == true { options.load = options.load > 60 ? 60 : max(10, options.load / 2) }
            options.originals = job.originals.map(file)
            options.reserved = Set(jobs.filter { $0.batch == job.batch && $0.id != job.id }
                .flatMap { $0.delivered.union([$0.output, $0.download].compactMap { $0 }) }.map { $0.lowercased() })
            return (job, options)
        }
        return nil
    }

    /// Return true when a cooperative stop acknowledged the user's pause.
    func record(_ id: String, _ event: String, _ values: [String: Any], fingerprint: String?) throws -> Bool {
        try transaction {
            var job = try load(id)
            guard job.state == .running else { return false }
            if job.input.hasPrefix("/"), let fingerprint { job.checkpointFingerprint = fingerprint }
            if event == "saved" {
                // On record before anything else can fail, so a restart still knows about it.
                if let path = values["output"] as? String { job.delivered.insert(path) }
                job.pauseRequested = nil
                try save(job)
                return false
            }
            if event == "failed", values["error"] as? String == "stopped",
               job.pauseRequested == true, !job.cancelRequested, values["output"] == nil {
                job.hold()
                job.kept = values["kept"] as? String
                try save(job)
                return true
            }
            job.phase = event
            job.reason = values["reason"] as? String
            if let path = values["output"] as? String, event != "waiting" { job.output = path }
            if let path = values["download"] as? String { job.download = path }
            if let range = values["dynamic_range"] as? String {
                job.dynamicRange = range
                job.dropsDynamicMetadata = values["drops_dynamic_metadata"] as? Bool
            }
            if let fraction = values["fraction"] as? NSNumber { job.fraction = fraction.doubleValue }
            job.remaining = values["seconds_remaining"] as? Int
            switch event {
            case "started": job.fraction = 0
            case "done", "skipped": job.finish(nil)
            case "failed":
                job.kept = values["kept"] as? String
                job.finish(values["error"] as? String)
                job.output = values["output"] as? String
            default: break
            }
            if ["done", "skipped", "failed"].contains(event) { job.delivered.formUnion([job.output, job.download].compactMap { $0 }) }
            try save(job)
            return false
        }
    }

    @MainActor func work() async throws {
        let lock = FileHandle(fileDescriptor: 3, closeOnDealloc: true)
        var held = stat(), expected = stat()
        guard fstat(3, &held) == 0, stat(root.appendingPathComponent(".worker").path, &expected) == 0,
              held.st_dev == expected.st_dev, held.st_ino == expected.st_ino, flock(3, LOCK_EX | LOCK_NB) == 0
        else { throw CocoaError(.fileLocking) }
        while let (job, options) = try transaction({
            let next = try next()
            if next == nil { try lock.close() }
            return next
        }) {
            let exporter = Exporter(options)
            exporter.onEvent = { [weak exporter] event, values in
                let held: Bool
                do { held = try record(job.id, event, values, fingerprint: exporter?.fingerprint) }
                catch { note("Could not update job \(job.id)."); exit(1) }
                if event == "progress" { return } // The record has it; the log would only grow.
                var line: [String: Any] = held ? ["reason": "user"] : values
                line["event"] = held ? "paused" : event
                line["input"] = job.input
                line["id"] = job.id
                line["pid"] = getpid()
                if let data = try? JSONSerialization.data(withJSONObject: line, options: [.withoutEscapingSlashes]) {
                    note(String(decoding: data, as: UTF8.self))
                }
            }
            let active = Task { await exporter.run("export") }
            exporter.active = active
            let monitor = Task {
                while !Task.isCancelled {
                    if let current = try? load(job.id), current.state == .running {
                        if current.cancelRequested { exporter.stopQueuedJob(pause: false); return }
                        // A finishing renderer can ignore suspend. Keep monitoring
                        // through the subsequent network transfer in that case.
                        if current.pauseRequested == true { exporter.stopQueuedJob(pause: true) }
                    }
                    try await Task.sleep(for: .milliseconds(200))
                }
            }
            _ = await active.value
            monitor.cancel()
        }
    }
}

func printJob(_ job: Job, event: String, json: Bool) throws {
    if json {
        let fields: [String: Any] = [
            "id": job.id, "event": event, "input": job.input, "state": job.state.rawValue,
            "fraction": decimal(job.fraction, places: 3), "seconds_remaining": job.remaining as Any,
            "pause_requested": job.pauseRequested == true,
            "output": job.output as Any, "error": job.error as Any, "kept": job.kept as Any,
            "dynamic_range": job.dynamicRange as Any, "drops_dynamic_metadata": job.dropsDynamicMetadata as Any,
            "phase": job.phase as Any, "reason": job.reason as Any, "download": job.download as Any
        ]
        let data = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes])
        print(String(decoding: data, as: UTF8.self))
    } else if event == "added" { print(job.id) }
    else {
        let time = job.remaining.map { "\($0)s" } ?? "-"
        let state = job.isPaused ? "paused" : job.pauseRequested == true ? "pausing" : job.state.rawValue
        print([job.id, state, "\(Int(job.fraction * 100))%", time, job.input, job.output, job.error, job.kept]
            .compactMap { $0 }.joined(separator: "  "))
    }
}

func manage(_ command: String, _ arguments: [String], store: JobStore) throws -> Int32 {
    let json = arguments.contains("--json")
    let wait = arguments.contains("--wait")
    let ids = arguments.filter { $0 != "--json" && $0 != "--wait" }
    let options = command == "add" ? parse(command, arguments) : nil
    if options == nil {
        if arguments.contains("--help") || arguments.contains("-h") { print(usage); return 0 }
        guard ids.allSatisfy({ UUID(uuidString: $0) != nil }), !wait || (command == "jobs" && ids.count == 1),
              command == "jobs" ? ids.count <= 1 : command == "clear" ? ids.isEmpty : !ids.isEmpty
        else { wrongUsage("check the job IDs and options") }
    }
    repeat {
        let rows = try store.transaction {
            let rows: [Job]
            if let options { rows = try store.enqueue(options) }
            else if command == "clear" {
                rows = Job.clearable(in: try store.list())
                for job in rows { try store.remove(job) }
            } else if ids.isEmpty { rows = try store.list() }
            else if command == "pause" || command == "resume" {
                let jobs = try ids.map(store.load)
                // Validate the whole selection before holding any of its members.
                guard jobs.allSatisfy({ $0.input.hasPrefix("/") }) else {
                    wrongUsage("only local file jobs can be paused or resumed")
                }
                if command == "pause", !jobs.allSatisfy({ $0.canPause || $0.pauseRequested == true }) {
                    wrongUsage("pause needs unfinished jobs that have not published a file")
                }
                // An older worker reading a link is normally left running. It
                // would ignore a hold on the local movie behind that link.
                if command == "pause", try store.list().contains(where: {
                    $0.state == .running && !$0.input.hasPrefix("/") && ($0.build ?? 0) < Job.build
                }), try store.workerLock() == nil {
                    wrongUsage("wait for the download in the previous version before pausing local jobs")
                }
                if command == "resume", !jobs.allSatisfy(\.isPaused) {
                    wrongUsage("resume needs manually paused jobs; wait for any pending pause to finish")
                }
                rows = try jobs.map { current in
                    var job = current
                    if command == "pause" { job.requestPause() } else { job.resume() }
                    try store.save(job)
                    return job
                }
            }
            else {
                rows = try ids.map { id in
                    var job = try store.load(id)
                    if command == "cancel" && job.exitCode == nil {
                        if job.state == .queued { job.cancel() } else { job.cancelRequested = true }
                        try store.save(job)
                    } else if command == "retry" && job.state == .failed {
                        job.retry()
                        try store.save(job)
                    }
                    return job
                }
            }
            do { try store.launchIfNeeded() }
            catch { if options != nil { rows.forEach { try? store.remove($0) } }; throw error }
            return rows
        }
        if !wait || rows[0].exitCode != nil {
            for row in rows { try printJob(row, event: command == "add" ? "added" : "job", json: json) }
            return wait ? rows[0].exitCode! : 0
        }
        Thread.sleep(forTimeInterval: 0.25)
    } while true
}
