import Foundation
import CryptoKit

enum TransferError: Error {
    case unavailable, space, writing, download, html, resultChanged

    /// Temporary share errors can surface directly from POSIX, or wrapped by Foundation.
    /// A failed read is not evidence that a saved file was changed.
    static func receipt(_ error: Error) -> TransferError {
        if let transfer = error as? TransferError { return transfer }
        let issue = error as NSError
        if let underlying = issue.userInfo[NSUnderlyingErrorKey] as? NSError { return receipt(underlying) }
        if issue.domain == NSPOSIXErrorDomain {
            switch Int32(issue.code) {
            case ENOENT: return .resultChanged
            case ENOSPC, EDQUOT: return .space
            case ENOTCONN, ENETDOWN, ENETRESET, ENETUNREACH, EHOSTDOWN, EHOSTUNREACH,
                 ECONNABORTED, ECONNRESET, ECONNREFUSED, ETIMEDOUT, EPIPE, EIO, ENXIO, ENODEV,
                 ESTALE, EAGAIN, EINTR: return .unavailable
            default: return .writing
            }
        }
        switch error {
        case CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile: return .resultChanged
        case CocoaError.fileWriteOutOfSpace: return .space
        default: return .writing
        }
    }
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
    var waited: Bool { deadline != nil }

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
    func copy(_ source: URL, through temp: URL, fingerprint: String? = nil, publish: @Sendable (URL) -> URL?) async throws -> URL {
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
        if let fingerprint, Origin.hex(expected.1) != fingerprint { throw TransferError.resultChanged }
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

        init(_ url: URL) throws {
            let values = try FileManager.default.attributesOfItem(atPath: url.path)
            guard let size = values[.size] as? Int64, let date = values[.modificationDate] as? Date
            else { throw CocoaError(.fileReadUnknown) }
            (self.size, modified) = (size, date.timeIntervalSince1970)
        }

        func fits(_ current: Mark) -> Bool { current.size == size && abs(current.modified - modified) <= 2 }
    }

    let movie: URL
    let subtitles: [URL]
    let droppedDynamicMetadata: Bool?
    var delivered: [URL: URL] = [:]
    private var marks: [URL: Mark] = [:]
    private(set) var hashes: [URL: String] = [:]

    init(movie: URL, subtitles: [URL], droppedDynamicMetadata: Bool? = nil) async throws {
        (self.movie, self.subtitles, self.droppedDynamicMetadata) = (movie, subtitles, droppedDynamicMetadata)
        for file in [movie] + subtitles {
            marks[file] = try Mark(file)
            hashes[file] = try await Origin.fingerprint(file)
        }
    }

    /// Size and timestamp are only a quick filter. A sync may preserve both.
    func verify() async throws {
        for file in [movie] + subtitles {
            guard try await Origin.fingerprint(file) == hashes[file] else { throw TransferError.resultChanged }
            if let saved = delivered[file] {
                guard try await Origin.fingerprint(saved) == hashes[file] else { throw TransferError.resultChanged }
            }
        }
        if let saved = delivered[movie] {
            let known = subtitles.compactMap { delivered[$0]?.lastPathComponent }
            guard try Origin.hasOnlyKnownSubtitles(saved, known) else { throw TransferError.resultChanged }
        }
    }

    func fits(_ file: URL) -> Bool { (try? marks[file]?.fits(Mark(file))) == true }

    mutating func deliver(_ source: URL, as result: URL) {
        delivered[source] = result
        marks[result] = try? Mark(result)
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
        stage.delivered = stage.delivered.filter { _, result in
            // A share can be temporarily unreadable. Preserve the delivery path for
            // verify() to check by hash unless we can establish it is gone or replaced.
            do {
                let current = try Mark(result)
                return saved.marks[result]?.fits(current) ?? true
            } catch CocoaError.fileReadNoSuchFile { return false }
            catch { return true }
        }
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
    static func hex(_ hash: SHA256.Digest) -> String {
        hash.map { String(format: "%02x", $0) }.joined()
    }

    /// Read off the main actor, in cancellable chunks. Never accept a partial read as a movie's identity.
    static func fingerprint(_ file: URL) async throws -> String {
        let (count, hash) = try digest(file)
        guard try String(count) == size(file) else { throw CocoaError(.fileReadUnknown) }
        return hex(hash)
    }

    /// The input and requested transformation. The receipt below also checks what was saved.
    static func result(_ settings: String, source: String) -> String {
        "v3 \(source) \(settings)"
    }

    private struct Receipt: Codable {
        let recipe: String
        let movie: String
        let subtitles: [String: String]
        // Only a numbered result can stand in for its original requested name.
        // An explicit export to "Trip 2.mp4" must never satisfy "Trip.mp4".
        var requestedName: String?
    }

    static func finish(_ file: URL, subtitles: [URL], recipe: String, staged: StagedMovie? = nil,
                       requested: URL? = nil) async throws {
        let stem = file.deletingPathExtension().lastPathComponent
        if let staged, staged.subtitles.count != subtitles.count { throw TransferError.resultChanged }
        var hashes = [String: String]()
        for (index, subtitle) in subtitles.enumerated() {
            let suffix = String(subtitle.lastPathComponent.dropFirst(stem.count))
            if let staged, let hash = staged.hashes[staged.subtitles[index]] { hashes[suffix] = hash }
            else { hashes[suffix] = try await fingerprint(subtitle) }
        }
        let movie: String
        if let staged, let hash = staged.hashes[staged.movie] { movie = hash }
        else { movie = try await fingerprint(file) }
        // Another writer can claim a subtitle after the movie has taken its name.
        // Keep both files, but don't certify a group a player could load incorrectly.
        guard hashes.count == subtitles.count, try hasOnlyKnownSubtitles(file, subtitles.map(\.lastPathComponent))
        else { throw TransferError.resultChanged }
        let requestedName = requested?.lastPathComponent
        let receipt = Receipt(recipe: recipe, movie: movie, subtitles: hashes,
                              requestedName: requestedName != file.lastPathComponent ? requestedName : nil)
        try write(String(decoding: try JSONEncoder().encode(receipt), as: UTF8.self), to: file)
    }

    // Match the player's track boundaries and respect a longer movie name in
    // the same folder, as in OutputFiles.publishGroup.
    private static let videos = Set("mkv mp4 m4v mov webm avi ts m2ts mts flv wmv mpg mpeg 3gp rm rmvb mxf dv av1 obu vvc h266 cavs dnxhd dnxhr".components(separatedBy: " "))
    private static let tracks: Set<String> = ["ass", "ssa", "srt", "vtt", "mks"]
    private static let languages = Set(Locale.LanguageCode.isoLanguageCodes.map(\.identifier)).union(["zh-hans", "zh-hant"])

    private static func reservedStems(for file: URL, in names: [String], excluding known: [String] = [])
        -> (taken: Set<String>, owners: Set<String>) {
        let stem = file.deletingPathExtension().lastPathComponent.lowercased()
        let folder = file.deletingLastPathComponent()
        func regular(_ name: String) -> Bool {
            var st = stat()
            return stat(folder.appendingPathComponent(name).path, &st) == 0 && st.st_mode & S_IFMT == S_IFREG
        }
        var owners = Set<String>(), taken = Set<String>(), subtitles = [String]()
        for name in names where !name.hasPrefix(".") && !known.contains(name) {
            let lower = name.lowercased() as NSString
            guard lower.hasPrefix(stem) else { continue }
            if videos.contains(lower.pathExtension), lower as String != file.lastPathComponent.lowercased(),
               regular(name) { owners.insert(lower.deletingPathExtension) }
            guard tracks.contains(lower.pathExtension) else { continue }
            // CaptionOutputName binds generated SRT files to the complete media name.
            let base = (name as NSString).deletingPathExtension
            if lower.pathExtension == "srt", let ai = base.range(of: ".ai.", options: [.backwards, .caseInsensitive]) {
                let owner = String(base[..<ai.lowerBound])
                let ext = (owner as NSString).pathExtension.lowercased()
                let tags = base[ai.upperBound...].lowercased().components(separatedBy: ".")
                if videos.contains(ext), tags.count <= 2, tags.allSatisfy(languages.contains) {
                    if ext == file.pathExtension.lowercased() {
                        taken.insert((owner as NSString).deletingPathExtension.lowercased())
                    }
                    continue
                }
            }
            subtitles.append(lower.deletingPathExtension)
        }
        for subtitle in subtitles {
            var base = subtitle[...]
            while base.count >= stem.count {
                taken.insert(String(base))
                guard !owners.contains(String(base)), let cut = base.lastIndex(where: { ".-_ ([（【".contains($0) }) else { break }
                base = base[..<cut]
            }
        }
        return (taken, owners)
    }

    private static func shadowed(_ name: String, stem: String, owners: Set<String>) -> Bool {
        var base = (name.lowercased() as NSString).deletingPathExtension[...]
        while base.count > stem.count {
            if owners.contains(String(base)) { return true }
            guard let cut = base.lastIndex(where: { ".-_ ([（【".contains($0) }) else { break }
            base = base[..<cut]
        }
        return owners.contains(stem)
    }

    static func hasOnlyKnownSubtitles(_ file: URL, _ known: [String]) throws -> Bool {
        let names = try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path)
        guard known.allSatisfy(names.contains) else { return false }
        let stem = file.deletingPathExtension().lastPathComponent.lowercased()
        let (taken, owners) = reservedStems(for: file, in: names, excluding: known)
        return !taken.contains(stem) && !known.contains { shadowed($0, stem: stem, owners: owners) }
    }

    enum Match { case intact, changed, other }

    static func check(_ file: URL, recipe: String, requestedName: String? = nil,
                      requiringShadowAt target: URL? = nil, owners: Set<String> = []) async throws -> Match {
        do {
            guard let record = try read(file),
                  let receipt = try? JSONDecoder().decode(Receipt.self, from: Data(record.utf8)),
                  receipt.recipe == recipe,
                  requestedName == nil || receipt.requestedName == requestedName else { return .other }
            if let target {
                let stem = target.deletingPathExtension().lastPathComponent.lowercased()
                guard receipt.subtitles.keys.contains(where: { shadowed(stem + $0, stem: stem, owners: owners) })
                else { return .other }
            }
            guard try await fingerprint(file) == receipt.movie else { return .changed }
            let base = file.deletingPathExtension()
            guard try hasOnlyKnownSubtitles(file, receipt.subtitles.keys.map { base.lastPathComponent + $0 }) else { return .changed }
            for (suffix, hash) in receipt.subtitles {
                guard suffix.hasPrefix("."), !suffix.contains("/"), !suffix.contains("\0"),
                      suffix.hasSuffix(".ass") || suffix.hasSuffix(".mks") else { return .changed }
                let subtitle = base.deletingLastPathComponent().appendingPathComponent(base.lastPathComponent + suffix)
                guard try await fingerprint(subtitle) == hash else { return .changed }
            }
        } catch is CancellationError { throw CancellationError() }
        catch {
            let failure = TransferError.receipt(error)
            if failure == .resultChanged { return .changed }
            throw failure
        }
        return .intact
    }

    /// A subtitle can keep the requested path empty after a successful export.
    /// Require a receipt binding a numbered sibling to that exact request.
    static func numberedTarget(for target: URL, recipe: String?) async throws -> (file: URL, verified: Bool)? {
        let folder = target.deletingLastPathComponent()
        let stem = target.deletingPathExtension().lastPathComponent
        let prefix = stem + " "
        let suffix = "." + target.pathExtension
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        let (taken, owners) = reservedStems(for: target, in: names)
        let reserved = taken.contains(stem.lowercased())
        guard reserved || owners.contains(stem.lowercased()) ||
              owners.contains(where: { $0.hasPrefix(stem.lowercased() + ".") }) else { return nil }
        let candidates = names.compactMap { name -> Int? in
            // Verify using the requested spelling below. On a case-sensitive
            // volume lstat must still find that exact path.
            guard name.lowercased().hasPrefix(prefix.lowercased()), name.lowercased().hasSuffix(suffix.lowercased()) else { return nil }
            let digits = name.dropFirst(prefix.count).dropLast(suffix.count)
            guard let n = Int(digits), n > 1, digits == String(n) else { return nil }
            return n
        }
        for n in candidates.sorted(by: >) {
            guard let recipe else { break }
            try Task.checkCancellation()
            let file = folder.appendingPathComponent(prefix + String(n) + suffix)
            var st = stat()
            guard lstat(file.path, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { continue }
            switch try await check(file, recipe: recipe, requestedName: target.lastPathComponent,
                                   requiringShadowAt: reserved ? nil : target, owners: owners) {
            case .other: continue
            case .changed: throw TransferError.resultChanged
            case .intact: return (file, true)
            }
        }
        guard reserved else { return nil }
        // Check the first free name for a paused export before rendering.
        // Publication still chooses its name exclusively against the live directory.
        for n in 2...Int.max {
            if taken.contains(prefix.lowercased() + String(n)) { continue }
            let file = folder.appendingPathComponent(prefix + String(n) + suffix)
            var st = stat()
            if lstat(file.path, &st) == 0 { continue }
            guard errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            return (file, false)
        }
        throw TransferError.writing
    }

    static func movie(_ base: String, rate: Int, slow: Int, start: Double, duration: Double, cleanup: Int, animation: Bool = false,
                      sharpness: Int = 0, bitrate: Int = 0) -> String {
        let base = base + (sharpness > 0 ? " sharpen\(sharpness)" : "") + (bitrate > 0 ? " bitrate\(bitrate)" : "")
        if (rate == 0 || rate == 2) && slow == 1 && start == 0 && duration == 0 && cleanup == 0 && !animation { return base }
        return base + " \(rate) \(slow) \(start) \(duration) \(cleanup)" + (animation ? " animation" : "")
    }

    static let key = "app.openduckframe.origin"

    static func record(_ file: URL) -> URL {
        file.deletingLastPathComponent().appendingPathComponent(".\(file.lastPathComponent).odf-origin")
    }

    /// fileExists also returns false if the share disconnects during its lookup.
    static func existing(_ file: URL) throws -> stat? {
        var details = stat()
        if stat(file.path, &details) == 0 { return details }
        if errno == ENOENT { return nil }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    static func read(_ file: URL) throws -> String? {
        let count = getxattr(file.path, key, nil, 0, 0, 0)
        if count > 0 {
            var bytes = [UInt8](repeating: 0, count: count)
            let length = getxattr(file.path, key, &bytes, count, 0, 0)
            guard length >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            guard length == count else { throw TransferError.resultChanged }
            return String(decoding: bytes, as: UTF8.self)
        }
        let reason = count < 0 ? errno : 0
        // Some servers allow normal files but deny extended attributes altogether.
        let denied = reason == EACCES || reason == EPERM
        if count < 0, !denied, ![ENOATTR, ENOTSUP, ENOSYS, EINVAL].contains(reason) {
            throw POSIXError(POSIXErrorCode(rawValue: reason) ?? .EIO)
        }
        // The record outlives a movie that was moved or replaced by hand, so it also names the size.
        let saved: [Substring]
        do { saved = try String(contentsOf: record(file), encoding: .utf8).split(separator: "\n") }
        catch CocoaError.fileReadNoSuchFile {
            if denied { throw TransferError.writing }
            return nil
        }
        catch CocoaError.fileReadInapplicableStringEncoding { return nil }
        guard saved.count == 2, try saved[0].hasPrefix("{") || saved[1] == size(file) else { return nil }
        return String(saved[0])
    }

    static func write(_ origin: String, to file: URL) throws {
        do {
            let status = Data(origin.utf8).withUnsafeBytes { setxattr(file.path, key, $0.baseAddress, $0.count, 0, 0) }
            if status != 0 {
                let cause = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                if TransferError.receipt(cause) == .unavailable { throw TransferError.unavailable }
                try "\(origin)\n\(size(file))".write(to: record(file), atomically: true, encoding: .utf8)
            }
            // A stale, read-only extended attribute can mask a newly written fallback file.
            guard try read(file) == origin else { throw TransferError.writing }
        } catch { throw TransferError.receipt(error) }
    }

    private static func size(_ file: URL) throws -> String {
        guard let count = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64
        else { throw CocoaError(.fileReadUnknown) }
        return String(count)
    }
}
