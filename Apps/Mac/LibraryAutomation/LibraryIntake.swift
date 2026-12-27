import Foundation

struct LibraryInput {
    let video: URL
    let sidecars: [URL]
    let videoStamp: String
    let stamp: String
    let folders: [String]
    let title: String
    let issue: String?
    fileprivate let downloadMarkers: [URL]
    // A matching track or its download marker has an unresolved owner.
    var deferredTracks = false
}

enum LibraryIntake {
    // Report other video types recognized by the player for manual review.
    private static let supportedTypes: Set<String> = ["mov", "mp4", "mkv", "webm", "m4v"]
    private static let videoTypes = supportedTypes.union([
        "avi", "mpg", "mpeg", "ts", "m2ts", "mts", "flv", "wmv", "3gp", "rmvb", "rm",
        "mxf", "dv", "av1", "obu", "vvc", "h266", "cavs", "dnxhd", "dnxhr"
    ])
    private static let audioTypes: Set<String> = [
        "mka", "aac", "m4a", "ac3", "eac3", "dts", "flac", "mp3", "ogg", "opus", "wav"
    ]
    private static let companionTypes = audioTypes.union([
        "srt", "ass", "ssa", "vtt", "sub", "idx", "sup", "smi", "mks", "scc", "ttml"
    ])
    private static let temporary: Set<String> = [
        "part", "partial", "filepart", "crdownload", "download", "aria2", "!qb", "!ut",
        "bc!", "tmp", "temp", "td", "ytdl"
    ]

    // Match only track metadata after a stem. A later arrival named Film.Part.2.en.srt
    // must wait for Film.Part.2 even when Film was already imported.
    private static let trackTags: Set<String> = [
        "zh", "zho", "chi", "chs", "cht", "sc", "tc", "cn", "gb", "big5", "中文", "国语", "粤语",
        "cmn", "yue", "普通话", "普通話", "國語", "粵語", "简体中文", "簡體中文", "繁体中文", "繁體中文",
        "中文字幕", "简英双语", "繁英双语", "簡英雙語", "繁英雙語", "中英雙語",
        "简", "簡", "繁", "简体", "簡體", "繁体", "繁體", "简中", "簡中", "繁中", "双语", "雙語", "中英", "中英双语",
        "en", "eng", "english", "英文", "ja", "jpn", "jp", "日语", "日文", "ko", "kor", "韩语",
        "fr", "fra", "fre", "de", "deu", "ger", "es", "spa", "pt", "por", "it", "ita", "ru", "rus",
        "nl", "nld", "dut", "pl", "pol", "uk", "ukr", "tr", "tur", "th", "tha", "vi", "vie", "id", "ind",
        "ar", "ara", "hi", "hin", "sv", "swe", "da", "dan", "fi", "fin", "und",
        "forced", "default", "sdh", "cc", "ai", "commentary", "audio", "dub", "dubbed", "track",
        "aac", "ac3", "eac3", "dts", "flac", "truehd", "atmos", "stereo", "mono"
    ]

    // Match CaptionOutputName's language grammar without restricting generated
    // subtitles to the smaller vocabulary used for ordinary loose tracks.
    private static let captionLanguages = Set(Locale.LanguageCode.isoLanguageCodes.map(\.identifier))
        .union(["zh-hans", "zh-hant"])

    private static func isTrackSuffix(_ suffix: Substring) -> Bool {
        if suffix.isEmpty { return true }
        let tags = suffix.lowercased().split(whereSeparator: { " .-_()[]+&（）【】".contains($0) })
        for (index, tag) in tags.enumerated() {
            if trackTags.contains(String(tag)) { continue }
            // Bare numbers can be sequel titles. Put a language or audio tag first.
            if index > 0 && (["hans", "hant", "tw", "hk", "us", "ca", "au", "br"].contains(tag)
                || (tag.count <= 2 && Int(tag) != nil)) { continue }
            if tag.range(of: #"^(audio|track)\d{1,2}$"#, options: .regularExpression) != nil { continue }
            return false
        }
        return !tags.isEmpty
    }

    static func scan(_ inbox: URL,
                     priorImport: (URL, String) -> ([String], String)? = { _, _ in nil }) throws -> [LibraryInput] {
        var pending: [(URL, [URL])] = [(inbox, [])]
        var result: [LibraryInput] = []
        func unreadable(_ url: URL) {
            result.append(LibraryInput(video: url, sidecars: [], videoStamp: "unreadable", stamp: "unreadable", folders: [],
                                       title: url.lastPathComponent, issue: "unreadable", downloadMarkers: []))
        }
        while let (directory, markers) = pending.popLast() {
            let parents = Array(directory.pathComponents.dropFirst(inbox.pathComponents.count))
            try visit(directory, inbox: directory == inbox, descend: { child in
                // aria2 uses a single control file beside a multi-file torrent's top directory.
                pending.append((child, markers + [child.appendingPathExtension("aria2")]))
            }, unreadable: unreadable) { video, sidecars, ambiguous, deferred in
                let files = [video] + sidecars
                guard let stamp = try mark(files) else { return }
                let stem = video.deletingPathExtension().lastPathComponent
                var (folders, title) = classify(stem, parents)
                // New season rules can make old imports ambiguous. Only recover
                // their classification; still apply all name and ownership checks.
                if folders.isEmpty, let saved = priorImport(video, stamp.video) {
                    (folders, title) = saved
                }
                var issue: String?
                if !supportedTypes.contains(video.pathExtension.lowercased()) {
                    issue = "unsupported_format"
                } else if folders.isEmpty {
                    issue = "ambiguous_episode"
                } else if title.isEmpty || files.contains(where: {
                    title.utf8.count + $0.lastPathComponent.dropFirst(stem.count).utf8.count > 255
                }) {
                    issue = "unsafe_name"
                } else if ambiguous {
                    issue = "ambiguous_sidecar"
                }
                // A second video with the same stem can appear or disappear
                // without changing the shared subtitle itself.
                let identity = issue.map { stamp.group + "|" + $0 } ?? stamp.group
                result.append(LibraryInput(video: video, sidecars: sidecars, videoStamp: stamp.video, stamp: identity,
                                           folders: folders, title: title, issue: issue, downloadMarkers: markers,
                                           deferredTracks: deferred))
            }
        }
        return result.sorted { $0.video.path < $1.video.path }
    }

    /// Recheck this directory only. A new companion can make an otherwise
    /// unchanged job stale, even if no bytes in the original video changed.
    static func current(_ input: LibraryInput, allowingAdditions: Bool = false) throws -> Bool {
        guard input.issue == nil,
              !input.downloadMarkers.contains(where: { FileManager.default.fileExists(atPath: $0.path) })
        else { return false }
        var valid = false
        // Once rendering starts, a new track (even a partial download) can
        // wait for its own settling period. Still check every original input.
        let tracks = allowingAdditions ? Set(input.sidecars.map { $0.lastPathComponent.lowercased() }) : nil
        try visit(input.video.deletingLastPathComponent(), inbox: false, tracks: tracks, descend: { _ in },
                  unreadable: { _ in }) { video, sidecars, ambiguous, _ in
            guard video.path == input.video.path, !ambiguous else { return }
            valid = try mark([video] + sidecars)?.group == input.stamp
        }
        return valid
    }

    // Downloaders rename entries while a scan is in progress. Ignore just the
    // vanished entries; failure to open the inbox itself must still be reported.
    private static func vanished(_ error: Error) -> Bool {
        let failure = error as NSError
        return failure.domain == NSCocoaErrorDomain &&
            [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(failure.code)
    }

    // Downloaders can leave a playable extension on a temporary stream.
    // Film.en.f137.mp4 and Film.en.f140.m4a both reserve the Film.en stem.
    // Ordinary audio tracks need a format ID to count as downloader streams.
    private static func intermediateStem(_ stem: String, audio: Bool = false) -> String? {
        let marker = (stem as NSString).pathExtension
        guard (!audio && temporary.contains(marker)) || marker.range(of: #"^f\d{2,6}(?:-\d+)?$"#, options: .regularExpression) != nil
        else { return nil }
        return (stem as NSString).deletingPathExtension
    }

    private static func visit(_ directory: URL, inbox: Bool, tracks: Set<String>? = nil, descend: (URL) -> Void,
                              unreadable: (URL) -> Void,
                              group: (URL, [URL], Bool, Bool) throws -> Void) throws {
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        let children: [URL]
        do {
            let type = try manager.attributesOfItem(atPath: directory.path)[.type] as? FileAttributeType
            guard type == .typeDirectory else { throw CocoaError(.fileReadInvalidFileName) }
            children = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys),
                                                        options: .skipsHiddenFiles)
        } catch {
            if inbox { throw error }
            if !vanished(error) { unreadable(directory) }
            return
        }
        var videos: [URL] = [], companions: [URL] = []
        var unfinished = Set<String>()
        var pendingStems = Set<String>()
        var inaccessible = Set<URL>()
        let activeFolders = Set(children.lazy.filter { $0.pathExtension.lowercased() == "aria2" }
            .map { $0.deletingPathExtension().lastPathComponent.lowercased() })
        for child in children {
            let values: URLResourceValues?
            do { values = try child.resourceValues(forKeys: keys) }
            catch where vanished(error) { continue }
            catch { values = nil }
            guard values?.isSymbolicLink != true else { continue }
            let ext = child.pathExtension.lowercased()
            let name = child.lastPathComponent.lowercased()
            if temporary.contains(ext) {
                let target = (name as NSString).deletingPathExtension
                // Safari can use a .download package instead of a regular file.
                let targetType = (target as NSString).pathExtension
                let stem = (target as NSString).deletingPathExtension
                if videoTypes.contains(targetType) {
                    pendingStems.insert(intermediateStem(stem) ?? stem)
                } else if audioTypes.contains(targetType), let stream = intermediateStem(stem, audio: true) {
                    pendingStems.insert(stream)
                } else if values?.isRegularFile == false { continue }
                unfinished.insert(target)
            } else if values?.isDirectory == true {
                if !activeFolders.contains(name),
                   !["@recycle", "#recycle", "@eadir", "__macosx"].contains(name) {
                    descend(child)
                }
            } else if values?.isRegularFile != false {
                // Still match companions by name when metadata is unavailable.
                // Otherwise this video could be published without a subtitle.
                if values?.isRegularFile == nil { inaccessible.insert(child) }
                if videoTypes.contains(ext) {
                    if let stem = intermediateStem((name as NSString).deletingPathExtension) { pendingStems.insert(stem) }
                    else { videos.append(child) }
                } else if audioTypes.contains(ext), let stream = intermediateStem((name as NSString).deletingPathExtension, audio: true) {
                    pendingStems.insert(stream)
                } else if companionTypes.contains(ext) {
                    if tracks?.contains(name) != false { companions.append(child) }
                } else if inaccessible.contains(child) {
                    unreadable(child)
                }
            }
        }
        guard !videos.isEmpty else { return }
        let owners = Dictionary(grouping: videos) { $0.deletingPathExtension().lastPathComponent.lowercased() }
        // Prefer Film.Part.2 over Film for Film.Part.2.en.srt.
        func ownersOf(_ name: String) -> (videos: [URL], deferred: Bool) {
            let base = (name as NSString).deletingPathExtension
            // Film.mkv.ai.en.srt belongs to Film.mkv, never Film.mkv.mp4.
            // If the exact video hasn't arrived yet, leave the caption alone.
            if name.lowercased().hasSuffix(".srt"),
               let marker = base.range(of: ".ai.", options: [.backwards, .caseInsensitive]) {
                let media = base[..<marker.lowerBound].lowercased()
                let tags = base[marker.upperBound...].split(separator: ".", omittingEmptySubsequences: false)
                if videoTypes.contains((media as NSString).pathExtension), (1...2).contains(tags.count),
                   tags.allSatisfy({ captionLanguages.contains($0.lowercased()) }) {
                    let stem = (media as NSString).deletingPathExtension
                    return (owners[stem]?.filter { $0.lastPathComponent.lowercased() == media } ?? [], false)
                }
            }
            // Track the previous owner even if a longer download takes
            // precedence. Temporary uncertainty must not clear a review.
            var reserved = false
            for i in name.indices.reversed() where ".-_ ([（【".contains(name[i]) {
                let stem = name[..<i].lowercased()
                guard let candidates = owners[stem] else {
                    if pendingStems.contains(stem) { reserved = true }
                    continue
                }
                let exact = candidates.filter { name.lowercased().hasPrefix($0.lastPathComponent.lowercased() + ".") }
                let ownerLength = exact.first?.lastPathComponent.count ?? name[..<i].count
                guard isTrackSuffix(base.dropFirst(ownerLength)) else { break }
                return (exact.isEmpty ? candidates : exact, reserved || (exact.isEmpty && pendingStems.contains(stem)))
            }
            return ([], false)
        }
        var matches: [URL: [URL]] = [:]
        var ambiguous = Set<URL>()
        var deferred = Set<URL>()
        for sidecar in companions.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let (selected, reserved) = ownersOf(sidecar.lastPathComponent)
            if reserved {
                deferred.formUnion(selected)
                continue
            }
            for video in selected { matches[video, default: []].append(sidecar) }
            if selected.count > 1 { ambiguous.formUnion(selected) }
        }
        var blocked = Set<URL>()
        for name in unfinished {
            if tracks?.contains(name) != false && companionTypes.contains((name as NSString).pathExtension) {
                let (selected, reserved) = ownersOf(name)
                if reserved { deferred.formUnion(selected) }
                else { blocked.formUnion(selected) }
            }
        }
        for video in videos where !blocked.contains(video) {
            let stem = video.deletingPathExtension().lastPathComponent
            guard !unfinished.contains(stem.lowercased()),
                  !unfinished.contains(video.lastPathComponent.lowercased()) else { continue }
            let sidecars = matches[video] ?? []
            if inaccessible.contains(video) || !inaccessible.isDisjoint(with: sidecars) {
                unreadable(video)
                continue
            }
            do { try group(video, sidecars, ambiguous.contains(video), deferred.contains(video)) }
            catch { unreadable(video) }
        }
    }

    // A fresh stat on every poll, including before publication. Content verification
    // is separate: unchanged timestamps alone cannot prove that two files match.
    private static func mark(_ files: [URL]) throws -> (video: String, group: String)? {
        var parts: [String] = []
        for file in files {
            let attributes: [FileAttributeKey: Any]
            do { attributes = try FileManager.default.attributesOfItem(atPath: file.path) }
            catch where vanished(error) { return nil }
            guard FileManager.default.isReadableFile(atPath: file.path) else {
                throw CocoaError(.fileReadNoPermission)
            }
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = attributes[.size] as? UInt64, size > 0,
                  let date = attributes[.modificationDate] as? Date else { return nil }
            let inode = attributes[.systemFileNumber] as? UInt64 ?? 0
            let name = file.lastPathComponent
            parts.append("\(name.utf8.count):\(name):\(inode):\(size):\(date.timeIntervalSinceReferenceDate)")
        }
        // Use the same stat for both identities, retaining the existing group
        // format even when a filename itself contains the separator.
        guard let video = parts.first else { return nil }
        return (video, parts.joined(separator: "|"))
    }

    private static let tvFolders = ["tv", "shows", "tv shows", "series", "电视剧", "剧集"]
    // Captures 1–3 identify a season in the three supported notations.
    // The final capture is always the episode, including standalone "EP03".
    private static let episode = try! NSRegularExpression(pattern: #"""
        (?ix)
        (?:
            s(?:eason)?[\s._-]*(\d{1,2})[\s._-]*e(?:p(?:isode)?)?[\s._-]*
          | (?<!\d)(\d{1,2})x(?=\d{2,4}(?:$|[\s._()\[\]集话話-]))
          | (?:第\s*([零〇一二三四五六七八九十两\d]{1,3})\s*季[\s._-]*(?:第\s*)?|第\s*)
            (?=[零〇一二三四五六七八九十百两\d]{1,4}\s*(?:[-–至~～+＋]\s*第?\s*[零〇一二三四五六七八九十百两\d]{1,4}\s*)?[集话話])
          | (?:^|[\s._-]|(?<=\p{Han}))ep(?:isode)?[\s._-]*
        )
        ([零〇一二三四五六七八九十百两\d]{1,4})(?!\d)(?:\s*[集话話])?
        """#)
    private static let continuation = try! NSRegularExpression(pattern: #"""
        (?ix) ^[\s._]*(?:([-–至~～+＋])[\s._]*|(?=[se]))
        (?:
            (?:s(\d{1,2})[\s._-]*)?ep?(\d+)
          | 第?\s*([零〇一二三四五六七八九十百两\d]{1,4})\s*[集话話]
          | (\d{1,3})(?=$|[\s._()\[\]–至~～+＋-])
        )
        """#)
    private static let season = try! NSRegularExpression(
        pattern: #"(?i)(?:(?:^|[ ._-])s(?:eason)?[ ._-]*(\d{1,2})|第\s*([零〇一二三四五六七八九十两\d]{1,3})\s*季)[ ._-]*$"#)
    // Only in a show folder. Bare four-digit numbers can be years or resolutions.
    // Require an E on ranges to distinguish them from dates.
    private static let shortEpisode = try! NSRegularExpression(
        pattern: #"(?i)^(?:e(\d{1,4})(?:[-–~～+＋](?:e\d{1,4}|\d{1,3}))?|(\d{1,3}))$"#)

    private static func number(_ text: String) -> Int? {
        if let value = Int(text) { return value }
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.numberStyle = .spellOut
        return formatter.number(from: text)?.intValue
    }

    // E01E02 and E01+E02 list each episode; E01-E03 and E01~E03 give inclusive ranges. Never
    // invent missing episodes from a list, or collapse a cross-season bundle.
    private static func episodeRange(_ rest: String, season: Int, first: Int) -> String? {
        var last = first
        var remaining = NSRange(rest.startIndex..., in: rest)
        var rangeSeen = false
        while let match = continuation.firstMatch(in: rest, range: remaining) {
            let separator = match.range(at: 1)
            let explicit = separator.location != NSNotFound && !["+", "＋"].contains((rest as NSString).substring(with: separator))
            if match.range(at: 2).location != NSNotFound,
               Int((rest as NSString).substring(with: match.range(at: 2))) != season { return nil }
            guard !rangeSeen, let index = (3...5).first(where: { match.range(at: $0).location != NSNotFound }),
                  let next = number((rest as NSString).substring(with: match.range(at: index))),
                  next > last, next <= 9999, explicit ? last == first : next == last + 1 else { return nil }
            rangeSeen = explicit
            last = next
            remaining = NSRange(location: NSMaxRange(match.range), length: remaining.length - match.range.length)
        }
        guard episode.firstMatch(in: rest, range: remaining) == nil else { return nil }
        return last == first ? "" : String(format: "-E%02d", last)
    }

    private static func classify(_ stem: String, _ parents: [String]) -> ([String], String) {
        let explicitTV = parents.contains { tvFolders.contains($0.lowercased()) }
        var seasonNumber: Int?
        func acceptSeason(_ number: Int?) -> Bool {
            guard let number, seasonNumber == nil || seasonNumber == number else { return false }
            seasonNumber = number
            return true
        }
        // A season may stand alone or follow a show name, in either a
        // directory or the prefix of a filename such as "节目.第二季.EP03".
        func withoutSeason(_ text: String) -> String? {
            // A download may put its release tags before or after the season.
            for candidate in [text, withoutRelease(text)] {
                guard let found = season.firstMatch(in: candidate, range: NSRange(candidate.startIndex..., in: candidate)) else { continue }
                let range = found.range(at: found.range(at: 1).location == NSNotFound ? 2 : 1)
                guard acceptSeason(number((candidate as NSString).substring(with: range))) else { return nil }
                return (candidate as NSString).substring(to: found.range.location)
            }
            return text
        }
        var label: String?
        for folder in parents.reversed() {
            guard let name = withoutSeason(folder) else { return ([], stem) }
            if name.isEmpty { continue }
            label = name.trimmingCharacters(in: CharacterSet(charactersIn: " ._-"))
            break
        }
        var show = "", rest = "", episodeNumber: Int?
        if let found = episode.firstMatch(in: stem, range: NSRange(stem.startIndex..., in: stem)) {
            guard let name = withoutSeason((stem as NSString).substring(to: found.range.location)) else { return ([], stem) }
            show = clean(name)
            for i in 1...3 where found.range(at: i).location != NSNotFound {
                guard acceptSeason(number((stem as NSString).substring(with: found.range(at: i)))) else { return ([], stem) }
            }
            episodeNumber = number((stem as NSString).substring(with: found.range(at: 4)))
            rest = (stem as NSString).substring(from: NSMaxRange(found.range))
            guard episodeNumber != nil else { return ([], stem) }
        } else if explicitTV || seasonNumber != nil {
            let base = withoutRelease(stem)
            guard let found = shortEpisode.firstMatch(in: base, range: NSRange(base.startIndex..., in: base))
            else { return ([], stem) }
            let digits = found.range(at: found.range(at: 1).location == NSNotFound ? 2 : 1)
            episodeNumber = Int((base as NSString).substring(with: digits))
            rest = (base as NSString).substring(from: NSMaxRange(digits))
            guard episodeNumber != nil else { return ([], stem) }
        }
        if let index = episodeNumber {
            if show.isEmpty, let label, !tvFolders.contains(label.lowercased()) { show = clean(label) }
            guard !show.isEmpty, (1...9999).contains(index) else { return ([], stem) }
            let n = seasonNumber ?? 1
            guard let range = episodeRange(rest, season: n, first: index) else { return ([], stem) }
            let title = show + String(format: " S%02dE%02d", n, index) + range
            return (["TV", show, String(format: "Season %02d", n), title], title)
        }
        let title = clean(stem)
        return (["Movies", title], title)
    }

    private static func withoutRelease(_ name: String) -> String {
        let release = #"(?i)[ ._\-\[(]+(?:\d{3,4}[pi]|4k|8k|uhd|web[ ._-]?(?:dl|rip)|blu[ ._-]?ray|bdrip|remux|[xh]\.?26[45]|hevc|av1|hdr(?:10)?)(?![a-z0-9]).*$"#
        return name.replacingOccurrences(of: release, with: "", options: .regularExpression)
    }

    private static func clean(_ name: String) -> String {
        let year = #"^(.+?) [(\[]?((?:19|20)\d{2})[)\]]?$"#
        return withoutRelease(name)
            .replacingOccurrences(of: #"[._\\/:*?"<>|\p{Cc}\s]+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: " -"))
            .replacingOccurrences(of: year, with: "$1 ($2)", options: .regularExpression)
    }
}
