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
    /// Which start of the Mac this job last ran in.
    var boot: String?
    /// The Mac went down during this export, maybe because of it. It goes on with less load.
    var eased: Bool?
    var cancelRequested = false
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

    var exitCode: Int32? {
        switch state {
        case .queued, .running: nil
        case .completed: 0
        case .failed: error == "stopped" ? 130 : 1
        }
    }

    mutating func start() {
        if cancelRequested { cancel(); return }
        if state == .running {
            let restarted = boot != Self.currentBoot
            if restarted && eased == true { finish("mac_restarted"); return }
            guard restarts < 2 else { finish("processing"); return }
            restarts += 1
            if restarted { eased = true }
        }
        state = .running
        boot = Self.currentBoot
        fraction = 0
        remaining = nil
        phase = nil
        dynamicRange = nil
        dropsDynamicMetadata = nil
        reason = nil
        output = nil
    }

    private static let currentBoot: String = {
        var size = 0
        sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0)
        var value = [CChar](repeating: 0, count: size + 1)
        sysctlbyname("kern.bootsessionuuid", &value, &size, nil, 0)
        return String(cString: value)
    }()

    mutating func finish(_ failure: String?) {
        state = failure == nil ? .completed : .failed
        error = failure
        remaining = failure == nil ? 0 : nil
        if failure == nil { fraction = 1 }
        else { phase = "failed"; reason = nil; output = nil }
    }

    mutating func cancel() { finish("stopped") }

    mutating func retry() {
        state = .queued
        restarts = 0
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
