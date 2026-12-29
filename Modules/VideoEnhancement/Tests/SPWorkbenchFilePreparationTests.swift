// Drive the same main-thread callbacks as the player, in deterministic order.
@MainActor private final class SPActivityPrivacy {
    static let shared: SPActivityPrivacy? = SPActivityPrivacy()
    var count = 0
    func note(_ issue: ProductIssue) {
        precondition(issue.source == .file && issue.code == .fileEnhancement && (issue.cause == .engine || issue.cause == nil))
        count += 1
    }
}

private let SPScaleNoteOutput = "output", SPScaleNoteFailed = "failed", SPScaleNoteSize = "size", SPScaleNoteUnsupported = "unsupported", SPScaleNoteFormat = "format"

private struct Profile: Equatable {
    let sourceKind = "file"
    let usesSpatialScaler = false
    var interpolationEnabled = true, scaleEnabled = true, outputFullscreen = false
    var interpolationEngineID = "apple.lowlatency", scaleEngineID = "apple.low-sr"
    var fileSpatialScaler: String?
    var selectedScaler: String { fileSpatialScaler ?? scaleEngineID }
    var filePriorityID: String?
    var filePriority: String { filePriorityID ?? "balanced" }
    var fileScaleVariant = "variant", modelID = "model", interpolationQuality = "normal"
    var outputWidth = 0, outputHeight = 0, outputDisplayID: UInt32 = 0
}

@MainActor enum EnhancementText {
    static func t(_ en: String, _ zh: String) -> String { en }
    static func runtime(_ value: String) -> String { value }
    static func english(_ value: String) -> String { value }
}

@MainActor private final class Player {
    typealias Reply = (Bool, String) -> Void
    var openMediaPath = "movie"
    var provider: Reply?, scaler: Reply?
    var providerSync: Bool?, scalerSync: Bool?
    var providerCancels = 0, scalerCancels = 0, commits = 0, outputs = 0
    var commitOK = true, committedScaler: Bool?
    var variant: String?, pictures: Double?, engine: String?, priority: String?

    var retainedDetail: Bool?
    func workbenchPrepareFileLowLatency(pictures: Double, preserveDetail: Bool, completion: @escaping Reply) {
        precondition(pictures == 2)
        retainedDetail = preserveDetail
        provider = completion
        if let providerSync { completion(providerSync, "provider") }
    }
    func workbenchPrepareFileRife(modelID: String, quality: String, completion: @escaping Reply) { provider = completion }
    func workbenchPrepareFileDistil(completion: @escaping Reply) { provider = completion }
    func workbenchPrepareFileScaler(engine: String, variant: String, width: Int, height: Int, pictures: Double, priority: String, completion: @escaping Reply) {
        self.variant = variant; self.pictures = pictures
        self.engine = engine; self.priority = priority
        scaler = completion
        if let scalerSync { completion(scalerSync, "scaler") }
    }
    func workbenchCancelFileLanczosPreparation() { scalerCancels += 1 }
    func workbenchCancelFileRifePreparation() { providerCancels += 1 }
    func workbenchCommitFilePlan(interpolation: Bool, rife: Bool, cadence: Int,
                                 numerator: Int64, denominator: Int64, scaler: Bool) -> Bool {
        commits += 1
        committedScaler = scaler
        return commitOK
    }
    func workbenchApplyFileOutput(displayID: UInt32, fullscreen: Bool, completion: Reply) {
        outputs += 1
        completion(true, "")
    }
}

@MainActor private final class Workbench {
    struct Label {
        enum Color { case labelColor, systemRed, systemOrange }
        var stringValue = "", textColor = Color.labelColor
    }
    var statusLabel = Label(), profile = Profile()
    var fileApplied: Profile? = Profile(scaleEnabled: false)
    var fileRate: Int?, rematchHz = 0, fileScaleFailure = ""
    var filePrepareToken: UInt64 = 0, fileOutputToken: UInt64 = 0
    var filePreparing = false, applyingFileSettings = false, fileApplyError = ""
    var startedFromPlayer = false
    var filePreparingPlayer: Player?, fileOutputPlayer: Player?, selection: Player?
    func selectedFilePlayer() -> Player? { selection }
    func outputScreen(for id: UInt32) -> Bool? { true }
    func persist() {}
    func refreshActions() {}
    func refreshPlanLabel() {}
    func fileStatus() -> String { "" }
    var detail = ""
    func explain(_ advice: (en: String, zh: String), detail: String) -> String { self.detail = detail; return advice.en }

    func apply(_ player: Player) {
        selection = player
        let mode = 2, numerator: Int64 = 0, denominator: Int64 = 1, pictures = 2.0
        let request = profile, planned = 2, rematching: Int? = nil
        let stays = rematching != nil || startedFromPlayer
        func unchanged() -> Bool { rematching != nil || profile == request }
        // ACTUAL_FILE_REQUEST
    }
}

@main private struct FilePreparationTests {
    @MainActor static func main() {
        for mode in [nil, "quality", "smooth"] {
            let workbench = Workbench(), player = Player()
            workbench.profile.scaleEnabled = false
            workbench.profile.filePriorityID = mode
            workbench.apply(player)
            precondition(player.retainedDetail == (mode != "smooth") && player.scaler == nil)
            player.provider!(true, "")
            precondition(player.commits == 1 && player.committedScaler == false)
        }
        for choice in ["metalfx.spatial", "lanczos"] {
            for mode in ["balanced", "quality", "smooth"] {
                let workbench = Workbench(), player = Player()
                workbench.profile.fileSpatialScaler = choice
                workbench.profile.filePriorityID = mode == "balanced" ? nil : mode
                workbench.apply(player)
                precondition(player.engine == choice && player.priority == mode)
                precondition(player.retainedDetail == (mode != "smooth"))
                player.scaler!(true, "")
                precondition(player.commits == 0)
                player.provider!(true, "")
                precondition(player.commits == 1 && player.committedScaler == true)
                precondition(workbench.fileApplied?.selectedScaler == choice)
            }
        }
        for interpolate in [true, false] {
            let workbench = Workbench(), player = Player()
            workbench.profile.interpolationEnabled = interpolate
            workbench.profile.scaleEngineID = "apple.video-sr"
            workbench.profile.outputWidth = 2147483648
            workbench.profile.outputHeight = 1207959552
            workbench.apply(player)
            if interpolate { player.provider!(true, "") }
            precondition(player.scaler == nil && !workbench.filePreparing)
            if interpolate {
                precondition(player.commits == 1 && player.committedScaler == false && workbench.fileScaleFailure == SPScaleNoteOutput)
            } else {
                precondition(player.commits == 0 && workbench.fileApplyError.contains("3840"))
            }
        }
        for providerFirst in [true, false] {
            for failedStep in [0, 1, 2] {
                let workbench = Workbench(), player = Player()
                workbench.profile.scaleEngineID = providerFirst ? "apple.low-sr" : "artcnn.c4f16"
                SPActivityPrivacy.shared?.count = 0
                let previous = workbench.fileApplied
                workbench.apply(player)
                precondition(player.provider != nil && player.scaler != nil, "Both Apple preparations must start before either callback")
                precondition(player.variant == workbench.profile.fileScaleVariant && player.pictures == 2)
                let first = providerFirst ? player.provider! : player.scaler!
                let last = providerFirst ? player.scaler! : player.provider!
                // Frame generation starts without an upscaler that failed.
                let withoutScaler = failedStep == (providerFirst ? 2 : 1)
                let fails = failedStep != 0 && !withoutScaler
                first(failedStep != 1, "first")
                first(true, "") // A duplicate reply cannot stand in for the other stage.
                precondition(player.commits == 0 && workbench.filePreparing == !(fails && failedStep == 1))
                last(failedStep != 2, "last")
                last(true, "")
                precondition(!workbench.filePreparing)
                precondition(SPActivityPrivacy.shared?.count == (fails ? 1 : 0))
                if !fails {
                    precondition(player.commits == 1 && player.outputs == 1 && workbench.fileApplied == workbench.profile)
                    precondition(player.committedScaler == !withoutScaler)
                    precondition(workbench.fileScaleFailure == (withoutScaler ? SPScaleNoteFailed : ""), "say why it is missing")
                } else {
                    precondition(player.commits == 0 && player.outputs == 0 && workbench.fileApplied == previous)
                    precondition(player.providerCancels == 1 && player.scalerCancels == 1)
                    precondition(workbench.detail == (failedStep == 1 ? "first" : "last"), "keep the engine's own text")
                    precondition(workbench.fileApplyError.contains("Try again"), "tell the viewer what to do")
                }
            }
        }

        do {
            let workbench = Workbench(), player = Player()
            player.providerSync = false
            workbench.apply(player)
            precondition(!workbench.filePreparing && player.scaler == nil && player.commits == 0)
            player.providerSync = nil
            player.scalerSync = false
            workbench.profile.outputWidth = 2560
            workbench.profile.outputHeight = 1440
            workbench.apply(player)
            player.provider!(true, "")
            precondition(player.commits == 1 && player.committedScaler == false && workbench.fileScaleFailure == SPScaleNoteOutput)
            // Alone, a failed upscaler leaves nothing to start.
            workbench.profile.interpolationEnabled = false
            workbench.apply(player)
            precondition(!workbench.filePreparing && player.commits == 1 && workbench.detail == "scaler")
            workbench.profile.interpolationEnabled = true
            player.providerSync = true
            player.scalerSync = true
            workbench.apply(player)
            precondition(player.commits == 2 && player.outputs == 2 && player.committedScaler == true && workbench.fileScaleFailure.isEmpty)
            // Seeking interrupts both, so nothing starts.
            player.scalerSync = nil
            workbench.apply(player)
            player.scaler!(false, "准备已取消，原设置保持不变。")
            precondition(!workbench.filePreparing && player.commits == 2)
        }

        // Trying again helps only when nothing about the movie or the Mac rules it out.
        for (message, note) in [("苹果实时超分不支持当前视频尺寸或倍率。", SPScaleNoteSize), ("低延迟超分需要 macOS 26 或更高版本。", SPScaleNoteUnsupported),
                                ("文件缩放需要已呈现的 8 位 SDR 或 10 位 BT.709 SDR 视频帧。", SPScaleNoteFormat),
                                ("文件 Apple 超分需要完整的 8 位 SDR 或 10 位 BT.709 SDR 视频帧及有效时间戳。", SPScaleNoteFormat),
                                ("文件 Apple 超分暂不支持这种色度采样位置，请保留原始画面格式。", SPScaleNoteFormat),
                                ("低延迟超分模型准备失败。", SPScaleNoteFailed)] {
            let workbench = Workbench(), player = Player()
            workbench.apply(player)
            player.provider!(true, "")
            player.scaler!(false, message)
            precondition(player.commits == 1 && workbench.fileScaleFailure == note, message)
        }

        for change in ["file", "player", "profile", "commit rejected"] {
            SPActivityPrivacy.shared?.count = 0
            let workbench = Workbench(), player = Player()
            let previous = workbench.fileApplied
            workbench.apply(player)
            player.scaler!(true, "")
            switch change {
            case "file": player.openMediaPath = "next"
            case "player": workbench.selection = Player()
            case "profile": workbench.profile.fileScaleVariant = "changed"
            default: player.commitOK = false
            }
            player.provider!(true, "")
            precondition(SPActivityPrivacy.shared?.count == (change == "commit rejected" ? 1 : 0))
            precondition(player.commits == (change == "commit rejected" ? 1 : 0) && player.outputs == 0)
            precondition(workbench.fileApplied == previous && player.providerCancels == 1 && player.scalerCancels == 1)
        }

        do {
            SPActivityPrivacy.shared?.count = 0
            let workbench = Workbench(), player = Player()
            workbench.apply(player)
            player.provider!(false, "准备已取消，原设置保持不变。")
            precondition(!workbench.filePreparing && workbench.fileApplyError.contains("interrupted"))
            precondition(SPActivityPrivacy.shared?.count == 0, "seeking during preparation is not an error")
        }

        do {
            let workbench = Workbench(), player = Player()
            workbench.apply(player)
            let oldProvider = player.provider!, oldScaler = player.scaler!
            workbench.filePreparing = false
            workbench.filePrepareToken += 1
            oldProvider(true, "")
            workbench.apply(player)
            oldScaler(false, "stale")
            precondition(workbench.filePreparing && workbench.fileApplyError.isEmpty && player.providerCancels == 0)
            player.provider!(true, "")
            player.scaler!(true, "")
            precondition(player.commits == 1 && player.outputs == 1)
        }

        do {
            // A click in the player enhances where it is and never moves its window.
            let workbench = Workbench(), player = Player()
            workbench.startedFromPlayer = true
            workbench.apply(player)
            player.provider!(true, "")
            player.scaler!(true, "")
            precondition(player.commits == 1 && player.outputs == 0 && !workbench.startedFromPlayer)
        }

        for (engine, scaler) in [("rife.metal", "apple.low-sr"), ("distildrba.coreml", "apple.low-sr"),
                                 ("apple.lowlatency", "apple.video-sr")] {
            let workbench = Workbench(), player = Player()
            workbench.profile.interpolationEngineID = engine
            workbench.profile.scaleEngineID = scaler
            workbench.apply(player)
            precondition(player.scaler == nil, "Other engine pairs must stay sequential")
            player.provider!(true, "")
            player.scaler!(true, "")
            precondition(player.commits == 1)
        }
        for (interpolate, scale) in [(true, false), (false, true), (false, false)] {
            let workbench = Workbench(), player = Player()
            workbench.profile.interpolationEnabled = interpolate
            workbench.profile.scaleEnabled = scale
            workbench.apply(player)
            precondition((player.provider != nil) == interpolate && (player.scaler != nil) == scale)
            player.provider?(true, "")
            player.scaler?(true, "")
            precondition(player.commits == 1 && player.outputs == 1)
        }
        print("Workbench file preparation passed (parallel Apple warmup, failures, stale replies, serial alternatives).")
    }
}
