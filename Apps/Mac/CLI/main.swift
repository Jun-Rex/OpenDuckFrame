import Foundation

/// `odf` exports enhanced copies of movies without opening the app.
/// It ships at OpenDuckFrame.app/Contents/MacOS/odf, so the app's models are its own.
let usage = """
Usage:
  odf export MOVIE|URL... [options]  Export MP4, MOV, M4V, MKV or WebM files or direct HTTP(S) links
  odf add MOVIE|URL... [options]     Queue exports and print their IDs
  odf jobs [ID [--wait]] [--json]    List jobs or wait for one to finish
  odf pause ID... [--json]           Pause queued or rendering local files, keeping saved segments
  odf resume ID... [--json]          Return manually paused jobs to the queue
  odf cancel ID... [--json]          Stop queued or running jobs
  odf retry ID... [--json]           Queue failed jobs again
  odf clear [--json]                 Remove finished records only
  odf library status                 Show the NAS library queue as JSON
  odf info MOVIE [--json]         Show size, frame rate, duration and the available outputs
  odf --version

Export options:
  --size 4k|1440p|original        Picture size. Default: 4k. A movie already that large keeps its size
  --fps 60|120|2x|original        Frame rate. Default: 2x up to 30.5 fps, otherwise original
  --slow 2|4                      Stretch video without audio or subtitles
  --clean noise|light-noise|compression
                                  First remove noise and film grain, or only some of it (both need
                                  macOS 26), or the blocks and smears of strong compression
  --sharpen 0..100                Sharpen the finished picture without outlines. Default: 0
  --content video|animation       With animation, new frames go between drawings even when each one
                                  is held for a few frames. Default: video
  --start SECONDS                 First source time, default 0
  --duration SECONDS              Source length, default 0 (to the end)
  --format hevc|prores            hevc saves an MP4, prores a MOV. Default: hevc
  --bitrate high|medium|low       For hevc. medium is about half the size of high. low is about a
                                  third, and plays on most TVs at 4K and 60 fps. Default: high
  --out FILE                      Where to save one movie
  --out-dir DIR                   Destination folder. Default: next to local files, work folder for URLs
  --overwrite                     Replace an existing file. Without it, an earlier result of the same
                                  movie is skipped, and any other file with that name is an error
  --load low|medium|high|10..100   Processing time in percent (30, 60, 100). Export: high. Add: medium
  --threads N                     Most stages that may work at the same time
  --pause-on-battery              Pause rendering until plugged in
  --pause-when-hot                Pause rendering while thermal state is serious or critical
  --work-dir DIR                  Local staging folder. Default: ~/Library/Caches/OpenDuckFrame/Exports
  --wait-for-destination MINUTES  Retry an unavailable destination every 10 seconds. Default: 30
  --keep-download                 Keep the original download beside the result
  --json                          One JSON object per line on standard output

Frame interpolation needs macOS 15.4 on a real Mac. The original is never changed.
Movies are exported one at a time. A failed movie does not stop the next one.
Exit status: 0 everything exported or skipped, 1 something failed, 2 wrong usage, 130 stopped.
"""

func note(_ text: String) { try? FileHandle.standardError.write(contentsOf: Data((text + "\n").utf8)) }
/// Writes in order off the main queue, so a reader that pauses never delays a stop request.
let output = DispatchQueue(label: "odf.output")
func say(_ data: Data) { output.async { try? FileHandle.standardOutput.write(contentsOf: data) } }
func wrongUsage(_ text: String) -> Never { note("odf: \(text)\nRun odf --help for usage."); exit(2) }

let frameRates: [(String, SPOfflineRate)] = [
    ("original", .rateOriginal), ("2x", .rateTwice), ("60", .rate60), ("120", .rate120)
]
let cleanups: [(String, SPOfflineCleanup)] = [("noise", .noise), ("light-noise", .lightNoise), ("compression", .compression)]
let bitrates: [(String, SPOfflineBitrate)] = [("high", .high), ("medium", .medium), ("low", .low)]

struct Options {
    var movies: [URL] = []
    var size = SPOfflineUpscale.upscale2160
    var rate: SPOfflineRate?
    var slowdown = 1
    var cleanup = SPOfflineCleanup.none
    var animation = false
    /// The only file `overwrite` may replace, when the app asked about that one.
    var replacing: String?
    var start = 0.0
    var duration = 0.0
    var codec = SPOfflineCodec.HEVC10
    var bitrate = SPOfflineBitrate.high
    /// Percent.
    var sharpness = 0
    var out: URL?
    var folder: URL?
    var overwrite = false
    var json = false
    var load = 100
    var threads = 0
    var battery = false
    var hot = false
    var keepDownload = false
    var wait = 30
    var work = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/OpenDuckFrame/Exports", isDirectory: true)
    var originals: [URL] = []
    var reserved: Set<String> = []
    var jobID: String?
    var checkpointFingerprint: String?
    var fileExtension: String { codec == .proRes422HQ ? "mov" : "mp4" }
}

/// Keeps JSON numbers short; a rounded Double would print as 0.10000000000000001.
func decimal(_ value: Double, places: Int) -> NSDecimalNumber { NSDecimalNumber(string: String(format: "%.\(places)f", value)) }

func file(_ path: String) -> URL { URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL }

func parse(_ command: String, _ arguments: [String]) -> Options {
    var options = Options(), rest = arguments[...], literal = false, named = 0
    if command == "add" { options.load = 60 }
    func value(_ name: String) -> String {
        guard let next = rest.popFirst(), !next.isEmpty, !next.hasPrefix("-") else { wrongUsage("\(name) needs a value") }
        return next
    }
    while let argument = rest.popFirst() {
        guard !literal, argument.hasPrefix("-") else {
            named += 1
            let movie: URL
            if let url = URL(string: argument), url.scheme != nil {
                guard command != "info", isMovieURL(url) else { wrongUsage("expected a local path or a direct HTTP(S) movie URL") }
                movie = url
            } else { movie = file(argument) }
            if !options.movies.contains(movie) { options.movies.append(movie) }
            continue
        }
        if command == "info", !["--", "--json", "--help", "-h"].contains(argument) { wrongUsage("info only takes --json") }
        switch argument {
        case "--": literal = true
        case "--help", "-h": print(usage); exit(0)
        case "--size":
            switch value(argument).lowercased() {
            case "4k", "2160p": options.size = .upscale2160
            case "1440p", "2k": options.size = .upscale1440
            case "original": options.size = .upscaleNone
            case let other: wrongUsage("unknown size \(other)")
            }
        case "--fps":
            let name = value(argument).lowercased()
            guard let rate = frameRates.first(where: { $0.0 == name }) else { wrongUsage("unknown frame rate \(name)") }
            options.rate = rate.1
        case "--slow":
            guard let n = Int(value(argument)), n == 2 || n == 4 else { wrongUsage("--slow takes 2 or 4") }
            options.slowdown = n
        case "--clean":
            let name = value(argument).lowercased()
            guard let cleanup = cleanups.first(where: { $0.0 == name }) else { wrongUsage("--clean takes noise, light-noise or compression") }
            options.cleanup = cleanup.1
        case "--sharpen":
            guard let n = Int(value(argument)), (0...100).contains(n) else { wrongUsage("--sharpen takes 0 to 100") }
            options.sharpness = n
        case "--bitrate":
            let name = value(argument).lowercased()
            guard let bitrate = bitrates.first(where: { $0.0 == name }) else { wrongUsage("--bitrate takes high, medium or low") }
            options.bitrate = bitrate.1
        case "--content":
            switch value(argument).lowercased() {
            case "video": options.animation = false
            case "animation": options.animation = true
            default: wrongUsage("--content takes video or animation")
            }
        case "--start", "--duration":
            guard let seconds = Double(value(argument)), seconds.isFinite, seconds >= 0 else {
                wrongUsage("\(argument) needs nonnegative seconds")
            }
            if argument == "--start" { options.start = seconds } else { options.duration = seconds }
        case "--format":
            switch value(argument).lowercased() {
            case "hevc": options.codec = .HEVC10
            case "prores": options.codec = .proRes422HQ
            case let other: wrongUsage("unknown format \(other)")
            }
        case "--out": options.out = file(value(argument))
        case "--out-dir": options.folder = file(value(argument))
        case "--load":
            let name = value(argument)
            guard let n = ["low": 30, "medium": 60, "high": 100][name] ?? Int(name), (10...100).contains(n)
            else { wrongUsage("--load takes low, medium, high or 10..100") }
            options.load = n
        case "--threads":
            guard let n = Int(value(argument)), n > 0 else { wrongUsage("--threads needs a positive integer") }
            options.threads = n
        case "--wait-for-destination":
            guard let n = Int(value(argument)), n >= 0 else { wrongUsage("expected a nonnegative number of minutes") }
            options.wait = n
        case "--work-dir": options.work = file(value(argument))
        case "--pause-on-battery": options.battery = true
        case "--pause-when-hot": options.hot = true
        case "--keep-download": options.keepDownload = true
        case "--overwrite": options.overwrite = true
        case "--replacing":  // Not in the help: the app names the file its save panel asked about.
            options.replacing = value(argument)
        case "--json": options.json = true
        default: wrongUsage("unknown option \(argument)")
        }
    }
    if options.movies.isEmpty { wrongUsage("name at least one movie") }
    if options.codec == .proRes422HQ, options.bitrate != .high { wrongUsage("--bitrate is for --format hevc") }
    if options.out != nil, named > 1 || options.folder != nil {
        wrongUsage("--out takes one movie and no --out-dir")
    }
    if let out = options.out {
        if out.pathExtension.lowercased() != options.fileExtension { wrongUsage("--out must end in .\(options.fileExtension) for this format") }
        if out.resolvingSymlinksInPath() == options.movies[0].resolvingSymlinksInPath() { wrongUsage("--out must not be the original movie") }
    }
    options.originals = options.movies.filter(\.isFileURL)
    return options
}

/// Not an export error: the command never got as far as exporting.
let nameTaken = 100
let pausedTarget = 101

/// Stable names for scripts, with a sentence for people.
func describe(_ error: Error) -> (code: String, message: String) {
    if error is CancellationError { return ("stopped", "Stopped.") }
    if let transfer = error as? TransferError {
        switch transfer {
        case .html: return ("not_a_movie", "This link returned a web page. Download the movie with another tool first.")
        case .download: return ("download", "Could not download the movie. Check the direct HTTP(S) link.")
        case .unavailable: return ("destination_unavailable", "The destination is unavailable.")
        case .writing: return ("writing", "The movie can't be saved there.")
        case .space: return ("disk_space", "Not enough disk space.")
        case .resultChanged: return ("result_changed", "The saved video or its subtitles have changed or are missing. Use another output name to export again.")
        }
    }
    if let error = error as? CocoaError, error.code == .fileNoSuchFile { return ("not_found", "There is no file at this path.") }
    let error = error as NSError
    switch error.domain == SPOfflineErrorDomain ? error.code : 0 {
    case 1: return ("unsupported_system", "This Mac can't do that. New frames need macOS 15.4 and noise removal macOS 26, on a real Mac.")
    case 2: return ("unreadable", "The file can't be read. Use MP4, MOV, M4V, MKV or WebM.")
    case 3: return ("protected", "Protected movies can't be exported.")
    case 4: return ("hdr", "This HDR codec is unsupported.")
    case 5: return ("interlaced", "Interlaced movies can't be exported yet.")
    case 6: return ("unsupported_size", "Upscaling takes movies up to 1920×1080, or 1080×1920 in portrait."
                    + (SPOfflineRender.supportsFrameDoubling ? " Use --size original to double the frame rate only." : ""))
    case 8: return ("unsupported_rate", "This frame rate and slowdown do not fit the source frame rate.")
    case 9: return ("disk_space", "Not enough disk space. An export needs over twice the new file's size, plus 4 GB on the startup disk.")
    case 11: return ("writing", "The movie can't be saved there.")
    case 12: return ("stopped", "Stopped.")
    case 13: return ("source_changed", "The source movie has changed.")
    case 14: return ("incomplete_source", "The source movie is incomplete.")
    case 15: return ("dolby_vision", "Only Dolby Vision 5, 8.1 and 8.4 can be exported.")
    case 16: return ("linear_hdr", "Linear HDR cannot be exported. Use PQ or HLG.")
    case 17: return ("hdr_bit_depth", "The HDR source must decode to at least 10 bits per component.")
    case 18: return ("cleanup", "The cleanup did not produce usable pictures. Export without --clean.")
    case 19: return ("hdr_metadata", "The HDR color description or static metadata could not be preserved.")
    case 20: return ("unsupported_output", "macOS can't write this movie's picture, sound or subtitles to a new file.")
    case nameTaken: return ("name_taken", "Another movie has this file name, so nothing was saved. Use --out or a different --out-dir.")
    case pausedTarget: return ("name_taken", "A paused job is using this output. Resume or cancel that job first, or choose a different output.")
    default: return ("processing", "The export did not finish. Try again.")
    }
}

/// Immutable once inspection has finished.

@MainActor final class Exporter {
    let options: Options
    private var job: SPOfflineRender?
    private var stopping = false
    private var suspended = false
    /// Reading a movie can't be cancelled, so a second stop request leaves at once.
    private var reading = false
    /// Set once only the last lines are left to deliver.
    private var status: Int32?
    var active: Task<Int32, Never>?
    var onEvent: ((String, [String: Any]) -> Void)?
    private var input: URL?
    private var kept: URL?
    private var downloaded: URL?
    private var saved: URL?
    private var droppedDynamicMetadata: Bool?
    /// A picture finished just before a pause must not hide it.
    private var paused = false
    private(set) var fingerprint: String?
    private var preparingTransfer = false
    /// Every path this run has used, so no movie takes or replaces the result of another.
    private var used: Set<String> = []

    init(_ options: Options) { self.options = options; used = options.reserved }

    /// A render that has already committed to publication ignores suspend.
    /// Let that task finish writing its receipt, even if a pause just came in.
    func stopQueuedJob(pause: Bool) {
        guard !stopping, status == nil else { return }
        guard pause else { stop(); return }
        guard saved == nil, !preparingTransfer else { return }
        if let job { job.suspend() }
        else { stop(suspend: true) }
    }

    func stop(suspend: Bool = false) {
        if let status { DispatchQueue.main.asyncAfter(deadline: .now() + 5) { exit(status) } }
        if stopping, reading { exit(130) }
        stopping = true
        suspended = suspend
        active?.cancel()
        if suspend { job?.suspend() } else { job?.cancel() }
    }

    func run(_ command: String) async -> Int32 {
        var failed = false, unfinished = false
        for movie in options.movies {
            if stopping { unfinished = true; break }
            input = movie
            kept = nil
            downloaded = nil
            saved = nil
            droppedDynamicMetadata = nil
            fingerprint = nil
            do {
                if movie.isFileURL {
                    let info = try await inspect(movie)
                    if command == "info" { show(info, movie) } else { try await export(info, movie) }
                } else {
                    let workspace = try Destination.workspace(options.work)
                    defer { try? FileManager.default.removeItem(at: workspace) }
                    let download = MovieDownload(movie, folder: workspace) { [weak self] fraction in
                        Task { @MainActor in
                            self?.report("downloading", movie, ["fraction": fraction.map { decimal($0, places: 3) } ?? NSNull()],
                                         text: "Downloading \(displayInput(movie))")
                        }
                    }
                    let local = try await download.run()
                    let info = try await inspect(local)
                    try await export(info, local)
                }
            } catch {
                let (code, message) = describe(error)
                var values = ["error": code, "message": message]
                if let kept { values["kept"] = kept.path }
                if let saved { values["output"] = saved.path }
                report("failed", movie, values, text: "Failed: \(displayInput(movie)). \(message)" + (kept.map { " Kept \($0.path)" } ?? ""))
                if code == "stopped" { unfinished = true } else { failed = true }
            }
        }
        await withCheckedContinuation { done in SPOfflineRender.afterCleanup { done.resume() } }
        let status: Int32 = unfinished ? 130 : failed ? 1 : 0
        self.status = status
        active = nil
        return status
    }

    func inspect(_ url: URL) async throws -> SPOfflineMediaInfo {
        guard FileManager.default.fileExists(atPath: url.path) else { throw CocoaError(.fileNoSuchFile) }
        reading = true
        defer { reading = false }
        return try await withCheckedThrowingContinuation { done in
            SPOfflineMediaInfo.inspectURL(url) { info, error in
                if self.stopping { done.resume(throwing: NSError(domain: SPOfflineErrorDomain, code: 12)) }
                else if let info { done.resume(returning: info) }
                else { done.resume(throwing: error ?? CocoaError(.fileReadUnknown)) }
            }
        }
    }

    func report(_ event: String, _ movie: URL, _ values: [String: Any] = [:], text: String) {
        var values = values
        if let downloaded { values["download"] = downloaded.path }
        if let onEvent { onEvent(event, values); return }
        guard options.json else { say(Data((text + "\n").utf8)); return }
        values["event"] = event
        values["input"] = displayInput(input ?? movie)
        guard let data = try? JSONSerialization.data(withJSONObject: values, options: [.sortedKeys, .withoutEscapingSlashes]) else { return }
        say(data + Data("\n".utf8))
    }

    private func trackFields(_ track: SPOfflineTrack) -> [String: Any] {
        let handling: [SPOfflineTrackHandling: String] = [.keep: "keep", .transcode: "convert", .sidecar: "separate_file", .unsupported: "drop"]
        var fields: [String: Any] = ["type": track.type, "language": track.language, "title": track.title,
                                     "codec": track.codec, "default": track.defaultTrack, "export": handling[track.handling] ?? "drop"]
        fields["sidecar"] = track.sidecarExtension
        return fields
    }

    private func show(_ info: SPOfflineMediaInfo, _ movie: URL) {
        var sizes: [String: [Int]] = [:]
        for (name, choice) in [("1440p", SPOfflineUpscale.upscale1440), ("4k", .upscale2160)] {
            let size = info.outputSize(for: choice)
            if size.width > 0 { sizes[name] = [Int(size.width), Int(size.height)] }
        }
        let size = info.displaySize, rate = info.nominalFrameRate, width = Int(size.width.rounded()), height = Int(size.height.rounded())
        let available = frameRates.filter { _, choice in
            choice == .rateOriginal || (SPOfflineRender.supportsFrameDoubling && info.supportsRate(choice, slowdown: 1))
        }.map(\.0)
        // One finished HEVC movie, before any extra room for checkpoints or swap.
        var estimates: [String: Int64] = [:]
        if options.json {
            for (name, upscale) in [("4k", SPOfflineUpscale.upscale2160), ("original", .upscaleNone)] {
                guard name == "original" || sizes[name] != nil else { continue }
                for (rate, choice) in frameRates where available.contains(rate) && (rate == "2x" || (rate == "original" && name == "4k")) {
                    let request = SPOfflineRequest()
                    request.upscale = upscale
                    request.rate = choice
                    estimates[name + "/" + rate] = info.estimatedBytes(for: request)
                }
            }
        }
        let tracks = info.tracks.filter { $0.type != "video" }.map(trackFields)
        report("info", movie, ["tracks": tracks, "size": [width, height], "fps": decimal(rate, places: 3), "duration": decimal(info.duration, places: 3),
                               "estimated_output_bytes": estimates,
                               "dynamic_range": info.dynamicRange, "dolby_vision": info.dolbyVision,
                               "hdr10_plus": info.hdr10Plus, "drops_dynamic_metadata": info.dropsDynamicMetadata,
                               "supports_denoise": SPOfflineRender.supportsCleanup(.noise), "supports_decompress": SPOfflineRender.supportsCleanup(.compression),
                               "has_audio": info.hasAudio, "available_fps": available, "upscaled_sizes": sizes, "can_double_fps": SPOfflineRender.supportsFrameDoubling],
               text: """
               \(movie.lastPathComponent): \(width)×\(height), \(OfflineExportName.rate(rate)) fps, \(Int(info.duration.rounded())) seconds
               Dynamic range: \(([info.dynamicRange] + (info.dolbyVision.isEmpty ? [] : ["Dolby Vision \(info.dolbyVision)"]) + (info.hdr10Plus ? ["HDR10+"] : [])).joined(separator: ", "))\(info.dropsDynamicMetadata ? " (dynamic metadata will be lost)" : "")
               Upscales to: \(sizes.isEmpty ? "not available" : sizes.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value[0])×\($0.value[1])" }.joined(separator: ", "))
               """)
    }

    private func export(_ info: SPOfflineMediaInfo, _ movie: URL) async throws {
        let identity = try StagedMovie.identity(movie)
        func refuse(_ code: Int) -> NSError { NSError(domain: SPOfflineErrorDomain, code: code) }
        if let expected = options.checkpointFingerprint, try await sourceFingerprint(movie) != expected {
            throw refuse(13)
        }
        let request = SPOfflineRequest()
        request.sourceURL = movie
        request.codec = options.codec
        request.loadPercent = UInt(options.load)
        request.threads = UInt(options.threads)
        request.pauseOnBattery = options.battery
        request.pauseWhenHot = options.hot
        request.pauseChanged = { [weak self] reason in
            self?.paused = reason != nil
            if let reason { self?.report("paused", movie, ["reason": reason], text: "Paused: \(reason)") }
            else { self?.report("resumed", movie, text: "Resumed") }
        }
        request.rate = options.rate ?? (info.nominalFrameRate <= 30.5 ? .rateTwice : .rateOriginal)
        request.slowdown = options.slowdown
        request.cleanup = options.cleanup
        request.bitrate = options.bitrate
        request.sharpness = Double(options.sharpness) / 100
        request.animation = options.animation && (request.rate != .rateOriginal || request.slowdown > 1)
        request.startTime = options.start
        request.duration = options.duration
        request.keepsProgress = true
        guard info.supportsRate(request.rate, slowdown: request.slowdown) else { throw refuse(8) }
        guard request.startTime < info.duration else { throw refuse(2) }
        let interpolate = request.rate != .rateOriginal || request.slowdown > 1
        let clip = request.startTime > 0 || request.duration > 0
        // Already that large is fine. Too large for the upscaler, yet below the requested size, is a failure.
        request.upscale = options.size != .upscaleNone && info.reaches(options.size) ? .upscaleNone : options.size
        guard request.upscale != .upscaleNone || interpolate || clip || request.cleanup != .none || request.sharpness > 0 else {
            try await keepDownload(movie, in: options.out?.deletingLastPathComponent() ?? options.folder ?? defaultFolder(movie))
            report("skipped", movie, ["reason": "nothing_to_do"], text: "Skipped: \(movie.lastPathComponent) already has this size and frame rate.")
            return
        }
        let size = info.outputSize(for: request.upscale)
        guard size.width > 0 else { throw refuse(6) }
        guard SPOfflineRender.supportsCleanup(request.cleanup) else { throw refuse(1) }
        if interpolate && !SPOfflineRender.supportsFrameDoubling { throw refuse(1) }

        let rate = info.outputFrameRate(for: request.rate, slowdown: request.slowdown)
        var name = OfflineExportName.copy(of: movie, upscale: request.upscale, rate: interpolate ? rate : nil,
                                          slowdown: request.slowdown, cleanup: request.cleanup, animation: request.animation,
                                          sharpened: request.sharpness > 0, bitrate: request.bitrate)
        if clip { name += " clip" }
        let target = options.out ?? (options.folder ?? defaultFolder(movie))
            .appendingPathComponent(name)
            .appendingPathExtension(options.fileExtension)
        guard try !JobStore.standard.reservesCheckpoint(at: target, except: options.jobID) else { throw refuse(pausedTarget) }
        // Two movies of one command must not end up in one file.
        guard used.insert(target.path.lowercased()).inserted else { throw refuse(nameTaken) }
        // Copies made before 0.32 lack this metadata, so they don't count as the same export.
        let drops = info.dropsDynamicMetadata(in: options.codec)
        let base = "\(Self.attributes(movie)[.size] ?? 0) \(Int(size.width))x\(Int(size.height)) \(decimal(rate, places: 3)) \(options.fileExtension)" + (info.assumesPQ ? " pq" : "")
            + (!drops && !info.dolbyVision.isEmpty ? " dv" : "") + (!drops && info.hdr10Plus ? " hdr10+" : "")
        let recipe = Origin.movie(base, rate: request.rate.rawValue, slow: request.slowdown, start: request.startTime,
                                  duration: request.duration, cleanup: request.cleanup.rawValue, animation: request.animation,
                                  sharpness: options.sharpness, bitrate: request.bitrate.rawValue)
        let folder = target.deletingLastPathComponent()
        let destination = try await atDestination(folder, movie) { $0 }
        let digest = try await sourceFingerprint(movie)
        request.sourceFingerprint = digest
        let origin = Origin.result(recipe, source: digest)
        // Waiting for the destination and reading the whole source can both take a while.
        guard try StagedMovie.identity(movie) == identity else { throw refuse(13) }
        var stage: StagedMovie?
        var path: URL?
        if destination.network {
            _ = try Destination(options.work, localOnly: true)
            // A synced file can retain its path, size, inode and modification time after an edit.
            let source = input?.isFileURL == false ? "download \(digest)" : "\(identity) \(digest)"
            let settings = "\(recipe) \(request.rate.rawValue) \(request.upscale.rawValue)"
            let local = StagedMovie.path(in: options.work, source: source, settings: settings, target: target)
            path = local
            stage = try await atDestination(folder, movie) { _ in StagedMovie.load(local) }
            if let staged = stage {
                kept = staged.movie
                self.saved = staged.delivered[staged.movie]
                try await atDestination(folder, movie) { _ in
                    try await staged.verify()
                }
            }
        }
        defer {
            if let path, stopping && !suspended {
                stage?.remove(path)
                kept = nil
            }
        }
        request.replaceableFile = 0
        let published = stage.flatMap { $0.delivered[$0.movie] }
        if published == nil, let existing = try await atDestination(folder, movie, { _ in try Origin.existing(target) }) {
            if existing.st_mode & S_IFMT == S_IFDIR { throw refuse(11) }
            if options.overwrite, options.replacing == nil || options.replacing == OfflineExportName.mark(target) {
                // This is for earlier results, never for a movie named in this command,
                // and only for the file seen here. One that appears later is kept.
                if options.originals.contains(where: { Self.same($0, target) }) { throw refuse(nameTaken) }
                request.replaceableFile = NSNumber(value: existing.st_ino)
            } else {
                // The name alone can't tell whose result this is, and a wrong "exists" could cost someone the original.
                let match = try await atDestination(folder, movie) { _ in try await Origin.check(target, recipe: origin) }
                switch match {
                case .other: throw refuse(nameTaken)
                case .changed: throw TransferError.resultChanged
                case .intact: break
                }
                try await keepDownload(movie, in: folder)
                report("skipped", movie, ["reason": "exists", "output": target.path], text: "Skipped: \(target.path) already exists.")
                return
            }
        }
        if published == nil, let alternate = try await atDestination(folder, movie, { _ in
            try await Origin.numberedTarget(for: target, recipe: stage == nil && !options.overwrite ? origin : nil)
        }) {
            let file = alternate.file
            guard try !JobStore.standard.reservesCheckpoint(at: file, except: options.jobID) else { throw refuse(pausedTarget) }
            guard !used.contains(file.path.lowercased()) else { throw refuse(nameTaken) }
            if alternate.verified {
                used.insert(file.path.lowercased())
                try await keepDownload(movie, in: folder)
                report("skipped", movie, ["reason": "exists", "output": file.path], text: "Skipped: \(file.path) already exists.")
                return
            }
        }
        request.destinationURL = target
        request.reservedSibling = Self.reservationCheck(except: options.jobID)
        let placement: SPOfflinePlacement?
        let required = info.estimatedBytes(for: request)
        var originalSize: Int64 = 0
        if options.keepDownload, input?.isFileURL == false, try await savedDownload(movie, in: folder) == nil {
            originalSize = Self.attributes(movie)[.size] as? Int64 ?? 0
        }
        if let path {
            try destination.check((published == nil ? required : 0) + originalSize)
            placement = try SPOfflinePlacement(request: request)
            request.destinationURL = path
            request.replaceableFile = 0
        } else {
            placement = nil
            request.additionalBytes = originalSize
        }
        // Another job may have paused while we waited for the drive or read the source.
        guard try !JobStore.standard.reservesCheckpoint(at: target, except: options.jobID) else { throw refuse(pausedTarget) }
        let shape: [String: Any] = ["output": target.path, "dynamic_range": info.dynamicRange,
                                    "drops_dynamic_metadata": drops, "size": [Int(size.width), Int(size.height)], "fps": decimal(rate, places: 3)]
        let warning = drops ? " (\(info.dynamicRange), dynamic metadata will be lost)" : ""
        report("started", movie, shape, text: "Exporting \(movie.lastPathComponent) at \(Int(size.width))×\(Int(size.height)), \(OfflineExportName.rate(rate)) fps\(warning)")
        let started = Date.now
        let saved: URL, companions: [URL]
        if let path, let placement {
            var transfer: StagedMovie
            if let stage {
                transfer = stage
                droppedDynamicMetadata = stage.droppedDynamicMetadata
            } else {
                let (local, subtitles) = try await render(request, movie)
                // Preserve the handoff between local publication and the transfer receipt.
                preparingTransfer = true
                defer { preparingTransfer = false }
                transfer = try await StagedMovie(movie: local, subtitles: subtitles, droppedDynamicMetadata: droppedDynamicMetadata)
                stage = transfer
                kept = local
                try transfer.save(path)
            }
            let local = transfer.movie
            kept = local
            let prefixLength = local.deletingPathExtension().lastPathComponent.count + 1
            let suffixes = transfer.subtitles.map { String($0.lastPathComponent.dropFirst(prefixLength)) }
            (saved, companions) = try await deliverMovie(local, subtitles: transfer.subtitles, target: target) { source, proposed in
                if let previous = transfer.delivered[source] { return previous }
                guard transfer.fits(source) else { throw refuse(11) }
                let publication: SPOfflinePlacement
                if source == local { publication = placement }
                else {
                    let copy = SPOfflineRequest()
                    copy.sourceURL = movie
                    copy.destinationURL = proposed
                    copy.replaceableFile = 0
                    publication = try SPOfflinePlacement(request: copy)
                }
                let result = try await deliver(source, to: folder, placement: publication, network: true,
                                               fingerprint: transfer.hashes[source], subtitleSuffixes: source == local ? suffixes : [])
                transfer.deliver(source, as: result)
                if source == local {
                    self.saved = result
                    onEvent?("saved", ["output": result.path])
                }
                try transfer.save(path)
                return result
            }
            stage = transfer
        } else {
            (saved, companions) = try await render(request, movie)
            onEvent?("saved", ["output": saved.path])
        }
        self.saved = saved
        used.insert(saved.path.lowercased())
        try await atDestination(folder, movie, afterWait: {
            // A remote file may have been replaced while the receipt was waiting.
            try await stage?.verify()
        }) { volume in
            guard volume.network == destination.network else { throw TransferError.unavailable }
            try await Origin.finish(saved, subtitles: companions, recipe: origin, staged: stage, requested: target)
        }
        try await keepDownload(movie, in: folder)
        if let path {
            stage?.remove(path)
            kept = nil
        }
        let dropped = info.tracks.filter { $0.type != "video" && (!$0.isKept(in: options.codec) || request.slowdown > 1) }
            .map { trackFields($0).merging(["export": "drop"]) { $1 } }
        let lost = droppedDynamicMetadata ?? drops
        report("done", movie, shape.merging(["output": saved.path, "source_sha256": digest, "drops_dynamic_metadata": lost,
                                              "subtitles": companions.map(\.path), "dropped_tracks": dropped,
                                              "seconds": decimal(Date.now.timeIntervalSince(started), places: 1)]) { $1 },
               text: (["Saved \(saved.path)" + (lost && warning.isEmpty ? " (dynamic metadata was lost)" : "")]
                      + companions.map { "Saved \($0.path)" }).joined(separator: "\n"))
    }

    private static func attributes(_ url: URL) -> [FileAttributeKey: Any] {
        (try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path)) ?? [:]
    }

    private nonisolated static func reservationCheck(except jobID: String?) -> @Sendable (URL) -> NSNumber? {
        { candidate in
            guard let held = try? JobStore.standard.reservesCheckpoint(at: candidate, except: jobID) else { return nil }
            return NSNumber(value: held)
        }
    }

    private static func same(_ a: URL, _ b: URL) -> Bool {
        let a = attributes(a), b = attributes(b)
        return a[.systemFileNumber] as? Int == b[.systemFileNumber] as? Int && a[.systemNumber] as? Int == b[.systemNumber] as? Int
    }

    private func defaultFolder(_ movie: URL) -> URL {
        input?.isFileURL == false ? options.work : movie.deletingLastPathComponent()
    }

    private func atDestination<T>(_ folder: URL, _ movie: URL,
                                  afterWait: () async throws -> Void = {},
                                  _ operation: (Destination) async throws -> T) async throws -> T {
        var retry = DestinationRetry(minutes: options.wait)
        while true {
            try Task.checkCancellation()
            // What an earlier copy left behind would take the room for this one.
            PartialCopy.sweep(options.work)
            do {
                let destination = try Destination(folder)
                if retry.waited { try await afterWait() }
                return try await operation(destination)
            }
            catch is CancellationError { throw CancellationError() }
            catch {
                let failure = TransferError.receipt(error)
                guard failure == .unavailable else { throw failure }
                guard let delay = retry.delay(now: ProcessInfo.processInfo.systemUptime) else { throw TransferError.unavailable }
                report("waiting", movie, ["output": folder.path], text: "Waiting for \(folder.path)")
                try await Task.sleep(for: .seconds(delay))
            }
        }
    }

    private func deliver(_ source: URL, to folder: URL, placement: SPOfflinePlacement, network: Bool,
                         fingerprint: String? = nil, subtitleSuffixes: [String] = []) async throws -> URL {
        defer { PartialCopy.sweep(options.work) }
        return try await atDestination(folder, source) { volume in
            guard volume.network == network else { throw TransferError.unavailable }
            let partial = try PartialCopy(in: folder, work: options.work)
            defer { partial.close() }
            do {
                return try await volume.copy(source, through: partial.url, fingerprint: fingerprint) {
                    placement.publishTemporaryFile($0, subtitleSuffixes: subtitleSuffixes)
                }
            }
            catch is CancellationError { throw CancellationError() }
            catch let error as TransferError where [.space, .writing, .resultChanged].contains(error) { throw error }
            catch CocoaError.fileWriteOutOfSpace { throw TransferError.space }
            catch { throw network ? TransferError.unavailable : TransferError.writing }
        }
    }

    /// Reuse one pass for the export, a staged transfer and an optional copy of the download.
    private func sourceFingerprint(_ movie: URL) async throws -> String {
        if let fingerprint { return fingerprint }
        let value: String
        do { value = try await Origin.fingerprint(movie) }
        catch is CancellationError { throw CancellationError() }
        catch { throw NSError(domain: SPOfflineErrorDomain, code: 2) }
        fingerprint = value
        return value
    }

    private func savedDownload(_ movie: URL, in folder: URL) async throws -> URL? {
        let target = folder.appendingPathComponent(movie.lastPathComponent)
        guard let size = Self.attributes(movie)[.size] as? Int64 else { return nil }
        let hash = try await sourceFingerprint(movie)
        return try await atDestination(folder, movie) { _ in
            guard try Origin.existing(target)?.st_size == size, try Origin.read(target) == "download \(hash)",
                  try await Origin.fingerprint(target) == hash else { return nil }
            return target
        }
    }

    private func keepDownload(_ movie: URL, in folder: URL) async throws {
        guard options.keepDownload, input?.isFileURL == false else { return }
        let volume = try await atDestination(folder, movie) { $0 }
        if let earlier = try await savedDownload(movie, in: folder) {
            downloaded = earlier
            used.insert(earlier.path.lowercased())
            return
        }
        let request = SPOfflineRequest()
        request.sourceURL = movie
        request.destinationURL = folder.appendingPathComponent(movie.lastPathComponent)
        request.reservedSibling = Self.reservationCheck(except: options.jobID)
        guard try !JobStore.standard.reservesCheckpoint(at: request.destinationURL, except: options.jobID) else {
            throw NSError(domain: SPOfflineErrorDomain, code: pausedTarget)
        }
        request.replaceableFile = 0
        let placement = try SPOfflinePlacement(request: request)
        downloaded = try await deliver(movie, to: folder, placement: placement, network: volume.network)
        if let downloaded {
            used.insert(downloaded.path.lowercased())
            let hash = try await sourceFingerprint(movie)
            try await atDestination(folder, movie, afterWait: {
                guard try await Origin.fingerprint(downloaded) == hash else { throw TransferError.resultChanged }
            }) { current in
                guard current.network == volume.network else { throw TransferError.unavailable }
                try Origin.write("download \(hash)", to: downloaded)
            }
        }
    }

    private func render(_ request: SPOfflineRequest, _ movie: URL) async throws -> (URL, [URL]) {
        let job = SPOfflineRender(request: request)
        self.job = job
        paused = false
        defer { self.job = nil }
        if stopping { // The request came between reading and starting.
            if suspended { job.suspend() } else { job.cancel() }
        }
        var last = Date.now
        return try await withCheckedThrowingContinuation { done in
            job.start(progress: { progress in
                // Often enough to follow, rarely enough to keep an assistant's log short.
                guard !self.paused, Date.now.timeIntervalSince(last) >= (self.onEvent == nil ? 10 : 1) else { return }
                last = .now
                let percent = Int(progress.fraction * 100), left = progress.secondsRemaining
                self.report("progress", movie, ["fraction": decimal(progress.fraction, places: 3),
                                                "seconds_remaining": left >= 0 ? Int(left) : NSNull()],
                            text: "\(percent)%" + (left >= 0 ? ", about \(max(1, Int((left / 60).rounded()))) min left" : ""))
            }, completion: { error in
                self.droppedDynamicMetadata = job.droppedDynamicMetadata
                if let url = job.outputURL { done.resume(returning: (url, job.sidecarURLs)) }
                else { done.resume(throwing: error ?? CocoaError(.fileWriteUnknown)) }
            })
        }
    }
}

var arguments = Array(CommandLine.arguments.dropFirst())
let store = JobStore.standard
signal(SIGPIPE, SIG_IGN)
if arguments == ["--library-tick"] || arguments == ["library", "status"] {
    do {
        if arguments.first == "--library-tick" {
            try LibraryWorker.run()
        } else {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .secondsSince1970
            print(String(decoding: try encoder.encode(LibraryService.rows()), as: UTF8.self))
        }
        exit(0)
    } catch { note("odf: \(error.localizedDescription)"); exit(1) }
}
if arguments == ["--worker"] {
    Task { @MainActor in
        let activity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled], reason: "Exporting queued videos")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        do { try await store.work(); exit(0) }
        catch { note("Could not run the export queue."); exit(1) }
    }
    dispatchMain()
}
do {
    if let name = arguments.first, ["add", "jobs", "pause", "resume", "cancel", "retry", "clear"].contains(name) {
        exit(try manage(name, Array(arguments.dropFirst()), store: store))
    }
    if FileManager.default.fileExists(atPath: store.root.path) {
        try store.transaction { try store.launchIfNeeded() }
    }
} catch { note("odf: cannot access the job or start the worker."); exit(1) }
switch arguments.first {
case nil, "help", "--help", "-h": print(usage); exit(arguments.isEmpty ? 2 : 0)
case "--version", "version":
    let plist = Bundle.main.infoDictionary ?? [:]
    print("\(plist["CFBundleShortVersionString"] ?? "?") (\(plist["CFBundleVersion"] ?? "?"))")
    exit(0)
case "export", "info": break
case let other?: wrongUsage("unknown command \(other)")
}
let command = arguments.removeFirst()
let options = parse(command, arguments)
let exporter = Exporter(options)
let interrupts = [SIGINT, SIGTERM].map { number in
    signal(number, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
    source.setEventHandler { MainActor.assumeIsolated { exporter.stop(suspend: true) } }
    source.resume()
    return source
}
// Held until the process ends.
let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Exporting a video")
exporter.active = Task { @MainActor in
    let status = await exporter.run(command)
    output.async { exit(status) }
    if status == 130 { DispatchQueue.main.asyncAfter(deadline: .now() + 5) { exit(status) } }
    return status
}
withExtendedLifetime((interrupts, activity)) { dispatchMain() }
