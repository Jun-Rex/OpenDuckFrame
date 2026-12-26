import Foundation

@main
struct LibraryIntakeTests {
    static func main() {
        do { try run() }
        catch {
            print("Library intake failed: \(error)")
            exit(1)
        }
    }

    private static func run() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let inbox = root.appendingPathComponent("Incoming")
        defer { try? manager.removeItem(at: root) }

        func put(_ name: String, _ body: String = "sample") throws {
            let url = inbox.appendingPathComponent(name)
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(body.utf8).write(to: url, options: .atomic)
        }
        func link(_ name: String, to target: URL) throws {
            try manager.createSymbolicLink(at: inbox.appendingPathComponent(name), withDestinationURL: target)
        }

        try put("Empty.mp4", "")
        for name in ["Browser.download/partial.mov", "Zero.mp4", "Partial.mp4.aria2", "Partial.mp4",
                     "Zero.srt", "Growing.mp4", "Growing.en.srt.part", "Torrent.mkv.!qB", "yt.f137.mp4",
                     "Web.tmp.mp4", ".hidden/secret.mp4", "@Recycle/deleted.mkv", "piece.mov.crdownload"] {
            try put(name)
        }
        try put("Zero.srt", "")
        try put("../outside/private.mov")
        try link("cycle", to: inbox)
        try link("external", to: root.appendingPathComponent("outside"))
        try link("other.mov", to: root.appendingPathComponent("outside/private.mov"))
        let ignored = try LibraryIntake.scan(inbox)
        precondition(ignored.isEmpty, "\(ignored)")
        do {
            _ = try LibraryIntake.scan(inbox.appendingPathComponent("external"))
            preconditionFailure("symlink inbox accepted")
        } catch is CocoaError {}
        do {
            _ = try LibraryIntake.scan(inbox.appendingPathComponent("missing"))
            preconditionFailure("unavailable inbox accepted")
        } catch {}

        let movie = "Film.Part.2.2024.1080p.BluRay"
        let files = ["\(movie).zh-Hans.forced.srt", "\(movie).eng.mka", "\(movie).idx", "\(movie).sub",
                     "\(movie.lowercased()).ass"]
        try put("Film.mkv")
        try put(movie + ".MOV")
        try put("Film.srt")
        try put("Films.srt")
        try put("Film2.en.mka")
        for name in files { try put(name) }
        let first = try LibraryIntake.scan(inbox)
        precondition(first.count == 2)
        let item = first.first { $0.video.pathExtension == "MOV" }!
        precondition(item.sidecars.map(\.lastPathComponent) == files.sorted())
        precondition(first.first { $0.video.pathExtension == "mkv" }!.sidecars.map(\.lastPathComponent) == ["Film.srt"])
        precondition(item.folders == ["Movies", "Film Part 2 (2024)"], "\(item)")
        let stable = try LibraryIntake.current(item)
        precondition(stable)
        try put(files[0], "changed")
        let stale = try LibraryIntake.current(item)
        precondition(!stale)
        let next = try LibraryIntake.scan(inbox).first { $0.title == item.title }!
        try put(movie + ".fr.vtt")
        let late = try LibraryIntake.current(next)
        precondition(!late)
        let updated = try LibraryIntake.scan(inbox).first { $0.title == item.title }!
        let original = try manager.attributesOfItem(atPath: updated.video.path)[.modificationDate] as! Date
        try put(movie + ".MOV", "foobar")
        try manager.setAttributes([.modificationDate: original], ofItemAtPath: updated.video.path)
        let replaced = try LibraryIntake.current(updated)
        precondition(!replaced)
        try put(movie + ".MOV.aria2")
        let held = try LibraryIntake.scan(inbox)
        precondition(!held.contains { $0.title == item.title })

        let cases = [
            "TV/The Show/Season 02/S02E03.mkv": ["TV", "The Show", "Season 02", "The Show S02E03"],
            "TV/The Show/Season 02/04.mp4": ["TV", "The Show", "Season 02", "The Show S02E04"],
            "Another.Show.1x07.1080p.WEB-DL.mkv": ["TV", "Another Show", "Season 01", "Another Show S01E07"],
            "TV/节目/第二季/第十二集.mkv": ["TV", "节目", "Season 02", "节目 S02E12"],
            "节目第1季第108集.m4v": ["TV", "节目", "Season 01", "节目 S01E108"],
            "Daily.Season.4.Episode.7.mp4": ["TV", "Daily", "Season 04", "Daily S04E07"],
            "Daily.EP05.mp4": ["TV", "Daily", "Season 01", "Daily S01E05"],
            "Sports.F1.mp4": ["Movies", "Sports F1"],
            "Concert.WeBm": ["Movies", "Concert"],
            "日常.S01E08.2160p.mkv": ["TV", "日常", "Season 01", "日常 S01E08"],
            "1917.2019.1080p.WEB-DL.mkv": ["Movies", "1917 (2019)"],
            "👋?Hi|Bob (2020).mp4": ["Movies", "👋 Hi Bob (2020)"],
            "Wide.1920x1080.mkv": ["Movies", "Wide 1920x1080"]
        ]
        for name in cases.keys { try put(name) }
        try put("TV/Show/Unknown.mp4")
        try put("Daily.S01E03-E04.mp4")
        try put("Old.AVI")
        try put("Stream.ts")
        try put("Raw.obu")
        try put("Notes.txt")
        try put("Duplicate.mp4")
        try put("Duplicate.mkv")
        try put("Duplicate.en.srt")
        let final = try LibraryIntake.scan(inbox)
        for (name, expected) in cases {
            let result = final.first { $0.video.path.hasSuffix("/" + name) }!
            precondition(result.folders == expected && result.title == expected.last && result.issue == nil,
                         "\(name) -> \(result.folders)")
        }
        precondition(final.filter { $0.issue == "ambiguous_episode" }.count == 2)
        precondition(final.filter { $0.issue == "ambiguous_sidecar" }.count == 2)
        let unsupported = final.filter { $0.issue == "unsupported_format" }
        precondition(unsupported.map(\.video.lastPathComponent) == ["Old.AVI", "Raw.obu", "Stream.ts"])
        precondition(!final.contains { $0.title == "Notes" })
        let duplicate = final.first { $0.video.lastPathComponent == "Duplicate.mp4" }!
        try manager.moveItem(at: inbox.appendingPathComponent("Duplicate.mkv"), to: root.appendingPathComponent("Other.mkv"))
        let resolved = try LibraryIntake.scan(inbox).first { $0.video.path == duplicate.video.path }!
        precondition(resolved.issue == nil && resolved.stamp != duplicate.stamp)
        let nested = final.first { $0.title == "The Show S02E03" }!
        try manager.moveItem(at: inbox.appendingPathComponent("TV"), to: root.appendingPathComponent("Old"))
        let gone = try LibraryIntake.current(nested)
        precondition(!gone)
        // Root can read even mode-000 files. Exercise these permissions as a normal user.
        if geteuid() != 0 {
            try put("Restricted/Hidden.mp4")
            try put("Blocked.mkv")
            try put("Subtitles.mp4")
            try put("Subtitles.srt")
            try put("Allowed/Ready.mp4")
            let source = try LibraryIntake.scan(inbox).first { $0.title == "Subtitles" }!
            let protected = ["Restricted", "Blocked.mkv", "Subtitles.srt"].map { inbox.appendingPathComponent($0) }
            func permissions(_ mode: Int) throws {
                for entry in protected { try manager.setAttributes([.posixPermissions: mode], ofItemAtPath: entry.path) }
            }
            defer { try? permissions(0o700) }
            try permissions(0)
            let partial = try LibraryIntake.scan(inbox)
            precondition(partial.contains { $0.title == "Ready" && $0.issue == nil })
            precondition(!partial.contains { $0.title == "Hidden" })
            let held = partial.filter { $0.issue == "unreadable" }
            precondition(held.map(\.video.lastPathComponent) == ["Blocked.mkv", "Restricted", "Subtitles.mp4"])
            let current = try LibraryIntake.current(source)
            precondition(!current)
            do {
                _ = try LibraryIntake.scan(protected[0])
                preconditionFailure("unreadable inbox accepted")
            } catch {}
            try permissions(0o700)
            let restored = try LibraryIntake.scan(inbox)
            precondition(!restored.contains { $0.issue == "unreadable" })
            precondition(restored.contains { $0.title == "Hidden" && $0.issue == nil })
        }
        print("Library intake passed (permissions, partial downloads, identity, companions, movie and TV naming)")
    }
}
