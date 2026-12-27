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
                     "片段.f100050.mp4", "分片.f137-1.mp4", "节目.F100026-2.webm",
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
        // Keep the persisted group stamp byte-for-byte compatible with pre-existing queues.
        let previous = try ([item.video] + item.sidecars).map { url -> String in
            let attrs = try manager.attributesOfItem(atPath: url.path)
            let inode = attrs[.systemFileNumber] as! UInt64
            let size = attrs[.size] as! UInt64
            let date = attrs[.modificationDate] as! Date
            let name = url.lastPathComponent
            return "\(name.utf8.count):\(name):\(inode):\(size):\(date.timeIntervalSinceReferenceDate)"
        }
        precondition(item.videoStamp == previous.first && item.stamp == previous.joined(separator: "|"))
        try put(files[0], "changed")
        let stale = try LibraryIntake.current(item)
        precondition(!stale)
        let next = try LibraryIntake.scan(inbox).first { $0.title == item.title }!
        precondition(next.videoStamp == item.videoStamp && next.stamp != item.stamp)
        try put(movie + ".fr.vtt.part")
        let partial = try LibraryIntake.current(next)
        let partialDuringRender = try LibraryIntake.current(next, allowingAdditions: true)
        precondition(!partial && partialDuringRender)
        try put(files[0] + ".part")
        let existingTrackBusy = try LibraryIntake.current(next, allowingAdditions: true)
        precondition(!existingTrackBusy)
        try manager.removeItem(at: inbox.appendingPathComponent(files[0] + ".part"))
        try manager.removeItem(at: inbox.appendingPathComponent(movie + ".fr.vtt.part"))
        try put(movie + ".fr.vtt")
        let late = try LibraryIntake.current(next)
        let extraDuringRender = try LibraryIntake.current(next, allowingAdditions: true)
        let changedDuringRender = try LibraryIntake.current(item, allowingAdditions: true)
        precondition(!late && extraDuringRender && !changedDuringRender)
        let updated = try LibraryIntake.scan(inbox).first { $0.title == item.title }!
        precondition(updated.videoStamp == item.videoStamp && updated.stamp != next.stamp)
        try put(movie + ".fr.mka")
        let dubbed = try LibraryIntake.scan(inbox).first { $0.title == item.title }!
        precondition(dubbed.videoStamp == item.videoStamp && dubbed.stamp != updated.stamp)
        let original = try manager.attributesOfItem(atPath: updated.video.path)[.modificationDate] as! Date
        try put(movie + ".MOV", "foobar")
        try manager.setAttributes([.modificationDate: original], ofItemAtPath: updated.video.path)
        let replaced = try LibraryIntake.current(dubbed)
        let replacedDuringRender = try LibraryIntake.current(next, allowingAdditions: true)
        precondition(!replaced && !replacedDuringRender)
        let different = try LibraryIntake.scan(inbox).first { $0.title == item.title }!
        precondition(different.videoStamp != item.videoStamp)
        try put(movie + ".MOV.aria2")
        let held = try LibraryIntake.scan(inbox)
        precondition(!held.contains { $0.title == item.title })

        try put("Late/Film.mp4")
        try put("Late/A.mkv")
        try put("Late/A.srt")
        try put("Late/剧.mp4")
        try put("Late/剧 (简体).ass")
        let tags = ["Film.mp4.ai.zh.srt", "Film.fr.commentary.mka", "Film.en.2.mka", "Film.uk.srt",
                    "Film.zh-Hans.forced.srt", "Film.en-US.sdh.srt", "Film.english.track2.ac3", "Film.gb.srt"]
        for name in tags { try put("Late/" + name) }
        let originalFilm = try LibraryIntake.scan(inbox).first { $0.video.lastPathComponent == "Film.mp4" }!
        precondition(originalFilm.sidecars.map(\.lastPathComponent) == tags.sorted())
        let future = ["Film.Part.2.en.srt", "Film.2.zh.srt", "Film (2025).fr.mka", "Film.2026.ass",
                      "Film - 2.zh.srt", "Film.Next.Title.en.mka", "Film.mkv.ai.zh.srt", "A.Different.Title.srt"]
        for name in future { try put("Late/" + name) }
        let beforeSequel = try LibraryIntake.current(originalFilm)
        precondition(beforeSequel)
        try put("Late/Film.Part.2.mp4")
        try put("Late/Film (2025).mkv")
        try put("Late/Film.mkv")
        let afterSequel = try LibraryIntake.scan(inbox).filter { $0.video.deletingLastPathComponent().lastPathComponent == "Late" }
        func matches(_ name: String) -> [String] {
            afterSequel.first { $0.video.lastPathComponent == name }!.sidecars.map(\.lastPathComponent)
        }
        precondition(matches("Film.Part.2.mp4") == ["Film.Part.2.en.srt"])
        precondition(matches("Film (2025).mkv") == ["Film (2025).fr.mka"])
        precondition(matches("Film.mp4") == tags.sorted())
        precondition(matches("Film.mkv").contains("Film.mkv.ai.zh.srt"))
        precondition(!matches("Film.mkv").contains("Film.mp4.ai.zh.srt"))
        precondition(matches("A.mkv") == ["A.srt"] && matches("剧.mp4") == ["剧 (简体).ass"])

        // "en" could be a language tag or part of a longer movie name.
        // A download can reserve its tracks before it becomes playable.
        let pendingFolder = inbox.appendingPathComponent("Late/Pending")
        let shared = ["Film.en.fr.mka", "Film.en.zh.srt"]
        let kept = ["Film.de.srt", "Film.mp4.ai.zh.srt"]
        for name in ["Film.mp4", "Other.mp4"] + shared + kept { try put("Late/Pending/" + name) }
        let beforeDownload = try LibraryIntake.scan(pendingFolder).first!
        precondition(beforeDownload.sidecars.map(\.lastPathComponent) == (kept + shared).sorted())
        for name in ["Film.en.f140.m4a.part", "Film.en.f140.m4a", "Film.en.f140-2.m4a",
                     "Film.en.mp4.part", "Film.EN.MKV.!qB", "Film.en.mp4.crdownload", "Film.en.mov.aria2",
                     "Film.en.mp4.download", "Film.en.tmp.mp4", "Film.en.f137.webm", "Film.en.f137.webm.part"] {
            let marker = pendingFolder.appendingPathComponent(name)
            if name.hasSuffix(".download") {
                try manager.createDirectory(at: marker, withIntermediateDirectories: false)
            } else {
                try put("Late/Pending/" + name)
            }
            let ready = try LibraryIntake.scan(pendingFolder)
            precondition(ready.map { $0.video.lastPathComponent } == ["Film.mp4", "Other.mp4"])
            precondition(ready[0].sidecars.map(\.lastPathComponent) == kept, "Misassigned tracks for \(name)")
            precondition(ready[0].deferredTracks && !ready[1].deferredTracks, "Lost pending ownership for \(name)")
            let current = try LibraryIntake.current(beforeDownload, allowingAdditions: true)
            precondition(!current, "A new download took ownership before publication")
            try put("Late/Pending/Film.en.ja.srt.part")
            let unrelated = try LibraryIntake.current(ready[0])
            precondition(unrelated, "A partial subtitle for the longer movie blocked Film.mp4")
            try manager.removeItem(at: pendingFolder.appendingPathComponent("Film.en.ja.srt.part"))
            try manager.removeItem(at: marker)
        }
        try put("Late/Pending/Film.en.mp4")
        let finished = try LibraryIntake.scan(pendingFolder)
        precondition(finished.first { $0.video.lastPathComponent == "Film.en.mp4" }?.sidecars.map(\.lastPathComponent) == shared)
        precondition(finished.first { $0.video.lastPathComponent == "Film.mp4" }?.sidecars.map(\.lastPathComponent) == kept)
        try put("Late/Pending/Film.en.mkv.part")
        try put("Late/Pending/Film.en.mp4.fr.srt")
        let explicit = try LibraryIntake.scan(pendingFolder).first { $0.video.lastPathComponent == "Film.en.mp4" }!
        precondition(explicit.deferredTracks && explicit.sidecars.map(\.lastPathComponent) == ["Film.en.mp4.fr.srt"])
        for name in ["Other.zh.m4a", "Other.en.mp4.part", "Other.en.Bonus.srt"] {
            try put("Late/Pending/" + name)
        }
        let other = try LibraryIntake.scan(pendingFolder).first { $0.video.lastPathComponent == "Other.mp4" }!
        precondition(!other.deferredTracks && other.sidecars.map(\.lastPathComponent) == ["Other.zh.m4a"])
        try put("Late/Pending/Other.en.fr.srt.part")
        let overlapping = try LibraryIntake.scan(pendingFolder).first { $0.video == other.video }!
        precondition(overlapping.deferredTracks && overlapping.sidecars == other.sidecars && overlapping.stamp == other.stamp)

        // Generated captions name the entire owner, even if its filename
        // happens to be the stem of a different movie.
        let bound = ["en", "he", "el", "cs", "ro", "hu"].map { "Film.mkv.ai.zh-Hans." + $0 + ".srt" }
        for name in bound + ["Film.mkv", "Film.mkv.ai.zh.srt", "Film.mkv.mp4", "Film.mkv.mp4.ai.cs.srt", "Film.mkv.en.srt",
                             "Film.mov.mp4", "Film.mov.ai.en.srt", "Film.mkv.ai.fake.srt",
                             "Film.ai.en.mkv", "Film.ai.en.srt"] {
            try put("Late/Generated/" + name)
        }
        let captionFolder = inbox.appendingPathComponent("Late/Generated")
        let captions = try LibraryIntake.scan(captionFolder)
        precondition(captions.count == 4 && captions.allSatisfy { $0.issue == nil })
        func tracks(_ name: String) -> [String] {
            captions.first { $0.video.lastPathComponent == name }!.sidecars.map(\.lastPathComponent)
        }
        precondition(tracks("Film.mkv") == (bound + ["Film.mkv.ai.zh.srt"]).sorted(), "Wrong generated caption owner")
        precondition(tracks("Film.mkv.mp4") == ["Film.mkv.en.srt", "Film.mkv.mp4.ai.cs.srt"])
        precondition(tracks("Film.mov.mp4").isEmpty && tracks("Film.ai.en.mkv") == ["Film.ai.en.srt"])
        try put("Late/Generated/Film.mkv.ai.zh-Hans.he.srt.part")
        let blocked = try LibraryIntake.scan(captionFolder)
        precondition(!blocked.contains { $0.video.lastPathComponent == "Film.mkv" })
        precondition(blocked.contains { $0.video.lastPathComponent == "Film.mkv.mp4" })

        let chinese = [".简体中文.srt", ".繁體中文.srt", ".普通话.mka", ".yue.mka", ".简英双语.ass",
                       ".中文字幕.srt", "（简体）.srt", "【简中】.srt", "【簡中】.srt", "【普通话】.srt",
                       "【国语】.srt", "【粵語】.srt", "【雙語】.srt"].map { "边城第01集" + $0 }
        try put("Late/边城第01集.mp4")
        for name in chinese + ["边城第01集【第二季】.简体中文.srt", "边城第01集（2026）.普通话.mka",
                               "边城第01集【花絮】.繁體中文.srt", "边城第02集.简体中文.srt"] {
            try put("Late/" + name)
        }
        let chineseVideo = try LibraryIntake.scan(inbox).first { $0.video.lastPathComponent == "边城第01集.mp4" }!
        precondition(chineseVideo.sidecars.map(\.lastPathComponent) == chinese.sorted(), "Missing or misassigned Chinese tracks")
        try put("Late/边城第01集【简中】.srt.part")
        let pendingChinese = try LibraryIntake.current(chineseVideo, allowingAdditions: true)
        precondition(!pendingChinese)

        try put("Pack/Top.mp4")
        try put("Pack/Nested/Nested.mp4")
        let pack = try LibraryIntake.scan(inbox).filter { $0.video.path.contains("/Pack/") }
        precondition(pack.count == 2)
        try put("Pack.aria2", "")
        let downloading = try LibraryIntake.scan(inbox)
        precondition(!downloading.contains { $0.video.path.contains("/Pack/") })
        precondition(downloading.contains { $0.video.lastPathComponent == "A.mkv" })
        for video in pack {
            let current = try LibraryIntake.current(video)
            precondition(!current)
        }
        try manager.moveItem(at: inbox.appendingPathComponent("Pack.aria2"), to: root.appendingPathComponent("Finished"))
        let complete = try LibraryIntake.scan(inbox).filter { $0.video.path.contains("/Pack/") }
        precondition(complete.count == 2)
        try manager.moveItem(at: inbox.appendingPathComponent("Late"), to: root.appendingPathComponent("Matched"))

        let cases = [
            "TV/The Show/Season 02/S02E03.mkv": ["TV", "The Show", "Season 02", "The Show S02E03"],
            "TV/The Show/Season 02/04.mp4": ["TV", "The Show", "Season 02", "The Show S02E04"],
            "Another.Show.1x07.1080p.WEB-DL.mkv": ["TV", "Another Show", "Season 01", "Another Show S01E07"],
            "TV/节目/第二季/第十二集.mkv": ["TV", "节目", "Season 02", "节目 S02E12"],
            "节目第二季/01.mp4": ["TV", "节目", "Season 02", "节目 S02E01"],
            "节目 第二季/第03集.mp4": ["TV", "节目", "Season 02", "节目 S02E03"],
            "剧集/节目第二季/EP04.mp4": ["TV", "节目", "Season 02", "节目 S02E04"],
            "节目 Season 02/E05.mp4": ["TV", "节目", "Season 02", "节目 S02E05"],
            "节目第二季/节目.S02E06.mp4": ["TV", "节目", "Season 02", "节目 S02E06"],
            "节目第二季/Season 02/第7集.mp4": ["TV", "节目", "Season 02", "节目 S02E07"],
            "剧集/节目/第二季/03.1080p.mp4": ["TV", "节目", "Season 02", "节目 S02E03"],
            "桥第二季.1080p.WEB-DL/03.mp4": ["TV", "桥", "Season 02", "桥 S02E03"],
            "桥第二季 [1080P]/第03集.mp4": ["TV", "桥", "Season 02", "桥 S02E03"],
            "剧集/桥/第二季.2160p.BluRay/04.mp4": ["TV", "桥", "Season 02", "桥 S02E04"],
            "桥第二季.1080p.WEB-DL/桥第05集.mp4": ["TV", "桥", "Season 02", "桥 S02E05"],
            "桥.S01E01+E02.mkv": ["TV", "桥", "Season 01", "桥 S01E01-E02"],
            "桥.S01E01~E03.mp4": ["TV", "桥", "Season 01", "桥 S01E01-E03"],
            "桥第二季/E01+E02.mp4": ["TV", "桥", "Season 02", "桥 S02E01-E02"],
            "桥第二季/E03~05.mp4": ["TV", "桥", "Season 02", "桥 S02E03-E05"],
            "桥第二季第01＋02集.mp4": ["TV", "桥", "Season 02", "桥 S02E01-E02"],
            "桥第1集～第3集.mp4": ["TV", "桥", "Season 01", "桥 S01E01-E03"],
            "山顶第三季/E01-02.mp4": ["TV", "山顶", "Season 03", "山顶 S03E01-E02"],
            "剧集/日落/E01-E02.mkv": ["TV", "日落", "Season 01", "日落 S01E01-E02"],
            "节目 Season 02/E05.WEB-DL.mkv": ["TV", "节目", "Season 02", "节目 S02E05"],
            "TV/日落/S02/e08-e10.2160p.WEB-DL.mkv": ["TV", "日落", "Season 02", "日落 S02E08-E10"],
            "电影/03.1080p.mp4": ["Movies", "03"],
            "电影/E01-02.mp4": ["Movies", "E01-02"],
            "电影/1917.1080p.mp4": ["Movies", "1917"],
            "边城.第二季.EP03.mkv": ["TV", "边城", "Season 02", "边城 S02E03"],
            "边城EP04.1080p.mkv": ["TV", "边城", "Season 01", "边城 S01E04"],
            "边城 第 3 集.mp4": ["TV", "边城", "Season 01", "边城 S01E03"],
            "边城.第二季.05集.mp4": ["TV", "边城", "Season 02", "边城 S02E05"],
            "边城第2季第01-02集.mkv": ["TV", "边城", "Season 02", "边城 S02E01-E02"],
            "边城 第 三 季 第三集至第五集.mp4": ["TV", "边城", "Season 03", "边城 S03E03-E05"],
            "边城第六話-第七話.mp4": ["TV", "边城", "Season 01", "边城 S01E06-E07"],
            "电影/第一天.mp4": ["Movies", "第一天"],
            "电影/边城 第 3 部.mp4": ["Movies", "边城 第 3 部"],
            "亲友们Friends02/01.mp4": ["Movies", "01"],
            "精彩瞬间.48x60秒.mp4": ["Movies", "精彩瞬间 48x60秒"],
            "节目第1季第108集.m4v": ["TV", "节目", "Season 01", "节目 S01E108"],
            "Daily.Season.4.Episode.7.mp4": ["TV", "Daily", "Season 04", "Daily S04E07"],
            "Daily.EP05.mp4": ["TV", "Daily", "Season 01", "Daily S01E05"],
            "Daily.S01E03-E04.mp4": ["TV", "Daily", "Season 01", "Daily S01E03-E04"],
            "Double.S01E01E02.mkv": ["TV", "Double", "Season 01", "Double S01E01-E02"],
            "Double.S01E01.mkv": ["TV", "Double", "Season 01", "Double S01E01"],
            "Double.S01E01-03.mkv": ["TV", "Double", "Season 01", "Double S01E01-E03"],
            "Triple.s01e01e02e03.1080p.mp4": ["TV", "Triple", "Season 01", "Triple S01E01-E03"],
            "Special.S00E02.mkv": ["TV", "Special", "Season 00", "Special S00E02"],
            "TV/Special/Season 00/03.mkv": ["TV", "Special", "Season 00", "Special S00E03"],
            "Range.S01E01-S01E04.mkv": ["TV", "Range", "Season 01", "Range S01E01-E04"],
            "Single.S01E02-720p.mp4": ["TV", "Single", "Season 01", "Single S01E02"],
            "1920x1080.mp4": ["Movies", "1920x1080"],
            "Sports.F1.mp4": ["Movies", "Sports F1"],
            "Concert.WeBm": ["Movies", "Concert"],
            "日常.S01E08.2160p.mkv": ["TV", "日常", "Season 01", "日常 S01E08"],
            "1917.2019.1080p.WEB-DL.mkv": ["Movies", "1917 (2019)"],
            "👋?Hi|Bob (2020).mp4": ["Movies", "👋 Hi Bob (2020)"],
            "Wide.1920x1080.mkv": ["Movies", "Wide 1920x1080"]
        ]
        for name in cases.keys { try put(name) }
        let ambiguous = ["TV/Show/Unknown.mp4", "Gap.S01E01E03.mkv", "Cross.S01E01-S02E01.mkv",
                         "节目第二季/节目.S01E08.mp4", "剧集/节目/S02/节目第一季第8集.mkv",
                         "节目第二季/Season 03/第9集.mp4", "剧集 第二季/03.mp4",
                         "桥第二季.1080p.WEB-DL/桥.S01E03.mp4", "桥第二季 [1080P]/Season 03/03.mp4",
                         "桥.S01E01+E03.mp4", "桥.S01E03~E01.mp4", "桥.S01E01+S02E02.mp4",
                         "桥第1集+第3集.mp4", "桥第二季/E03+05.mp4",
                         "TV/节目/2024.1080p.mp4", "节目第二季/1917.mp4", "节目第二季/1080.mp4",
                         "节目第二季/E03-01.mkv", "节目第二季/E01-E02-E03.mp4", "节目第二季/E01-2025.mp4",
                         "节目第二季/03.04.mp4", "节目第二季/01 - 起点.mp4", "剧集/03.WEB-DL.mkv",
                         "边城第3-1集.mp4", "边城第1-1集.mp4", "边城第3集-第四季第5集.mp4",
                         "Back.S01E03-E02.mp4", "Repeat.S01E01E01.mp4"]
        for name in ambiguous { try put(name) }
        try put("Double.S01E01E02.fr.srt")
        try put("Double.S01E01-E04.en.srt")
        try put("Double.S01E01.zh.srt")
        try put("Double.S01E01-03.de.mka")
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
        for name in ambiguous {
            let result = final.first { $0.video.path.hasSuffix("/" + name) }!
            precondition(result.issue == "ambiguous_episode", name)
        }
        for (episode, suffix) in [("01", ".zh.srt"), ("01E02", ".fr.srt"), ("01-03", ".de.mka")] {
            let stem = "Double.S01E" + episode
            let result = final.first { $0.video.lastPathComponent == stem + ".mkv" }!
            precondition(result.sidecars.map(\.lastPathComponent) == [stem + suffix])
        }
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
