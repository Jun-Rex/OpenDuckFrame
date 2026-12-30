import Foundation

struct Job: Codable {
    enum State: String, Codable { case queued, running, completed, failed }
    var id = UUID().uuidString.lowercased()
    var created = Date()
    let input: String
    let arguments: [String]
    var batch = UUID()
    var originals: [String] = []
    var state = State.queued
    var restarts = 0
    /// The build of the app that last added or ran this job.
    var build: Int?
    /// The Mac went down during this export, maybe because of it. It goes on with less load.
    var eased: Bool?
    /// It already went on after such a restart since someone last asked for it. Another one ends it.
    var wentDown: Bool?
    var cancelRequested = false
    /// Set while the worker closes a segment and while the job is held in the queue.
    /// Nil in records from earlier versions.
    var pauseRequested: Bool?
    /// The local input used by the saved segments. An explicit retry may select a changed file.
    var checkpointFingerprint: String?
    /// A second job aiming at this output could discard the suspended movie's segments.
    var checkpointTarget: String?
    var fraction = 0.0
    var remaining: Int?
    var output: String?
    var error: String?
    var kept: String?
    var phase: String?
    var reason: String?
    var download: String?
    var dynamicRange: String?
    var dropsDynamicMetadata: Bool?
    /// Files this job has saved, also in earlier attempts. Other jobs of the command must not replace them.
    var delivered: Set<String> = []

    static func clearable(in jobs: [Job]) -> [Job] {
        // Siblings share output reservations until the last one finishes.
        let unfinished = Set(jobs.filter { $0.exitCode == nil }.map(\.batch))
        return jobs.filter { !unfinished.contains($0.batch) }
    }

    var isPaused: Bool { state == .queued && pauseRequested == true && !cancelRequested }
    var canPause: Bool {
        input.hasPrefix("/") && exitCode == nil && !cancelRequested && pauseRequested != true && delivered.isEmpty
    }

    mutating func requestPause() {
        guard canPause else { return }
        pauseRequested = true
        if state == .queued { hold() }
    }

    mutating func hold() {
        if let output { checkpointTarget = output }
        state = .queued
        pauseRequested = true
        phase = "paused"
        reason = "user"
        remaining = nil
        output = nil
    }

    mutating func resume() {
        guard isPaused else { return }
        pauseRequested = nil
        phase = nil
        reason = nil
    }

    var exitCode: Int32? {
        switch state {
        case .queued, .running: nil
        case .completed: 0
        case .failed: error == "stopped" ? 130 : 1
        }
    }

    /// `written` is when the record last changed, which is every second while a worker is busy with it.
    mutating func start(written: Date = .now) {
        if cancelRequested { cancel(); return }
        if state == .running {
            // Waiting for a share, a download or the charger can't bring the Mac down.
            let idle = phase == "waiting" || phase == "downloading" || (phase == "paused" && reason == "battery")
            let restarted = written < Self.booted && !idle
            if restarted && wentDown == true { finish("mac_restarted"); return }
            guard restarts < 2 else { finish("processing"); return }
            restarts += 1
            if restarted { (eased, wentDown) = (true, true) }
        }
        state = .running
        build = Self.build
        fraction = 0
        remaining = nil
        phase = nil
        dynamicRange = nil
        dropsDynamicMetadata = nil
        reason = nil
        output = nil
    }

    static let build = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String).flatMap { Int($0) } ?? 0

    private static let booted: Date = {
        var time = timeval(), size = MemoryLayout<timeval>.size
        sysctlbyname("kern.boottime", &time, &size, nil, 0)
        return Date(timeIntervalSince1970: Double(time.tv_sec))
    }()

    mutating func finish(_ failure: String?) {
        pauseRequested = nil
        checkpointFingerprint = nil
        checkpointTarget = nil
        state = failure == nil ? .completed : .failed
        error = failure
        remaining = failure == nil ? 0 : nil
        if failure == nil { fraction = 1 }
        else { phase = "failed"; reason = nil; output = nil }
    }

    mutating func cancel() { finish("stopped") }

    mutating func retry() {
        state = .queued
        pauseRequested = nil
        checkpointFingerprint = nil
        checkpointTarget = nil
        build = Self.build
        restarts = 0
        wentDown = nil
        cancelRequested = false
        fraction = 0
        remaining = nil
        error = nil
        output = nil
        kept = nil
        phase = nil
        dynamicRange = nil
        dropsDynamicMetadata = nil
        reason = nil
        download = nil
    }
}

struct JobStore {
    let root: URL
    static var standard: JobStore {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return JobStore(root: home.appendingPathComponent("Library/Application Support/OpenDuckFrame/Jobs", isDirectory: true))
    }

    private func lock(_ name: String, blocking: Bool) throws -> FileHandle? {
        let fd = open(root.appendingPathComponent(name).path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        if flock(fd, blocking ? LOCK_EX : LOCK_EX | LOCK_NB) == 0 { return file }
        if !blocking && errno == EWOULDBLOCK { return nil }
        throw CocoaError(.fileLocking)
    }

    func workerLock() throws -> FileHandle? { try lock(".worker", blocking: false) }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = try lock(".store", blocking: true)
        defer { try? file?.close() }
        return try body()
    }

    func path(_ id: String) -> URL { root.appendingPathComponent(id + ".json") }
    func source(_ id: String) -> URL { root.appendingPathComponent("." + id + ".source") }

    func save(_ job: Job) throws {
        try JSONEncoder().encode(job).write(to: path(job.id), options: .atomic)
    }

    func written(_ job: Job) -> Date {
        (try? FileManager.default.attributesOfItem(atPath: path(job.id).path))?[.modificationDate] as? Date ?? .now
    }

    func load(_ id: String) throws -> Job {
        guard UUID(uuidString: id) != nil else { throw CocoaError(.fileNoSuchFile) }
        return try JSONDecoder().decode(Job.self, from: Data(contentsOf: path(id)))
    }

    func list() throws -> [Job] {
        try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            // One damaged record must not stop the other jobs, or every other command.
            .compactMap { try? load($0.deletingPathExtension().lastPathComponent) }
            .sorted { $0.created < $1.created }
    }

    func remove(_ job: Job) throws {
        if FileManager.default.fileExists(atPath: source(job.id).path) {
            try FileManager.default.removeItem(at: source(job.id))
        }
        try FileManager.default.removeItem(at: path(job.id))
    }
}
