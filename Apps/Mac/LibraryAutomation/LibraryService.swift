#if !SP_APP_STORE
import CryptoKit
import Foundation

/// Each playing window holds a shared lock until it stops or exits. Only the
/// opt-in library worker looks for the lock. No playback details are stored.
enum LibraryPlayback {
    private static let path = LibraryService.directory.appendingPathComponent(".playback").path

    static func hold() -> FileHandle? {
        let fd = open(path, O_CREAT | O_RDONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return nil }
        guard flock(fd, LOCK_SH) == 0 else { close(fd); return nil }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    static func busy() -> Bool {
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return flock(fd, LOCK_EX | LOCK_NB) != 0 && errno == EWOULDBLOCK
    }

    @MainActor final class Session {
        // Keep filesystem work off the player's state callback. Releasing the
        // task also releases its result, including on a rapid start/stop.
        private var lease: Task<FileHandle?, Never>?
        func update(_ active: Bool) {
            if !active { lease = nil }
            else if lease == nil { lease = Task.detached(priority: .utility) { LibraryPlayback.hold() } }
        }
    }
}

struct LibraryConfiguration: Codable, Equatable, Sendable {
    let inbox: String
    let root: String
    let mode: String
    let enabled: Bool

    var scope: String { LibraryService.key([inbox, root]) }

    fileprivate static func identity(_ path: String) throws -> [String] {
        let url = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
        guard path.hasPrefix("/"), url.path != "/",
              try FileManager.default.attributesOfItem(atPath: path)[.type] as? FileAttributeType == .typeDirectory
        else { throw LibraryIssue.path }
        var fs = statfs()
        guard statfs(url.path, &fs) == 0 else { throw LibraryIssue.offline }
        let mount = withUnsafeBytes(of: fs.f_mntonname) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        if url.path.hasPrefix("/Volumes/") && !mount.hasPrefix("/Volumes/") { throw LibraryIssue.offline }
        guard fs.f_flags & UInt32(MNT_LOCAL) == 0 else { return [url.path] }
        // A different share may mount under the same name.
        let source = withUnsafeBytes(of: fs.f_mntfromname) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        return [url.path, source]
    }

    /// Keep the original combined digest for existing queues and workers.
    func check() throws -> String { try checkedSettings().volumes }

    fileprivate func checkedSettings() throws -> LibraryService.Settings {
        let input = try Self.identity(inbox), target = try Self.identity(root)
        let a = input[0].lowercased() + "/", b = target[0].lowercased() + "/"
        guard ["auto", "frames", "original"].contains(mode), !b.hasPrefix(a),
              !a.hasPrefix(b + "movies/"), !a.hasPrefix(b + "tv/"),
              a != b + ".downloads/", !a.hasPrefix(b + ".downloads/.odf-") else {
            throw LibraryIssue.path
        }
        return LibraryService.Settings(config: self, volumes: LibraryService.key(input + target),
                                       inboxVolume: LibraryService.key(input), rootVolume: LibraryService.key(target))
    }
}

enum LibraryIssue: LocalizedError {
    case path, offline, agent, busy, missing
    var errorDescription: String? {
        switch self {
        case .path: NSLocalizedString("library.pathError", comment: "")
        case .offline: NSLocalizedString("library.offline", comment: "")
        case .agent: NSLocalizedString("library.agentError", comment: "")
        case .busy: NSLocalizedString("library.agentBusy", comment: "")
        case .missing: NSLocalizedString("library.missing", comment: "")
        }
    }
}

struct LibrarySnapshot: Sendable {
    let rows: [LibraryRow]
    let checked: Date?
    let config: LibraryConfiguration?
    let offline: Bool
    var enabled: Bool { config?.enabled == true }
}

struct LibraryRow: Codable, Equatable, Sendable {
    let name: String
    let phase: String
    let detail: String
    var id: String?
    var destination: String?
    var retryAt: Date?
    var fraction: Double?
    var remaining: Int?
    var relativeSource: String?
}

/// Progress is temporary. Keep it separate from durable records, so an
/// encoder update never rewrites the whole queue.
struct LibraryProgress: Codable {
    let workID: String
    let started: Date
    let fraction: Double?
    let remaining: Int?

    static let url = LibraryService.directory.appendingPathComponent("render.progress")

    func save() {
        try? JSONEncoder().encode(self).write(to: Self.url, options: .atomic)
    }
}

/// Both endpoints must still be the same files before a later subtitle can
/// join an existing movie. Never infer ownership from a matching name alone.
struct LibraryReceipt: Codable, Equatable {
    let sourceStamp: String
    let sourceHash: String
    let folders: [String]
    let movie: String
    let movieHash: String
    let generated: [String]
    var acceptedStamp: String?
}

struct LibraryRecord: Codable, Equatable {
    let name: String
    let stamp: String
    var phase = "waiting"
    var detail = "settling"
    var updated: Date
    var failures = 0
    var next: Date?
    var workID: String?
    var workSource: String?
    // A migrated checkpoint stays in its original group-named folder.
    var legacyWorkGroup: String?
    var receipt: LibraryReceipt?
    var relativeSource: String?
    // An older queue recorded only a relative destination. Keep this until
    // both endpoints are verified, including across retries and restarts.
    struct LegacyImport: Codable, Equatable {
        let stamp: String
        let destination: String
    }
    var legacy: LegacyImport?

    var readyAt: Date? {
        guard phase == "waiting" || phase == "retry" else { return nil }
        return max(updated.addingTimeInterval(60), next ?? .distantPast)
    }

    var row: LibraryRow {
        let text: String
        switch detail {
        case "settling", "incomplete_source": text = NSLocalizedString("library.busy", comment: "")
        case "unsupported_format": text = NSLocalizedString("library.unsupported", comment: "")
        case "preserve_space": text = NSLocalizedString("library.spaceOriginal", comment: "")
        case "verification": text = NSLocalizedString("library.verify", comment: "")
        case "interrupted": text = NSLocalizedString("library.interrupted", comment: "")
        case "unreadable": text = NSLocalizedString("library.permission", comment: "")
        case "supplemented": text = NSLocalizedString("library.supplemented", comment: "")
        case "playback": text = NSLocalizedString("library.playback", comment: "")
        case "conflict": text = NSLocalizedString("library.conflict", comment: "")
        case "identify": text = NSLocalizedString("library.identify", comment: "")
        case "disk_space": text = NSLocalizedString("library.space", comment: "")
        case "preserve_tracks", "preserve_hdr": text = NSLocalizedString("library.keep", comment: "")
        default: text = detail
        }
        return LibraryRow(name: name, phase: phase, detail: text)
    }
}

struct LibraryState: Codable {
    var records: [String: LibraryRecord] = [:]
    var checked: Date?
    var offline = false
    var inaccessible: [String: String]?
}

enum LibraryService {
    struct Settings: Codable, Equatable {
        let config: LibraryConfiguration
        let volumes: String
        var inboxVolume: String?
        var rootVolume: String?

        // Adding independently verified bindings to old settings does not
        // switch the active worker to another library.
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.config == rhs.config && lhs.volumes == rhs.volumes
        }
    }
    static let label = "app.openduckframe.library"
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let directory = home.appendingPathComponent("Library/Application Support/OpenDuckFrame/LibraryAutomation")
    static let preferences = directory.appendingPathComponent("settings.json")
    static let agent = home.appendingPathComponent("Library/LaunchAgents/\(label).plist")
    static var executable: URL {
        URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
            .deletingLastPathComponent().appendingPathComponent("odf")
    }

    static func key(_ strings: [String]) -> String {
        SHA256.hash(data: Data(strings.joined(separator: "\0").utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func read<T: Decodable>(_ type: T.Type, at file: URL) throws -> T? {
        do { return try JSONDecoder().decode(T.self, from: Data(contentsOf: file)) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    static func settings() throws -> Settings? { try read(Settings.self, at: preferences) }
    static func configuration() throws -> LibraryConfiguration? { try settings()?.config }

    /// Only upgrade an old binding after both endpoints match its original digest.
    static func checkVolumes(_ expected: Settings) throws {
        let verified = try expected.config.checkedSettings()
        guard verified == expected else { throw LibraryIssue.offline }
        if expected.inboxVolume == nil || expected.rootVolume == nil {
            try JobStore(root: directory).transaction {
                guard let current = try settings(), current == expected else { throw LibraryIssue.offline }
                if current.inboxVolume == nil || current.rootVolume == nil {
                    try JSONEncoder().encode(verified).write(to: preferences, options: .atomic)
                }
            }
        }
    }

    enum Location { case inbox, root }

    /// Read actions check only the selected endpoint, off the UI thread.
    static func checkLocation(_ location: Location, for config: LibraryConfiguration) throws {
        guard let current = try settings(), current.config == config else { throw LibraryIssue.offline }
        let path = location == .inbox ? config.inbox : config.root
        guard let actual = try? LibraryConfiguration.identity(path) else { throw LibraryIssue.offline }
        if let expected = location == .inbox ? current.inboxVolume : current.rootVolume {
            guard key(actual) == expected else { throw LibraryIssue.offline }
        } else if config.enabled || !current.volumes.isEmpty {
            // Two unchanged local paths have a known legacy binding even
            // before the first scan. Otherwise require a full check once.
            if current.volumes == config.scope && actual == [path] { return }
            do { try checkVolumes(current) } catch { throw LibraryIssue.offline }
        }
    }

    static func queue(_ config: LibraryConfiguration) -> URL {
        directory.appendingPathComponent(config.scope + ".json")
    }
    static func heartbeat(_ config: LibraryConfiguration) -> URL {
        directory.appendingPathComponent(config.scope + ".checked")
    }
    static func state(_ config: LibraryConfiguration) throws -> LibraryState {
        var state = try read(LibraryState.self, at: queue(config)) ?? LibraryState()
        if let date = try? read(Date.self, at: heartbeat(config)), date > state.checked ?? .distantPast {
            state.checked = date
        }
        return state
    }

    // Keep the bounded CLI status response. The window searches the entire
    // local history, without walking the NAS or exposing inbox paths to tools.
    static func rows() throws -> [LibraryRow] { try snapshot(includeHistory: false).rows }

    static func snapshot(includeHistory: Bool = true) throws -> LibrarySnapshot {
        guard let config = try configuration() else {
            return LibrarySnapshot(rows: [], checked: nil, config: nil, offline: false)
        }
        let state = try state(config)
        let progress = try? read(LibraryProgress.self, at: LibraryProgress.url)
        let rank = ["running": 0, "review": 1, "retry": 2, "waiting": 3, "done": 4]
        let sorted = state.records.sorted {
            let lhs = rank[$0.value.phase] ?? 1, rhs = rank[$1.value.phase] ?? 1
            if lhs != rhs { return lhs < rhs }
            if $0.value.updated != $1.value.updated { return $0.value.updated > $1.value.updated }
            return $0.key < $1.key
        }
        var rows: [LibraryRow] = []
        for (id, record) in sorted {
            if !includeHistory && record.phase == "done" && rows.count >= 200 { break }
            if state.inaccessible?[id] != nil { continue }
            var row = record.row
            row.id = id
            if includeHistory { row.relativeSource = record.relativeSource }
            row.retryAt = record.next
            if record.phase == "running", let progress, progress.workID == record.workID,
               progress.started == record.updated {
                row.fraction = progress.fraction
                row.remaining = progress.remaining
            }
            let addingTracks = includeHistory && (record.phase == "waiting" || record.phase == "running")
            if let receipt = record.receipt, record.phase == "done" || addingTracks {
                row.destination = ([config.root] + receipt.folders + [receipt.movie]).joined(separator: "/")
            }
            rows.append(row)
        }
        for name in state.inaccessible?.values.sorted(by: >) ?? [] {
            rows.insert(LibraryRow(name: name, phase: "review", detail: NSLocalizedString("library.permission", comment: "")), at: 0)
        }
        if state.offline && config.enabled {
            rows.insert(LibraryRow(name: config.inbox, phase: "retry",
                                   detail: LibraryIssue.offline.localizedDescription), at: 0)
        }
        return LibrarySnapshot(rows: rows, checked: state.checked, config: config, offline: state.offline)
    }

    /// Change only the chosen job, under the same lock as the worker. Never
    /// terminate an active export to run a manual scan.
    static func scanNow(retrying id: String? = nil, for config: LibraryConfiguration) throws {
        try requestScan(retrying: id, expected: config) {
            guard try control(["kickstart", "gui/\(getuid())/\(label)"]) else { throw LibraryIssue.agent }
        }
    }

    static func requestScan(retrying id: String?, expected: LibraryConfiguration? = nil, launch: () throws -> Void) throws {
        let store = JobStore(root: directory)
        try store.transaction {
            guard let config = try configuration(), config.enabled else { throw LibraryIssue.agent }
            if let expected, expected != config { throw LibraryIssue.offline }
            guard let lock = try store.workerLock() else { throw LibraryIssue.busy }
            do {
                defer { try? lock.close() }
                if let id {
                    var jobs = try state(config)
                    guard var job = jobs.records[id], ["review", "retry"].contains(job.phase) else {
                        throw LibraryIssue.busy
                    }
                    job.next = nil
                    job.failures = 0
                    job.phase = "retry"
                    // A new file stamp still starts a full settling period on the next scan.
                    job.updated = min(job.updated, Date.now.addingTimeInterval(-60))
                    jobs.records[id] = job
                    try JSONEncoder().encode(jobs).write(to: queue(config), options: .atomic)
                }
            }
            try launch()
        }
    }

    private static func control(_ args: [String]) throws -> Bool {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        task.arguments = args
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try task.run()
        task.waitUntilExit()
        return task.terminationStatus == 0
    }

    /// Called only from the explicit Save action, never at app startup.
    static func save(_ config: LibraryConfiguration, worker: URL = executable) throws {
        let manager = FileManager.default
        let store = JobStore(root: directory)
        try store.transaction {
            let domain = "gui/\(getuid())"
            let service = "\(domain)/\(label)"
            let previous = try settings()
            let retained = previous?.config.scope == config.scope ? previous : nil
            let updated = config.enabled ? try config.checkedSettings()
                : Settings(config: config, volumes: retained?.volumes ?? "",
                           inboxVolume: retained?.inboxVolume, rootVolume: retained?.rootVolume)
            let oldPlist = try? Data(contentsOf: agent)
            let loaded = try control(["print", service])
            let plist: [String: Any] = [
                "Label": label, "ProgramArguments": [worker.path, "--library-tick"],
                "RunAtLoad": true, "StartInterval": 60, "ProcessType": "Background",
                "LowPriorityIO": true, "Nice": 10
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            guard !config.enabled || manager.isExecutableFile(atPath: worker.path) else { throw LibraryIssue.agent }
            try JSONEncoder().encode(updated).write(to: preferences, options: .atomic)
            if config.enabled && loaded && oldPlist == data { return }
            do {
                if loaded, try !control(["bootout", service]) { throw LibraryIssue.agent }
                if config.enabled {
                    try manager.createDirectory(at: agent.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try data.write(to: agent, options: .atomic)
                    guard try control(["bootstrap", domain, agent.path]) else { throw LibraryIssue.agent }
                } else if oldPlist != nil {
                    try manager.removeItem(at: agent)
                }
            } catch {
                if let previous { try JSONEncoder().encode(previous).write(to: preferences, options: .atomic) }
                else { try? manager.removeItem(at: preferences) }
                if let oldPlist {
                    try oldPlist.write(to: agent, options: .atomic)
                    if loaded { _ = try? control(["bootstrap", domain, agent.path]) }
                } else { try? manager.removeItem(at: agent) }
                throw error
            }
        }
    }
}
#endif
