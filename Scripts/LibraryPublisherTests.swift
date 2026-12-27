import Foundation

@main
enum LibraryPublisherTests {
    enum Failure: Error { case unexpectedSuccess, paused, mismatch }

    static func rejects(_ expected: LibraryPublishError, _ body: () throws -> Void) throws {
        do {
            try body()
            throw Failure.unexpectedSuccess
        } catch let error as LibraryPublishError where error == expected {}
    }

    static func cancelled(_ operation: @escaping @Sendable () throws -> Void) async throws {
        do {
            try await Task.detached {
                withUnsafeCurrentTask { $0?.cancel() }
                try operation()
            }.value
            throw Failure.unexpectedSuccess
        } catch is CancellationError {}
    }

    static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }

        let source = root.appendingPathComponent("input.mp4")
        let subtitle = root.appendingPathComponent("input.en.srt")
        var movie = Data(repeating: 0x12, count: 1_048_576)
        movie += Data(repeating: 0x34, count: 1_048_576)
        movie += Data(repeating: 0x56, count: 210_000)
        try movie.write(to: source)
        try Data("test".utf8).write(to: subtitle)
        let files = [
            LibraryAsset(source: source, name: "Sample.mp4"),
            LibraryAsset(source: subtitle, name: "Sample.en.srt")
        ]
        let stage = root.appendingPathComponent(".downloads/.odf-stage-abcd")
        let destination = root.appendingPathComponent("Movies/Sample")
        let target = destination.appendingPathComponent(files[0].name)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        try movie.prefix(1_070_000).write(to: stage.appendingPathComponent(files[0].name))
        let sha = try LibraryPublisher.fingerprint(source)
        guard sha == "999e7d084102df2b6074f57ed7680f86f8ab026811862ac57ac75c3971c81005" else { throw Failure.mismatch }
        var digests = [String]()
        func publish(_ name: String = "Sample", id: String = "abcd", check: () throws -> Void = {}) throws {
            let url = try LibraryPublisher.publish(files, root: root, folders: ["Movies", name], id: id,
                                                   videoDigest: { digests.append($0) }, beforeCommit: check)
            guard url.path == root.appendingPathComponent("Movies/" + name).path else { throw Failure.mismatch }
        }

        do {
            try publish {
                guard !fm.fileExists(atPath: target.path) else { throw Failure.mismatch }
                throw Failure.paused
            }
            throw Failure.unexpectedSuccess
        } catch Failure.paused {}
        guard !fm.fileExists(atPath: destination.path) else { throw Failure.mismatch }
        try publish()
        try publish()
        guard try Data(contentsOf: target) == movie,
              try Data(contentsOf: destination.appendingPathComponent(files[1].name)) == Data(contentsOf: subtitle),
              !fm.fileExists(atPath: stage.path) else { throw Failure.mismatch }
        guard digests == [sha, sha] else { throw Failure.mismatch }
        let late = LibraryAsset(source: subtitle, name: "Sample.zh.srt")
        try rejects(.conflict) {
            _ = try LibraryPublisher.publish(files + [late], root: root, folders: ["Movies", "Sample"], id: "f01") {}
        }
        try supplements(root: root, destination: destination, target: target, sha: sha, late: late, files: files)
        try Data("edit".utf8).write(to: destination.appendingPathComponent(files[1].name))
        try rejects(.conflict) { try publish() }

        // Another writer claims even an empty directory after the long copy.
        try rejects(.conflict) {
            try publish("Other", id: "abcd2") {
                try fm.createDirectory(at: root.appendingPathComponent("Movies/Other"), withIntermediateDirectories: false)
            }
        }
        try rejects(.conflict) { try publish("Other", id: "abcd2") }
        try rejects(.unsafePath) { try publish("../escape") }
        try rejects(.unsafePath) { try publish("Sample", id: "../bad") }
        try rejects(.unsafePath) {
            _ = try LibraryPublisher.publish(files + [files[0]], root: root, folders: ["Bad"], id: "1") {}
        }
        let outside = root.appendingPathComponent("Outside")
        try fm.createDirectory(at: outside, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: root.appendingPathComponent("TV"), withDestinationURL: outside)
        try rejects(.unsafePath) {
            _ = try LibraryPublisher.publish(files, root: root, folders: ["TV", "Episode"], id: "1") {}
        }
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        let partial = stage.appendingPathComponent(files[0].name)
        try Data([0xff]).write(to: partial)
        try rejects(.verification) { try publish("Damaged") }
        try fm.removeItem(at: partial)
        try fm.createSymbolicLink(at: partial, withDestinationURL: source)
        try rejects(.unsafePath) { try publish("Linked") }
        guard try Data(contentsOf: source) == movie else { throw Failure.mismatch }

        try rejects(.verification) {
            try publish("Changed", id: "bad") {
                let changed = root.appendingPathComponent(".downloads/.odf-stage-bad/Sample.mp4")
                try Data("rewritten".utf8).write(to: changed)
            }
        }
        let fd = open(root.path, O_RDONLY | O_DIRECTORY)
        guard fd >= 0 else { throw Failure.mismatch }
        defer { close(fd) }
        // Cancellation immediately before a fallback rename must preserve
        // the source and leave no reservation in the destination.
        let to = open(destination.path, O_RDONLY | O_DIRECTORY)
        guard to >= 0 else { throw Failure.mismatch }
        defer { close(to) }
        try await cancelled { try LibraryPublisher.reserveAndRename(fd, "Outside", fd, "Reserved") }
        try await cancelled { try LibraryPublisher.reserveCompanion(fd, to, "input.mp4") }
        guard fm.fileExists(atPath: outside.path), !fm.fileExists(atPath: root.appendingPathComponent("Reserved").path),
              !fm.fileExists(atPath: destination.appendingPathComponent("input.mp4").path),
              try Data(contentsOf: source) == movie else { throw Failure.mismatch }
        try LibraryPublisher.reserveAndRename(fd, "Outside", fd, "Reserved")
        try rejects(.conflict) { try LibraryPublisher.reserveAndRename(fd, "Movies", fd, "Reserved") }
        do {
            try LibraryPublisher.reserveAndRename(fd, "Absent", fd, "MustVanish")
            throw Failure.unexpectedSuccess
        } catch POSIXError.ENOENT {}
        guard !fm.fileExists(atPath: root.appendingPathComponent("MustVanish").path) else { throw Failure.mismatch }
        guard digests == [sha, sha] else { throw Failure.mismatch }
        try relocation(root: root.appendingPathComponent("Relocation"), files: files)
        print("Library publication checks passed")
    }

    static func relocation(root: URL, files: [LibraryAsset]) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        let season = root.appendingPathComponent("TV/剧/Season 01")
        let archive = root.appendingPathComponent("Archive")
        let episode = season.appendingPathComponent("Episode")
        let folders = ["TV", "剧", "Season 01", "Episode"]
        var calls = 0
        func send(check: () throws -> Void = {}) throws {
            _ = try LibraryPublisher.publish(files, root: root, folders: folders, id: "dad",
                                            videoDigest: { _ in calls += 1 }, beforeCommit: check)
        }
        try rejects(.conflict) {
            try send {
                try fm.moveItem(at: season, to: archive)
                try fm.createDirectory(at: season, withIntermediateDirectories: false)
            }
        }
        guard calls == 0, !fm.fileExists(atPath: episode.path),
              !fm.fileExists(atPath: archive.appendingPathComponent("Episode").path) else { throw Failure.mismatch }
        try send()
        let archived = archive.appendingPathComponent("Episode")
        try rejects(.conflict) {
            try send {
                try fm.moveItem(at: episode, to: archived)
                try fm.createDirectory(at: episode, withIntermediateDirectories: false)
            }
        }
        guard try fm.contentsOfDirectory(atPath: episode.path).isEmpty else { throw Failure.mismatch }
        try fm.removeItem(at: episode)
        try fm.moveItem(at: archived, to: episode)
        for file in files.reversed() {
            let item = episode.appendingPathComponent(file.name)
            let replacement = Data("replacement".utf8)
            try rejects(.conflict) { try send { try replacement.write(to: item, options: .atomic) } }
            guard try Data(contentsOf: item) == replacement else { throw Failure.mismatch }
            try Data(contentsOf: file.source).write(to: item, options: .atomic)
        }
        guard calls == 1 else { throw Failure.mismatch }
    }

    static func supplements(root: URL, destination: URL, target: URL, sha: String,
                            late: LibraryAsset, files: [LibraryAsset]) throws {
        let fm = FileManager.default
        let audio = LibraryAsset(source: root.appendingPathComponent("sound.mka"), name: "Sample.ja.mka")
        let second = destination.appendingPathComponent(audio.name)
        let first = destination.appendingPathComponent(late.name)
        try Data("audio".utf8).write(to: audio.source)
        func add(_ assets: [LibraryAsset], digest: String? = nil, check: () throws -> Void = {}) throws {
            try LibraryPublisher.supplement(assets, root: root, folders: ["Movies", "Sample"], id: "f01",
                                            videoName: "Sample.mp4", videoSHA256: digest ?? sha, beforeCommit: check)
        }
        try rejects(.conflict) { try add([late], digest: String(repeating: "0", count: 64)) }
        try rejects(.unsafePath) { try add([files[0]]) }
        try rejects(.unsafePath) { try add([late, late]) }
        try fm.createSymbolicLink(at: first, withDestinationURL: late.source)
        try rejects(.unsafePath) { try add([late]) }
        try fm.removeItem(at: first)
        try Data("existing".utf8).write(to: second)
        try rejects(.conflict) { try add([late, audio]) }
        guard !fm.fileExists(atPath: first.path), try Data(contentsOf: second) == Data("existing".utf8) else {
            throw Failure.mismatch
        }
        try fm.removeItem(at: second)
        try rejects(.conflict) {
            try add([late, audio]) { try Data("racing".utf8).write(to: second) }
        }
        guard !fm.fileExists(atPath: first.path), try Data(contentsOf: second) == Data("racing".utf8) else {
            throw Failure.mismatch
        }
        try fm.removeItem(at: second)
        let original = try Data(contentsOf: target)
        try rejects(.conflict) {
            try add([late, audio]) { try Data("replacement".utf8).write(to: target, options: .atomic) }
        }
        guard !fm.fileExists(atPath: first.path), !fm.fileExists(atPath: second.path) else { throw Failure.mismatch }
        try fm.removeItem(at: target)
        try rejects(.conflict) { try add([late]) }
        try fm.createSymbolicLink(at: target, withDestinationURL: files[0].source)
        try rejects(.unsafePath) { try add([late]) }
        try fm.removeItem(at: target)
        try original.write(to: target)
        try add([files[1], late, audio])
        let marks = try [target, first, second].map { try fm.attributesOfItem(atPath: $0.path)[.systemFileNumber] as? UInt64 }
        try add([late, audio])
        try add([])
        guard try [target, first, second].map({ try fm.attributesOfItem(atPath: $0.path)[.systemFileNumber] as? UInt64 }) == marks,
              try Data(contentsOf: first) == Data(contentsOf: late.source),
              try Data(contentsOf: second) == Data(contentsOf: audio.source),
              try Data(contentsOf: target) == original,
              !fm.fileExists(atPath: root.appendingPathComponent(".downloads/.odf-supplement-f01").path) else {
            throw Failure.mismatch
        }

        // Exercise the SMB fallback even when the local test volume supports RENAME_EXCL.
        let from = open(root.path, O_RDONLY | O_DIRECTORY)
        let to = open(destination.path, O_RDONLY | O_DIRECTORY)
        guard from >= 0, to >= 0 else { throw Failure.mismatch }
        defer { close(from); close(to) }
        try LibraryPublisher.reserveCompanion(from, to, "sound.mka")
        try rejects(.conflict) { try LibraryPublisher.reserveCompanion(from, to, "sound.mka") }
        do {
            try LibraryPublisher.reserveCompanion(from, to, "missing.srt")
            throw Failure.unexpectedSuccess
        } catch POSIXError.ENOENT {}
        guard !fm.fileExists(atPath: destination.appendingPathComponent("missing.srt").path),
              try Data(contentsOf: destination.appendingPathComponent("sound.mka")) == Data("audio".utf8) else {
            throw Failure.mismatch
        }
    }
}
