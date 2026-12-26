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

    static func main() throws {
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
        func publish(_ name: String = "Sample", id: String = "abcd", check: () throws -> Void = {}) throws {
            let url = try LibraryPublisher.publish(files, root: root, folders: ["Movies", name], id: id,
                                                   beforeCommit: check)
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
        try LibraryPublisher.reserveAndRename(fd, "Outside", fd, "Reserved")
        try rejects(.conflict) { try LibraryPublisher.reserveAndRename(fd, "Movies", fd, "Reserved") }
        do {
            try LibraryPublisher.reserveAndRename(fd, "Absent", fd, "MustVanish")
            throw Failure.unexpectedSuccess
        } catch POSIXError.ENOENT {}
        guard !fm.fileExists(atPath: root.appendingPathComponent("MustVanish").path) else { throw Failure.mismatch }
        print("Library publication checks passed")
    }
}
