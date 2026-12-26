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

    private static func valid(_ name: String) -> Bool {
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
        if renameat(from, staged, to, name) != 0 {
            let error = failure()
            var now = stat()
            if fstatat(to, name, &now, AT_SYMLINK_NOFOLLOW) == 0,
               now.st_ino == reserved.st_ino, now.st_dev == reserved.st_dev {
                unlinkat(to, name, AT_REMOVEDIR)
            }
            throw error
        }
    }

    static func publish(_ files: [LibraryAsset], root: URL, folders: [String], id: String,
                        beforeCommit: () throws -> Void) throws -> URL {
        guard root.isFileURL, let name = folders.last, folders.allSatisfy(valid),
              !id.isEmpty, id.count <= 128, id.allSatisfy(\.isHexDigit),
              !files.isEmpty, files.allSatisfy({ $0.source.isFileURL && valid($0.name) }),
              Set(files.map { $0.name.lowercased() }).count == files.count else {
            throw LibraryPublishError.unsafePath
        }
        let destination = folders.reduce(root) { $0.appendingPathComponent($1, isDirectory: true) }
        let base = try library(root)
        defer { close(base) }
        var parent = base
        defer { if parent != base { close(parent) } }
        for component in folders.dropLast() {
            let next = try directory(parent, component, create: true)
            if parent != base { close(parent) }
            parent = next
        }

        // Reconcile the case where a share disconnected after committing the rename.
        var status = stat()
        if fstatat(parent, name, &status, AT_SYMLINK_NOFOLLOW) == 0 {
            guard status.st_mode & S_IFMT == S_IFDIR else { throw LibraryPublishError.conflict }
            let existing = try directory(parent, name, create: false)
            defer { close(existing) }
            for file in files {
                let expected = try read(AT_FDCWD, file.source.path)
                do {
                    guard try read(existing, file.name) == expected else { throw LibraryPublishError.conflict }
                } catch POSIXError.ENOENT { throw LibraryPublishError.conflict }
            }
            try beforeCommit()
            return destination
        }
        guard errno == ENOENT else { throw failure() }

        let downloads = try directory(base, ".downloads", create: true)
        defer { close(downloads) }
        let staged = ".odf-stage-" + id
        let folder = try directory(downloads, staged, create: true)
        do {
            defer { close(folder) }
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
            let url = root.appendingPathComponent(".downloads").appendingPathComponent(staged)
            let names = try FileManager.default.contentsOfDirectory(atPath: url.path)
            guard Set(names) == Set(files.map(\.name)) else { throw LibraryPublishError.conflict }
        }

        if renameatx_np(downloads, staged, parent, name, UInt32(RENAME_EXCL)) != 0 {
            switch errno {
            case ENOTSUP, EINVAL: try reserveAndRename(downloads, staged, parent, name)
            case EEXIST, ENOTEMPTY: throw LibraryPublishError.conflict
            default: throw failure()
            }
        }
        return destination
    }
}
