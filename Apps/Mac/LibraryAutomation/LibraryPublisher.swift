import CryptoKit
import Foundation

struct LibraryAsset {
    let source: URL
    let name: String
}

enum LibraryPublishError: Error, LocalizedError {
    case conflict, unsafePath, verification

    var errorDescription: String? {
        switch self {
        case .conflict: return "A different item already uses this library name."
        case .unsafePath: return "Check the library folder and file names."
        case .verification: return "The transferred files could not be verified."
        }
    }
}

enum LibraryPublisher {
    private static func failure(_ code: Int32 = errno) -> Error {
        if code == ELOOP || code == ENOTDIR { return LibraryPublishError.unsafePath }
        return POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    static func valid(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.hasSuffix(".") &&
        name == name.trimmingCharacters(in: .whitespacesAndNewlines) &&
        name.rangeOfCharacter(from: .controlCharacters) == nil &&
        !name.contains("/") && !name.contains("\\") && !name.contains(":")
    }

    private static func directory(_ parent: Int32, _ name: String, create: Bool) throws -> Int32 {
        if create && mkdirat(parent, name, 0o755) != 0 && errno != EEXIST { throw failure() }
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw failure() }
        return fd
    }

    private static func library(_ root: URL) throws -> Int32 {
        let fd = try directory(AT_FDCWD, root.path, create: false)
        // A disconnected share can leave its old mount point as an ordinary local directory.
        if root.pathComponents.dropFirst().first == "Volumes" {
            var fs = statfs()
            guard fstatfs(fd, &fs) == 0 else {
                let error = failure()
                close(fd)
                throw error
            }
            let mount = withUnsafeBytes(of: fs.f_mntonname) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            guard mount.hasPrefix("/Volumes/"), root.path == mount || root.path.hasPrefix(mount + "/") else {
                close(fd)
                throw POSIXError(.ENODEV)
            }
        }
        return fd
    }

    private static func read(_ parent: Int32, _ name: String, into output: FileHandle? = nil,
                             matching prefix: Int = 0) throws -> SHA256.Digest {
        let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw failure() }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw failure() }
        guard info.st_mode & S_IFMT == S_IFREG else { throw LibraryPublishError.unsafePath }
        var hash = SHA256()
        var count = 0, remaining = prefix
        while let bytes = try file.read(upToCount: 1024 * 1024), !bytes.isEmpty {
            try Task.checkCancellation()
            hash.update(data: bytes)
            count += bytes.count
            if let output {
                // Only resume a partial transfer after comparing every previously written byte.
                var start = 0
                while remaining > 0 && start < bytes.count {
                    guard let old = try output.read(upToCount: min(remaining, bytes.count - start)),
                          !old.isEmpty, bytes.dropFirst(start).starts(with: old) else {
                        throw LibraryPublishError.verification
                    }
                    remaining -= old.count
                    start += old.count
                }
                if start < bytes.count { try output.write(contentsOf: bytes.dropFirst(start)) }
            }
        }
        guard remaining == 0, count == info.st_size else { throw LibraryPublishError.verification }
        return hash.finalize()
    }

    // The last source check may run while another client is editing this directory.
    private struct Mark: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let seconds: Int
        let nanos: Int

        init(_ folder: Int32, _ name: String) throws {
            var info = stat()
            guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw failure() }
            guard info.st_mode & S_IFMT == S_IFREG else { throw LibraryPublishError.unsafePath }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            seconds = info.st_mtimespec.tv_sec
            nanos = info.st_mtimespec.tv_nsec
        }
    }

    private static func stage(_ asset: LibraryAsset, in folder: Int32) throws -> SHA256.Digest {
        let fd = openat(folder, asset.name, O_RDWR | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o644)
        guard fd >= 0 else { throw failure() }
        let out = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw failure() }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw LibraryPublishError.unsafePath }
        let expected = try read(AT_FDCWD, asset.source.path, into: out, matching: Int(info.st_size))
        guard fsync(fd) == 0 else { throw failure() }
        try out.close()
        return expected
    }

    // Some network shares do not implement RENAME_EXCL. Reserve only the last
    // component. A directory rename can replace an empty directory, never its contents.
    static func reserveAndRename(_ from: Int32, _ staged: String, _ to: Int32, _ name: String) throws {
        guard mkdirat(to, name, 0o755) == 0 else {
            if errno == EEXIST { throw LibraryPublishError.conflict }
            throw failure()
        }
        var reserved = stat()
        guard fstatat(to, name, &reserved, AT_SYMLINK_NOFOLLOW) == 0 else { throw failure() }
        guard reserved.st_mode & S_IFMT == S_IFDIR else { throw LibraryPublishError.conflict }
        do {
            try Task.checkCancellation()
            guard renameat(from, staged, to, name) == 0 else { throw failure() }
        } catch {
            var now = stat()
            if fstatat(to, name, &now, AT_SYMLINK_NOFOLLOW) == 0,
               now.st_ino == reserved.st_ino, now.st_dev == reserved.st_dev {
                unlinkat(to, name, AT_REMOVEDIR)
            }
            throw error
        }
    }

    private static func validate(_ files: [LibraryAsset], root: URL, folders: [String], id: String) throws {
        guard root.isFileURL, !folders.isEmpty, folders.allSatisfy(valid),
              !id.isEmpty, id.count <= 128, id.allSatisfy(\.isHexDigit),
              files.allSatisfy({ $0.source.isFileURL && valid($0.name) }),
              Set(files.map { $0.name.lowercased() }).count == files.count else {
            throw LibraryPublishError.unsafePath
        }
    }

    private static func walk(_ base: Int32, _ path: ArraySlice<String>, create: Bool) throws -> Int32 {
        var parent = fcntl(base, F_DUPFD_CLOEXEC, 0)
        guard parent >= 0 else { throw failure() }
        do {
            for component in path {
                let next = try directory(parent, component, create: create)
                close(parent)
                parent = next
            }
            return parent
        } catch {
            close(parent)
            throw error
        }
    }

    // An open directory descriptor survives a move. Reopen the configured path
    // just before publication or reuse, including the root selected by the user.
    private static func recheck(_ target: Int32, root: URL, path: ArraySlice<String>,
                                existing: [String: Mark] = [:], pending: [LibraryAsset] = []) throws {
        try Task.checkCancellation()
        let base = try library(root)
        defer { close(base) }
        do {
            let current = try walk(base, path, create: false)
            defer { close(current) }
            var pinned = stat(), now = stat()
            guard fstat(target, &pinned) == 0, fstat(current, &now) == 0 else { throw failure() }
            guard pinned.st_dev == now.st_dev, pinned.st_ino == now.st_ino else { throw LibraryPublishError.conflict }
            for (name, mark) in existing {
                guard try Mark(current, name) == mark else { throw LibraryPublishError.conflict }
            }
            for file in pending {
                var info = stat()
                if fstatat(current, file.name, &info, AT_SYMLINK_NOFOLLOW) == 0 { throw LibraryPublishError.conflict }
                guard errno == ENOENT else { throw failure() }
            }
        } catch POSIXError.ENOENT { throw LibraryPublishError.conflict }
    }

    private static func prepare(_ files: [LibraryAsset], in folder: Int32, downloads: Int32, staged: String,
                                beforeCommit: () throws -> Void) throws -> [SHA256.Digest] {
        let expected = try files.map { try stage($0, in: folder) }
        let marks = try files.map { try Mark(folder, $0.name) }
        for (file, digest) in zip(files, expected) {
            guard try read(folder, file.name) == digest else { throw LibraryPublishError.verification }
        }
        try beforeCommit()
        try Task.checkCancellation()
        var original = stat(), current = stat()
        guard fstat(folder, &original) == 0,
              fstatat(downloads, staged, &current, AT_SYMLINK_NOFOLLOW) == 0 else { throw failure() }
        guard original.st_dev == current.st_dev, original.st_ino == current.st_ino else {
            throw LibraryPublishError.unsafePath
        }
        // SMB can report its final write timestamp only after close and readback.
        // Prove changed entries again, and require a stable mark around that read.
        for i in files.indices {
            let file = files[i]
            let current = try Mark(folder, file.name)
            guard current != marks[i] else { continue }
            guard current.device == marks[i].device, current.inode == marks[i].inode,
                  try read(folder, file.name) == expected[i],
                  try Mark(folder, file.name) == current else { throw LibraryPublishError.verification }
        }
        return expected
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    static func fingerprint(_ url: URL) throws -> String {
        guard url.isFileURL else { throw LibraryPublishError.unsafePath }
        return try hex(read(AT_FDCWD, url.path))
    }

    // Match the exporter's fallback on volumes without an exclusive rename.
    // Never replace or remove a file unless it is still our own empty reservation.
    static func reserveCompanion(_ from: Int32, _ to: Int32, _ name: String) throws {
        let fd = openat(to, name, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard fd >= 0 else {
            if errno == EEXIST { throw LibraryPublishError.conflict }
            throw failure()
        }
        var reserved = stat()
        guard fstat(fd, &reserved) == 0 else {
            let error = failure()
            close(fd)
            throw error
        }
        func owned() throws -> Bool {
            var info = stat()
            guard fstatat(to, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw failure() }
            return info.st_mode & S_IFMT == S_IFREG && info.st_size == 0 &&
                info.st_dev == reserved.st_dev && info.st_ino == reserved.st_ino
        }
        let closed = close(fd) == 0
        guard try owned() else { throw LibraryPublishError.conflict }
        do {
            guard closed else { throw POSIXError(.EIO) }
            try Task.checkCancellation()
            guard renameat(from, name, to, name) == 0 else { throw failure() }
        } catch {
            if (try? owned()) == true { unlinkat(to, name, 0) }
            throw error
        }
    }

    /// Attach companions to a previously published video. A retry can find
    /// any number of these companions already present after a disconnect.
    static func supplement(_ files: [LibraryAsset], root: URL, folders: [String], id: String,
                           videoName: String, videoSHA256: String, beforeCommit: () throws -> Void) throws {
        try validate(files, root: root, folders: folders, id: id)
        guard valid(videoName), !files.contains(where: { $0.name.lowercased() == videoName.lowercased() }) else {
            throw LibraryPublishError.unsafePath
        }
        let base = try library(root)
        defer { close(base) }
        let target: Int32
        do { target = try walk(base, folders[...], create: false) }
        catch POSIXError.ENOENT { throw LibraryPublishError.conflict }
        defer { close(target) }

        var existing = [String: Mark]()
        do {
            existing[videoName] = try Mark(target, videoName)
            guard try hex(read(target, videoName)) == videoSHA256 else { throw LibraryPublishError.conflict }
        } catch POSIXError.ENOENT { throw LibraryPublishError.conflict }
        var pending = [LibraryAsset]()
        for file in files {
            do { existing[file.name] = try Mark(target, file.name) }
            catch POSIXError.ENOENT {
                pending.append(file)
                continue
            }
            guard try read(target, file.name) == read(AT_FDCWD, file.source.path) else {
                throw LibraryPublishError.conflict
            }
        }

        guard !pending.isEmpty else {
            try beforeCommit()
            try recheck(target, root: root, path: folders[...], existing: existing)
            return try Task.checkCancellation()
        }

        let downloads = try directory(base, ".downloads", create: true)
        defer { close(downloads) }
        let staged = ".odf-supplement-" + id
        let folder = try directory(downloads, staged, create: true)
        do {
            defer { close(folder) }
            _ = try prepare(pending, in: folder, downloads: downloads, staged: staged, beforeCommit: beforeCommit)
            try recheck(target, root: root, path: folders[...], existing: existing, pending: pending)
            for file in pending {
                guard try Mark(target, videoName) == existing[videoName] else { throw LibraryPublishError.conflict }
                try Task.checkCancellation()
                if renameatx_np(folder, file.name, target, file.name, UInt32(RENAME_EXCL)) != 0 {
                    switch errno {
                    case ENOTSUP, EINVAL: try reserveCompanion(folder, target, file.name)
                    case EEXIST: throw LibraryPublishError.conflict
                    default: throw failure()
                    }
                }
            }
        }
        unlinkat(downloads, staged, AT_REMOVEDIR)
    }

    static func publish(_ files: [LibraryAsset], root: URL, folders: [String], id: String,
                        videoDigest: ((String) -> Void)? = nil, beforeCommit: () throws -> Void) throws -> URL {
        try validate(files, root: root, folders: folders, id: id)
        guard let name = folders.last, !files.isEmpty else { throw LibraryPublishError.unsafePath }
        let destination = folders.reduce(root) { $0.appendingPathComponent($1, isDirectory: true) }
        let base = try library(root)
        defer { close(base) }
        let parent = try walk(base, folders.dropLast(), create: true)
        defer { close(parent) }

        // Reconcile the case where a share disconnected after committing the rename.
        var status = stat()
        if fstatat(parent, name, &status, AT_SYMLINK_NOFOLLOW) == 0 {
            guard status.st_mode & S_IFMT == S_IFDIR else { throw LibraryPublishError.conflict }
            let existing = try directory(parent, name, create: false)
            defer { close(existing) }
            var first: SHA256.Digest?
            var marks = [String: Mark]()
            for file in files {
                let expected = try read(AT_FDCWD, file.source.path)
                if first == nil { first = expected }
                do {
                    marks[file.name] = try Mark(existing, file.name)
                    guard try read(existing, file.name) == expected else { throw LibraryPublishError.conflict }
                } catch POSIXError.ENOENT { throw LibraryPublishError.conflict }
            }
            try beforeCommit()
            try recheck(existing, root: root, path: folders[...], existing: marks)
            try Task.checkCancellation()
            if let first { videoDigest?(hex(first)) }
            return destination
        }
        guard errno == ENOENT else { throw failure() }

        let downloads = try directory(base, ".downloads", create: true)
        defer { close(downloads) }
        let staged = ".odf-stage-" + id
        let digests: [SHA256.Digest]
        let folder = try directory(downloads, staged, create: true)
        do {
            defer { close(folder) }
            digests = try prepare(files, in: folder, downloads: downloads, staged: staged, beforeCommit: beforeCommit)
            let url = root.appendingPathComponent(".downloads").appendingPathComponent(staged)
            let names = try FileManager.default.contentsOfDirectory(atPath: url.path)
            guard Set(names) == Set(files.map(\.name)) else { throw LibraryPublishError.conflict }
        }

        try recheck(parent, root: root, path: folders.dropLast())
        // A slow directory lookup may have outlived the active settings.
        // Once renamed, always return the receipt for the committed files.
        try Task.checkCancellation()
        if renameatx_np(downloads, staged, parent, name, UInt32(RENAME_EXCL)) != 0 {
            switch errno {
            case ENOTSUP, EINVAL: try reserveAndRename(downloads, staged, parent, name)
            case EEXIST, ENOTEMPTY: throw LibraryPublishError.conflict
            default: throw failure()
            }
        }
        videoDigest?(hex(digests[0]))
        return destination
    }
}
