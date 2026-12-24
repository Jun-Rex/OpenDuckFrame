// Drive the same main-thread callbacks as the player, in deterministic order.
@MainActor private final class SPActivityPrivacy {
    static let shared: SPActivityPrivacy? = SPActivityPrivacy()
    var count = 0
    func note(_ issue: ProductIssue) {
        precondition(issue.source == .file && issue.code == .fileEnhancement && (issue.cause == .engine || issue.cause == nil))
        count += 1
    }
}

private struct Profile: Equatable {
    var interpolationEnabled = true, scaleEnabled = true, outputFullscreen = false
    var interpolationEngineID = "apple.lowlatency", scaleEngineID = "apple.low-sr"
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
    var commitOK = true
    var variant: String?, pictures: Double?

    func workbenchPrepareFileLowLatency(completion: @escaping Reply) {
        provider = completion
        if let providerSync { completion(providerSync, "provider") }
    }
    func workbenchPrepareFileRife(modelID: String, quality: String, completion: @escaping Reply) { provider = completion }
    func workbenchPrepareFileDistil(completion: @escaping Reply) { provider = completion }
    func workbenchPrepareFileScaler(engine: String, variant: String, width: Int, height: Int, pictures: Double, completion: @escaping Reply) {
        self.variant = variant; self.pictures = pictures
        scaler = completion
        if let scalerSync { completion(scalerSync, "scaler") }
    }
    func workbenchCancelFileLanczosPreparation() { scalerCancels += 1 }
    func workbenchCancelFileRifePreparation() { providerCancels += 1 }
    func workbenchCommitFilePlan(interpolation: Bool, rife: Bool, cadence: Int,
                                 numerator: Int64, denominator: Int64, scaler: Bool) -> Bool {
        commits += 1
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
    var fileRate: Int?, rematchHz = 0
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
                first(failedStep != 1, "first")
                first(true, "") // A duplicate reply cannot stand in for the other stage.
                precondition(player.commits == 0 && workbench.filePreparing == (failedStep != 1))
                last(failedStep != 2, "last")
                last(true, "")
                precondition(!workbench.filePreparing)
                precondition(SPActivityPrivacy.shared?.count == (failedStep == 0 ? 0 : 1))
                if failedStep == 0 {
                    precondition(player.commits == 1 && player.outputs == 1 && workbench.fileApplied == workbench.profile)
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
            workbench.apply(player)
            player.provider!(true, "")
            precondition(!workbench.filePreparing && player.commits == 0 && workbench.detail == "scaler")
            player.providerSync = true
            player.scalerSync = true
            workbench.apply(player)
            precondition(player.commits == 1 && player.outputs == 1)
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
