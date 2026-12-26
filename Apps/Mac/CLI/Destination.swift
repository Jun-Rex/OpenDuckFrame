import Foundation
import CryptoKit

enum TransferError: Error {
    case unavailable, space, writing, download, html
}

func volumeRoot(_ path: String) -> String? {
    let parts = path.split(separator: "/")
    guard parts.count >= 2, parts[0] == "Volumes" else { return nil }
    return "/Volumes/" + parts[1]
}

func mounted(_ path: String, on mount: String) -> Bool {
    guard let root = volumeRoot(path) else { return path != "/Volumes" }
    return mount == root || mount.hasPrefix(root + "/")
}

private func mountPoint(_ fs: statfs) -> String {
    withUnsafeBytes(of: fs.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
}

struct DestinationRetry {
    let minutes: Int
    private var deadline: Double?

    init(minutes: Int) { self.minutes = minutes }

    mutating func delay(now: Double) -> Double? {
        let end = deadline ?? now + Double(minutes) * 60
        deadline = end
        return now < end ? min(10, end - now) : nil
    }
}

private func digest(_ url: URL, into output: FileHandle? = nil) throws -> (Int, SHA256.Digest) {
    try Task.checkCancellation()
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    var hash = SHA256(), count = 0
    while let data = try file.read(upToCount: 1024 * 1024), !data.isEmpty {
        try Task.checkCancellation()
        try output?.write(contentsOf: data)
        hash.update(data: data)
        count += data.count
    }
    try Task.checkCancellation()
    return (count, hash.finalize())
}

struct Destination {
    let folder: URL
    let network: Bool
    let available: Int64

    init(_ folder: URL, localOnly: Bool = false) throws {
        self.folder = folder
        var fs = statfs()
        var parent = folder
        var missing: [URL] = []
        while statfs(parent.path, &fs) != 0 {
            guard errno == ENOENT, parent.path != volumeRoot(folder.path), parent.path != "/" else {
                throw volumeRoot(folder.path) == nil ? TransferError.writing : TransferError.unavailable
            }
            missing.append(parent)
            parent.deleteLastPathComponent()
        }
        guard mounted(folder.path, on: mountPoint(fs)) else { throw TransferError.unavailable }
        network = (fs.f_flags & UInt32(MNT_LOCAL)) == 0
        if localOnly && network { throw TransferError.writing }
        available = Int64(fs.f_bavail) * Int64(fs.f_bsize)
        // Never create the mount point, even if a share disappears between statfs and mkdir.
        for directory in missing.reversed() {
            if mkdir(directory.path, 0o755) != 0 && errno != EEXIST {
                if errno == ENOSPC { throw TransferError.space }
                throw network && ![EACCES, EPERM, EROFS].contains(errno) ? TransferError.unavailable : TransferError.writing
            }
        }
    }

    func check(_ bytes: Int64) throws {
        if available < bytes { throw TransferError.space }
    }

    static func workspace(_ root: URL) throws -> URL {
        _ = try Destination(root, localOnly: true)
        let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return directory
    }

    /// Copies through the hidden file `temp`.
    func copy(_ source: URL, through temp: URL, publish: @Sendable (URL) -> URL?) async throws -> URL {
        let fd = open(temp.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard fd >= 0 else {
            switch errno {
            case ENOSPC, EDQUOT: throw TransferError.space
            case EACCES, EPERM, EROFS: throw TransferError.writing // Waiting would not help.
            default: throw TransferError.unavailable
            }
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { unlink(temp.path) }
        let expected = try digest(source, into: handle)
        guard fsync(fd) == 0 else { throw [ENOSPC, EDQUOT].contains(errno) ? TransferError.space : TransferError.unavailable }
        try handle.close()
        guard try digest(temp) == expected else { throw TransferError.unavailable }
        try Task.checkCancellation()
        guard let saved = publish(temp) else { throw TransferError.unavailable }
        return saved
    }
}

/// The hidden file a copy is written to. A share that goes away keeps it, and may hold on to its name for a while.
/// So does a share when this process or the Mac goes down. A record in the local work folder outlives all of that.
struct PartialCopy {
    let url: URL
    private let record: FileHandle

    /// Every attempt gets a name of its own. The record stays locked until `close()` or the end of the process.
    init(in folder: URL, work: URL) throws {
        let id = UUID().uuidString
        url = Self.file(id, in: folder)
        let fd = open(work.appendingPathComponent(Self.prefix + id).path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC | O_EXLOCK, 0o600)
        guard fd >= 0 else { throw TransferError.space }
        record = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do { try record.write(contentsOf: Data(folder.path.utf8)) } catch { throw TransferError.space }
    }

    func close() { try? record.close() }

    /// Removes the copies nobody is writing any more, wherever their volume is there.
    static func sweep(_ work: URL) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: work.path)) ?? [] where name.hasPrefix(prefix) {
            let record = work.appendingPathComponent(name).path
            let fd = open(record, O_RDONLY | O_CLOEXEC | O_EXLOCK | O_NONBLOCK)
            guard fd >= 0 else { continue }
            defer { Darwin.close(fd) }
            guard let folder = try? String(contentsOfFile: record, encoding: .utf8) else { continue }
            if !folder.isEmpty {
                var fs = statfs()
                guard statfs(folder, &fs) == 0, mounted(folder, on: mountPoint(fs)),
                      unlink(file(String(name.dropFirst(prefix.count)), in: URL(fileURLWithPath: folder)).path) == 0 || errno == ENOENT
                else { continue }
            }
            unlink(record)
        }
    }

    private static let prefix = "Partial-"
    private static func file(_ id: String, in folder: URL) -> URL { folder.appendingPathComponent(".odf-" + id) }
}

struct StagedMovie: Codable {
    /// Enough to tell a file from another put in its place. Network drives may renumber
    /// their files and round times to two seconds.
    struct Mark: Codable {
        let size: Int64, modified: Double

        init?(_ url: URL) {
            guard let values = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let size = values[.size] as? Int64, let date = values[.modificationDate] as? Date else { return nil }
            (self.size, modified) = (size, date.timeIntervalSince1970)
        }

        func fits(_ url: URL) -> Bool { Mark(url).map { $0.size == size && abs($0.modified - modified) <= 2 } ?? false }
    }

    let movie: URL
    let subtitles: [URL]
    let droppedDynamicMetadata: Bool?
    var delivered: [URL: URL] = [:]
    private var marks: [URL: Mark] = [:]

    init(movie: URL, subtitles: [URL], droppedDynamicMetadata: Bool? = nil) {
        (self.movie, self.subtitles, self.droppedDynamicMetadata) = (movie, subtitles, droppedDynamicMetadata)
        for file in [movie] + subtitles { marks[file] = Mark(file) }
    }

    func fits(_ file: URL) -> Bool { marks[file]?.fits(file) == true }

    mutating func deliver(_ source: URL, as result: URL) {
        delivered[source] = result
        marks[result] = Mark(result)
    }

    static func identity(_ url: URL) throws -> String {
        var st = stat()
        guard stat(url.path, &st) == 0 else { throw CocoaError(.fileReadUnknown) }
        return "\(url.path) \(st.st_ino) \(st.st_size) \(st.st_mtimespec.tv_sec) \(st.st_mtimespec.tv_nsec)"
    }

    static func path(in work: URL, source: String, settings: String, target: URL) -> URL {
        let key = SHA256.hash(data: Data("\(source)\0\(settings)\0\(target.path)".utf8))
            .map { String(format: "%02x", $0) }.joined()
        return work.appendingPathComponent("Stage-\(key).\(target.pathExtension)")
    }

    static func load(_ path: URL) -> StagedMovie? {
        guard let data = try? Data(contentsOf: path.appendingPathExtension("plist")),
              var stage = try? PropertyListDecoder().decode(Self.self, from: data),
              ([stage.movie] + stage.subtitles).allSatisfy({
                  $0.standardizedFileURL.deletingLastPathComponent().path == path.deletingLastPathComponent().path &&
                  $0.lastPathComponent.hasPrefix(path.deletingPathExtension().lastPathComponent) &&
                  stage.fits($0)
              })
        else { return nil }
        let saved = stage
        stage.delivered = stage.delivered.filter { saved.fits($0.value) }
        if stage.delivered[stage.movie] == nil { stage.delivered.removeAll() }
        return stage
    }

    func save(_ path: URL) throws {
        try PropertyListEncoder().encode(self).write(to: path.appendingPathExtension("plist"), options: .atomic)
    }

    func remove(_ path: URL) {
        for file in [movie] + subtitles where fits(file) { try? FileManager.default.removeItem(at: file) }
        try? FileManager.default.removeItem(at: path.appendingPathExtension("plist"))
    }
}

@MainActor
func deliverMovie(_ local: URL, subtitles: [URL], target: URL,
                  copy: (URL, URL) async throws -> URL) async throws -> (URL, [URL]) {
    let saved = try await copy(local, target)
    var companions: [URL] = []
    for subtitle in subtitles {
        let suffix = subtitle.lastPathComponent.dropFirst(local.deletingPathExtension().lastPathComponent.count)
        let name = saved.deletingPathExtension().lastPathComponent + suffix
        companions.append(try await copy(subtitle, target.deletingLastPathComponent().appendingPathComponent(name)))
    }
    return (saved, companions)
}

enum Origin {
    /// Read off the main actor, in cancellable chunks. Never accept a partial read as a movie's identity.
    static func fingerprint(_ file: URL) async throws -> String {
        let (count, hash) = try digest(file)
        guard String(count) == size(file) else { throw CocoaError(.fileReadUnknown) }
        return hash.map { String(format: "%02x", $0) }.joined()
    }

    /// Earlier size-only records cannot prove which source produced a finished export.
    static func result(_ settings: String, source: String) -> String {
        "v2 \(source) \(settings)"
    }

    static func movie(_ base: String, rate: Int, slow: Int, start: Double, duration: Double, cleanup: Int, animation: Bool = false) -> String {
        if (rate == 0 || rate == 2) && slow == 1 && start == 0 && duration == 0 && cleanup == 0 && !animation { return base }
        return base + " \(rate) \(slow) \(start) \(duration) \(cleanup)" + (animation ? " animation" : "")
    }

    static let key = "app.openduckframe.origin"

    static func record(_ file: URL) -> URL {
        file.deletingLastPathComponent().appendingPathComponent(".\(file.lastPathComponent).odf-origin")
    }

    static func read(_ file: URL) -> String? {
        var bytes = [UInt8](repeating: 0, count: 256)
        let count = getxattr(file.path, key, &bytes, bytes.count, 0, 0)
        if count > 0 { return String(decoding: bytes[..<count], as: UTF8.self) }
        // The record outlives a movie that was moved or replaced by hand, so it also names the size.
        guard let saved = try? String(contentsOf: record(file), encoding: .utf8).split(separator: "\n"), saved.count == 2,
              saved[1] == size(file) else { return nil }
        return String(saved[0])
    }

    static func write(_ origin: String, to file: URL) {
        let status = Data(origin.utf8).withUnsafeBytes { setxattr(file.path, key, $0.baseAddress, $0.count, 0, 0) }
        if status != 0 { try? "\(origin)\n\(size(file))".write(to: record(file), atomically: true, encoding: .utf8) }
    }

    private static func size(_ file: URL) -> String {
        "\((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int64 ?? -1)"
    }
}
