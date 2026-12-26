#if !SP_APP_STORE
import CryptoKit
import Foundation

struct LibraryConfiguration: Codable, Equatable, Sendable {
    let inbox: String
    let root: String
    let mode: String
    let enabled: Bool

    var scope: String { LibraryService.key([inbox, root]) }

    /// Only the selected inbox may feed the library. Never scan our own staging or output.
    func check() throws -> String {
        let input = URL(fileURLWithPath: inbox).resolvingSymlinksInPath().standardizedFileURL
        let target = URL(fileURLWithPath: root).resolvingSymlinksInPath().standardizedFileURL
        let a = input.path.lowercased() + "/", b = target.path.lowercased() + "/"
        guard ["auto", "frames", "original"].contains(mode), inbox.hasPrefix("/"), root.hasPrefix("/"),
              input.path != "/", target.path != "/", !b.hasPrefix(a),
              !a.hasPrefix(b + "movies/"), !a.hasPrefix(b + "tv/"),
              a != b + ".downloads/", !a.hasPrefix(b + ".downloads/.odf-stage-") else {
            throw LibraryIssue.path
        }
        var sources: [String] = []
        for url in [input, target] {
            var fs = statfs()
            let values = try url.resourceValues(forKeys: [.isDirectoryKey])
            guard values.isDirectory == true, statfs(url.path, &fs) == 0 else { throw LibraryIssue.offline }
            let mount = withUnsafeBytes(of: fs.f_mntonname) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            if url.path.hasPrefix("/Volumes/") && !mount.hasPrefix("/Volumes/") { throw LibraryIssue.offline }
            // Bind a network path to the configured share, even if another share mounts under the same name.
            let source = withUnsafeBytes(of: fs.f_mntfromname) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            sources.append(url.path)
            if fs.f_flags & UInt32(MNT_LOCAL) == 0 { sources.append(source) }
        }
        for path in [inbox, root] {
            guard try FileManager.default.attributesOfItem(atPath: path)[.type] as? FileAttributeType == .typeDirectory
            else { throw LibraryIssue.path }
        }
        return LibraryService.key(sources)
    }
}

enum LibraryIssue: LocalizedError {
    case path, offline, agent
    var errorDescription: String? {
        switch self {
        case .path: NSLocalizedString("library.pathError", comment: "")
        case .offline: NSLocalizedString("library.offline", comment: "")
        case .agent: NSLocalizedString("library.agentError", comment: "")
        }
    }
}

struct LibraryRow: Codable, Sendable {
    let name: String
    let phase: String
    let detail: String
}

struct LibraryRecord: Codable {
    let name: String
    let stamp: String
    var phase = "waiting"
    var detail = "settling"
    var updated: Date
    var failures = 0
    var next: Date?
    var workID: String?

    var row: LibraryRow {
        let text: String
        switch detail {
        case "settling", "incomplete_source": text = NSLocalizedString("library.busy", comment: "")
        case "unsupported_format": text = NSLocalizedString("library.unsupported", comment: "")
        case "preserve_space": text = NSLocalizedString("library.spaceOriginal", comment: "")
        case "verification": text = NSLocalizedString("library.verify", comment: "")
        case "interrupted": text = NSLocalizedString("library.interrupted", comment: "")
        case "unreadable": text = LibraryIssue.offline.localizedDescription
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
}

enum LibraryService {
    struct Settings: Codable, Equatable {
        let config: LibraryConfiguration
        let volumes: String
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
    static func queue(_ config: LibraryConfiguration) -> URL {
        directory.appendingPathComponent(config.scope + ".json")
    }
    static func state(_ config: LibraryConfiguration) throws -> LibraryState {
        try read(LibraryState.self, at: queue(config)) ?? LibraryState()
    }

    static func rows() throws -> [LibraryRow] {
        guard let config = try configuration() else { return [] }
        let state = try state(config)
        var rows = state.records.values.sorted {
            if ($0.phase == "done") != ($1.phase == "done") { return $1.phase == "done" }
            return $0.updated > $1.updated
        }.prefix(200).map(\.row)
        if state.offline && config.enabled {
            rows.insert(LibraryRow(name: config.inbox, phase: "retry",
                                   detail: LibraryIssue.offline.localizedDescription), at: 0)
        }
        return rows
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
            let volumes = config.enabled ? try config.check() : ""
            let updated = Settings(config: config, volumes: volumes)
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
