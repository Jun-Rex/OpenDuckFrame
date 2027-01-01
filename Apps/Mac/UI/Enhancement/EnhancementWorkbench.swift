import AppKit
@preconcurrency import ApplicationServices
import CoreVideo
import Darwin
import Metal
import MetalFX
@preconcurrency import ScreenCaptureKit
import VideoToolbox

extension Notification.Name {
    static let odfMotionPlusChanged = Notification.Name("openduckframe.motionPlusChanged")
}

/// One place for the workbench type scale, spacing and surfaces.
private enum WorkbenchStyle {
    static let edge: CGFloat = 16
    static let gap: CGFloat = 12
    static let groupRadius: CGFloat = 14
    // Grouped workbench form: a centered band of rounded groups with inset rows.
    static let stageMargin: CGFloat = 20
    static let stageMaxWidth: CGFloat = 640
    static let groupSpacing: CGFloat = 12
    static let rowInset: CGFloat = 15
    static let rowPadding: CGFloat = 6
    static let rowHeight: CGFloat = 41
    static let controlWidth: CGFloat = 220
    static let selection = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(white: 0.44, alpha: 1) : .white
    }
    static var titleFont: NSFont { .systemFont(ofSize: 20, weight: .semibold) }
    static var brandFont: NSFont { .systemFont(ofSize: 13, weight: .semibold) }
    static var captionFont: NSFont { .systemFont(ofSize: 11) }
}

@MainActor enum EnhancementText {
    static let languageKey = "OpenDuckFrameWorkbenchLanguage"
    static var pairs: [String: (en: String, zh: String)] = [:]
    static var chinese: Bool {
        language(in: .standard)
    }
    static func language(in defaults: UserDefaults) -> Bool {
        if let preferred = defaults.string(forKey: languageKey) { return preferred == "zh" }
        return (AppLanguage.effectiveLanguage(for: AppLanguage.current) ?? "en").hasPrefix("zh")
    }
    static func setLanguage(_ language: String, in defaults: UserDefaults) {
        defaults.set(language == "zh" ? "zh" : "en", forKey: languageKey)
    }

    static func t(_ en: String, _ zh: String) -> String {
        pairs[en] = (en, zh); pairs[zh] = (en, zh)
        return chinese ? zh : en
    }
    static func translated(_ text: String, chinese: Bool) -> String {
        guard let pair = pairs[text] else { return text }
        return chinese ? pair.zh : pair.en
    }
    /// The note says why upscaling was left out. Without one the picture is large enough already.
    static func originalSizeStatus(interpolating: Bool, detecting: Bool = false, note: String = "") -> String {
        let size = t("Original size", "保留原尺寸")
        let reason = note.isEmpty ? size : runtime(note)
        if detecting { return t("Detecting frame rate", "正在识别帧率") + " · " + reason }
        if interpolating { return t("Frame generation", "正在补帧") + " · " + reason }
        if reason.hasPrefix(size + " · ") { return reason }
        return size + " · " + (note.isEmpty ? t("Upscaling skipped", "已跳过超分") : reason)
    }
    /// A playing movie. `scaling` is empty unless the upscaler runs, `rate` unless frame generation fell short.
    static func movieStatus(scaling: String, interpolating: Bool, originalSize: Bool, note: String, rate: String = "") -> String {
        let running: String
        if originalSize || (scaling.isEmpty && !note.isEmpty) { running = originalSizeStatus(interpolating: interpolating, note: note) }
        else if !scaling.isEmpty { running = scaling }
        else { running = interpolating || rate.isEmpty ? t("Frame generation on", "正在补帧") : "" }
        return [running, rate].filter { !$0.isEmpty }.joined(separator: " · ")
    }
    /// This Mac could not carry the rate a movie was asked for, and plays it at a lower one for now.
    static func reducedRate(from wanted: Double, to rate: Double, source: Double) -> String {
        let goal = WorkbenchRate.formatted(wanted), now = WorkbenchRate.formatted(rate)
        return rate > source
            ? t("This Mac can't keep up with \(goal) FPS, so it runs at \(now) and tries again later", "电脑跟不上 \(goal) 帧，先补到 \(now) 帧，稍后自动再试")
            : t("This Mac can't keep up with \(goal) FPS, so it plays the original rate and tries again later", "电脑跟不上 \(goal) 帧，先按原帧率播放，稍后自动再试")
    }
    static let budgetWarningText = (zh: "电脑跟不上目标帧率，部分画面会保持原画。可降低倍率，或用「框选区域」只增强一部分。",
                                    en: "This Mac can't keep up with the target rate, so some frames stay original. Try a lower multiplier, or Select Area to enhance only a part.")
    static var gameOriginalSize: String {
        t("Original size · Upscaling will resume automatically", "暂用原尺寸，稍后自动重试放大。")
    }
    static let gameRestText = (zh: "电脑暂时跟不上，先放原画面，稍后自动再试。也可以用「框选区域」只增强一部分。",
                               en: "This Mac can't keep up, so it shows the original for now and tries again later. Or use Select Area to enhance only a part.")
    static func runtime(_ value: String) -> String { runtime(value, chinese: chinese) }
    static func english(_ value: String) -> String { runtime(value, chinese: false) }
    private static func runtime(_ value: String, chinese: Bool) -> String {
        if value == "已暂停放大，稍后自动重试" {
            return chinese ? value : "Upscaling paused. The app will retry automatically."
        }
        if value == LiveRuntimeStatus.interactiveBudgetWarning || value == budgetWarningText.zh || value == budgetWarningText.en {
            return chinese ? budgetWarningText.zh : budgetWarningText.en
        }
        if [LiveRuntimeStatus.gameRestWarning, gameRestText.zh, gameRestText.en].contains(value) {
            return chinese ? gameRestText.zh : gameRestText.en
        }
        let messages: [(String, String)] = [
            ("正在捕获", "Capturing"), ("正在捕获（BGRA，将转换）", "Capturing (BGRA)"),
            ("增强运行", "Enhancement running"), ("缩放运行", "Scaling"),
            ("预览原画面", "Original preview"), ("来源已接入", "Source connected"),
            ("正在准备引擎", "Preparing engine"), ("准备引擎", "Preparing engine"),
            ("计划已记下，等到来源画面后准备引擎", "Waiting for source frames to prepare the engine"),
            ("计划已接受，等到来源画面后准备引擎", "Waiting for source frames to prepare the engine"),
            ("已停止", "Stopped"), ("来源中断", "Source interrupted"),
            ("请重新选择窗口或显示器", "Choose a window or display again"),
            ("增强区域必须位于来源内容范围内，请重新框选。", "Select an area inside the source again."),
            ("无法确认来源内容的位置，请重新选择窗口或显示器。", "The source position is unknown. Choose the window or display again."),
            ("增强区域至少需要 160 × 90 像素，请扩大选区。", "Select an area of at least 160×90 pixels."),
            ("已取消选择", "Selection cancelled"), ("帧率请求无效", "Invalid frame rate"),
            ("不能选择本应用的窗口或输出画面", "Choose a window outside this app"),
            ("Apple 视频超分暂不支持同时插帧，请先关闭帧生成。", "Apple video super-resolution currently requires frame generation to be off."),
            ("DistilDRBA 当前支持 720p 来源和 X2。", "DistilDRBA currently supports 720p sources at X2."),
            ("倍率只接受 X2、X3、X4", "Choose X2, X3, or X4."),
            ("自定义帧率的分子和分母都要大于 0", "The custom frame rate numerator and denominator must be positive."),
            ("RIFE 只处理 8 位 SDR，HDR 已停用", "RIFE supports 8-bit SDR; HDR is not enhanced."),
            ("HDR 捕获未增强", "HDR capture is not enhanced."),
            ("低延迟不能表达固定帧率里的任意相位。请改用 Apple 帧率转换，或改成 X2 / X4。", "For a fixed frame rate, use Apple frame-rate conversion, or choose X2 / X4."),
            ("低延迟只提供 1/2，或 1/4、1/2、3/4。X3 的 1/3 和 2/3 不会被改写，可改用 Apple 帧率转换。", "Low-latency interpolation supports X2 or X4; use Apple frame-rate conversion for X3."),
            ("这台 Mac 跟不上这个尺寸的超分", "This Mac can't upscale this size fast enough"),
            ("这个画面尺寸不能超分", "This picture size can't be upscaled"),
            ("超分做不出所选的输出尺寸，可改成自动", "The upscaler can't produce the chosen output size. Try Automatic"),
            ("这台 Mac 用不了所选的超分", "This Mac can't use the selected upscaler"),
            ("这种画面格式不能超分", "This picture format can't be upscaled"),
            ("超分没能启动，可再试一次", "Upscaling didn't start. Try again"),
            ("超分中途停了，可再试一次", "Upscaling stopped. Try again"),
            ("该动画超分当前使用 2× 来源尺寸。", "This animation scaler currently uses 2× the source size."),
            ("苹果超分不支持当前输入尺寸或输出倍率，请缩小超分输入尺寸并选择自动输出。", "Apple super resolution does not support this input or output. Reduce the SR input size and choose automatic output."),
            ("正在准备苹果视频超分模型，可能需要下载", "Preparing the Apple video super resolution model; a download may be needed"),
            ("苹果视频超分不支持当前输入尺寸或倍率。", "Apple video super resolution does not support this input or factor."),
            ("苹果视频超分的实时输出尺寸过大，请选择自动输出或更小尺寸。", "The live Apple video super resolution output is too large. Choose automatic or a smaller output."),
            ("苹果实时超分不支持当前视频尺寸或倍率。", "Apple real-time super resolution does not support this video size or factor."),
            ("准备失败，仍使用上一份可用计划", "Preparation failed; the previous plan remains active."),
            ("引擎还没有准备好", "The engine is not ready yet."),
            ("输出尺寸无效", "Invalid output size."),
            ("这台 Mac 不支持 Apple 帧率转换", "This Mac does not support Apple frame-rate conversion."),
            ("这台系统没有 Apple 低延迟插帧", "Apple low-latency interpolation is unavailable on this system."),
            ("游戏预测或高倍率只支持关闭缩放或使用自动尺寸的空间缩放", "For higher game multipliers or prediction, turn scaling off or choose a spatial scaler with automatic output size."),
            ("鼠标辅助仅适用于所选游戏窗口", "Select the game window to use mouse controls."),
            ("游戏预测比例必须在 0% 到 100% 之间", "Choose a prediction target between 0% and 100%."),
            ("游戏预测未能启动，请切换到普通游戏模式", "Game prediction couldn't start. Switch to Game."),
            ("游戏预测已停止，已恢复普通游戏补帧", "Prediction stopped. Standard game interpolation resumed."),
            ("来源窗口尺寸计划无效或缺少已确认的窗口身份。", "Couldn't verify the source window or its size. Select the window again."),
            ("来源窗口模式需要匹配的 2× 输出尺寸。", "Set the output to twice the source window size."),
            ("输出尺寸超过本轮 3840×2160 预算", "Choose an output size up to 3840×2160."),
            ("纹理缓存创建失败", "Couldn't create the texture cache."),
            ("这台 Mac 不支持 MetalFX 空间缩放", "This Mac doesn't support MetalFX spatial upscaling."),
            ("MetalFX 空间缩放器创建失败", "Couldn't start the MetalFX spatial upscaler."),
            ("Lanczos 着色器不可用", "The Lanczos shader is unavailable."),
            ("缩放创建失败", "Couldn't start the scaler."),
            ("超分输入缩放创建失败", "Couldn't prepare input resizing for super resolution."),
            ("超分输入缩放失败", "Couldn't resize the input for super resolution."),
            ("这一段原帧间隔需要超过 3 张插帧，已暂时保持原画面；可降低目标帧率。", "This source interval needs more than 3 interpolated frames, so the original is held; lower the target rate."),
            ("文件缩放当前需要已打开的 SDR 视频。", "File scaling requires an open SDR video."),
            ("文件缩放准备失败。", "File scaling preparation failed."),
            ("文件缩放准备任务繁忙。", "File scaling preparation is busy."),
            ("文件缩放处理失败。", "File scaling failed."),
            ("文件超分需要有效的偶数输出尺寸，最高 3840×2160。", "File super resolution needs even output dimensions up to 3840×2160."),
            ("文件 Apple 超分需要完整的 8 位 SDR 或 10 位 BT.709 SDR 视频帧及有效时间戳。", "Apple real-time SR needs a full 8-bit SDR or 10-bit BT.709 SDR frame with a valid timestamp."),
            ("文件 Apple 超分暂不支持这种色度采样位置，请保留原始画面格式。", "Apple real-time SR doesn't support this chroma layout. Keep the original picture format."),
            ("Apple 超分需要保持来源宽高比。 ", "Apple real-time SR needs the original aspect ratio."),
            ("Apple 视频超分需要设备支持的整数倍率和来源宽高比。", "Apple video SR needs a supported whole-number scale factor and the original aspect ratio."),
            ("无法准备文件超分输出格式转换。 ", "Couldn't prepare the output format conversion for file upscaling."),
            ("文件 Apple 视频超分（逐帧实验）需要完整的 SDR 8 位 NV12、支持的 601/709 色彩和有效时间戳。", "Experimental frame-by-frame Apple video SR needs full 8-bit NV12 SDR frames, BT.601 or BT.709 color and valid timestamps."),
            ("文件 Apple 超分失败。", "Apple file super resolution failed."),
            ("文件 Apple 超分输出格式转换失败。", "Apple file super resolution output conversion failed."),
            ("文件插帧运行中。", "File frame generation is active."),
            ("文件插帧需要已打开的 SDR 视频帧。", "Open an SDR video frame before applying frame generation."),
            ("文件插帧准备失败。", "File frame generation could not be prepared."),
            ("文件低延迟插帧当前需要完整的 SDR 8 位 NV12 和 BT.709 色彩。", "Low-latency frame generation needs full 8-bit NV12 SDR frames with BT.709 color."),
            ("文件 RIFE 的视频尺寸最高 1920×1080，且须为偶数。", "File RIFE supports even dimensions up to 1920×1080."),
            ("文件 RIFE 需要完整 SDR 8 位 NV12 帧和已知色彩信息。", "File RIFE needs uncropped SDR 8-bit NV12 and known color information."),
            ("DistilDRBA 文件插帧只支持 1280×720 的视频尺寸。", "DistilDRBA supports 1280×720 files only."),
            ("DistilDRBA 文件插帧需要 SDR 8 位 NV12 和 BT.709 色彩。", "DistilDRBA needs SDR 8-bit NV12 in BT.709."),
            ("所选 RIFE 模型不可用。", "The selected RIFE model is unavailable."),
            ("所选 RIFE 质量档位不可用。", "The selected RIFE quality is unavailable."),
            ("RIFE 模型准备失败。", "RIFE model preparation failed."),
            ("RIFE 色彩转换准备失败。", "RIFE color conversion preparation failed."),
            ("RIFE 预检任务繁忙。", "RIFE preflight is busy."),
            ("RIFE 帧对的格式或色彩信息不兼容。", "The RIFE source frames have incompatible formats or color information."),
            ("RIFE 输入画面分配失败。", "RIFE input allocation failed."),
            ("RIFE 输入格式转换失败。", "RIFE input conversion failed."),
            ("RIFE 输出画面分配失败。", "RIFE output allocation failed."),
            ("RIFE 输出格式转换失败。", "RIFE output conversion failed."),
            ("RIFE 暂时无法接收任务。", "RIFE cannot accept another task right now."),
            ("文件插帧没有返回结果。", "The file frame generator returned no output."),
            ("无法确定或设置文件的色彩矩阵。", "The file color matrix is missing or unavailable."),
            ("无法确定或设置文件的色彩信息。", "The file color information is missing or unavailable."),
            ("动画超分使用来源尺寸的 2× 输出。", "Animation super resolution outputs twice the source dimensions."),
            ("动画超分需要完整的 SDR 8 位 NV12 帧和有效时间戳。", "Animation super resolution needs full SDR 8-bit NV12 frames and valid timestamps."),
            ("动画超分需要偶数输入尺寸，2× 输出最高 3840×2160。", "Animation super resolution requires even input dimensions and outputs up to 3840×2160."),
            ("当前安装包的 Real-CUGAN 运行库需要 macOS 27，或模型、运行库缺失。", "This Real-CUGAN runtime requires macOS 27, or its model or runtime is missing."),
            ("文件 Lanczos 当前需要已打开的 SDR 视频。", "File Lanczos requires an open SDR video."),
            ("文件 Lanczos 需要 SDR 的 8 位 NV12 或 10 位 BT.709 视频。", "Lanczos needs 8-bit NV12 or 10-bit BT.709 SDR video."),
            ("10 位文件插帧需要色彩信息完整的 BT.709 SDR 视频。", "10-bit frame generation needs BT.709 SDR video with complete color metadata."),
            ("所选文件缩放引擎尚未接入。", "The selected scaler is unavailable for file playback."),
            ("文件缩放需要已呈现的 8 位 SDR 或 10 位 BT.709 SDR 视频帧。", "Scaling needs a displayed 8-bit SDR or 10-bit BT.709 SDR frame."),
            ("无法准备文件缩放所需的视频帧。", "Couldn't prepare a video frame for scaling."),
            ("设备不支持 MetalFX 或文件输出尺寸无效。", "MetalFX is unavailable on this Mac or can't use this output size."),
            ("MetalFX 文件缩放准备失败。", "Couldn't prepare MetalFX for file playback."),
            ("MetalFX 纹理分配失败。", "Couldn't allocate the MetalFX texture."),
            ("MetalFX 需要完整的 SDR 视频帧、有效时间戳和受支持的色彩标记。", "MetalFX needs full SDR frames, valid timestamps and supported color metadata."),
            ("MetalFX 画面分配失败。", "Couldn't allocate the MetalFX frame."),
            ("MetalFX 色彩转换准备失败。", "Couldn't prepare MetalFX color conversion."),
            ("MetalFX 指令创建失败。", "Couldn't create a MetalFX command."),
            ("MetalFX 输入转换失败。", "Couldn't convert the MetalFX input."),
            ("MetalFX 输出转换失败。", "Couldn't convert the MetalFX output."),
            ("MetalFX GPU 处理失败。", "MetalFX GPU processing failed."),
            ("文件 Lanczos 暂不支持带裁切区域的视频。", "File Lanczos does not yet support cropped video frames."),
            ("文件 Lanczos 暂不支持这种色度采样位置，请保留原始画面格式。", "Lanczos doesn't support this chroma layout. Keep the original picture format."),
            ("设备不支持或输出尺寸无效（须为偶数，最高 3840×2160）。", "Device unsupported or invalid output size (even dimensions up to 3840×2160)."),
            ("Lanczos 图像处理器准备失败。", "Lanczos image processor could not be prepared."),
            ("无法分配缩放输出。", "Could not allocate the scaled output."),
            ("无法创建缩放纹理或 GPU 命令。", "Could not create scaling textures or GPU commands."),
            ("Lanczos GPU 处理失败。", "Lanczos GPU processing failed."),
            ("准备已取消，原设置保持不变。", "Preparation was cancelled; the previous settings remain."),
            ("文件 Lanczos 准备失败。", "File Lanczos preparation failed."),
            ("文件 Lanczos 准备任务繁忙。", "File Lanczos preparation is busy."),
        ]
        for (zh, en) in messages {
            if value == zh || value == en { return chinese ? zh : en }
        }
        let prefixes: [(String, String)] = [("捕获没有开始：", "Capture could not start: "), ("选择器没有打开：", "Picker could not open: "), ("来源中断：", "Source interrupted: ")]
        for (zh, en) in prefixes {
            if value.hasPrefix(zh) { return chinese ? value : en + value.dropFirst(zh.count) }
            if value.hasPrefix(en) { return chinese ? zh + value.dropFirst(en.count) : value }
        }
        return value
    }
}

enum RateRequest: Codable, Equatable {
    case fixedFPS(numerator: Int64, denominator: Int64)
    case multiplier(Int)

    private enum CodingKeys: String, CodingKey { case kind, numerator, denominator, multiplier }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .fixedFPS(numerator, denominator):
            try container.encode("fixedFPS", forKey: .kind)
            try container.encode(numerator, forKey: .numerator)
            try container.encode(denominator, forKey: .denominator)
        case let .multiplier(value):
            try container.encode("multiplier", forKey: .kind)
            try container.encode(value, forKey: .multiplier)
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .kind) {
        case "fixedFPS":
            self = .fixedFPS(numerator: try container.decode(Int64.self, forKey: .numerator),
                             denominator: try container.decode(Int64.self, forKey: .denominator))
        case "multiplier":
            let value = try container.decode(Int.self, forKey: .multiplier)
            guard value == 2 || value == 3 || value == 4 else { throw DecodingError.dataCorruptedError(forKey: .multiplier, in: container, debugDescription: "multiplier") }
            self = .multiplier(value)
        default:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "kind")
        }
    }
}

/// Controls describe a request. Only presentation statistics describe actual output.
enum WorkbenchRate {
    static let presets: [Int64] = [24, 25, 30, 50, 60, 90, 120]
    static let fixedTag = 0
    static let displayTag = 1
    static let fileFPSLimit = 240.0

    /// `matching` offers the display's own rhythm. It needs the frame rate of the video itself.
    static func segments(engine: String, source: String, matching: Bool, game: Bool = false) -> [Int] {
        guard engine == "apple.lowlatency" else { return [2, 3, 4, fixedTag] }
        if game && source != "file" { return [2, 3, 4] }
        return (matching ? [displayTag] : []) + (source == "file" ? [2] : [2, 4])
    }

    static func lowLatencyModel(for rate: RateRequest) -> String {
        rate == .multiplier(2) ? "vt.llfi.temporal.1" : "vt.llfi.temporal.2"
    }

    static func target(_ rate: RateRequest, input: Double?) -> Double? {
        switch rate {
        case .multiplier(let value):
            guard let input, input.isFinite, input > 0 else { return nil }
            return input * Double(value)
        case let .fixedFPS(n, d):
            guard n > 0, d > 0 else { return nil }
            return Double(n) / Double(d)
        }
    }

    // Once cadence detection owns the timeline, desktop updates (controls,
    // cursor motion, idle captures) no longer define the requested rate.
    static func liveInput(_ stats: [String: Any], automatic: Bool) -> Double? {
        LiveFPSOverlay.input(stats, automatic: automatic)
    }

    static func fileAllows(_ rate: RateRequest, input: Double) -> Bool {
        guard case .fixedFPS = rate else { return true }
        guard input.isFinite, input > 0, let target = target(rate, input: input), target <= fileFPSLimit else { return false }
        // 23.976 reaches 120 as well, the same as in the player.
        return target <= input * 5 + 0.01 || (target == 5 * input.rounded() && abs(target * 1000 / 1001 - input * 5) <= 0.01)
    }

    static func formatted(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...2)).grouping(.never))
    }
}

struct EnhancementCountdown {
    private(set) var token: UInt64 = 0
    private(set) var remaining = 0
    var active: Bool { remaining > 0 }
    mutating func begin(seconds: Int = 3) -> UInt64? {
        guard !active else { return nil }
        token &+= 1; remaining = seconds; return token
    }
    mutating func cancel() { token &+= 1; remaining = 0 }
    mutating func tick(_ candidate: UInt64) -> Int? {
        guard active, candidate == token else { return nil }
        remaining -= 1
        return remaining
    }
}

enum FPSPreference {
    private static let key = "OpenDuckFrameShowFPS"
    static func enabled(in defaults: UserDefaults) -> Bool { defaults.bool(forKey: key) }
    static func set(_ value: Bool, in defaults: UserDefaults) { defaults.set(value, forKey: key) }
}

enum EnhancementDelayPreference {
    private static let key = "OpenDuckFrameEnhancementDelaySeconds"
    static let presets = [3, 5, 10]
    static func seconds(in defaults: UserDefaults) -> Int {
        guard defaults.object(forKey: key) != nil else { return 3 }
        return min(20, max(1, defaults.integer(forKey: key)))
    }
    static func set(_ seconds: Int, in defaults: UserDefaults) {
        defaults.set(min(20, max(1, seconds)), forKey: key)
    }
}

enum FPSPresentation {
    static func rate(_ value: Double?, observing: Bool, now: TimeInterval, receipt: TimeInterval) -> Double? {
        guard observing, receipt > 0, now >= receipt, now - receipt < 1.5,
              let value, value.isFinite, value > 0 else { return nil }
        return value
    }
}

enum R7ContentChangeEvidence {
    static func isFresh(now: UInt64, host: UInt64, numer: UInt32, denom: UInt32,
                        generation: UInt64, config: UInt64, epoch: UInt64,
                        evidenceGeneration: UInt64, evidenceConfig: UInt64, evidenceEpoch: UInt64,
                        snapshotStale: Bool) -> Bool {
        guard !snapshotStale, host > 0, now >= host, denom > 0, epoch > 0,
              generation == evidenceGeneration, config == evidenceConfig, epoch == evidenceEpoch else { return false }
        let ageSeconds = Double(now - host) * Double(numer) / Double(denom) / 1_000_000_000
        return ageSeconds <= 1.5
    }
}

enum FooterMetrics {
    // Keep each measurement with its label and units. On narrow panels the
    // output and interpolation sizes share a row, then the rate and coverage.
    static func fileLines(output: String, processing: String, rate: String, coverage: String, lag: String,
                          fits: (String) -> Bool) -> (text: String, detail: String) {
        func row(_ fields: String...) -> String {
            fields.filter { !$0.isEmpty }.joined(separator: " · ")
        }
        let detail = row(output, processing, rate, coverage, lag)
        if fits(detail) { return (detail, detail) }
        let picture = row(output, processing)
        let cadence = row(rate, coverage)
        let withDelay = row(picture, lag)
        let lines = fits(withDelay) ? [withDelay, cadence] : [picture, fits(row(cadence, lag)) ? row(cadence, lag) : cadence]
        return (lines.filter { !$0.isEmpty }.joined(separator: "\n"), detail)
    }

    @MainActor static func fileCoverage(_ fraction: Double, guided: Bool, reduced: Double, source: Double) -> String {
        guard fraction.isFinite, (0...1).contains(fraction), reduced <= 0 || reduced > source else { return "" }
        let format: String
        if guided {
            format = EnhancementText.t("GPU-assisted · %.0f%% coverage", "GPU 辅助 · 覆盖率 %.0f%%")
        } else if reduced > 0 {
            format = EnhancementText.t("Current rate · %.0f%% coverage", "当前帧率下覆盖率 %.0f%%")
        } else {
            format = EnhancementText.t("Frame generation coverage %.0f%%", "补帧覆盖率 %.0f%%")
        }
        return String(format: format, fraction * 100)
    }

    @MainActor static func processing(_ inference: CGSize, source: (Int, Int)) -> String {
        guard inference.width > 0, inference.height > 0, source.0 > 0, source.1 > 0,
              Int(inference.width) < source.0 || Int(inference.height) < source.1 else { return "" }
        return EnhancementText.t("Interpolation", "补帧计算") + " \(Int(inference.width))×\(Int(inference.height))"
    }

    @MainActor static func timing(_ stats: [String: Any]) -> String {
        guard stats["outputPresentationUntimed"] as? Bool != true,
              let p95 = stats["intervalP95Ms"] as? Double, let max = stats["intervalMaxMs"] as? Double,
              p95.isFinite, max.isFinite, p95 > 0, max >= p95 else { return "" }
        let format = EnhancementText.t("95%% of frame gaps ≤ %.1f ms · Longest %.1f ms",
                                       "95%% 帧间隔 ≤ %.1f 毫秒 · 最长 %.1f 毫秒")
        return String(format: format, ceil(p95 * 10) / 10, ceil(max * 10) / 10)
    }

    @MainActor static func output(_ rate: Double?, untimed: Bool) -> String {
        if untimed { return EnhancementText.t("Output — (no frame timing)", "输出 —（无显示时间）") }
        return rate.map { String(format: EnhancementText.t("Output %.1f FPS", "输出 %.1f FPS"), $0) }
            ?? EnhancementText.t("Output — FPS", "输出 — FPS")
    }
    static func lines(target: String, output: String, generation: String, budget: String,
                      stalled: String, overdue: String, supplemental: [String]) -> (primary: String, secondary: String) {
        let primary = [target, output, generation].filter { !$0.isEmpty }.joined(separator: " · ")
        let secondary = ([budget, stalled, overdue] + supplemental).filter { !$0.isEmpty }.joined(separator: " · ")
        return (primary, secondary)
    }
}

struct R7PresentationHealth {
    private(set) var stallSeconds = 0
    private(set) var recoveryAttempted = false
    private var generation: UInt64?
    private var config: UInt64?
    private var lastAccepted: UInt64?
    private var lastPresented: UInt64?
    private var lastUntimedSequence: UInt64 = 0

    mutating func reset() { self = R7PresentationHealth() }

    mutating func observe(generation: UInt64, config: UInt64, running: Bool, visible: Bool,
                          accepted: UInt64, presented: UInt64, changingContent: Bool,
                          untimedSequence: UInt64 = 0) -> (firstStall: Bool, rearm: Bool) {
        guard running else { reset(); return (false, false) }
        if self.generation != generation || self.config != config ||
            (lastAccepted != nil && accepted < lastAccepted!) || (lastPresented != nil && presented < lastPresented!) {
            reset()
            self.generation = generation
            self.config = config
        }
        let untimedProgress = untimedSequence > lastUntimedSequence
        lastUntimedSequence = untimedSequence
        guard let previousAccepted = lastAccepted, let previousPresented = lastPresented else {
            lastAccepted = accepted; lastPresented = presented
            return (false, false)
        }
        if presented > previousPresented { recoveryAttempted = false }
        if visible && accepted > previousAccepted && presented == previousPresented && !untimedProgress {
            stallSeconds += 1
        } else { stallSeconds = 0 }
        let firstStall = stallSeconds == 3
        let rearm = stallSeconds >= 3 && changingContent && !recoveryAttempted
        if rearm { recoveryAttempted = true }
        lastAccepted = accepted; lastPresented = presented
        return (firstStall, rearm)
    }
}

// Explicit diagnostic only. AX is queried on a worker, never in the tap callback.
enum P1AXInvestigation {
    static func rectMatches(_ a: CGRect, _ b: CGRect) -> Bool {
        [a.minX-b.minX, a.minY-b.minY, a.width-b.width, a.height-b.height].allSatisfy { $0.isFinite && abs($0) <= 2 }
    }
    static func uniqueGeometry(total: Int, readable: Int, matches: Int, listSucceeded: Bool) -> Bool {
        listSucceeded && total <= 8 && total == readable && matches == 1
    }
    private static func attribute(_ element: AXUIElement, _ name: String) -> (AXError, CFTypeRef?) {
        var value: CFTypeRef?; let code = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        return (code, value)
    }
    private static func rect(_ element: AXUIElement) -> CGRect? {
        let (_, pv) = attribute(element, kAXPositionAttribute as String)
        let (_, sv) = attribute(element, kAXSizeAttribute as String)
        guard let pv, let sv, CFGetTypeID(pv) == AXValueGetTypeID(), CFGetTypeID(sv) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero; var s = CGSize.zero
        guard AXValueGetValue(unsafeDowncast(pv, to: AXValue.self), .cgPoint, &p), AXValueGetValue(unsafeDowncast(sv, to: AXValue.self), .cgSize, &s),
              p.x.isFinite, p.y.isFinite, s.width.isFinite, s.height.isFinite, s.width > 0, s.height > 0 else { return nil }
        return CGRect(origin: p, size: s)
    }
    static func inspect(pid: pid_t, targetBounds: CGRect, source: CGRect) -> Data {
        let app = AXUIElementCreateApplication(pid), system = AXUIElementCreateSystemWide()
        _ = AXUIElementSetMessagingTimeout(app, 0.2) // system-wide timeout would alter this process globally
        let (listCode, listValue) = attribute(app, kAXWindowsAttribute as String)
        let windows = listValue as? [AXUIElement]
        let bounded = windows != nil && windows!.count <= 8
        var matches: [AXUIElement] = []; var readable = 0
        if bounded, let windows {
            for window in windows {
                _ = AXUIElementSetMessagingTimeout(window, 0.2)
                if let bounds = rect(window) { readable += 1; if rectMatches(bounds, targetBounds) { matches.append(window) } }
            }
        }
        let unique = uniqueGeometry(total: windows?.count ?? 0, readable: readable, matches: matches.count, listSucceeded: listCode == .success && bounded)
        let selected = unique ? matches.first : nil
        let positions: [(String, CGFloat, CGFloat)] = [("upperLeft",0.02,0.02),("center",0.5,0.5),("right",0.75,0.5)]
        var points: [[String: Any]] = []
        for (name, x, y) in positions {
            let pt = CGPoint(x: source.minX + source.width*x, y: source.minY + source.height*y)
            var hit: AXUIElement?
            let code = AXUIElementCopyElementAtPosition(system, Float(pt.x), Float(pt.y), &hit)
            var row: [String: Any] = ["point": name, "position": [pt.x,pt.y], "status": code.rawValue, "association": "unknown"]
            if let hit, code == .success {
                _ = AXUIElementSetMessagingTimeout(hit, 0.2)
                var hitPID: pid_t = 0; let pidStatus = AXUIElementGetPid(hit, &hitPID)
                row["pidStatus"] = pidStatus.rawValue
                if pidStatus == .success { row["pid"] = hitPID }
                let (roleStatus, role) = attribute(hit, kAXRoleAttribute as String)
                row["roleStatus"] = roleStatus.rawValue
                if let role = role as? String { row["role"] = role }
                let (windowStatus, value) = attribute(hit, kAXWindowAttribute as String)
                row["windowStatus"] = windowStatus.rawValue
                let window: AXUIElement? = (role as? String) == (kAXWindowRole as String) ? hit :
                    value.flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? unsafeDowncast($0, to: AXUIElement.self) : nil }
                if let window {
                    _ = AXUIElementSetMessagingTimeout(window, 0.2)
                    let (roleStatus, windowRole) = attribute(window, kAXRoleAttribute as String)
                    row["windowRoleStatus"] = roleStatus.rawValue
                    if let role = windowRole as? String { row["windowRole"] = role }
                    if let frame = rect(window) { row["windowBounds"] = [frame.minX,frame.minY,frame.width,frame.height] }
                    if let selected, pidStatus == .success {
                        row["association"] = hitPID == pid && CFEqual(window, selected) ? "unique_geometry_matched_ax_window" : "other_or_different_window"
                    }
                }
            }
            points.append(row)
        }
        let result: [String: Any] = ["scope":"AX z-order observation only; not a mouse-delivery receipt", "windowListStatus":listCode.rawValue,
            "windowCount":windows?.count ?? 0, "windowListBounded":bounded, "windowBoundsReadable":readable, "matchingWindowCount":matches.count,
            "uniqueGeometryAssociation":selected != nil, "associationScope":"geometry and AX identity only; CGWindowID linkage is not independently verified", "points":points]
        return (try? JSONSerialization.data(withJSONObject: result)) ?? Data()
    }
}

enum P1FocusPolicy {
    enum Decision { case ready, wait, cancel }
    static func decide(targetReady: Bool, acquired: Bool, ownFront: Bool, now: TimeInterval, deadline: TimeInterval) -> Decision {
        if targetReady { return .ready }
        if !acquired && ownFront && now.isFinite && now < deadline { return .wait }
        return .cancel
    }
}

// A single applied request may wait briefly for a transient obstruction.
struct P1ObstructionWait {
    private var started: TimeInterval?
    private var generation: UInt64 = 0
    private var config: UInt64 = 0
    mutating func reset() { started = nil; generation = 0; config = 0 }
    mutating func observe(blocked: Bool, now: TimeInterval, generation: UInt64, config: UInt64) -> Bool {
        guard now.isFinite, generation > 0, config > 0 else { reset(); return false }
        if let began = started {
            guard self.generation == generation, self.config == config, now >= began, now - began < 5 else { reset(); return false }
        }
        if !blocked { reset(); return true }
        if started == nil { started = now; self.generation = generation; self.config = config }
        return true
    }
}

enum TargetOverlayPolicy {
    struct WindowMetadata {
        let id: CGWindowID
        let owner: pid_t
        let layer: Int
        let onscreen: Bool
        let alpha: Double?
        let bounds: CGRect
        let name: String?
    }
    struct WindowDecision {
        let target: WindowMetadata?
        let competing: WindowMetadata?
        let reason: String
        var ignored: [WindowMetadata] = []
        var matches: Bool { reason == "matched" }
    }
    static func normalizeWindow(_ item: [String: Any]) -> WindowMetadata? {
        guard let id = (item[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
              let owner = (item[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
              let layer = (item[kCGWindowLayer as String] as? NSNumber)?.intValue,
              let dict = item[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: dict as CFDictionary),
              bounds.minX.isFinite, bounds.minY.isFinite, bounds.width.isFinite, bounds.height.isFinite,
              bounds.width > 1, bounds.height > 1 else { return nil }
        let alpha = (item[kCGWindowAlpha as String] as? NSNumber)?.doubleValue
        guard alpha?.isFinite ?? true else { return nil }
        return WindowMetadata(id: id, owner: owner, layer: layer,
                              onscreen: (item[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false,
                              alpha: alpha, bounds: bounds, name: item[kCGWindowName as String] as? String)
    }
    /// Core Graphics lists windows front to back. Limit selection to the active
    /// app so a desktop or an app without a window cannot select a window behind it.
    static func focusedWindow(_ ordered: [[String: Any]], frontPID: pid_t?, ownPID: pid_t,
                              focusedBounds: CGRect? = nil, minimumSize: CGSize = .zero,
                              displays: [CGRect] = []) -> WindowMetadata? {
        guard let frontPID, frontPID != ownPID else { return nil }
        // Never fall through to a document behind an explicitly focused
        // small window. Without AX focus, ignore tiny sharing indicators.
        if let focusedBounds, focusedBounds.width < minimumSize.width || focusedBounds.height < minimumSize.height {
            return nil
        }
        let candidates = ordered.compactMap(normalizeWindow).filter {
            $0.owner == frontPID && $0.layer == 0 && $0.onscreen && ($0.alpha ?? 1) > 0
        }
        func eligible(_ window: WindowMetadata) -> Bool {
            window.bounds.width >= minimumSize.width && window.bounds.height >= minimumSize.height
        }
        if let focusedBounds, let focused = candidates.first(where: {
            abs($0.bounds.minX-focusedBounds.minX)<2 && abs($0.bounds.minY-focusedBounds.minY)<2 &&
                abs($0.bounds.width-focusedBounds.width)<2 && abs($0.bounds.height-focusedBounds.height)<2
        }) { return eligible(focused) ? focused : nil }
        guard let first = candidates.first(where: eligible) else { return nil }
        // Chrome can put a separate, untitled toolbar above its fullscreen
        // content. Require a matching display and the same front-to-back
        // snapshot that will be used to validate the output.
        for display in displays where first.bounds.height <= 160 && display.height > 160 {
            let bars = candidates.prefix { window in
                !eligible(window) || ((window.name ?? "").isEmpty &&
                    isTopBar(window.bounds, over: display) &&
                    window.bounds.width <= display.width + 4 && window.bounds.maxY >= display.minY - 2)
            }
            guard bars.contains(where: { $0.id == first.id }),
                  let content = candidates.dropFirst(bars.count).first,
                  eligible(content), content.bounds == display,
                  evaluateWindow(ordered, orderedOnscreen: ordered, id: content.id,
                                 owner: frontPID, frontPID: frontPID).matches else { continue }
            return content
        }
        return first
    }

    private static func isTopBar(_ rect: CGRect, over target: CGRect) -> Bool {
        rect.height <= 160 && abs(rect.minX - target.minX) <= 2 &&
            rect.width >= target.width - 4 && rect.minY <= target.minY + 2
    }

    @MainActor static var displayBounds: [CGRect] {
        NSScreen.screens.compactMap { screen in
            guard let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value else { return nil }
            return CGDisplayBounds(id)
        }
    }
    // Read existing Accessibility access only; selection never requests a new
    // permission. Window-server ordering remains the fallback when unavailable.
    static func focusedWindowBounds(pid: pid_t) -> CGRect? {
        guard AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let window = unsafeDowncast(value, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(window, 0.15)
        var p: CFTypeRef?, s: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &p) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &s) == .success,
              let p, let s, CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(unsafeDowncast(p, to: AXValue.self), .cgPoint, &point),
              AXValueGetValue(unsafeDowncast(s, to: AXValue.self), .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }
    // The 5 Hz visibility check usually needs the identity of one window.
    // Quartz can omit an offscreen window from a targeted lookup. Confirm
    // absence against the full list before treating it as closed.
    static func targetRecords(id: CGWindowID, read: (CGWindowListOption, CGWindowID) -> [[String: Any]]?) -> [[String: Any]]? {
        guard let records = read(.optionIncludingWindow, id) else { return nil }
        if records.contains(where: { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == id }) {
            return records
        }
        return read(.optionAll, kCGNullWindowID)
    }
    static func evaluateWindow(_ records: [[String: Any]], orderedOnscreen: [[String: Any]]?, id: CGWindowID, owner: pid_t, frontPID: pid_t?) -> WindowDecision {
        guard let rawTarget = records.first(where: { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == id }) else {
            return WindowDecision(target: nil, competing: nil, reason: "target_missing")
        }
        guard let target = normalizeWindow(rawTarget) else {
            return WindowDecision(target: nil, competing: nil, reason: "target_metadata_incomplete")
        }
        guard target.owner == owner else { return WindowDecision(target: target, competing: nil, reason: "target_owner_changed") }
        // Only the on-screen CG list has a documented front-to-back order.
        // The chosen window remains eligible at its actual level; competing
        // windows must be visible, nontransparent ordinary windows.
        // Only the target in this same ordered snapshot can justify a bar exemption.
        let rawOnscreen = orderedOnscreen?.first(where: { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == id })
        let snapshotTarget = rawOnscreen.flatMap(normalizeWindow)
        let barTarget = snapshotTarget.flatMap { value in
            value.owner == owner && value.onscreen && (value.alpha.map { $0 > 0.01 } ?? true) ? value : nil
        }
        var top: WindowMetadata?
        var ignored: [WindowMetadata] = []
        for item in orderedOnscreen ?? [] {
            guard (item[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == owner,
                  let window = normalizeWindow(item), window.onscreen,
                  window.alpha.map({ $0 > 0.01 }) ?? true else { continue }
            if window.id == id { top = window; break }
            guard window.layer == 0, window.bounds.width >= 80, window.bounds.height >= 80 else { continue }
            if let target = barTarget, isTopBar(window.bounds, over: target.bounds) {
                ignored.append(window); continue
            }
            top = window; break
        }
        let competing = top.flatMap { $0.id == id ? nil : $0 }
        guard target.onscreen else { return WindowDecision(target: target, competing: competing, reason: "target_offscreen", ignored: ignored) }
        guard target.alpha.map({ $0 > 0.01 }) ?? true else { return WindowDecision(target: target, competing: competing, reason: "target_transparent", ignored: ignored) }
        guard orderedOnscreen != nil else { return WindowDecision(target: target, competing: nil, reason: "onscreen_window_list_unavailable", ignored: ignored) }
        guard rawOnscreen != nil else {
            return WindowDecision(target: target, competing: competing, reason: "target_not_in_ordered_list", ignored: ignored)
        }
        guard let currentTarget = snapshotTarget, currentTarget.owner == owner, currentTarget.onscreen else {
            return WindowDecision(target: target, competing: competing, reason: "target_identity_changed_in_ordered_list", ignored: ignored)
        }
        guard currentTarget.alpha.map({ $0 > 0.01 }) ?? true else { return WindowDecision(target: currentTarget, competing: competing, reason: "target_transparent", ignored: ignored) }
        guard let frontPID else { return WindowDecision(target: currentTarget, competing: competing, reason: "front_process_unknown", ignored: ignored) }
        guard frontPID == owner else { return WindowDecision(target: currentTarget, competing: competing, reason: "other_app_frontmost", ignored: ignored) }
        guard let top else { return WindowDecision(target: currentTarget, competing: nil, reason: "no_visible_candidate", ignored: ignored) }
        if top.id != id { return WindowDecision(target: currentTarget, competing: top, reason: "other_window_frontmost", ignored: ignored) }
        return WindowDecision(target: currentTarget, competing: nil, reason: "matched", ignored: ignored)
    }
    // The ordered list is only a sampled observation, never a delivery receipt.
    // Treat an incomplete preceding window as unknown rather than assuming clear.
    // Until the matching surface and tap exist, the visible preparation
    // panel absorbs pointer input and keeps its stop button available.
    static func interactionCanPassThrough(available: Bool, routerActive: Bool) -> Bool {
        available && routerActive
    }
    static func interactionOwnedPassThrough(output: CGWindowID?, controls: CGWindowID?, huds: [CGWindowID]) -> Set<CGWindowID> {
        Set(([output, controls].compactMap { $0 } + huds).filter { $0 != 0 })
    }
    struct InteractionGuardResult {
        let clear: Bool
        let reason: String
        let missing: [String]
        let blocker: [String: Any]
        let targetFound: String
        var diagnostic: [String: Any] {
            ["clear": clear, "reason": reason, "missing": missing, "blocker": blocker, "targetFound": targetFound]
        }
    }
    static func interactionGuard(_ windows: [[String: Any]]?, id: CGWindowID, owner: pid_t,
                                 source: CGRect, passthrough: Set<CGWindowID>) -> InteractionGuardResult {
        func result(_ clear: Bool, _ reason: String, _ missing: [String] = [], _ blocker: [String: Any] = [:], _ found: String = "unknown") -> InteractionGuardResult {
            InteractionGuardResult(clear: clear, reason: reason, missing: missing, blocker: blocker, targetFound: found)
        }
        guard let windows else { return result(false, "window_list_unavailable") }
        guard source.minX.isFinite, source.minY.isFinite, source.width.isFinite, source.height.isFinite,
              source.width > 0, source.height > 0 else { return result(false, "source_bounds_invalid") }
        let found = windows.contains { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == id }
            ? "yes" : (windows.contains { ($0[kCGWindowNumber as String] as? NSNumber) == nil } ? "unknown" : "no")
        for item in windows {
            let windowID = (item[kCGWindowNumber as String] as? NSNumber)?.uint32Value
            if let windowID, passthrough.contains(windowID), windowID != id { continue }
            let pid = (item[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
            let layer = (item[kCGWindowLayer as String] as? NSNumber)?.intValue
            let alpha = (item[kCGWindowAlpha as String] as? NSNumber)?.doubleValue
            let on = (item[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue
            let bounds = (item[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
            let validBounds = bounds.map { $0.minX.isFinite && $0.minY.isFinite && $0.width.isFinite && $0.height.isFinite && $0.width > 0 && $0.height > 0 } ?? false
            let validAlpha = alpha?.isFinite ?? false
            var missing: [String] = []
            if windowID == nil { missing.append("windowID") }; if pid == nil { missing.append("pid") }
            if layer == nil { missing.append("layer") }; if !validAlpha { missing.append("alpha") }
            if on == nil { missing.append("onscreen") }; if !validBounds { missing.append("bounds") }
            let blocker: [String: Any] = ["windowID": windowID.map { $0 as Any } ?? NSNull(),
                "pid": pid.map { $0 as Any } ?? NSNull(), "layer": layer.map { $0 as Any } ?? NSNull(),
                "alpha": validAlpha ? alpha! : NSNull(),
                "bounds": validBounds ? [bounds!.minX, bounds!.minY, bounds!.width, bounds!.height] : NSNull()]
            if windowID == id {
                guard missing.isEmpty, let target = normalizeWindow(item), target.owner == owner, target.onscreen, target.alpha.map({ $0 > 0.01 }) == true else {
                    return result(false, "target_invalid", missing, blocker, found)
                }
                return result(true, "clear", [], [:], found)
            }
            // A finite positive bounding rectangle proves disjointness; unrelated
            // identity or opacity fields cannot change that geometric fact.
            if validBounds, let bounds, !bounds.intersects(source) { continue }
            guard missing.isEmpty else { return result(false, "preceding_metadata_incomplete", missing, blocker, found) }
            // Opacity alone does not prove that an overlapping window is
            // unable to receive events; require it to be offscreen or disjoint.
            if on == true { return result(false, "overlapping_window", [], blocker, found) }
        }
        return result(false, "target_not_found", [], [:], found)
    }
    static func interactionUnobstructed(_ windows: [[String: Any]]?, id: CGWindowID, owner: pid_t,
                                        source: CGRect, passthrough: Set<CGWindowID>) -> Bool {
        interactionGuard(windows, id: id, owner: owner, source: source, passthrough: passthrough).clear
    }
    static func shouldCancel(exists: Bool, onscreen: Bool, wasOnscreen: Bool) -> Bool {
        !exists || (wasOnscreen && !onscreen)
    }
    static func nativeFrame(_ rect: CGRect, cgDisplay: CGRect, screen: NSRect) -> NSRect {
        guard cgDisplay.width > 0, cgDisplay.height > 0 else { return .zero }
        let sx = screen.width / cgDisplay.width, sy = screen.height / cgDisplay.height
        return NSRect(x: screen.minX + (rect.minX - cgDisplay.minX) * sx,
                      y: screen.maxY - (rect.maxY - cgDisplay.minY) * sy,
                      width: rect.width * sx, height: rect.height * sy)
    }
    static func canReveal(token: UInt64, currentToken: UInt64, generation: UInt64, currentGeneration: UInt64,
                          config: UInt64, currentConfig: UInt64, targetReady: Bool) -> Bool {
        token != 0 && token == currentToken && generation == currentGeneration && config == currentConfig && targetReady
    }
    static func windowInputAligned(viewMode: String) -> Bool { viewMode != "compare" }
    static func outputFrame(target: NSRect, fullscreen: Bool, display: NSRect?) -> NSRect? {
        fullscreen ? display : target
    }
    static func activeWindowViewer(windowTarget: Bool, viewerSelected: Bool, viewerFollowOverride: Bool) -> Bool {
        windowTarget && viewerSelected && !viewerFollowOverride
    }
    static func usesFullscreen(windowTarget: Bool, explicitViewer: Bool, interactiveAvailable: Bool,
                               diagnosticFullscreen: Bool, viewerFollowOverride: Bool) -> Bool {
        diagnosticFullscreen || (windowTarget && ((explicitViewer && !viewerFollowOverride) || interactiveAvailable))
    }
    static func screenIndex(target: NSRect, screens: [NSRect]) -> Int? {
        guard !target.isEmpty else { return nil }
        let candidates = screens.enumerated().map { index, frame -> (Int, CGFloat) in
            let overlap = frame.intersection(target)
            return (index, overlap.isNull ? 0 : overlap.width * overlap.height)
        }
        guard let best = candidates.max(by: { $0.1 < $1.1 }), best.1 > 0 else { return nil }
        return best.0
    }
}

struct RecentEnhancementSource: Codable, Equatable {
    var kind: String
    var title: String
    var bundleIdentifier: String
}

enum LiveEngineSelection {
    static let engines = ["rife.metal", "apple.lowlatency", "apple.frc"]

    static var defaultSelection: (engine: String, model: String, quality: String) {
        if #available(macOS 26.0, *), VTLowLatencyFrameInterpolationConfiguration.isSupported {
            return ("apple.lowlatency", "vt.llfi.temporal.1", "normal")
        }
        return ("rife.metal", "rife-v4.25", "fast")
    }

    static func fromPopup(_ index: Int, quality: String) -> (engine: String, model: String) {
        let engine = engines.indices.contains(index) ? engines[index] : engines[0]
        switch engine {
        case "apple.lowlatency": return (engine, "vt.llfi.temporal.1")
        case "apple.frc": return (engine, quality == "quality" ? "vt.frc.quality" : "vt.frc.normal")
        default: return (engine, "rife-v4.25")
        }
    }

    static func qualities(engine: String, source: String) -> [String] {
        switch engine {
        case "apple.lowlatency": return ["normal"]
        case "apple.frc": return source == "file" ? ["normal"] : ["normal", "quality"]
        default: return ["fast", "balanced", "hq"]
        }
    }

    static func validQuality(_ quality: String, engine: String = "rife.metal", source: String = "window") -> String {
        let choices = qualities(engine: engine, source: source)
        return choices.contains(quality) ? quality : choices[0]
    }

    static func normalize(_ profile: inout EnhancementProfile) {
        if !engines.contains(profile.interpolationEngineID) { profile.interpolationEngineID = engines[0] }
        profile.interpolationQuality = validQuality(profile.interpolationQuality, engine: profile.interpolationEngineID, source: profile.sourceKind)
        if profile.interpolationEngineID == "apple.lowlatency" {
            let high = profile.rate == .multiplier(4) || (profile.liveContent.isGame && profile.rate == .multiplier(3))
            if profile.sourceKind == "file" || profile.tier != nil || !high { profile.rate = .multiplier(2) }
            profile.modelID = WorkbenchRate.lowLatencyModel(for: profile.rate)
        } else {
            profile.modelID = fromPopup(engines.firstIndex(of: profile.interpolationEngineID) ?? 0,
                                        quality: profile.interpolationQuality).model
        }
        profile.rifeStreamEnabled = true
    }
}

enum ScalerSelection {
    /// Lines and flat colors stay clean. A Mac that can't follow playback gets Apple's instead.
    static let animation = "artcnn.c4f16"
    static let metalFX = "metalfx.spatial"
    static let denoisingLevels = ["none", "light", "medium", "strong"]
    static func denoising(_ value: String?) -> String? {
        guard let value, value != "none", denoisingLevels.contains(value) else { return nil }
        return value
    }
    static let lanczos = "lanczos"
    static let integer = "integer"
    static let bilinear = "bilinear"
    static let edgeAdaptive = "edge-adaptive"
    static let catmullRom = "catmull-rom"
    static let fsr1 = "fsr1"
    static let spatial = [metalFX, lanczos, integer, bilinear, edgeAdaptive, catmullRom, fsr1]
    static let shared = ["apple.low-sr", "apple.video-sr", animation]
    static let ids = shared + spatial
    static let fileSpatial = [metalFX, lanczos]
    static let file = shared + fileSpatial
    static let inputSizes = [0, 480, 720, 1080, -1]
    static let supportsMetalFX = MTLCreateSystemDefaultDevice().map { MTLFXSpatialScalerDescriptor.supportsDevice($0) } ?? false
    /// Mirror SPFileMetalFXScaler's manual size rules, including a pixel of rounding on the short edge.
    static func allowsFileMetalFX(source: (width: Int, height: Int), width: Int, height: Int) -> Bool {
        let w = source.width, h = source.height
        guard w >= 16, h >= 16, width >= w, height >= h, width <= 3840, height <= 2160,
              width <= 2 * w, height <= 2 * h, (w | h | width | height) & 1 == 0 else { return false }
        return abs(width * h - height * w) <= max(w, h)
    }
    static func supportsDuo(efficient: Bool, realtime: Bool, metalFX: Bool) -> Bool {
        realtime || (!efficient && metalFX)
    }
    static func contains(_ id: String) -> Bool { ids.contains(id) }
    static func fromPopup(_ index: Int) -> String { ids.indices.contains(index) ? ids[index] : ids[0] }
    static func popupIndex(_ id: String) -> Int { ids.firstIndex(of: id) ?? 0 }
    @MainActor static func title(_ id: String) -> String {
        switch id {
        case "apple.video-sr": EnhancementText.t("Apple video super resolution", "苹果视频超分")
        case animation: EnhancementText.t("Animation upscaling", "动画超分")
        case metalFX: EnhancementText.t("MetalFX Spatial", "MetalFX 空间缩放")
        case lanczos: EnhancementText.t("Lanczos", "Lanczos 缩放")
        case integer: EnhancementText.t("Integer (pixel art)", "整数缩放（像素画）")
        case bilinear: EnhancementText.t("Bilinear", "双线性缩放")
        case edgeAdaptive: EnhancementText.t("Edge-adaptive", "边缘自适应缩放")
        case catmullRom: EnhancementText.t("Catmull-Rom", "Catmull-Rom 三次缩放")
        case fsr1: "AMD FSR 1"
        default: EnhancementText.t("Apple real-time super resolution", "苹果实时超分")
        }
    }
    /// The status says so when the real-time upscaler had to take over from the chosen one.
    @MainActor static func status(_ text: String, running: String?, chosen: String) -> String {
        running == ids[0] && chosen != ids[0] ? text + " · " + EnhancementText.t("Apple real-time SR", "苹果实时超分") : text
    }

    @MainActor static func fileScaleStatus(interpolating: Bool, running: String, chosen: String,
                                           source: (Int, Int), output: (Int, Int)) -> String {
        if fileSpatial.contains(running), source.0 > 0, source.1 > 0, output.0 > 0, output.1 > 0 {
            let prefix = interpolating ? EnhancementText.t("Frame generation", "正在补帧") + " · " : ""
            if output == source { return prefix + EnhancementText.t("Original size", "保留原尺寸") }
            if output.0 < source.0 || output.1 < source.1 { return prefix + title(running) }
        }
        let text = interpolating ? EnhancementText.t("Frame generation + upscaling", "补帧和超分已开启")
                                 : EnhancementText.t("Upscaling", "正在超分")
        return status(text, running: running, chosen: chosen)
    }

    static func normalize(_ profile: inout EnhancementProfile) {
        // Only explicit source-specific choices can reactivate a spatial scaler.
        // Older versions stored experimental IDs in the shared field.
        if let spatialID = profile.liveSpatialScaler, !spatial.contains(spatialID) { profile.liveSpatialScaler = nil }
        if let id = profile.fileSpatialScaler, !fileSpatial.contains(id) { profile.fileSpatialScaler = nil }
        profile.fileMetalFXDenoising = denoising(profile.fileMetalFXDenoising)
        profile.liveMetalFXDenoising = denoising(profile.liveMetalFXDenoising)
        if let id = profile.filePriorityID, !["quality", "smooth"].contains(id) { profile.filePriorityID = nil }
        if !shared.contains(profile.scaleEngineID) {
            profile.scaleEngineID = ids[0]
            profile.outputWidth = 0
            profile.outputHeight = 0
            if profile.srInputPreset == 0 || profile.srInputPreset == 1080 { profile.srInputPreset = 720 }
        }
        if !inputSizes.contains(profile.srInputPreset) { profile.srInputPreset = 720 }
        // Spatial output is always automatic. Keep the file scaler's size
        // and Efficient setting dormant until the user returns to a movie.
        if !profile.usesSpatialScaler && !profile.usesEfficientScaling { profile.efficientScaling = nil }
        if profile.selectedScaler == animation {
            profile.outputWidth = 0
            profile.outputHeight = 0
        }
        profile.scaleQualityID = "none"
    }
}

enum LiveCoverage {
    static func modelScheduled(total: Int, held: Int) -> Int { max(0, total - held) }
}

struct LiveApplyTracker {
    private(set) var serial: UInt64 = 0
    private(set) var pending: UInt64?
    mutating func begin() -> UInt64 { serial &+= 1; pending = serial; return serial }
    mutating func resolve(_ id: UInt64, state: Int) -> Bool {
        guard pending == id else { return false }
        if state == 0 || state == 2 { pending = nil }
        return true
    }
    mutating func cancel() { serial &+= 1; pending = nil }
}

/// What a captured window or display shows. It decides how long a picture may wait.
enum LiveContent: String, CaseIterable {
    case video, game, predictiveGame, other

    var isGame: Bool { self == .game || self == .predictiveGame }

    @MainActor var title: String {
        switch self {
        case .video: EnhancementText.t("Video", "视频")
        case .game: EnhancementText.t("Game", "游戏")
        case .predictiveGame: EnhancementText.t("Game prediction (Beta)", "游戏预测（测试版）")
        case .other: EnhancementText.t("Other", "其他")
        }
    }
}

/// A post-processing pass on the enhanced side of a live output. Bypassing
/// the pass preserves the mix, including a request for HDR on an SDR screen.
struct LiveLook: Codable, Equatable {
    var enabled = false
    var crt = false
    var scanlines = false
    var grid = false
    var sharpness = 25
    var hdr = false

    var strength: Int { min(100, max(0, sharpness)) }
    var active: Bool { enabled && (crt || scanlines || grid || strength > 0 || hdr) }
    @MainActor static var title: String { EnhancementText.t("Picture effects", "画面效果") }
}

struct EnhancementProfile: Codable, Equatable {
    var schemaVersion = 1
    var sourceKind = "window"
    var sourceTitle = ""
    var sourceBundleIdentifier = ""
    var interpolationEnabled = true
    var interpolationEngineID: String
    var interpolationQuality: String
    var rifeStreamEnabled = true
    var rate = RateRequest.multiplier(2)
    var scaleEnabled = false
    var scaleEngineID = "apple.low-sr"
    // A window-only scaler never replaces the last file-compatible algorithm.
    var liveSpatialScaler: String?
    // Keep file-only spatial choices separate from old experimental scaler IDs.
    var fileSpatialScaler: String?
    var filePriorityID: String?
    var scaleQualityID = "none"
    // Never apply a legacy animation model's noise setting to a game or movie.
    var fileMetalFXDenoising: String?
    var liveMetalFXDenoising: String?
    var metalFXDenoising: String {
        guard selectedScaler == ScalerSelection.metalFX else { return "none" }
        return ScalerSelection.denoising(sourceKind == "file" ? fileMetalFXDenoising : liveMetalFXDenoising) ?? "none"
    }
    var liveLook: LiveLook?
    var hasLiveLook: Bool { sourceKind != "file" && liveLook?.active == true }
    var hasEnhancement: Bool { interpolationEnabled || scaleEnabled || hasLiveLook }
    var srInputPreset = -1
    // Absent on older profiles. The regular input limit survives a round trip through Efficient.
    var efficientScaling: Bool?
    var sourceWindowPreset = 0
    var outputWidth = 0
    var outputHeight = 0
    var outputDisplayID: UInt32 = 0
    var outputFullscreen = false
    // Legacy window output stays source-aligned; saved interaction is never
    // armed until the user explicitly applies it in the current session.
    var windowOutputMode = "follow"
    // Selecting an external screen for a game never changes the file player.
    var windowDisplayID: UInt32?
    var windowFullscreen: Bool {
        sourceKind == "window" && (windowOutputMode == "viewer" || windowOutputMode == "absolute")
    }
    var presentationDisplayID: UInt32 {
        sourceKind == "window" ? (windowDisplayID ?? 0) : outputDisplayID
    }
    func windowOutputDiffers(from other: EnhancementProfile) -> Bool {
        sourceKind == "window" && (windowOutputMode != other.windowOutputMode ||
            (windowFullscreen && presentationDisplayID != other.presentationDisplayID))
    }
    var soundMode = "sourceApplication"
    var viewMode = "enhanced"
    var appearance = "system"
    var captureLimit = "auto"
    var automaticVideoCadence: Bool
    // Absent on older profiles.
    var favorsLatency: Bool?
    var predictsGameFrames: Bool?
    // Older predictive profiles used a full forecast. Mouse sampling is always opt-in.
    var predictionPercent: Int?
    var automaticPrediction: Bool?
    var neuralMotion: Bool?
    var gameAdaptiveRate: Bool?
    var gameTargetFPS: Int?
    var mouseWarpEnabled: Bool?
    var measureMouseLatency: Bool?
    // Never grant an unrelated foreground app the last game's mouse settings.
    var mouseSettingsBundle: String?
    /// The presets this was saved with. Absent before 0.22.0.
    static let currentPresetRevision = 3
    var presetRevision: Int? = currentPresetRevision
    var lowLatencyProcessingPreset = 0
    // "auto" follows this Mac, "custom" keeps a frame rate chosen by hand.
    var tierID = "auto"
    var configName = "默认"
    var configID: String? = nil
    var modelID: String
    var recents: [RecentEnhancementSource] = []

    // Only a new or factory-reset profile adopts video timing. Decoding keeps
    // the saved choice and migrates pre-cadence profiles to general timing.
    init() {
        let selection = LiveEngineSelection.defaultSelection
        interpolationEngineID = selection.engine
        interpolationQuality = selection.quality
        modelID = selection.model
        automaticVideoCadence = selection.engine == "apple.lowlatency"
    }

    /// Files and the other engines have their own rate limits.
    var followsTiers: Bool { interpolationEngineID == "apple.lowlatency" && sourceKind != "file" }

    /// The low tier limits bursts of added frames. Games can also start at a smaller size.
    var startsLight: Bool { followsTiers && (tier ?? .detected) == .low }

    /// A 24 FPS movie doubles to 48, which a 60 Hz display cannot show evenly. Apple low latency
    /// makes 60 instead, or 120 where this Mac and the display can carry it.
    var canMatchDisplay: Bool {
        interpolationEngineID == "apple.lowlatency" && (sourceKind == "file" || automaticVideoCadence)
    }
    var matchesDisplay: Bool { canMatchDisplay && tier != nil }
    var displayMatchRatio: Double { (tier ?? .detected).matchRatio(scaling: scaleEnabled) }

    /// Nil when the frame rate was set by hand.
    var tier: PerformanceTier? {
        tierID == "auto" ? .detected : PerformanceTier(rawValue: tierID)
    }

    /// The processor changes the rate itself when the picture moves to another display.
    var followsDisplayRate: Bool { rate(onDisplayHz: 60) != rate(onDisplayHz: 120) }

    /// The rate to run on this display. A tier decides it here instead of saving it,
    /// so it follows the screen and upscaling wherever they are changed.
    func rate(onDisplayHz hz: Double) -> RateRequest {
        guard followsTiers, let tier else { return rate }
        // Most games run at 60 already. 4× would then make pictures no display shows, and hold up those it does.
        if liveContent.isGame { return .multiplier(2) }
        return .multiplier(tier.multiplier(scaling: scaleEnabled, displayHz: hz))
    }

    /// `shown` is what the control displayed. Anything else was picked by hand and stays.
    mutating func pickRate(_ picked: RateRequest, shown: RateRequest) {
        if (followsTiers || canMatchDisplay) && tier != nil {
            if picked == shown { return }
            tierID = "custom"
        }
        // A saved adaptive cap may be dormant at 3× or 4×. Selecting a
        // fixed 2× by hand must not silently reactivate that cap.
        if usesLowestLatency && picked != shown { chooseGameOutput(nil) }
        rate = picked
    }

    var usesSpatialScaler: Bool { sourceKind != "file" && liveSpatialScaler != nil }
    var selectedScaler: String {
        get { (sourceKind == "file" ? fileSpatialScaler : liveSpatialScaler) ?? scaleEngineID }
        set {
            if ScalerSelection.spatial.contains(newValue) {
                if sourceKind != "file" { liveSpatialScaler = newValue }
                else if ScalerSelection.fileSpatial.contains(newValue) { fileSpatialScaler = newValue }
            } else {
                if sourceKind == "file" { fileSpatialScaler = nil }
                else { liveSpatialScaler = nil }
                scaleEngineID = newValue
            }
        }
    }

    /// The input popup still belongs to the previous scaler when the technology
    /// changes. Spatial scalers hide it and report a source-size input.
    mutating func readScaler(engineIndex: Int, inputIndex: Int, displayedFor source: String,
                             previousInput: Int? = nil, denoisingIndex: Int? = nil) {
        // A technology available to both sources must not leak across tabs.
        guard source == sourceKind else { return }
        let next = ScalerSelection.fromPopup(engineIndex)
        if next != selectedScaler {
            selectedScaler = next
            return
        }
        if selectedScaler == ScalerSelection.metalFX, scaleEnabled, let index = denoisingIndex,
           ScalerSelection.denoisingLevels.indices.contains(index) {
            let level = ScalerSelection.denoising(ScalerSelection.denoisingLevels[index])
            if sourceKind == "file" { fileMetalFXDenoising = level }
            else { liveMetalFXDenoising = level }
        }
        guard sourceKind != "file", !usesSpatialScaler, !usesEfficientScaling,
              ScalerSelection.inputSizes.indices.contains(inputIndex) else { return }
        let input = ScalerSelection.inputSizes[inputIndex]
        // An explicit output can temporarily display the source size or 720p for Automatic.
        // Changing content or frame generation must not turn that display value into a saved cap.
        if input != (previousInput ?? effectiveSRInput) { srInputPreset = input }
    }

    var usesEfficientScaling: Bool {
        efficientScaling == true && selectedScaler == "apple.low-sr" && outputWidth == 0 && outputHeight == 0
    }
    var allowsAutomaticInput: Bool {
        sourceKind != "file" && selectedScaler == "apple.low-sr" && outputWidth == 0 && outputHeight == 0 && !usesEfficientScaling
    }
    /// Mirrors SPLivePreservesVideoDetail. A manual cap or the game path still trades detail for speed.
    var preservesLiveVideoDetail: Bool {
        (sourceKind == "window" || sourceKind == "display") && interpolationEnabled &&
            interpolationEngineID == "apple.lowlatency" && !usesLowestLatency && lowLatencyProcessingPreset == 0
    }
    var preservesAppleSRInput: Bool {
        selectedScaler == "apple.low-sr" && !usesEfficientScaling &&
            (sourceKind == "file" || (preservesLiveVideoDetail && srInputPreset <= 0))
    }
    var manualSRInput: Int {
        if srInputPreset != -1 { return srInputPreset }
        return selectedScaler == "apple.low-sr" && preservesLiveVideoDetail ? 0 : 720
    }
    var effectiveSRInput: Int {
        if usesSpatialScaler || hasFileSpatialScaler { return 0 }
        if usesEfficientScaling { return 480 }
        if sourceKind == "file" { return preservesAppleSRInput ? 0 : 720 }
        return allowsAutomaticInput ? srInputPreset : manualSRInput
    }
    var canUseSpatialFallback: Bool {
        scaleEnabled && effectiveSRInput == -1 && usesAutomaticVideoCadence && !matchesDisplay && rate == .multiplier(2)
    }
    var hasFileSpatialScaler: Bool { sourceKind == "file" && fileSpatialScaler != nil }
    var canChooseFilePriority: Bool {
        sourceKind == "file" && interpolationEnabled && interpolationEngineID == "apple.lowlatency"
    }
    var filePriority: String {
        canChooseFilePriority ? filePriorityID ?? "balanced" : "smooth"
    }
    @MainActor static func filePriorityTitle(_ id: String) -> String {
        switch id {
        case "quality": EnhancementText.t("Favor detail", "画质优先")
        case "smooth": EnhancementText.t("Favor smoothness", "流畅优先")
        default: EnhancementText.t("Balanced", "智能均衡")
        }
    }
    func fileRate(matching target: RateRequest?, input fps: Double) -> RateRequest {
        guard matchesDisplay, let target else { return rate }
        if filePriority == "quality", fps.isFinite, fps > 0,
           let requested = WorkbenchRate.target(target, input: fps), requested > 2 * fps {
            return .multiplier(2)
        }
        return target
    }
    var canPrewarmFileInterpolation: Bool {
        sourceKind == "file" && interpolationEnabled && interpolationEngineID == "apple.lowlatency"
    }
    var canPrewarmFileAppleSR: Bool {
        sourceKind == "file" && scaleEnabled && selectedScaler == "apple.low-sr" &&
            !usesEfficientScaling && outputWidth == 0 && outputHeight == 0 &&
            (!interpolationEnabled || interpolationEngineID == "apple.lowlatency")
    }
    var fileScaleVariant: String { usesEfficientScaling ? "efficient" : metalFXDenoising }

    mutating func applyDualPreset(efficient: Bool, metalFX: Bool = ScalerSelection.supportsMetalFX) {
        applyDefaultPreset(&self)
        scaleEnabled = true
        scaleEngineID = "apple.low-sr"
        scaleQualityID = "none"
        sourceWindowPreset = 0
        outputWidth = 0
        outputHeight = 0
        srInputPreset = efficient ? 720 : -1
        // The two tabs keep independent selections after choosing the preset.
        // Efficient still asks Apple SR for a deliberately smaller input.
        liveSpatialScaler = !efficient && metalFX ? ScalerSelection.metalFX : nil
        fileSpatialScaler = liveSpatialScaler
        if !efficient && !metalFX && sourceKind != "file" {
            tierID = "custom"
            rate = .multiplier(2)
        }
        efficientScaling = efficient ? true : nil
        if efficient && interpolationEngineID == "apple.lowlatency" { lowLatencyProcessingPreset = 720 }
    }

    var sourceWindowResizeActive: Bool {
        sourceKind == "window" && scaleEnabled && sourceWindowPreset != 0
    }

    var liveContent: LiveContent {
        get {
            if automaticVideoCadence { return .video }
            guard favorsLatency == true else { return .other }
            return predictsGameFrames == true ? .predictiveGame : .game
        }
        set {
            automaticVideoCadence = newValue == .video
            favorsLatency = newValue.isGame ? true : nil
            predictsGameFrames = newValue == .predictiveGame ? true : nil
        }
    }

    var usesLowestLatency: Bool {
        liveContent.isGame && interpolationEnabled && interpolationEngineID == "apple.lowlatency" && sourceKind != "file"
    }

    static let gameTargets = [0, 60, 90, 120, 144, 165, 240]
    static let gameLimit = 30...240
    static func gameLimitValue(_ text: String) -> Int? {
        let digits = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: .widthInsensitive, locale: nil)
        guard digits.utf8.allSatisfy({ (48...57).contains($0) }),
              let value = Int(digits), gameLimit.contains(value) else { return nil }
        return value
    }
    var adaptiveGameTarget: Int? {
        guard gameAdaptiveRate == true, usesLowestLatency,
              tier != nil || rate == .multiplier(2) else { return nil }
        let target = gameTargetFPS ?? 0
        return Self.gameLimit.contains(target) ? target : 0
    }
    mutating func chooseGameOutput(_ target: Int?) {
        gameAdaptiveRate = target == nil ? nil : true
        gameTargetFPS = target
        // Adaptive output starts from 2×. Only an explicit selection can
        // override a saved fixed 3× or 4× rate.
        if target != nil { rate = .multiplier(2) }
    }
    var adaptPrediction: Bool { usesGamePrediction && automaticPrediction == true }
    var useNeuralMotion: Bool { usesGamePrediction && neuralMotion == true }

    @MainActor func gameGoalLabel(displayHz: Int) -> String? {
        guard let cap = adaptiveGameTarget else { return nil }
        let target = cap == 0 ? displayHz : min(displayHz,cap)
        return EnhancementText.t("Adaptive", "自适应") + (target > 0 ? " · " + String(target) + " FPS" : "")
    }

    var predictionTarget: Int { min(100, max(0, predictionPercent ?? 100)) }
    var effectivePredictionPercent: Int {
        guard usesLowestLatency, predictsGameFrames == true, !scaleEnabled || usesSpatialScaler else { return 0 }
        if tier == nil {
            guard case .multiplier(let factor) = rate, (2...4).contains(factor) else { return 0 }
        }
        return predictionTarget
    }
    var usesGamePrediction: Bool { effectivePredictionPercent > 0 }
    var usesMouseWarp: Bool { sourceKind == "window" && usesGamePrediction && mouseWarpEnabled == true }
    var measuresMouseLatency: Bool { sourceKind == "window" && usesLowestLatency && measureMouseLatency == true }

    mutating func clearMouseOptions(warp: Bool = true, measurement: Bool = true) {
        if warp { mouseWarpEnabled = nil }
        if measurement { measureMouseLatency = nil }
        if mouseWarpEnabled != true && measureMouseLatency != true { mouseSettingsBundle = nil }
    }

    func mouseOptions(owner: Int32) -> (pid: Int32, warp: Bool, measure: Bool) {
        guard owner > 0 && (usesMouseWarp || measuresMouseLatency) else { return (0, false, false) }
        return (owner, usesMouseWarp, measuresMouseLatency)
    }

    var usesAutomaticVideoCadence: Bool {
        automaticVideoCadence && interpolationEnabled && interpolationEngineID == "apple.lowlatency" && sourceKind != "file"
    }
    var effectiveCaptureLimit: Int { usesAutomaticVideoCadence ? 60 : (Int(captureLimit) ?? 0) }
}

private func applyDefaultPreset(_ profile: inout EnhancementProfile) {
    let defaults = EnhancementProfile()
    profile.liveLook = nil
    profile.interpolationEnabled = defaults.interpolationEnabled
    profile.interpolationEngineID = defaults.interpolationEngineID
    profile.interpolationQuality = defaults.interpolationQuality
    profile.rifeStreamEnabled = defaults.rifeStreamEnabled
    profile.liveContent = defaults.liveContent
    profile.predictionPercent = nil
    profile.automaticPrediction = nil
    profile.neuralMotion = nil
    profile.gameAdaptiveRate = nil
    profile.gameTargetFPS = nil
    profile.clearMouseOptions()
    profile.lowLatencyProcessingPreset = defaults.lowLatencyProcessingPreset
    profile.modelID = defaults.modelID
    profile.rate = defaults.rate
    profile.scaleEnabled = defaults.scaleEnabled
    profile.liveSpatialScaler = ScalerSelection.supportsMetalFX ? ScalerSelection.metalFX : nil
    profile.scaleEngineID = defaults.scaleEngineID
    profile.fileSpatialScaler = nil
    profile.liveMetalFXDenoising = nil
    profile.fileMetalFXDenoising = nil
    profile.filePriorityID = nil
    profile.srInputPreset = defaults.srInputPreset
    profile.efficientScaling = nil
    profile.windowOutputMode = defaults.windowOutputMode
    profile.windowDisplayID = nil
    profile.liveLook = nil
    profile.tierID = defaults.tierID
}

private func applyAirBetaPreset(_ profile: inout EnhancementProfile) {
    guard Bundle.main.object(forInfoDictionaryKey: "ODFAirBeta") as? Bool == true else { return }
    profile.configID = "preset:air-beta"
    profile.configName = "Air 实验档 · 2× 插帧"
    profile.sourceKind = "window"
    profile.interpolationEnabled = true
    profile.interpolationEngineID = "rife.metal"
    profile.interpolationQuality = "fast"
    profile.rifeStreamEnabled = true
    profile.modelID = "rife-v4.25"
    profile.rate = .multiplier(2)
    profile.scaleEnabled = false
    profile.liveSpatialScaler = nil
    profile.fileSpatialScaler = nil
    profile.liveMetalFXDenoising = nil
    profile.fileMetalFXDenoising = nil
    profile.filePriorityID = nil
    profile.scaleEngineID = "apple.low-sr"
    profile.srInputPreset = 720
    profile.sourceWindowPreset = 0
    profile.outputWidth = 0
    profile.outputHeight = 0
    profile.outputFullscreen = false
    profile.windowOutputMode = "follow"
    profile.captureLimit = "auto"
    profile.viewMode = "enhanced"
}

@MainActor enum GameFrameMetrics {
    static func text(_ stats: [String: Any], measure: Bool) -> String {
        func time(_ key: String) -> String? {
            guard let ms = stats[key] as? Double, ms.isFinite, ms >= 0 else { return nil }
            return String(format: "%.1f ms", ms)
        }
        guard stats["snapshotStale"] as? Bool != true,
              stats["outputPresentationUntimed"] as? Bool != true else { return "" }
        // EnhancementText caches translation pairs. Keep live values out of its keys.
        var lines: [String] = []
        if let source = time("gameSourceToDisplayMs") {
            var line = EnhancementText.t("Original to screen", "原画接收 → 上屏") + " " + source
            if let p95 = time("gameSourceToDisplayP95Ms"), (stats["gameSourceSamples"] as? Int ?? 0) >= 20 {
                line += " · P95 " + p95
            }
            lines.append(line)
        }
        let processing = time("gameProcessingMs") ?? "—"
        lines.append(EnhancementText.t("Added frame processing", "补帧处理") + " " + processing)
        var note = EnhancementText.t("5s medians", "近 5 秒中位数")
        if measure {
            let sample = stats["mouseMonitorActive"] as? Bool == true
                ? time("mouseToPresentMs") ?? EnhancementText.t("No recent click", "暂无近期点击")
                : EnhancementText.t("Inactive", "未采样")
            lines.append(EnhancementText.t("Click → next original", "点击 → 下一张原画") + " " + sample)
            if let change = LiveFPSOverlay.clickChange(stats, chinese: EnhancementText.chinese) {
                lines.append(change)
                note += EnhancementText.t(" · The change may be unrelated to the click.", " · 画面变化可能与点击无关。")
            } else {
                note += EnhancementText.t(" · Game response may come later.", " · 游戏实际响应可能更晚。")
            }
        }
        return (lines + [note]).joined(separator: "\n")
    }
}

enum EnhancementProfileStore {
    // Set only by the isolated, single-threaded store contract executable.
    nonisolated(unsafe) static var testDirectory: URL?
    static func fileURL() -> URL {
        if let testDirectory { return testDirectory.appendingPathComponent("EnhancementProfile.json") }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let defaultDirectory = Bundle.main.object(forInfoDictionaryKey: "ODFExperimentTrial") as? Bool == true
            ? "OpenDuckFrame/ExperimentComparison" : "OpenDuckFrame"
        // Bundle overrides are relative to the current user's Application Support.
        let directory = Bundle.main.object(forInfoDictionaryKey: "ODFEnhancementProfileDirectory") as? String
            ?? defaultDirectory
        return base.appendingPathComponent(directory, isDirectory: true).appendingPathComponent("EnhancementProfile.json")
    }

    static func decode(_ data: Data, fallbackName: String) -> EnhancementProfile? {
        guard var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        object["rifeStreamEnabled"] = true
        if object["srInputPreset"] == nil { object["srInputPreset"] = 720 }
        if object["scaleEngineID"] == nil { object["scaleEngineID"] = "apple.low-sr" }
        if object["sourceWindowPreset"] == nil { object["sourceWindowPreset"] = 0 }
        if object["captureLimit"] == nil { object["captureLimit"] = "auto" }
        if object["automaticVideoCadence"] == nil { object["automaticVideoCadence"] = false }
        if (object["lowLatencyProcessingPreset"] as? Int) != 720 { object["lowLatencyProcessingPreset"] = 0 }
        object["windowOutputMode"] = "follow"
        object["viewMode"] = "enhanced"
        if object["configName"] == nil { object["configName"] = fallbackName }
        if object["scaleQualityID"] == nil { object["scaleQualityID"] = "none" }
        if object["interpolationEngineID"] == nil { object["interpolationEngineID"] = "rife.metal" }
        if object["modelID"] == nil { object["modelID"] = "rife-v4.25" }
        if object["interpolationQuality"] == nil { object["interpolationQuality"] = "fast" }
        let beforeTiers = object["tierID"] == nil
        if beforeTiers { object["tierID"] = "auto" }
        guard let normalized = try? JSONSerialization.data(withJSONObject: object),
              var profile = try? JSONDecoder().decode(EnhancementProfile.self, from: normalized),
              profile.schemaVersion == 1 else { return nil }
        // 2× was the default. 4× was chosen by hand.
        if beforeTiers && profile.followsTiers && profile.rate == .multiplier(4) { profile.tierID = "custom" }
        LiveEngineSelection.normalize(&profile)
        ScalerSelection.normalize(&profile)
        return profile
    }

    static func load() -> EnhancementProfile {
        guard let data = try? Data(contentsOf: fileURL()), var profile = decode(data, fallbackName: "默认"),
              profile.soundMode == "sourceApplication" else {
            var fresh = EnhancementProfile()
            applyDefaultPreset(&fresh)
            return fresh
        }
        // Reopen the default preset source-aligned, including old auto-viewer state.
        if resolvedID(profile) == "preset:default" { profile.windowOutputMode = "follow" }
        return profile
    }

    static func save(_ profile: EnhancementProfile) throws {
        var profile = profile
        profile.viewMode = "enhanced"
        profile.presetRevision = EnhancementProfile.currentPresetRevision
        ScalerSelection.normalize(&profile)
        let url = fileURL()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(profile)
        try data.write(to: url, options: .atomic)
    }

    static func safeName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleaned = trimmed.replacingOccurrences(of: "/", with: " ").replacingOccurrences(of: ":", with: " ")
        return cleaned.isEmpty ? "默认" : String(cleaned.prefix(80))
    }

    static func namedDirectory() -> URL {
        fileURL().deletingLastPathComponent().appendingPathComponent("EnhancementConfigs", isDirectory: true)
    }

    static var presets: [(id: String, name: String, english: String, symbol: String)] {
        if Bundle.main.object(forInfoDictionaryKey: "ODFAirBeta") as? Bool == true {
            return [("preset:air-beta", "Air 实验档 · 2× 插帧", "Air Beta · 2× Interpolation", "play.rectangle")]
        }
        return [
            ("preset:default", "默认", "Default", "doc.text"),
            ("preset:film", "电影", "Film", "film"),
            ("preset:dual", "补帧 + 超分", "Frames + Upscale", "sparkles.rectangle.stack"),
            ("preset:efficient", "轻量双开", "Efficient Duo", "leaf"),
            ("preset:native", "原生画质 X2", "Native quality X2", "viewfinder"),
            ("preset:game", "游戏", "Game", "gamecontroller"),
            ("preset:anime", "动画", "Animation", "photo"),
        ]
    }

    static func resolvedID(_ profile: EnhancementProfile) -> String {
        if let id = profile.configID, !id.isEmpty { return id }
        // Legacy named files take precedence, including names matching presets.
        if namedNames().contains(profile.configName) { return "custom:" + profile.configName }
        return presets.first(where: { $0.name == profile.configName })?.id ?? "custom:" + profile.configName
    }

    static func presetDirectory() -> URL {
        fileURL().deletingLastPathComponent().appendingPathComponent("EnhancementPresets", isDirectory: true)
    }

    static func savePreset(_ profile: EnhancementProfile, id: String) throws {
        var profile = profile
        profile.viewMode = "enhanced"
        ScalerSelection.normalize(&profile)
        guard presets.contains(where: { $0.id == id }) else { throw CocoaError(.fileWriteInvalidFileName) }
        profile.presetRevision = EnhancementProfile.currentPresetRevision
        let dir = presetDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONEncoder().encode(profile).write(to: dir.appendingPathComponent(String(id.dropFirst(7)) + ".json"), options: .atomic)
    }

    static func loadPreset(_ id: String) -> EnhancementProfile? {
        guard let preset = presets.first(where: { $0.id == id }),
              let data = try? Data(contentsOf: presetDirectory().appendingPathComponent(String(id.dropFirst(7)) + ".json")) else { return nil }
        guard var profile = decode(data, fallbackName: preset.name) else { return nil }
        if id == "preset:default" { profile.windowOutputMode = "follow" }
        return isReplacedPreset(profile, id) ? nil : profile
    }

    /// Choosing a preset saves it, and 0.22.0 gave these two other engines. A copy from before
    /// that nobody changed would hide them.
    static func isReplacedPreset(_ profile: EnhancementProfile, _ id: String) -> Bool {
        if id == "preset:dual", (profile.presetRevision ?? 0) < EnhancementProfile.currentPresetRevision {
            // Only replace a saved copy whose options still match the old factory preset.
            var factory = profile
            if profile.presetRevision == 2 {
                // The previous built-in pair used MetalFX for capture and
                // Apple SR for files. Leave named and modified plans intact.
                guard ScalerSelection.supportsMetalFX else { return false }
                factory.applyDualPreset(efficient: false, metalFX: true)
                factory.fileSpatialScaler = nil
                return factory == profile
            }
            factory.applyDualPreset(efficient: false, metalFX: false)
            factory.srInputPreset = 720
            factory.tierID = "auto"
            return factory == profile
        }
        return profile.presetRevision == nil && ["preset:game", "preset:anime"].contains(id)
            && profile.interpolationEnabled && profile.interpolationEngineID == "rife.metal" && profile.rate == .multiplier(2)
            && profile.interpolationQuality == "fast"
            && profile.scaleEnabled && profile.scaleEngineID == "apple.low-sr" && profile.srInputPreset == 720
            && profile.outputWidth == 0 && profile.outputHeight == 0 && !profile.usesEfficientScaling
            && profile.sourceWindowPreset == 0 && profile.captureLimit == "auto"
    }

    static func namedNames() -> [String] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: namedDirectory(), includingPropertiesForKeys: nil)) ?? []
        return urls.filter { $0.pathExtension == "json" }.map { $0.deletingPathExtension().lastPathComponent }.sorted()
    }

    struct ConfigMetadata: Codable {
        var titles: [String: String] = [:]
        var hiddenPresets: [String] = []
    }
    static func metadataURL() -> URL {
        fileURL().deletingLastPathComponent().appendingPathComponent("EnhancementConfigMetadata.json")
    }
    static func metadata() -> ConfigMetadata {
        guard let data = try? Data(contentsOf: metadataURL()), let value = try? JSONDecoder().decode(ConfigMetadata.self, from: data) else { return ConfigMetadata() }
        return value
    }
    static func saveMetadata(_ value: ConfigMetadata) throws {
        let url = metadataURL()
        if FileManager.default.fileExists(atPath: url.path) {
            let existing = try Data(contentsOf: url)
            guard (try? JSONDecoder().decode(ConfigMetadata.self, from: existing)) != nil else { throw CocoaError(.fileReadCorruptFile) }
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
    }

    enum NameCheck { case valid, invalid, duplicate }
    static func checkNewName(_ name: String) -> NameCheck {
        guard !name.isEmpty, name.count <= 80, safeName(name) == name else { return .invalid }
        let meta = metadata()
        let existing = namedNames() + presets.map(\.name) + presets.map(\.english) + Array(meta.titles.values)
        return existing.contains(where: { $0.compare(name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }) ? .duplicate : .valid
    }
    static func checkRename(_ name: String, excluding id: String) -> NameCheck {
        guard !name.isEmpty, name.count <= 80, !id.hasPrefix("custom:") || safeName(name) == name else { return .invalid }
        let meta = metadata()
        var others: [String] = []
        for preset in presets where preset.id != id {
            others.append(meta.titles[preset.id] ?? preset.name)
            others.append(preset.english)
        }
        others += namedNames().filter { "custom:" + $0 != id }
        return others.contains(where: { $0.compare(name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }) ? .duplicate : .valid
    }

    static func saveNamed(_ profile: EnhancementProfile) throws {
        var copy = profile
        copy.viewMode = "enhanced"
        ScalerSelection.normalize(&copy)
        copy.configName = safeName(profile.configName)
        let url = namedDirectory().appendingPathComponent(copy.configName + ".json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(copy)
        try data.write(to: url, options: .atomic)
    }

    static func saveCurrent(_ profile: EnhancementProfile) throws {
        let id = resolvedID(profile)
        if id.hasPrefix("custom:") {
            var copy = profile
            copy.configName = String(id.dropFirst(7))
            try saveNamed(copy)
        } else { try savePreset(profile, id: id) }
        try save(profile)
    }

    static func loadNamed(_ name: String) -> EnhancementProfile? {
        let url = namedDirectory().appendingPathComponent(safeName(name) + ".json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return decode(data, fallbackName: safeName(name))
    }

    static func moveNamedFile(_ oldURL: URL, to newURL: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: newURL.path) {
            let oldID = try fm.attributesOfItem(atPath: oldURL.path)[.systemFileNumber] as? NSNumber
            let newID = try fm.attributesOfItem(atPath: newURL.path)[.systemFileNumber] as? NSNumber
            guard oldID != nil && oldID == newID else { throw CocoaError(.fileWriteFileExists) }
            let temporary = oldURL.deletingLastPathComponent().appendingPathComponent(".rename-" + UUID().uuidString)
            try fm.moveItem(at: oldURL, to: temporary)
            do { try fm.moveItem(at: temporary, to: newURL) }
            catch { try? fm.moveItem(at: temporary, to: oldURL); throw error }
        } else { try fm.moveItem(at: oldURL, to: newURL) }
    }

    static func renameNamed(_ oldName: String, to name: String) throws {
        let directory = namedDirectory()
        let oldURL = directory.appendingPathComponent(oldName + ".json")
        let newURL = directory.appendingPathComponent(name + ".json")
        let original = try Data(contentsOf: oldURL)
        guard var saved = decode(original, fallbackName: oldName) else { throw CocoaError(.fileReadCorruptFile) }
        try moveNamedFile(oldURL, to: newURL)
        saved.configName = name; saved.configID = "custom:" + name
        do { try saveNamed(saved) }
        catch {
            do {
                try original.write(to: newURL, options: .atomic)
                try moveNamedFile(newURL, to: oldURL)
            } catch let rollback {
                throw NSError(domain: "OpenDuckFrame.ConfigRename", code: 1, userInfo: [NSLocalizedDescriptionKey: "重命名未完成，回退也失败；请检查 \(newURL.path)：\(rollback.localizedDescription)"])
            }
            throw error
        }
    }

    static func roundTripForTest() -> Bool {
        let url = fileURL()
        let backup = try? Data(contentsOf: url)
        var profile = EnhancementProfile()
        profile.interpolationEnabled = true
        profile.interpolationEngineID = "apple.frc"
        profile.modelID = "vt.frc.quality"
        profile.interpolationQuality = "quality"
        profile.rate = .fixedFPS(numerator: 60000, denominator: 1001)
        profile.scaleEnabled = true
        profile.scaleEngineID = "apple.low-sr"
        profile.outputWidth = 1920
        profile.outputHeight = 1080
        profile.viewMode = "enhanced"
        profile.appearance = "light"
        profile.captureLimit = "30"
        profile.recents = [RecentEnhancementSource(kind: "window", title: "Preview", bundleIdentifier: "com.example.preview")]
        do {
            try save(profile)
            let loaded = load()
            if let backup {
                try backup.write(to: url, options: .atomic)
            } else {
                try? FileManager.default.removeItem(at: url)
            }
            return loaded == profile
        } catch {
            if let backup { try? backup.write(to: url, options: .atomic) }
            return false
        }
    }
}

enum VideoSRAvailability {
    static func readyFactors(isFile: Bool, inputReady: Bool, factors: [Int]) -> [Int] {
        guard inputReady else { return [] }
        let available = factors.filter { $0 > 1 }.sorted()
        return isFile ? available : available.filter { $0 == 4 }
    }
}

@MainActor private enum LiveSizeChain {
    static func text(_ stats: [String: Any], generation: UInt64, config: UInt64) -> String {
        guard let chain = stats["sizeChain"] as? [String: Any],
              let gen = chain["sourceGeneration"] as? UInt64, gen == generation,
              let version = chain["configVersion"] as? UInt64, version == config,
              let endpoint = chain["endpoint"] as? String, ["output", "preview"].contains(endpoint),
              let sw = chain["sourceWidth"] as? Int, let sh = chain["sourceHeight"] as? Int,
              let pw = chain["processingWidth"] as? Int, let ph = chain["processingHeight"] as? Int,
              let bw = chain["bufferWidth"] as? Int, let bh = chain["bufferHeight"] as? Int,
              let dw = chain["drawableWidth"] as? Int, let dh = chain["drawableHeight"] as? Int,
              [sw, sh, pw, ph, bw, bh, dw, dh].allSatisfy({ $0 > 0 }) else { return "" }
        let endpointText = endpoint == "output" ? EnhancementText.t("Output", "输出") : EnhancementText.t("Preview", "预览")
        let down = (chain["downsampled"] as? Bool) == true ? " · " + EnhancementText.t("Downsampled", "已降采样") : ""
        return endpointText + ": " + EnhancementText.t("Input", "输入") + " \(sw)×\(sh) → " +
            EnhancementText.t("Processing", "处理") + " \(pw)×\(ph) → " +
            EnhancementText.t("Buffer", "缓冲") + " \(bw)×\(bh) → " +
            EnhancementText.t("Drawable", "显示面") + " \(dw)×\(dh)" + down
    }
}

// Only used after the user selects the native preset; does not touch saved settings.
private func applyNativeQualityPreset(_ profile: inout EnhancementProfile) {
    profile.interpolationEnabled = true
    profile.interpolationEngineID = "rife.metal"
    profile.interpolationQuality = "fast"
    profile.modelID = "rife-v4.25"
    profile.rate = .multiplier(2)
    profile.scaleEnabled = false
    profile.liveSpatialScaler = nil
    profile.fileSpatialScaler = nil
    profile.liveMetalFXDenoising = nil
    profile.fileMetalFXDenoising = nil
    profile.filePriorityID = nil
    profile.scaleEngineID = "apple.low-sr"
    profile.srInputPreset = 720
    profile.outputWidth = 0
    profile.outputHeight = 0
}

private enum WorkbenchDimensionPolicy {
    static let maxWidth = 3840, maxHeight = 2160

    @MainActor static var advice: String {
        EnhancementText.t("Choose Automatic or even dimensions up to 3840×2160.", "请选择自动尺寸，或输入不超过 3840×2160 的偶数宽高。")
    }

    // Keep an oversized entry visible for correction. Validate saved values too,
    // before converting them to either the live API's Int32 or a file scaler's factor.
    static func output(_ profile: EnhancementProfile) -> (width: Int32, height: Int32)? {
        let width = profile.outputWidth, height = profile.outputHeight
        if !profile.scaleEnabled || profile.usesSpatialScaler || (width == 0 && height == 0) { return (0, 0) }
        guard (2...maxWidth).contains(width), (2...maxHeight).contains(height),
              width.isMultiple(of: 2), height.isMultiple(of: 2) else { return nil }
        return (Int32(width), Int32(height))
    }

    static func canStart(_ profile: EnhancementProfile) -> Bool {
        // File playback can keep interpolation running when the scaler is unavailable.
        (profile.sourceKind == "file" && profile.interpolationEnabled) || output(profile) != nil
    }

    static func value(_ text: String, maximum: Int = maxWidth) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.allSatisfy({ $0.isASCII && $0.isNumber }),
              let number = Int(trimmed), number >= 2 else { return nil }
        return number > maximum ? number : number & ~1
    }
    static func text(_ value: Int) -> String { value > 0 ? String(value) : "—" }
    static func editable(sizeIndex: Int, scaleEnabled: Bool) -> Bool { scaleEnabled && sizeIndex == 4 }
}

enum P0DiagnosticPolicy {
    static func controlsEnabled(args: [String], isolated: Bool) -> Bool {
        isolated && args.contains("--odf-p0-controls")
    }
    static func flag(_ name: String, args: [String], isolated: Bool, overrideValue: Bool?) -> Bool {
        guard isolated else { return false }
        if controlsEnabled(args: args, isolated: isolated), let overrideValue { return overrideValue }
        return args.contains(name)
    }
}

enum WorkbenchTitle {
    static func text(_ base: String, version: String?) -> String {
        let value = (version ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return base + (value.isEmpty ? "" : " · v" + value)
    }
}

// Keep selection menus anchored below the control rather than centered on
// the selected item, while retaining NSPopUpButton's selection and actions.
@MainActor private final class AnchoredPopUpButton: NSPopUpButton {
    private func showAnchoredMenu() {
        guard isEnabled else { return }
        let choices = NSMenu()
        choices.autoenablesItems = false
        choices.minimumWidth = bounds.width
        for (index, original) in itemArray.enumerated() {
            guard let item = original.copy() as? NSMenuItem else { continue }
            item.target = self
            item.action = #selector(selectAnchoredItem(_:))
            item.representedObject = index
            item.state = index == indexOfSelectedItem ? .on : .off
            choices.addItem(item)
        }
        let bottom = isFlipped ? bounds.maxY : bounds.minY
        choices.popUp(positioning: nil, at: NSPoint(x: bounds.minX, y: bottom), in: self)
    }

    @objc private func selectAnchoredItem(_ item: NSMenuItem) {
        guard let index = item.representedObject as? Int else { return }
        selectItem(at: index)
        if let action { NSApp.sendAction(action, to: target, from: self) }
    }

    override func mouseDown(with event: NSEvent) { showAnchoredMenu() }
    override func performClick(_ sender: Any?) { showAnchoredMenu() }
    override func keyDown(with event: NSEvent) {
        if [36, 49, 76, 125].contains(event.keyCode) { showAnchoredMenu() }
        else { super.keyDown(with: event) }
    }
    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        DispatchQueue.main.async { [weak self] in self?.showAnchoredMenu() }
        return true
    }
}

private final class CollapsingLabel: NSTextField {
    override var stringValue: String {
        didSet { isHidden = stringValue.isEmpty }
    }
}

/// Wraps at the width layout assigns, so text reflows when the window resizes.
private final class FittingLabel: NSTextField {
    override func layout() {
        super.layout()
        // The wrapping width is measured on the alignment rect, which is narrower than the bounds.
        let width = alignmentRect(forFrame: bounds).width
        guard abs(preferredMaxLayoutWidth - width) > 0.5 else { return }
        preferredMaxLayoutWidth = width
        invalidateIntrinsicContentSize()
    }
}

final class EnhancementWorkbenchController: NSWindowController, NSWindowDelegate, NSTextFieldDelegate, NSToolbarDelegate {
    /// Capture callbacks call only the processor's queueing entry points.
    private final class CaptureProcessorSink: @unchecked Sendable {
        let processor: SPLiveProcessor
        init(_ processor: SPLiveProcessor) { self.processor = processor }
    }
    static let shared = EnhancementWorkbenchController()
#if !SP_APP_STORE
    // Opening a file directly must not construct a workbench just for metrics.
    private(set) static weak var existing: EnhancementWorkbenchController?

    var deferPrivacyPrompts: Bool {
        capture.running || countdown.active || filePreparing || fileOutputPlayer != nil ||
            quickWindow != nil || sourceWindowPreparing || delayedWindowSelection || startImmediatelyAfterPreparation ||
            guideStep != nil || guideStartScheduled
    }

    var usageSample: UsageSample? {
        guard capture.running, !capture.paused, let panel = outputWindow,
              panel.isVisible, panel.alphaValue > 0,
              let source = ActivitySource(rawValue: applied.sourceKind), source != .file else { return nil }
        let plan = processor.resolvedPlan
        guard plan.committed, plan.interpolationActive || plan.scaleActive else { return nil }
        return UsageSample(source: source, interpolation: plan.interpolationActive, upscale: plan.scaleActive)
    }
#endif
#if ODF_AIR_BETA_DIAGNOSTIC
    private(set) static weak var betaInstance: EnhancementWorkbenchController?
    static var betaSessionRecordingEnabled: Bool {
        SPAirBetaSessionRecorder.isEnabled
    }
    private var betaRecorder: SPAirBetaSessionRecorder?
    private var betaLiveLogWriter: SPAirBetaLiveLogWriter?
    private var betaLogWritesPaused = false
    private var betaFinishInProgress = false
    private var betaSessionFinished = false
    private var betaFinishCompletions: [() -> Void] = []
    private var betaFinishToken: UUID?
    private var betaFinishPhase = "export"
    private var betaFinishDeadline: DispatchWorkItem?
#endif

    private final class WorkbenchWindow: NSWindow {
        var beforeMouseDown: ((NSEvent) -> Void)?
        var openSettings: (() -> Void)?
        var shortcut: ((NSEvent) -> Bool)?
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
               event.charactersIgnoringModifiers == "," {
                openSettings?()
                return true
            }
            if shortcut?(event) == true { return true }
            return super.performKeyEquivalent(with: event)
        }
        override func sendEvent(_ event: NSEvent) {
            if event.type == .leftMouseDown { beforeMouseDown?(event) }
            super.sendEvent(event)
        }
    }

    private let processor = SPLiveProcessor()
    private let capture = WindowCaptureSource()
    private let outputPreview = SPLivePreviewView(frame: .zero)
    private var outputWindow: NSWindow?
    private var outputFollowsWindow = false
    private var viewerActive = false
    private var viewerFollowOverride = false
    private var viewerReturnPID: pid_t?
    private var viewerControls: ViewerCornerControls?
    private var viewerControlMode = ViewerControlMode.load()
    private let viewerModeControl = NSSegmentedControl(labels: ["", "", ""], trackingMode: .selectOne, target: nil, action: nil)
    private let viewerModeDetail = NSTextField(labelWithString: "")
    private var viewerControlsPanel: NSPanel?
    private let exitShortcut = EnhancementExitShortcut()
    private let gameShortcut = EnhancementExitShortcut(action: .game)
    private var gameControlsPanel: GameControlsPanel?
    private static let windowShortcut = EnhancementExitShortcut(action: .window)
    private var quickWindow: QuickWindow?
    private var lastQuickGeneration: UInt64?
    /// The window the shortcut session left. Coming back to it continues the session.
    private var quickReturn: (session: QuickWindow, outcome: LiveOutcome?)?
    private var quickReturnCheck: TimeInterval = 0
    /// Set while a start still owes its result.
    private var outcome: LiveOutcome?
    private var reportsPlan = false
    /// A start made here whose picture has not been on screen yet, because this window is in front.
    private var awaitingView = false
    private weak var pictureNotice: NSPanel?
    private var quickNotice: NSPanel?
    private weak var viewerStopButton: NSButton?
    private var targetHUD: NSPanel?
    private var targetCountdownHUD: NSPanel?
    private let targetFPS = NSTextField(labelWithString: "")
    private let targetCountdown = NSTextField(labelWithString: "")
    private var targetWasOnscreen = false
    private var targetOnscreen = false
    private var targetFrontmost = false
    private var targetFrame = NSRect.zero
    private var targetContentRectVerified = false
    private var targetGeometryWarned = false
    private var targetDecision: [String: Any] = [:]
    private var targetDecisionReason = "no_target"
    private var outputHiddenReason = "no_target"
    private var hudHiddenReason = "no_target"
    private var outputWarmupToken: UInt64 = 0
    private var outputMinimumCaptureHost: Int64 = 0
    private var outputWarmupStartedAt: TimeInterval = 0
    private var outputWarmupWarningShown = false
    private var profile = EnhancementProfileStore.load()
    private var applied = EnhancementProfile()
    private var cadenceRefreshHz: Double = -1
    private var cadenceCaptureLimit: Int = -1
    private var cadenceDisplayID: UInt32 = 0
    private var fileURL: URL?
    private weak var filePlayer: PlayerViewController?
    private let playlistView = SPPlaylistView(overlay: false)
    private var playlistHeight: NSLayoutConstraint!
    private var shareableWindows: [SCWindowBox] = []
    private var windowSelectionList: WindowSelectionList?
    private var shareableDisplays: [SCDisplayBox] = []
    private var ownCaptureApplications: [SCRunningApplication] = []

    private let statusLabel = FittingLabel(labelWithString: "")
    private var lastWindowOptimizationStatus = ""
    private let statsLabel = CollapsingLabel(labelWithString: "")
    private let budgetLabel = CollapsingLabel(labelWithString: "")
    private let planLabel = NSTextField(wrappingLabelWithString: "")
    private let sizeChainLabel = NSTextField(wrappingLabelWithString: "")
    private let airBetaStatusLabel = FittingLabel(wrappingLabelWithString: "")
    private let airBetaReasonLabel = FittingLabel(wrappingLabelWithString: "")
    private let sourceLabel = NSTextField(labelWithString: "")
    private let fileLimitLabel = FittingLabel(wrappingLabelWithString: "")
    private let interpolationSwitch = NSSwitch()
    private let scaleSwitch = NSSwitch()
    private let qualityPopup = NSPopUpButton()
    private let contentPopup = NSPopUpButton()
    private let predictionSlider = NSSlider(value: 100, minValue: 0, maxValue: 100, target: nil, action: nil)
    private let predictionValue = NSTextField(labelWithString: "100%")
    private let mouseWarpSwitch = NSSwitch()
    private var unbundledMouseOwner: Int32 = 0
    private var gameSourceChanging = false
    private let mouseLatencySwitch = NSSwitch()
    private let gameMetricsLabel = FittingLabel(wrappingLabelWithString: "")
    private var predictionRow: NSView?
    private let gameGoal = NSPopUpButton(frame: .zero, pullsDown: false)
    private let adaptForecast = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let neuralSearch = NSSwitch()
    private var gameGoalRow: NSView?
    private var neuralSearchRow: NSView?
    private var mouseWarpRow: NSView?
    private var mouseLatencyRow: NSView?
    private let detailsToggle = NSButton()
    private let detailsValue = NSTextField(labelWithString: "")
    private let scrubber = WorkbenchScrubber(frame: .zero)
    private let sourceSidebar = NSStackView()
    private var sourceButtons: [SourceButton] = []
    private let sidebarMaterial = NSVisualEffectView()
    private let sourceSummary = NSStackView()
    private let sourceText = NSStackView()
    private let summarySpacer = NSView()
    private var detailsExpanded = false
    private let statusIcon = NSImageView()
    private var choosingWindow = false
    private var wideLayout = false
    private var compactConstraints: [NSLayoutConstraint] = []
    private var wideConstraints: [NSLayoutConstraint] = []
    private weak var sourceSeparator: NSBox?
    private var displayedFilePath: String?
    private let playbackBar = NSStackView()
    private let previewPlay = NSButton()
    private let previewBack = NSButton()
    private let previewNext = NSButton()
    private let showPlayerButton = NSButton()
    private let lowLatencySizePopup = NSPopUpButton()
    private let tierPopup = NSPopUpButton()
    private let tierHint = NSTextField(wrappingLabelWithString: "")
    private var tierGroup: NSView?
    private var tierRows: [NSView] = []
    private lazy var gameCheckButton = button(EnhancementText.t("Test this Mac", "测试本机性能"), #selector(checkGamePerformance))
    private lazy var useCheckButton = button(EnhancementText.t("Use suggestion", "填入推荐设置"), #selector(useGameCheck))
    private let gameCheckSpinner = NSProgressIndicator()
    private let gameCheckHint = NSTextField(wrappingLabelWithString: "")
    private var checkRow: FormRow?
    private var gameCheck: (job: SPGameBenchmark, profile: EnhancementProfile, hz: Int)?
    private let gameCheckQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        return queue
    }()
    private let rateSummary = NSTextField(labelWithString: "")
    private let fpsPopup = NSPopUpButton()
    private let fpsNum = NSTextField()
    private let fpsDen = NSTextField()
    private let multiplierControl = NSSegmentedControl()
    private let scalePopup = NSPopUpButton()
    private let scaleQualityPopup = NSPopUpButton()
    private var scaleQualityRow: NSView?
    private let filePriorityPopup = NSPopUpButton()
    private let filePriorityHint = FittingLabel(wrappingLabelWithString: "")
    private var filePriorityRow: NSView?
    private var srLibraryButtons: [String: NSButton] = [:]
    private let sizePopup = AnchoredPopUpButton()
    private let srInputPopup = NSPopUpButton()
    private let srInputHelp = NSButton(title: "", target: nil, action: nil)
    private let sourceWindowPopup = NSPopUpButton()
    private let sourceWindowHelp = NSButton(title: "", target: nil, action: nil)
    private var srInputRow: NSView?
    private var sourceWindowRow: NSView?
    private let sourceWindowHint = FittingLabel(wrappingLabelWithString: "")
    private let srInputHint = FittingLabel(wrappingLabelWithString: "")
    private var sourceWindowPreparing = false
    private var sourceWindowConfirmedAfter: UInt64 = 0
    private var sourceWindowConfirmedStarted: TimeInterval = 0
    private var sourceWindowConfirmedTarget: CaptureTarget?
    private var sourceWindowConfirmedSelection: SourceWindowResize.Selected?
    private let widthField = NSTextField()
    private let heightField = NSTextField()
    private var dimensionEditOriginal: [ObjectIdentifier: String] = [:]
    private let displayPopup = NSPopUpButton()
    private let windowPresentationPopup = NSPopUpButton()
    private let windowPresentationHint = FittingLabel(wrappingLabelWithString: "")
    private var windowPresentationRow: NSView?
    private var windowPresentationTarget: CaptureTarget?
    private let fullscreenCheck = NSSwitch()
    private var interactionArmed = false
    private var interactionFailure = ""
    private var interactionSourceUnobstructed = false
    private var interactionObstructionWait = P1ObstructionWait()
    private var interactionRequestGeneration: UInt64 = 0
    private var interactionRequestConfig: UInt64 = 0
    private var interactionFocusAcquired = false
    private var interactionFocusDeadline: TimeInterval = 0
    private var interactionGuardFirst: [String: Any]?
    private var interactionGuardLast: [String: Any]?
    private var interactionAXBusy = false
    private var interactionAXLastRequest: TimeInterval = 0
    private var interactionGeometryWaitAt: TimeInterval = 0
    private var inputRouter: LiveInputRouter?
    private let fpsSwitch = NSSwitch()
    private let compareSwitch = NSSwitch()
    private let lookSwitch = NSSwitch()
    private let lookHDR = NSSwitch()
    private let lookCRT = NSButton(checkboxWithTitle: "CRT", target: nil, action: nil)
    private let lookLines = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let lookGrid = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let lookSharpness = NSSlider(value: 25, minValue: 0, maxValue: 100, target: nil, action: nil)
    private let lookValue = NSTextField(labelWithString: "")
    private let lookHint = FittingLabel(wrappingLabelWithString: "")
    private var lookGroup: NSView?
    private var lookBody: NSStackView?
    private var compareSplit = 0.5
    private var compareRedrawing = false
    private weak var comparedPlayer: PlayerViewController?
    private var comparePanels: (line: NSPanel, grip: NSPanel)?
    private var comparing: Bool { compareSwitch.state == .on }
    private let regionButton = NSButton(title: "", target: nil, action: nil)
    private let outputFPS = NSTextField(labelWithString: "")
    private var lastStatsReceipt: TimeInterval = 0
    private var fpsCanObserve = false
    private var fpsOutputObservable = false
#if !SP_APP_STORE
    private var qualityReportButton: NSButton?
    private var lastQualityObservation: TimeInterval = 0
#endif
    private let appearanceControl = NSSegmentedControl(labels: ["S", "L", "D"], trackingMode: .selectOne, target: nil, action: nil)
    private let languageControl = NSSegmentedControl(labels: ["中文", "English", "More"], trackingMode: .selectOne, target: nil, action: nil)
    private let languageDetail = NSTextField(wrappingLabelWithString: "")
    private var settingsWindow: NSWindow?
    private var settingsStack: NSStackView?
    private var experimentComparisonPanel: ExperimentComparisonPanel?
    private var experimentPanelAutoOpened = false
    private let enhancementDelayControl = NSSegmentedControl(labels: ["3 s", "5 s", "10 s", "Custom"], trackingMode: .selectOne, target: nil, action: nil)
    private let enhancementDelayField = NSTextField(string: "3")
    private let enhancementDelayStepper = NSStepper()
    private let enhancementDelayCustomRow = NSStackView()
    private var enhancementDelayCustomSelected = false
    private let pageControl = NSSegmentedControl()
    private let configPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let configActions = NSPopUpButton(frame: .zero, pullsDown: true)
    private var scaleBody: NSView?
    private var framesBody: NSView?
    private var targetRateRow: NSView?
    private var multiplierRow: NSView?
    private var dimensionRow: NSView?
    private var fullscreenRow: NSView?
    private var displayRow: NSView?
    private var formLabels: [(NSTextField, NSView)] = []
    private var hasPendingFormChanges = false
    private let captureCapPopup = NSPopUpButton()
    private let recentStack = NSStackView()
    private var liveLogTimer: Timer?
    private var visibilityTimer: Timer?
#if !SP_APP_STORE
    private let libraryPlayback = LibraryPlayback.Session()
#endif
    static var liveLogPath: String?
    private var r7Health = R7PresentationHealth()
    private var r7Visibility = ""
    private var r7LastHealthAt: TimeInterval = 0
    private var r7Diagnostics: Bool { PixelDiagnosticsPolicy.enabled(CommandLine.arguments) }
    private var p0ControlsEnabled: Bool { P0DiagnosticPolicy.controlsEnabled(args: CommandLine.arguments, isolated: r7Diagnostics) }
    private var p0OpaqueOverride: Bool?
    private var p0ActivateOverride: Bool?
    private var p0OpaqueButton: NSButton?
    private var p0ActivateButton: NSButton?
    private var p0CaptureButton: NSButton?
    private var p0MainOpaqueButton: NSButton?
    private var p0MainActivateButton: NSButton?
    private var p0MainCaptureButton: NSButton?
    private var p0MainActionInProgress = false
    private var geometryObservedWindow: CGWindowID = 0
    private var geometryObservedGeneration: UInt64 = 0
    private var geometryObservedBounds: CGRect = .null
    private var geometryBoundsChangedHost: UInt64 = 0
    private func r7Flag(_ flag: String) -> Bool {
        let overrideValue = flag == "--odf-r7-opaque" ? p0OpaqueOverride : (flag == "--odf-r7-activate" ? p0ActivateOverride : nil)
        return P0DiagnosticPolicy.flag(flag, args: CommandLine.arguments, isolated: r7Diagnostics, overrideValue: overrideValue)
    }
    private let shareStack = NSStackView()
    private let diagnosticLabel = NSTextField(labelWithString: "")
    private let sourceStripLabel = NSTextField(labelWithString: "")
    private let sourceMetaLabel = NSTextField(labelWithString: "")
    private var startButton: NSButton?
    private var windowShortcutGroup: NSView?
    private var delayedStartButton: NSButton?
    private var stopButton: NSButton?
    private var actionButtons: NSStackView?
    private let footerStack = NSStackView()
    private var sourceActionButton: NSButton?
    private var sourceStrip: NSView?
    private var playbackRow: NSView?
    private let sourceSymbol = NSImageView()
    private lazy var sourceSymbolSize = sourceSymbol.widthAnchor.constraint(equalToConstant: 44)
    private var emptySourceButton: NSButton?
    private var guideStep: WorkbenchGuideStep?
    private var guidePopover: NSPopover?
    private var guideStartScheduled = false
    private let loginControl = NSSwitch()
    private let dockControl = NSSwitch()
    private var activeSourceTitle = ""
    private var activeSourceKind = ""
    private var activeSourceBundle = ""
    private let rememberApp = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private var appRules = AppRules.load()
    private var appWatch = AppWatch()
    private var competingWindow: CGWindowID?
    /// The manual settings to return to. Set only while an app started enhancement by itself.
    private var autoPrevious: EnhancementProfile?
    private var autoStarting: TimeInterval?
    private var autoNextCheck: TimeInterval = 0
    private var liveHealth = LiveHealth()
    /// What the region picker was opened over.
    private var regionTarget: CaptureTarget?
    private var manualSourceChoice = false
    private let stageHost = NSView()
    private let sourceHost = NSView()
    private let libraryHost = NSView()
    private let enginePopup = AnchoredPopUpButton()
    private static let sourceKinds = ["window", "file", "display"]
    private let sourceKindControl = NSSegmentedControl(labels: ["窗口", "视频文件", "显示器"], trackingMode: .selectOne, target: nil, action: nil)
    private let phaseLabel = FittingLabel(wrappingLabelWithString: "")
    private let compatibilityButton = NSButton(title: "改用 Apple 帧率转换", target: nil, action: nil)
    private var page = 0
    private var pendingApply: EnhancementProfile?
    private var liveApply = LiveApplyTracker()
    private var pendingSourceGeneration: UInt64?
    private var liveApplyFailure = ""
    /// The rate the playing file was given.
    private var fileRate: RateRequest?
    private var shownReducedFPS = 0.0
    private var shownFileScale = ""
    /// Set when the applied plan went on without its upscaler.
    private var fileScaleFailure = ""
    /// What the size menus were last checked for.
    private var scaleChoicesKey = ""
    /// The refresh rate a rematch was last tried for, until it succeeds. Once is enough for each.
    private var rematchHz = 0
    private var fileApplied: EnhancementProfile?
    private var fileOutputToken: UInt64 = 0
    private weak var fileOutputPlayer: PlayerViewController?
    private var filePreparing = false
    private var filePrepareToken: UInt64 = 0
    private weak var filePreparingPlayer: PlayerViewController? {
        didSet {
            oldValue?.refreshMotionSmoothingControl()
            filePreparingPlayer?.refreshMotionSmoothingControl()
        }
    }
    /// The player's own button started this plan, so nobody is looking at the workbench.
    private var startedFromPlayer = false
    private var lastStats: [String: Any] = [:]
    private var customRateRow: NSView?
    private var interpolationQualityRow: NSView?
    private var engineRow: NSView?
    private var contentRow: NSView?
    private var lowLatencySizeRow: NSView?
    private var applyingFileSettings = false
    private var fileApplyError = "" {
        didSet {
            guard startedFromPlayer, !fileApplyError.isEmpty else { return }
            startedFromPlayer = false
            showWorkbench()
        }
    }
    /// The failure in the status line, in both languages, with the engine's own text for the tooltip.
    private var failure: (en: String, zh: String, detail: String)?
    private var lastFileStatsUpdate: TimeInterval = 0
    private var generation: UInt64 = 1
    private var renameEditor: ConfigRenameField?
    private var renameID: String?
    private var countdown = EnhancementCountdown()
    private var countdownTimer: Timer?
    private var countdownSourceGeneration: UInt64?
    private var delayedWindowSelection = false
    private var startImmediatelyAfterPreparation = false
    private var screenCountdownPanels: [NSPanel] = []
    private var screenCountdownLabels: [NSTextField] = []
    private let previewCountdown = NSTextField(labelWithString: "")
    private let outputCountdown = NSTextField(labelWithString: "")

    private struct SCWindowBox { var title: String; var bundle: String; var window: Any }
    private struct SCDisplayBox { var title: String; var display: Any }

    private init() {
        let window = WorkbenchWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 700),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "OpenDuckFrame"
        super.init(window: window)
#if !SP_APP_STORE
        Self.existing = self
#endif
#if ODF_AIR_BETA_DIAGNOSTIC
        Self.betaInstance = self
#endif
        let id = EnhancementProfileStore.resolvedID(profile)
        profile.configID = id
        if EnhancementProfileStore.isReplacedPreset(profile, id) { applyPresetDefaults(id) }
        if SPRifeExperiments.available { useRifeComparisonProfile() }
        applyAirBetaPreset(&profile)
        window.delegate = self
        let contentHost = NSView(frame: NSRect(origin: .zero, size: window.contentLayoutRect.size))
        contentHost.autoresizingMask = [.width, .height]
        window.contentView = contentHost
        let content = build()
        content.translatesAutoresizingMaskIntoConstraints = false
        contentHost.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
            content.topAnchor.constraint(equalTo: contentHost.topAnchor),
            content.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor),
        ])
        installToolbar(on: window)
        window.openSettings = { [weak self] in self?.showSettings() }
        window.shortcut = { [weak self] in self?.handleShortcut($0) ?? false }
        let minimumFrameSize = NSSize(width: 540, height: 620)
        let minimumContentSize = window.contentRect(forFrameRect: NSRect(origin: .zero, size: minimumFrameSize)).size
        // Auto Layout derives the window minimum from its content constraints.
        NSLayoutConstraint.activate([
            content.widthAnchor.constraint(greaterThanOrEqualToConstant: minimumContentSize.width),
            content.heightAnchor.constraint(greaterThanOrEqualToConstant: minimumContentSize.height),
        ])
        let frameName = "OpenDuckFrame.Workbench.Adaptive"
        window.setFrameAutosaveName(frameName)
        if !window.setFrameUsingName(frameName) {
            window.setFrame(NSRect(origin: window.frame.origin, size: NSSize(width: 904, height: 646)), display: false)
            window.center()
        }
        updateLayout(size: window.frame.size)
        window.initialFirstResponder = wideLayout ? sourceButtons.first : sourceKindControl
        window.beforeMouseDown = { [weak self] event in self?.endDimensionEditingBeforeClick(event) }
        installCountdownLabels()
        installFPSLabels()
        wire()
        loadControls()
        applyAppearance()
        refreshPlanLabel()
        updateFPSOverlay()
    }

    required init?(coder: NSCoder) { nil }

    private func installCountdownLabels() {
        for (host, label) in [(outputPreview, outputCountdown)] {
            label.font = .monospacedDigitSystemFont(ofSize: 40, weight: .semibold)
            label.textColor = .white
            label.alignment = .center
            label.wantsLayer = true
            label.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
            label.layer?.cornerRadius = 48
            label.isHidden = true
            label.translatesAutoresizingMaskIntoConstraints = false
            host.addSubview(label)
            NSLayoutConstraint.activate([
                label.centerXAnchor.constraint(equalTo: host.centerXAnchor),
                label.centerYAnchor.constraint(equalTo: host.centerYAnchor),
                label.widthAnchor.constraint(equalToConstant: 96),
                label.heightAnchor.constraint(equalToConstant: 96),
            ])
        }
    }

    private func installFPSLabels() {
        for (host, label) in [(outputPreview, outputFPS)] {
            let plate = NSView()
            plate.wantsLayer = true
            plate.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.62).cgColor
            plate.layer?.cornerRadius = 6
            plate.translatesAutoresizingMaskIntoConstraints = false
            label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            label.textColor = .white
            label.maximumNumberOfLines = 0
            label.lineBreakMode = .byWordWrapping
            label.translatesAutoresizingMaskIntoConstraints = false
            plate.addSubview(label)
            host.addSubview(plate)
            NSLayoutConstraint.activate([
                plate.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 12),
                plate.trailingAnchor.constraint(lessThanOrEqualTo: host.trailingAnchor, constant: -12),
                plate.topAnchor.constraint(equalTo: host.topAnchor, constant: 12),
                label.leadingAnchor.constraint(equalTo: plate.leadingAnchor, constant: 8),
                label.trailingAnchor.constraint(equalTo: plate.trailingAnchor, constant: -8),
                label.topAnchor.constraint(equalTo: plate.topAnchor, constant: 4),
                label.bottomAnchor.constraint(equalTo: plate.bottomAnchor, constant: -4),
            ])
            plate.isHidden = true
        }
    }

    private func updateFPSOverlay() {
        updateLiveLookHint()
        let enabled = fpsSwitch.state == .on
        let isFile = profile.sourceKind == "file"
        let now = ProcessInfo.processInfo.systemUptime
        let endpointVisible = outputPreview.drawableVisibleSnapshot && outputPreview.exposedSnapshot
        let canObserve = !isFile && capture.running && !capture.paused && (endpointVisible || targetFrontmost)
        fpsOutputObservable = !isFile && capture.running && !capture.paused && endpointVisible
        if canObserve != fpsCanObserve {
            fpsCanObserve = canObserve
            lastStatsReceipt = 0
            processor.resetFPSObservations()
        }
        let players = NSApp.windows.compactMap { $0.contentViewController as? PlayerViewController }
        let selectedPlayer = isFile ? selectedFilePlayer() : nil
        for player in players {
            player.setWorkbenchFPSObservation(player.workbenchFPSVisible)
        }
        let fileInput = selectedPlayer?.workbenchInputEstimateFPS ?? -1
        let fileOutput = selectedPlayer?.workbenchPresentedFPS ?? -1
        let fileInputText = fileInput.isFinite && fileInput > 0 ? String(format: "%.1f", fileInput) : "—"
        let fileOutputText = fileOutput.isFinite && fileOutput > 0 ? String(format: "%.1f", fileOutput) : "—"
        let hasPlan = isFile ? isEnhancing : (capture.running && processor.resolvedPlan.committed &&
            (processor.resolvedPlan.interpolationActive || processor.resolvedPlan.scaleActive))
        var text: String
        if isFile {
            text = EnhancementText.t("Input≈", "输入≈") + " \(fileInputText)" +
                (hasPlan ? " → " + EnhancementText.t("Output", "输出") + " \(fileOutputText)" : "") + " FPS"
            if hasPlan, let player = selectedPlayer, player.workbenchIsPlaying {
                let health = LiveHealth(missed: player.workbenchMotionPlusActive ? player.workbenchInterpolationMissed : -1,
                                        latencyMs: player.workbenchVideoDelayMs).text(chinese: EnhancementText.chinese)
                if !health.isEmpty { text += "\n" + health }
            }
        } else {
            let plan = processor.resolvedPlan
            text = LiveFPSOverlay.text(stats: lastStats, now: now, receipt: lastStatsReceipt,
                generation: capture.currentGeneration, config: plan.configVersion,
                running: capture.running, paused: capture.paused, committed: plan.committed,
                interpolation: plan.interpolationActive, canObserve: canObserve,
                outputObservable: fpsOutputObservable, chinese: EnhancementText.chinese,
                automatic: plan.interpolationActive && applied.usesAutomaticVideoCadence)
            let current = LiveFPSOverlay.fresh(stats: lastStats, now: now, receipt: lastStatsReceipt,
                generation: capture.currentGeneration, config: plan.configVersion,
                running: capture.running, paused: capture.paused)
            let health = hasPlan && fpsOutputObservable && current
                ? liveHealth.text(chinese: EnhancementText.chinese) : ""
            if !health.isEmpty { text += "\n" + health }
        }
        for label in [targetFPS] {
            label.stringValue = text
        }
        if !isFile && outputWarmupWarningShown && outputWindow?.isVisible == true && (outputWindow?.alphaValue ?? 1) < 1 {
            targetFPS.stringValue += EnhancementText.t(" · Not ready", " · 未就绪")
        }
        outputFPS.superview?.isHidden = true
        targetFPS.superview?.isHidden = !enabled
        let hasSample = fileInputText != "—" || (hasPlan && fileOutputText != "—")
        for player in players {
            player.setWorkbenchFPSOverlay(text: text, enabled: enabled && isFile && player === selectedPlayer
                && player.workbenchFPSVisible && hasSample)
        }
        if !isFile && !lastStats.isEmpty { updateStatsText(lastStats) }
    }

    @objc private func fpsVisibilityChanged() {
        FPSPreference.set(fpsSwitch.state == .on, in: .standard)
        updateFPSOverlay()
    }

    private func updateCountdownDisplay() {
        let showing = countdown.active && !sourceWindowPreparing && !delayedWindowSelection && !startImmediatelyAfterPreparation
        let text = showing ? "\(countdown.remaining)" : ""
        for label in screenCountdownLabels { label.stringValue = "\(countdown.remaining)" }
        for label in [previewCountdown, outputCountdown] {
            label.stringValue = text
            label.isHidden = !showing
        }
        outputCountdown.isHidden = true
        targetCountdown.stringValue = text
        targetCountdown.isHidden = !showing
        let selected = profile.sourceKind == "file" ? selectedFilePlayer() : nil
        for player in NSApp.windows.compactMap({ $0.contentViewController as? PlayerViewController }) {
            player.setWorkbenchCountdown(text, enabled: showing && player === selected)
        }
        refreshActions()
    }

    private func cancelCountdown() {
        let wasActive = countdown.active || delayedWindowSelection || startImmediatelyAfterPreparation
        delayedWindowSelection = false
        startImmediatelyAfterPreparation = false
        hideScreenCountdown()
        if let player = fileOutputPlayer {
            fileOutputToken &+= 1
            fileOutputPlayer = nil
            player.workbenchCancelFileOutput()
        }
        if filePreparing {
            filePrepareToken &+= 1
            filePreparing = false
            filePreparingPlayer?.workbenchCancelFileLanczosPreparation()
            filePreparingPlayer?.workbenchCancelFileRifePreparation()
            filePreparingPlayer = nil
            refreshActions()
        }
        sourceWindowPreparing = false
        sourceWindowConfirmedAfter = 0; sourceWindowConfirmedTarget = nil; sourceWindowConfirmedSelection = nil
        guard wasActive else { return }
        recordPlanEvent("countdown_cancelled")
        countdown.cancel()
        countdownTimer?.invalidate()
        countdownTimer = nil
        countdownSourceGeneration = nil
        updateCountdownDisplay()
    }

    func showWorkbench() {
        applyAppearance()
        showWindow(nil)
        installWorkbenchMenuEntries()
        NSApp.activate(ignoringOtherApps: true)
        startLiveLogIfNeeded()
        scheduleGuideIfNeeded()
        if SPRifeExperiments.available, !SPRifeExperiments.airBeta, !experimentPanelAutoOpened,
           CommandLine.arguments.contains("--odf-experiment-comparison") {
            experimentPanelAutoOpened = true
            showExperimentComparison()
        }
    }

    func isPreparing(_ player: PlayerViewController) -> Bool { filePreparingPlayer === player }

    static func prewarmFileIfSelected(_ player: PlayerViewController) {
        guard let path = player.openMediaPath else { return }
        // Opening a movie directly must not construct the workbench or read
        // its saved profile on the main thread.
        Task { [weak player] in
            let saved = await Task.detached(priority: .utility) { EnhancementProfileStore.load() }.value
            guard let player, player.openMediaPath == path, player.workbenchHasVideo,
                  saved.canPrewarmFileAppleSR || saved.canPrewarmFileInterpolation else { return }
            var pictures = 1.0
            if saved.interpolationEnabled {
                let fps = player.workbenchSourceFPS
                let hz = player.view.window?.screen?.maximumFramesPerSecond ?? 0
                let matched = saved.matchesDisplay ? displayTarget(source: fps, for: saved, hz: hz) : nil
                let rate = saved.fileRate(matching: matched, input: fps)
                guard fps > 0, let target = WorkbenchRate.target(rate, input: fps) else { return }
                pictures = target / fps
            }
            player.prewarmFile(pictures: pictures, appleSR: saved.canPrewarmFileAppleSR)
        }
    }

    /// One click in the player: enhance this movie with the current choices. The workbench opens only if that fails.
    func startFileEnhancement(for player: PlayerViewController) {
        guard !filePreparing, selectFile(of: player) else { return }
        startedFromPlayer = true
        applyFileRequest()
    }

    /// Turning it off in the player ends all of that, also while it is still getting ready.
    func stopFileEnhancement(for player: PlayerViewController) -> Bool {
        guard profile.sourceKind == "file", selectedFilePlayer() === player,
              filePreparing || fileApplied?.interpolationEnabled == true else { return false }
        startedFromPlayer = false
        stopImmediately()
        return true
    }

    func showFileEnhancement(for player: PlayerViewController) {
        if profile.sourceKind == "file", selectedFilePlayer() === player,
           countdown.active || filePreparing || fileOutputPlayer != nil || isEnhancing {
            showPage(0)
            showWorkbench()
            refreshActions()
            return
        }
        guard selectFile(of: player) else { return }
        showWorkbench()
        showNotice(EnhancementText.t("Click Start Enhancement to apply the selected engine to this video.",
                                    "点击开始增强，将所选引擎应用到此视频。"))
    }

    private func selectFile(of player: PlayerViewController) -> Bool {
        guard player.workbenchHasVideo, let path = player.openMediaPath else { return false }
        showPage(0)
        quickReturn = nil
        endPreviousSource()
        fileApplyError = ""
        statusLabel.textColor = .labelColor
        let url = URL(fileURLWithPath: path)
        if fileURL?.standardizedFileURL != url.standardizedFileURL { fileApplied = nil }
        fileURL = url
        filePlayer = player
        profile.sourceKind = "file"
        profile.sourceTitle = url.lastPathComponent
        profile.sourceBundleIdentifier = ""
        profile.interpolationEnabled = true
        LiveEngineSelection.normalize(&profile)
        activeSourceKind = "file"
        activeSourceBundle = ""
        showSourceTitle(url.lastPathComponent)
        loadControls()
        persist()
        return true
    }

    func showPlaybackFailure(_ message: String) {
        showWorkbench()
        statusLabel.stringValue = message
        statusLabel.textColor = .systemRed
    }

    func showNotice(_ message: String) {
        statusLabel.stringValue = message
        statusLabel.textColor = .labelColor
    }

    @objc private func showExperimentComparison() {
        guard SPRifeExperiments.available, !SPRifeExperiments.airBeta else { return }
        if experimentComparisonPanel == nil {
            experimentComparisonPanel = ExperimentComparisonPanel(selectionChanged: { [weak self] selection in
                self?.selectExperimentComparison(selection)
            }, switchBuild: { [weak self] in
                guard let self else { throw CancellationError() }
                self.readControls()
                self.stop()
                guard self.saveCurrentProfile() else {
                    throw NSError(domain: "OpenDuckFrame.ExperimentComparison", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: self.statusLabel.stringValue])
                }
                try await SPRifeExperiments.switchBuild()
            })
        }
        experimentComparisonPanel?.window?.appearance = window?.appearance
        experimentComparisonPanel?.present()
    }

    private func selectExperimentComparison(_ selection: SPRifeExperimentSelection) {
        guard SPRifeExperiments.available, !SPRifeExperiments.airBeta else { return }
        readControls()
        stop()
        SPRifeExperiments.selection = selection
        useRifeComparisonProfile()
        loadControls()
        guard saveCurrentProfile() else {
            experimentComparisonPanel?.showStatus(statusLabel.stringValue, error: true)
            return
        }
        let message = EnhancementText.t(
            "Options saved for ODF-VFI. Enhancement stopped; click Start Enhancement to apply them.",
            "方案已保存为 ODF-VFI。增强已停止，请点击开始增强后应用。")
        showNotice(message)
        experimentComparisonPanel?.showStatus(message)
    }

    private func useRifeComparisonProfile() {
        profile.interpolationEnabled = true
        profile.interpolationEngineID = "rife.metal"
        profile.modelID = "rife-v4.25"
        profile.rifeStreamEnabled = true
        if !["fast", "balanced", "hq"].contains(profile.interpolationQuality) {
            profile.interpolationQuality = "fast"
        }
    }

    private func handleShortcut(_ event: NSEvent) -> Bool {
        guard page == 0, window?.attachedSheet == nil, renameEditor == nil,
              !SPRifeExperiments.airBeta, !event.isARepeat else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if modifiers == .command, event.charactersIgnoringModifiers == "f", profile.sourceKind == "window" {
            if hasSelectedSource && windowSelectionList?.isHidden == true {
                changeWindow()
            } else {
                windowSelectionList?.reloadWindows()
            }
            if guideStep != nil { finishWorkbenchGuide() }
            return windowSelectionList?.focusSearch() == true
        }
        guard guideStep == nil else { return false }
        if profile.sourceKind == "window", windowSelectionList?.handleReturn(event) == true { return true }
        guard !(window?.firstResponder is NSTextView) else { return false }
        if modifiers.isEmpty, event.keyCode == 53 {
            if countdown.active || delayedWindowSelection || startImmediatelyAfterPreparation {
                start()
                return true
            }
            if filePreparing || (pendingApply != nil && !isEnhancing) {
                stop()
                return true
            }
        }
        if modifiers == .command, [36, 76].contains(event.keyCode), hasSelectedSource,
           !countdown.active, !delayedWindowSelection, !startImmediatelyAfterPreparation,
           !filePreparing, pendingApply == nil, startButton?.isHidden == false, startButton?.isEnabled == true {
            startSelectedSource(immediate: true)
            return true
        }
        return false
    }

    private func build() -> NSView {
        let root = WorkbenchVideoDrop()
        if !SPRifeExperiments.airBeta {
            root.openVideo = { [weak self] urls in
                guard let self else { urls.forEach(spReleaseSecurityScopedGrant); return }
                if self.profile.sourceKind == "file", let player = self.selectedFilePlayer() {
                    player.playlist.append(urls)
                } else {
                    self.openWorkbenchVideo(urls)
                }
            }
        }
        root.wantsLayer = true
        for view in [stageHost, sourceHost, libraryHost] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        appearanceControl.target = self
        appearanceControl.action = #selector(appearanceChanged)
        languageControl.target = self
        languageControl.action = #selector(languageChanged)
        languageControl.selectedSegment = EnhancementText.chinese ? 0 : 1

        // The sidebar folds above the inspector on narrow windows.
        sidebarMaterial.material = .sidebar
        sidebarMaterial.blendingMode = .behindWindow
        sidebarMaterial.isHidden = true
        let source = stageBand(sourceBlock(), top: 16, bottom: 12)
        let sourceDivider = divider()
        sourceSeparator = sourceDivider
        let inspectorScroll = scrolled(stageBand(inspectorColumn(), top: 16, bottom: 20), inset: 0)
        let runDivider = divider()
        let run = stageBand(runPanel(), top: 14, bottom: 14)
        for view in [sidebarMaterial, source, sourceDivider, inspectorScroll, runDivider, run] {
            view.translatesAutoresizingMaskIntoConstraints = false
            stageHost.addSubview(view)
        }
        let sourceScroll = scrolled(readableColumn(sourceColumn(), maxWidth: 720))
        let libraryScroll = scrolled(readableColumn(libraryColumn(), maxWidth: 720))
        sourceHost.addSubview(sourceScroll)
        libraryHost.addSubview(libraryScroll)
        NSLayoutConstraint.activate([
            stageHost.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            stageHost.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stageHost.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stageHost.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            sourceHost.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor, constant: 10),
            sourceHost.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: WorkbenchStyle.edge),
            sourceHost.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -WorkbenchStyle.edge),
            sourceHost.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -WorkbenchStyle.edge),
            libraryHost.leadingAnchor.constraint(equalTo: sourceHost.leadingAnchor),
            libraryHost.trailingAnchor.constraint(equalTo: sourceHost.trailingAnchor),
            libraryHost.topAnchor.constraint(equalTo: sourceHost.topAnchor),
            libraryHost.bottomAnchor.constraint(equalTo: sourceHost.bottomAnchor),
            sourceScroll.leadingAnchor.constraint(equalTo: sourceHost.leadingAnchor),
            sourceScroll.trailingAnchor.constraint(equalTo: sourceHost.trailingAnchor),
            sourceScroll.topAnchor.constraint(equalTo: sourceHost.topAnchor),
            sourceScroll.bottomAnchor.constraint(equalTo: sourceHost.bottomAnchor),
            libraryScroll.leadingAnchor.constraint(equalTo: libraryHost.leadingAnchor),
            libraryScroll.trailingAnchor.constraint(equalTo: libraryHost.trailingAnchor),
            libraryScroll.topAnchor.constraint(equalTo: libraryHost.topAnchor),
            libraryScroll.bottomAnchor.constraint(equalTo: libraryHost.bottomAnchor),
            source.topAnchor.constraint(equalTo: stageHost.topAnchor),
            source.leadingAnchor.constraint(equalTo: stageHost.leadingAnchor),
            sidebarMaterial.topAnchor.constraint(equalTo: stageHost.topAnchor),
            sidebarMaterial.leadingAnchor.constraint(equalTo: source.leadingAnchor),
            sidebarMaterial.trailingAnchor.constraint(equalTo: source.trailingAnchor),
            sidebarMaterial.bottomAnchor.constraint(equalTo: stageHost.bottomAnchor),
            sourceDivider.topAnchor.constraint(equalTo: source.bottomAnchor),
            sourceDivider.leadingAnchor.constraint(equalTo: stageHost.leadingAnchor),
            sourceDivider.trailingAnchor.constraint(equalTo: source.trailingAnchor),
            inspectorScroll.trailingAnchor.constraint(equalTo: stageHost.trailingAnchor),
            inspectorScroll.bottomAnchor.constraint(equalTo: runDivider.topAnchor),
            runDivider.leadingAnchor.constraint(equalTo: inspectorScroll.leadingAnchor),
            runDivider.trailingAnchor.constraint(equalTo: stageHost.trailingAnchor),
            run.topAnchor.constraint(equalTo: runDivider.bottomAnchor),
            run.leadingAnchor.constraint(equalTo: inspectorScroll.leadingAnchor),
            run.trailingAnchor.constraint(equalTo: stageHost.trailingAnchor),
            run.bottomAnchor.constraint(equalTo: stageHost.bottomAnchor),
        ])
        compactConstraints = [
            source.trailingAnchor.constraint(equalTo: stageHost.trailingAnchor),
            inspectorScroll.topAnchor.constraint(equalTo: sourceDivider.bottomAnchor),
            inspectorScroll.leadingAnchor.constraint(equalTo: stageHost.leadingAnchor),
        ]
        let sidebarWidth = source.widthAnchor.constraint(equalToConstant: 382)
        sidebarWidth.priority = .init(499)
        let sidebarHeight = source.bottomAnchor.constraint(lessThanOrEqualTo: stageHost.bottomAnchor)
        sidebarHeight.priority = .init(490)
        let sidebarEdge = inspectorScroll.leadingAnchor.constraint(equalTo: source.trailingAnchor)
        // The system computes the minimum before the resize callback switches columns.
        sidebarEdge.priority = .init(499)
        wideConstraints = [
            sidebarWidth, sidebarHeight,
            inspectorScroll.topAnchor.constraint(equalTo: stageHost.topAnchor),
            sidebarEdge,
        ]
        NSLayoutConstraint.activate(compactConstraints)
        showPage(0)
        rebuildConfigRows()
        return root
    }

    func windowDidResize(_ notification: Notification) {
        guard let window else { return }
        updateLayout(size: window.frame.size)
#if !SP_APP_STORE
        fitUpdateToolbar()
#endif
    }

    private func updateLayout(size: NSSize) {
        guard !wideConstraints.isEmpty else { return }
        let wide = size.width >= 858 && !SPRifeExperiments.airBeta
        windowSelectionList?.setExpandedLayout(wide)
        playlistHeight.constant = wide ? max(160, size.height - 360) : (size.height < 680 ? 136 : 184)
        guard wide != wideLayout else { return }
        wideLayout = wide
        NSLayoutConstraint.deactivate(wide ? compactConstraints : wideConstraints)
        NSLayoutConstraint.activate(wide ? wideConstraints : compactConstraints)
        sourceSeparator?.isHidden = wide
        sidebarMaterial.isHidden = !wide
        sourceSidebar.isHidden = !wide
        sourceKindControl.isHidden = wide || SPRifeExperiments.airBeta
        summarySpacer.isHidden = wide
        sourceSymbolSize.constant = wide ? 68 : 44
        sourceSummary.orientation = wide ? .vertical : .horizontal
        sourceSummary.alignment = wide ? .centerX : .centerY
        sourceText.alignment = wide ? .centerX : .leading
        for label in [sourceStripLabel, sourceMetaLabel] { label.alignment = wide ? .center : .left }
        refreshSourceBar()
    }

    private var hasSelectedSource: Bool {
        if profile.sourceKind == "file" { return selectedFilePlayer() != nil }
        return activeSourceKind == profile.sourceKind && capture.target != nil
    }

    private func updateSourceChrome(hasSource: Bool) {
        let windowSource = sourceKindControl.selectedSegment == 0
        sourceStrip?.isHidden = windowSource && !hasSource
        for button in sourceButtons {
            button.state = button.tag == sourceKindControl.selectedSegment ? .on : .off
        }
        windowSelectionList?.isHidden = !windowSource || (hasSource && !choosingWindow)
        sourceActionButton?.isHidden = windowSource && !hasSource
        sourceActionButton?.bezelColor = hasSource ? nil : .controlAccentColor
        sourceMetaLabel.isHidden = sourceMetaLabel.stringValue.isEmpty || (!hasSource && profile.sourceKind != "file")
        refreshActions()
    }


    private func refreshFormLabels() {
        for (label, view) in formLabels {
            let control = (view as? NSControl) ?? view.subviews.compactMap { $0 as? NSControl }.first
            label.textColor = control?.isEnabled == false ? .tertiaryLabelColor : .labelColor
        }
    }

    private enum ToolbarID {
        static let brand = NSToolbarItem.Identifier("odf.brand")
        static let pages = NSToolbarItem.Identifier("odf.pages")
        static let compare = NSToolbarItem.Identifier("odf.compare")
        static let update = NSToolbarItem.Identifier("odf.update")
        static let settings = NSToolbarItem.Identifier("odf.settings")
    }

    private func installToolbar(on window: NSWindow) {
        let toolbar = NSToolbar(identifier: "odf.main")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.centeredItemIdentifiers = [ToolbarID.pages]
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        window.titleVisibility = .hidden
        window.title = "OpenDuckFrame"
#if !SP_APP_STORE
        fitUpdateToolbar()
#endif
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        let compare: [NSToolbarItem.Identifier] = SPRifeExperiments.available && !SPRifeExperiments.airBeta ? [ToolbarID.compare] : []
        var items = [ToolbarID.brand, .flexibleSpace, ToolbarID.pages, .flexibleSpace] + compare
#if !SP_APP_STORE
        if SPSoftwareUpdater.isConfigured { items.append(ToolbarID.update) }
#endif
        return items + [ToolbarID.settings]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: identifier)
        switch identifier {
        case ToolbarID.brand:
            let icon = NSImageView(image: NSApp.applicationIconImage)
            icon.imageScaling = .scaleProportionallyUpOrDown
            icon.widthAnchor.constraint(equalToConstant: 22).isActive = true
            icon.heightAnchor.constraint(equalToConstant: 22).isActive = true
            let name = NSTextField(labelWithString: "OpenDuckFrame")
            name.font = WorkbenchStyle.brandFont
            let brand = NSStackView(views: [icon, name])
            brand.alignment = .centerY
            brand.spacing = 6
            item.view = brand
            item.label = "OpenDuckFrame"
            item.isBordered = false
            // The brand is decoration: when the toolbar is too narrow it leaves first, without an overflow entry.
            item.visibilityPriority = NSToolbarItem.VisibilityPriority(rawValue: NSToolbarItem.VisibilityPriority.low.rawValue - 1)
            item.menuFormRepresentation = nil
        case ToolbarID.pages:
            var titles = [EnhancementText.t("Workbench", "工作台"), EnhancementText.t("Input", "输入源")]
            if !SPRifeExperiments.airBeta { titles.append(EnhancementText.t("Library", "技术库")) }
            pageControl.segmentCount = titles.count
            for (index, title) in titles.enumerated() { pageControl.setLabel(title, forSegment: index) }
            pageControl.selectedSegment = page
            pageControl.trackingMode = .selectOne
            // Equal segments are all as wide as the longest title, which pushes Settings into the overflow menu in English.
            pageControl.segmentDistribution = .fit
            pageControl.target = self
            pageControl.action = #selector(pageControlChanged(_:))
            item.view = pageControl
            item.label = EnhancementText.t("Page", "页面")
            item.visibilityPriority = .high
        case ToolbarID.compare:
            let compare = NSButton(image: NSImage(systemSymbolName: "slider.horizontal.3", accessibilityDescription: nil) ?? NSImage(), target: self, action: #selector(showExperimentComparison))
            compare.identifier = NSUserInterfaceItemIdentifier("experiments.comparison.open")
            compare.bezelStyle = .texturedRounded
            item.view = compare
            item.label = EnhancementText.t("Compare Options", "方案对比")
            item.toolTip = item.label
            compare.setAccessibilityLabel(item.label)
            item.visibilityPriority = .low
#if !SP_APP_STORE
        case ToolbarID.update:
            guard SPSoftwareUpdater.isConfigured else { return nil }
            let button = NSButton(title: "", target: self, action: #selector(checkForUpdates))
            button.bezelStyle = .texturedRounded
            item.view = button
            refreshUpdateItem(item)
            item.visibilityPriority = .high
#endif
        case ToolbarID.settings:
            item.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
            item.label = EnhancementText.t("Settings", "设置")
            item.toolTip = item.label
            item.isBordered = true
            item.target = self
            item.action = #selector(showSettings)
            item.visibilityPriority = .high
        default:
            return nil
        }
        return item
    }

#if !SP_APP_STORE
    private func refreshUpdateItem(_ item: NSToolbarItem) {
        guard let button = item.view as? NSButton else { return }
        let available = SPSoftwareUpdater.hasAvailableUpdate
        let checking = SPSoftwareUpdater.isChecking
        let label = checking ? EnhancementText.t("Checking for updates…", "正在检查更新…")
            : (available ? EnhancementText.t("Update Available", "有新版本") : EnhancementText.t("Check for Updates…", "检查更新…"))
        if available {
            let dot = NSImage(size: NSSize(width: 10, height: 10), flipped: false) { _ in
                NSColor.systemRed.setFill()
                NSBezierPath(ovalIn: NSRect(x: 1, y: 1, width: 8, height: 8)).fill()
                return true
            }
            dot.isTemplate = false
            button.image = dot
            button.imagePosition = .imageLeading
            button.title = EnhancementText.t("Update", "有新版本")
        } else {
            button.image = NSImage(systemSymbolName: checking ? "hourglass" : "arrow.down.circle", accessibilityDescription: nil)
            button.imagePosition = .imageOnly
            button.title = ""
        }
        button.isEnabled = SPSoftwareUpdater.canCheckForUpdates
        item.label = label
        item.toolTip = label
        button.toolTip = label
        button.setAccessibilityLabel(label)
    }

    // At narrow widths keep the application icon and make room for the
    // update label without moving the action into the overflow menu.
    private func fitUpdateToolbar() {
        guard let toolbar = window?.toolbar,
              let brand = toolbar.items.first(where: { $0.itemIdentifier == ToolbarID.brand })?.view as? NSStackView,
              let name = brand.views.last as? NSTextField,
              let update = toolbar.items.first(where: { $0.itemIdentifier == ToolbarID.update })?.view as? NSButton else { return }
        let compact = !update.title.isEmpty && (window?.frame.width ?? 0) < 640
        if name.isHidden != compact { name.isHidden = compact }
    }

    @objc private func updateAvailabilityChanged() {
        if let item = window?.toolbar?.items.first(where: { $0.itemIdentifier == ToolbarID.update }) {
            refreshUpdateItem(item)
            fitUpdateToolbar()
        }
        refreshUpdateSettings()
    }

    @objc private func checkForUpdates() { SPSoftwareUpdater.checkForUpdates() }
#endif

    @objc private func pageControlChanged(_ sender: NSSegmentedControl) {
        switch sender.selectedSegment {
        case 1: showSourcePage()
        case 2: showLibrary()
        default: showStage()
        }
    }

    private func installWorkbenchMenuEntries() {
        updateRememberCommand()
        guard let help = NSApp.mainMenu?.items.compactMap(\.submenu).first(where: {
            $0.identifier?.rawValue == "sp.helpMenu"
        }) else { return }
        let guideID = NSUserInterfaceItemIdentifier("workbench.guide.replay")
        let guideItem = help.items.first { $0.identifier == guideID } ?? NSMenuItem()
        if guideItem.menu == nil { help.insertItem(guideItem, at: 0) }
        guideItem.title = EnhancementText.t("Getting Started", "新手引导")
        guideItem.identifier = guideID
        guideItem.target = self
        guideItem.action = #selector(replayWorkbenchGuide)
        for (title, key) in [(EnhancementText.t("Website", "官网"), "ODFWebsiteURL"),
                             ("GitHub", "ODFRepositoryURL"),
                             (EnhancementText.t("Feedback", "反馈"), "ODFFeedbackURL")] {
            guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String, !value.isEmpty else { continue }
            let item = help.items.first { $0.identifier?.rawValue == key || ($0.representedObject as? String) == value }
                ?? NSMenuItem(title: title, action: nil, keyEquivalent: "")
            if item.menu == nil { help.addItem(item) }
            item.title = title
            item.identifier = NSUserInterfaceItemIdentifier(key)
            item.target = self
            item.action = #selector(openProjectLink(_:))
        }
    }

    @objc private func chooseExportVideo() { OfflineExportController.shared.chooseVideo() }
    @objc private func showExport() { OfflineExportController.shared.showCurrent() }

    func windowDidBecomeKey(_ notification: Notification) {
        installWorkbenchMenuEntries()
        if guideStep != nil, page == 0, guidePopover?.isShown != true {
            DispatchQueue.main.async { [weak self] in self?.showGuideStep() }
        }
    }

    private func scheduleGuideIfNeeded() {
        guard !SPRifeExperiments.airBeta, guideStep == nil, !guideStartScheduled,
              WorkbenchGuidePreference.shouldShow(in: .standard) else { return }
        guideStartScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.guideStartScheduled = false
            guard self.window?.isVisible == true, self.guideStep == nil,
                  WorkbenchGuidePreference.shouldShow(in: .standard) else { return }
            self.beginWorkbenchGuide()
        }
    }

    @objc private func replayWorkbenchGuide() {
        showWorkbench()
        beginWorkbenchGuide()
    }

    private func beginWorkbenchGuide() {
        guideStep = .source
        if page != 0 { showPage(0) }
        showGuideStep()
    }

    private func showGuideStep() {
        guard let step = guideStep, page == 0, let window, window.isVisible else { return }
        let isRunning = isEnhancing
        let target: NSView?
        let edge: NSRectEdge
        switch step {
        case .source:
            target = wideLayout ? sourceSidebar : sourceKindControl
            edge = wideLayout ? .maxX : .minY
        case .frameGeneration:
            target = interpolationSwitch
            edge = .minX
        case .start:
            target = isRunning ? stopButton : (profile.sourceKind == "window" ? actionButtons : startButton)
            edge = .minY
        }
        guard let target, target.window === window, !target.isHiddenOrHasHiddenAncestor else { return }
        target.scrollToVisible(target.bounds)
        window.contentView?.layoutSubtreeIfNeeded()
        let content = WorkbenchGuideContent(step: step, sourceKind: profile.sourceKind, alreadyRunning: isRunning,
            shortcut: canStartQuickWindow ? quickWindowKey : nil,
            skip: { [weak self] in self?.finishWorkbenchGuide() },
            advance: { [weak self] in self?.advanceWorkbenchGuide() })
        let popover = NSPopover()
        popover.behavior = .applicationDefined
        popover.animates = true
        popover.contentViewController = content
        popover.contentSize = NSSize(width: 328, height: 164)
        guidePopover?.close()
        guidePopover = popover
        popover.show(relativeTo: target.bounds, of: target, preferredEdge: edge)
    }

    private func advanceWorkbenchGuide() {
        guard let step = guideStep else { return }
        guard let next = step.next else { finishWorkbenchGuide(); return }
        guideStep = next
        showGuideStep()
    }

    private func finishWorkbenchGuide() {
        WorkbenchGuidePreference.complete(in: .standard)
        guideStep = nil
        guidePopover?.close()
        guidePopover = nil
    }

    private final class SourceButton: NSButton {
        override func draw(_ dirtyRect: NSRect) {
            if state == .on || isHighlighted {
                let fill = state == .on ? NSColor.controlAccentColor.withAlphaComponent(0.15)
                    : NSColor.labelColor.withAlphaComponent(0.07)
                fill.setFill()
                NSBezierPath(roundedRect: bounds, xRadius: 9, yRadius: 9).fill()
            }
            let label = NSAttributedString(string: title, attributes: [
                .font: NSFont.systemFont(ofSize: 14, weight: state == .on ? .semibold : .regular),
                .foregroundColor: NSColor.labelColor
            ])
            let size = label.size()
            label.draw(at: NSPoint(x: 44, y: round(bounds.midY - size.height / 2)))
            if let image {
                let frame = NSRect(x: 21 - image.size.width / 2, y: bounds.midY - image.size.height / 2,
                                   width: image.size.width, height: image.size.height)
                image.draw(in: frame, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
        }
    }

    @objc private func sidebarChanged(_ sender: NSButton) {
        sourceKindControl.selectedSegment = sender.tag
        sourceKindChanged()
    }

    private func labelSources() {
        let names = [EnhancementText.t("Window", "网页与窗口"),
                     EnhancementText.t("Video File", "本地视频"),
                     EnhancementText.t("Display", "显示器")]
        for (index, name) in names.enumerated() {
            sourceKindControl.setLabel(name, forSegment: index)
            sourceButtons[index].title = name
            sourceButtons[index].setAccessibilityLabel(name)
        }
    }

    private func sourceBlock() -> NSView {
        sourceKindControl.target = self
        sourceKindControl.action = #selector(sourceKindChanged)
        sourceKindControl.selectedSegmentBezelColor = WorkbenchStyle.selection
        sourceSidebar.orientation = .vertical
        sourceSidebar.alignment = .leading
        sourceSidebar.spacing = 3
        let heading = heading(EnhancementText.t("Source", "画面来源"))
        heading.font = WorkbenchStyle.titleFont
        sourceSidebar.addArrangedSubview(heading)
        heading.heightAnchor.constraint(equalToConstant: 32).isActive = true
        sourceSidebar.setCustomSpacing(12, after: heading)
        sourceSidebar.isHidden = true
        sourceKindControl.isHidden = SPRifeExperiments.airBeta
        sourceKindControl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        sourceKindControl.segmentDistribution = .fillEqually
        sourceKindControl.controlSize = .large
        for (index, symbol) in ["macwindow", "film", "display"].enumerated() {
            let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            sourceKindControl.setImage(image, forSegment: index)
            let button = SourceButton(title: "", target: self, action: #selector(sidebarChanged(_:)))
            button.tag = index
            button.isBordered = false
            button.setButtonType(.radio)
            button.setAccessibilityRole(.radioButton)
            let symbol = NSImage.SymbolConfiguration(pointSize: 16, weight: .medium)
                .applying(.init(paletteColors: [.controlAccentColor]))
            button.image = image?.withSymbolConfiguration(symbol)
            sourceButtons.append(button)
            sourceSidebar.addArrangedSubview(button)
            button.widthAnchor.constraint(equalTo: sourceSidebar.widthAnchor).isActive = true
            button.heightAnchor.constraint(equalToConstant: 37).isActive = true
        }
        labelSources()
        sourceKindControl.setAccessibilityLabel(EnhancementText.t("Source", "画面来源"))
        sourceSymbol.contentTintColor = .secondaryLabelColor
        sourceSymbol.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 20, weight: .medium)
        sourceSymbol.setAccessibilityElement(false)
        // NSImageView otherwise captures file drops meant for the workbench.
        sourceSymbol.unregisterDraggedTypes()
        sourceSymbol.imageScaling = .scaleProportionallyUpOrDown
        sourceSymbolSize.isActive = true
        sourceSymbol.heightAnchor.constraint(equalTo: sourceSymbol.widthAnchor).isActive = true
        sourceStripLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        sourceMetaLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        sourceMetaLabel.textColor = .secondaryLabelColor
        for label in [sourceStripLabel, sourceMetaLabel] {
            label.lineBreakMode = .byTruncatingTail
            label.allowsExpansionToolTips = true
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        sourceText.addArrangedSubview(sourceStripLabel)
        sourceText.addArrangedSubview(sourceMetaLabel)
        sourceText.orientation = .vertical
        sourceText.alignment = .leading
        sourceText.spacing = 2
        sourceText.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let changeSource = button(EnhancementText.t("Change Window", "更换窗口"), #selector(changeWindow))
        changeSource.bezelStyle = .push
        changeSource.controlSize = .large
        changeSource.setContentCompressionResistancePriority(.required, for: .horizontal)
        sourceActionButton = changeSource
        summarySpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        rememberApp.target = self
        rememberApp.action = #selector(toggleRememberApp)
        rememberApp.setContentCompressionResistancePriority(.required, for: .horizontal)
        regionButton.target = self
        regionButton.action = #selector(toggleRegion)
        regionButton.bezelStyle = .push
        regionButton.controlSize = .large
        regionButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        for view in [sourceSymbol, sourceText, summarySpacer, rememberApp, regionButton, changeSource] { sourceSummary.addArrangedSubview(view) }
        sourceSummary.orientation = .horizontal
        sourceSummary.alignment = .centerY
        sourceSummary.distribution = .fill
        sourceSummary.spacing = 10
        sourceText.widthAnchor.constraint(lessThanOrEqualTo: sourceSummary.widthAnchor).isActive = true
        let windows = WindowSelectionList { [weak self] selected in
            guard let self else { return }
            self.cancelCountdown()
            self.inputRouter?.stop(reason: "source_changed")
            self.interactionArmed = false
            self.switchToLiveSource("window")
            self.startSelectedCapture(filter: SCContentFilter(desktopIndependentWindow: selected), selection: CaptureSelection(window: selected))
        }
        windows.accessDidChange = { [weak self] in
            guard let self, self.profile.sourceKind == "window" else { return }
            self.refreshActions()
        }
        windowSelectionList = windows
        DispatchQueue.main.async { [weak self, weak windows] in
            if self?.profile.sourceKind == "window" { windows?.reloadWindows() }
        }
        for (control, icon, action) in [(previewBack, "backward.end.fill", #selector(previousVideo)),
                                         (previewPlay, "play.fill", #selector(toggleFilePlayback)),
                                         (previewNext, "forward.end.fill", #selector(nextVideo))] {
            control.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 17, weight: .medium))
            control.imagePosition = .imageOnly
            control.isBordered = false
            control.target = self
            control.action = action
            control.imageScaling = .scaleNone
            control.contentTintColor = .labelColor
            control.widthAnchor.constraint(equalToConstant: 34).isActive = true
            control.heightAnchor.constraint(equalToConstant: 26).isActive = true
            playbackBar.addArrangedSubview(control)
        }
        let space = NSView()
        space.setContentHuggingPriority(.init(1), for: .horizontal)
        playbackBar.addArrangedSubview(space)
        showPlayerButton.bezelStyle = .rounded
        showPlayerButton.target = self
        showPlayerButton.action = #selector(revealPlayer)
        playbackBar.addArrangedSubview(showPlayerButton)
        playbackBar.distribution = .fill
        playbackBar.alignment = .centerY
        playbackBar.spacing = 6
        let transport = stageBand(column([scrubber, playbackBar], spacing: 10), top: 0, bottom: 0)
        playbackRow = transport
        playlistView.isHidden = true
        playlistView.onReplace = { [weak self] in self?.chooseFile() }
        playlistHeight = playlistView.heightAnchor.constraint(equalToConstant: 160)
        playlistHeight.priority = .init(489)
        playlistHeight.isActive = true
        let strip = column([sourceSummary, playlistView, transport], spacing: 14)
        sourceStrip = strip
        let content = column([sourceSidebar, sourceKindControl, windows, strip], spacing: 12)
        content.setCustomSpacing(28, after: sourceSidebar)
        return content
    }

    private func column(_ views: [NSView], spacing: CGFloat = 8) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        stack.detachesHiddenViews = true
        for view in views { view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        return stack
    }

    private func divider() -> NSBox {
        let line = NSBox()
        line.boxType = .separator
        return line
    }

    /// The first row of a switchable group: its title and the switch that enables it.
    private func sectionHeader(_ title: String, _ toggle: NSView) -> NSView {
        let spacer = NSView()
        spacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        let frameGeneration = toggle === interpolationSwitch
        let symbol = NSImageView()
        let fps = toggle === fpsSwitch, compare = toggle === compareSwitch
        let glyph = toggle === lookSwitch ? "camera.filters" : frameGeneration ? "square.stack.3d.forward.dottedline"
            : (fps ? "speedometer" : (compare ? "rectangle.split.2x1" : "arrow.up.left.and.arrow.down.right"))
        symbol.image = NSImage(systemSymbolName: glyph, accessibilityDescription: nil)
        symbol.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
        symbol.contentTintColor = .white
        let background = NSView()
        background.wantsLayer = true
        background.layer?.cornerRadius = 7
        background.layer?.cornerCurve = .continuous
        background.layer?.backgroundColor = (frameGeneration ? NSColor.systemBlue : (fps ? .systemGreen : (compare ? .systemTeal : .systemIndigo))).cgColor
        background.addSubview(symbol)
        symbol.translatesAutoresizingMaskIntoConstraints = false
        symbol.setAccessibilityElement(false)
        symbol.unregisterDraggedTypes()
        NSLayoutConstraint.activate([
            background.widthAnchor.constraint(equalToConstant: 26),
            background.heightAnchor.constraint(equalToConstant: 26),
            symbol.centerXAnchor.constraint(equalTo: background.centerXAnchor),
            symbol.centerYAnchor.constraint(equalTo: background.centerYAnchor)
        ])
        let label = heading(title)
        label.font = .systemFont(ofSize: 15, weight: .semibold)
        var items: [NSView] = [background, label, spacer]
        if frameGeneration {
            rateSummary.font = .monospacedDigitSystemFont(ofSize: 14, weight: .semibold)
            rateSummary.lineBreakMode = .byTruncatingTail
            rateSummary.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            items.append(rateSummary)
        }
        toggle.setAccessibilityLabel(title)
        let header = NSStackView(views: items + [toggle])
        header.spacing = 8
        header.orientation = .horizontal
        header.alignment = .centerY
        header.distribution = .fill
        return FormRow(header, padding: 11)
    }

    /// A rounded settings group whose rows are separated by inset hairlines.
    private func formGroup(_ rows: [NSView]) -> NSView {
        (rows.first as? FormRow)?.separated = false
        let group = FormGroup()
        let stack = column(rows, spacing: 0)
        stack.translatesAutoresizingMaskIntoConstraints = false
        group.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: group.leadingAnchor, constant: WorkbenchStyle.rowInset),
            stack.trailingAnchor.constraint(equalTo: group.trailingAnchor, constant: -WorkbenchStyle.rowInset),
            stack.topAnchor.constraint(equalTo: group.topAnchor, constant: 2),
            stack.bottomAnchor.constraint(equalTo: group.bottomAnchor, constant: -2),
        ])
        return group
    }

    /// A full-width band whose content keeps the stage margins and a readable maximum width.
    private func stageBand(_ content: NSView, top: CGFloat, bottom: CGFloat) -> NSView {
        let host = NSView()
        content.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(content)
        let fill = content.widthAnchor.constraint(equalTo: host.widthAnchor, constant: -2 * WorkbenchStyle.stageMargin)
        // The content can stop growing before the sidebar and inspector separate.
        fill.priority = .init(480)
        NSLayoutConstraint.activate([
            fill,
            content.widthAnchor.constraint(lessThanOrEqualToConstant: WorkbenchStyle.stageMaxWidth),
            content.leadingAnchor.constraint(greaterThanOrEqualTo: host.leadingAnchor, constant: WorkbenchStyle.stageMargin),
            content.centerXAnchor.constraint(equalTo: host.centerXAnchor),
            content.topAnchor.constraint(equalTo: host.topAnchor, constant: top),
            content.bottomAnchor.constraint(equalTo: host.bottomAnchor, constant: -bottom),
        ])
        return host
    }

    private func readableColumn(_ content: NSView, maxWidth: CGFloat) -> NSView {
        let host = NSView()
        content.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(content)
        let fill = content.widthAnchor.constraint(equalTo: host.widthAnchor)
        // Preferred fill must yield to window resizing, whose priority is 500.
        fill.priority = .dragThatCannotResizeWindow
        NSLayoutConstraint.activate([
            fill,
            content.widthAnchor.constraint(lessThanOrEqualToConstant: maxWidth),
            // A centered column wider than its host is clipped on both sides.
            content.leadingAnchor.constraint(greaterThanOrEqualTo: host.leadingAnchor),
            content.centerXAnchor.constraint(equalTo: host.centerXAnchor),
            content.topAnchor.constraint(equalTo: host.topAnchor),
            content.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])
        return host
    }

    /// Wrapping text follows the column width up to a readable maximum, so it reflows instead of overflowing.
    private func wrap(_ label: NSTextField, in column: NSView, maxWidth: CGFloat = 640) {
        let fill = label.widthAnchor.constraint(equalTo: column.widthAnchor)
        // One step below the column's own fill: capped text must not narrow the column.
        fill.priority = NSLayoutConstraint.Priority(NSLayoutConstraint.Priority.dragThatCannotResizeWindow.rawValue - 1)
        NSLayoutConstraint.activate([fill, label.widthAnchor.constraint(lessThanOrEqualToConstant: maxWidth)])
    }

    /// A source title of any length truncates at the column edge instead of widening the window.
    private func truncate(_ control: NSControl) {
        control.lineBreakMode = .byTruncatingTail
        control.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    private final class Plate: NSView {
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.cornerRadius = WorkbenchStyle.groupRadius
        }
        required init?(coder: NSCoder) { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            refresh()
        }
        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            refresh()
        }
        override func layout() {
            super.layout()
            refresh()
        }
        func refresh() {
            let appearance = window?.effectiveAppearance ?? effectiveAppearance
            appearance.performAsCurrentDrawingAppearance {
                layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.045).cgColor
            }
        }
    }

    /// Grouped-form surface: a faint fill and hairline edge that follow light and dark appearance.
    private final class FormGroup: NSView {
        override var wantsUpdateLayer: Bool { true }
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.cornerRadius = WorkbenchStyle.groupRadius
            layer?.cornerCurve = .continuous
        }
        required init?(coder: NSCoder) { nil }
        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            needsDisplay = true
        }
        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            needsDisplay = true
        }
        override func updateLayer() {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                layer?.backgroundColor = (dark ? NSColor(white: 0.20, alpha: 1) : .white).cgColor
                layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
            }
            layer?.borderWidth = 1 / max(1, window?.backingScaleFactor ?? 2)
        }
    }

    /// One form row. Rows after the first in a group draw a separator above themselves,
    /// so hiding a row also hides its separator.
    private final class FormRow: NSView {
        private let line = NSBox()
        var separated = true { didSet { line.isHidden = !separated } }
        init(_ content: NSView, padding: CGFloat = WorkbenchStyle.rowPadding) {
            super.init(frame: .zero)
            line.boxType = .separator
            for view in [line, content] {
                view.translatesAutoresizingMaskIntoConstraints = false
                addSubview(view)
            }
            let compact = heightAnchor.constraint(equalToConstant: WorkbenchStyle.rowHeight)
            compact.priority = .defaultLow
            NSLayoutConstraint.activate([
                line.topAnchor.constraint(equalTo: topAnchor),
                line.leadingAnchor.constraint(equalTo: leadingAnchor),
                line.trailingAnchor.constraint(equalTo: trailingAnchor),
                content.leadingAnchor.constraint(equalTo: leadingAnchor),
                content.trailingAnchor.constraint(equalTo: trailingAnchor),
                content.centerYAnchor.constraint(equalTo: centerYAnchor),
                content.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: padding),
                heightAnchor.constraint(greaterThanOrEqualToConstant: WorkbenchStyle.rowHeight),
                compact,
            ])
        }
        required init?(coder: NSCoder) { nil }
    }

    private func fill(_ box: NSView, with stack: NSView) {
        stack.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: box.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: box.bottomAnchor, constant: -12),
        ])
    }

    /// A source or engine choice, with a native action that stays visible as its description wraps.
    private func selectionRow(_ title: String, _ detail: String, symbol: String, color: NSColor, action: NSButton) -> FormRow {
        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = .init(pointSize: 19, weight: .medium)
        icon.contentTintColor = color
        icon.setAccessibilityElement(false)
        icon.widthAnchor.constraint(equalToConstant: 28).isActive = true
        let label = FittingLabel(wrappingLabelWithString: title)
        label.font = .systemFont(ofSize: 14, weight: .semibold)
        let body = FittingLabel(wrappingLabelWithString: detail)
        body.font = .systemFont(ofSize: 12)
        body.textColor = .secondaryLabelColor
        let labels = column([label, body], spacing: 3)
        labels.setContentHuggingPriority(.init(1), for: .horizontal)
        action.setAccessibilityTitleUIElement(label)
        action.setContentCompressionResistancePriority(.required, for: .horizontal)
        action.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        action.widthAnchor.constraint(greaterThanOrEqualToConstant: 64).isActive = true
        let line = NSStackView(views: [icon, labels, action])
        line.alignment = .centerY
        line.distribution = .fill
        line.spacing = 12
        return FormRow(line, padding: 12)
    }

    private func sourceColumn() -> NSView {
        let title = NSTextField(labelWithString: EnhancementText.t("Choose a source", "选择画面来源"))
        title.font = WorkbenchStyle.titleFont
        truncate(sourceLabel)
        sourceLabel.allowsExpansionToolTips = true
        sourceLabel.alignment = .right
        sourceLabel.setContentHuggingPriority(.init(1), for: .horizontal)
        let current = NSStackView(views: [title, sourceLabel])
        current.alignment = .firstBaseline
        current.distribution = .fill
        current.spacing = 16
        fileLimitLabel.maximumNumberOfLines = 3
        fileLimitLabel.font = .systemFont(ofSize: 12)
        fileLimitLabel.textColor = .secondaryLabelColor
        fileLimitLabel.alignment = .right

        let window = button(EnhancementText.t("Choose Window", "选择窗口"), #selector(chooseWindow))
        var sourceActions = [window]
        var choices = [
            selectionRow(EnhancementText.t("Window", "网页与窗口"),
                         EnhancementText.t("Watch a video in a browser or another player.", "增强浏览器或播放器里的视频。"),
                         symbol: "macwindow", color: .systemBlue, action: window)
        ]
        captureCapPopup.removeAllItems()
        captureCapPopup.addItems(withTitles: [EnhancementText.t("Auto", "自动"), "30 FPS", "60 FPS"])
        captureCapPopup.target = self
        captureCapPopup.action = #selector(captureCapChanged)
        if !SPRifeExperiments.airBeta {
            let file = button(EnhancementText.t("Open Video…", "打开视频…"), #selector(chooseFile))
            let display = button(EnhancementText.t("Choose Display", "选择显示器"), #selector(chooseDisplay))
            choices.append(selectionRow(EnhancementText.t("Video File", "本地视频"),
                                        EnhancementText.t("Drop a video here. No screen access needed.", "拖入视频即可播放，无需录屏权限。"),
                                        symbol: "film", color: .systemIndigo, action: file))
            choices.append(selectionRow(EnhancementText.t("Display", "显示器"),
                                        EnhancementText.t("Capture the entire screen except this app.", "采集整个屏幕，自动排除本应用。"),
                                        symbol: "display", color: .systemTeal, action: display))
            sourceActions += [file, display]
            let export = button(EnhancementText.t("Choose Video…", "选择视频…"), #selector(chooseExportVideo))
            choices.append(selectionRow(EnhancementText.t("Export Enhanced Video", "导出增强视频"),
                                        EnhancementText.t("Save a sharper or smoother copy. The original stays as it is.", "提高清晰度或帧率，另存一份，原片不变。"),
                                        symbol: "square.and.arrow.down", color: .systemGreen, action: export))
            sourceActions.append(export)
        }
        let sources = formGroup(choices)
        for control in sourceActions.dropFirst() {
            control.widthAnchor.constraint(equalTo: window.widthAnchor).isActive = true
        }

        for list in [recentStack, shareStack] {
            list.orientation = .vertical
            list.alignment = .leading
            list.spacing = 6
        }
        let shared = heading(EnhancementText.t("Windows and displays", "窗口与显示器"))
        shared.setContentHuggingPriority(.init(1), for: .horizontal)
        let refresh = button(EnhancementText.t("Refresh List", "刷新列表"), #selector(refreshShareable))
        refresh.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
        refresh.imagePosition = .imageLeading
        let sharedHeader = NSStackView(views: [shared, refresh])
        sharedHeader.alignment = .centerY
        sharedHeader.distribution = .fill
        var rows = [FormRow(column([sharedHeader, shareStack], spacing: 4), padding: 8)]
        if !SPRifeExperiments.airBeta {
            let cap = NSTextField(labelWithString: EnhancementText.t("Capture frame rate limit", "采集帧率上限"))
            cap.setContentHuggingPriority(.init(1), for: .horizontal)
            captureCapPopup.setAccessibilityTitleUIElement(cap)
            let line = NSStackView(views: [cap, captureCapPopup])
            line.alignment = .centerY
            line.distribution = .fill
            rows.append(FormRow(line))
        }
        return column([column([current, fileLimitLabel], spacing: 2), sources, formGroup(rows), recentStack],
                      spacing: WorkbenchStyle.groupSpacing)
    }

    private func inspectorColumn() -> NSView {
        configurePopups()
        var items: [NSView] = []
        if SPRifeExperiments.airBeta {
            items.append(formGroup([FormRow(airBetaInspector(), padding: 10)]))
        } else {
            configPopup.target = self
            configPopup.action = #selector(configPopupChanged(_:))
            (configActions.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
            configActions.setAccessibilityLabel(EnhancementText.t("Manage configs", "管理配置"))
            configPopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            configPopup.setContentHuggingPriority(.defaultLow, for: .horizontal)
            configPopup.lineBreakMode = .byTruncatingTail
            configPopup.controlSize = .large
            let sectionTitle = heading(EnhancementText.t("Enhancement", "画质增强"))
            sectionTitle.font = WorkbenchStyle.titleFont
            let space = NSView()
            space.setContentHuggingPriority(.init(1), for: .horizontal)
            configPopup.widthAnchor.constraint(equalToConstant: 168).isActive = true
            configActions.widthAnchor.constraint(equalToConstant: 32).isActive = true
            let configurations = NSStackView(views: [sectionTitle, space, configPopup, configActions])
            configurations.alignment = .centerY
            configurations.distribution = .fill
            configurations.spacing = 8
            items.append(configurations)

            let title = NSTextField(labelWithString: EnhancementText.t("Window shortcut", "一键窗口补帧"))
            title.font = .systemFont(ofSize: 14, weight: .semibold)
            let icon = NSImageView(image: NSImage(systemSymbolName: "keyboard", accessibilityDescription: nil)!)
            icon.contentTintColor = .controlAccentColor
            let keyRow = NSStackView(views: [icon, title, NSView(), Self.windowShortcut.makeSettingsControl()])
            keyRow.alignment = .centerY
            keyRow.spacing = 6
            let guide = EnhancementExitShortcut.shortcutGuide()
            let shortcut = formGroup([FormRow(column([keyRow, guide], spacing: 4), padding: 9)])
            windowShortcutGroup = shortcut
            items.append(shortcut)

            for control in [interpolationSwitch, scaleSwitch] { control.controlSize = .small }
            multiplierControl.controlSize = .large
            multiplierControl.selectedSegmentBezelColor = WorkbenchStyle.selection
            multiplierControl.segmentDistribution = .fillEqually
            multiplierControl.trackingMode = .selectOne
            let frameQuality = row(EnhancementText.t("Quality", "质量"), qualityPopup)
            interpolationQualityRow = frameQuality
            let content = row(EnhancementText.t("Content", "内容"), contentPopup)
            contentRow = content
            predictionValue.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
            predictionValue.alignment = .right
            predictionValue.widthAnchor.constraint(equalToConstant: 46).isActive = true
            predictionSlider.setContentHuggingPriority(.defaultLow, for: .horizontal)
            gameGoal.toolTip = EnhancementText.t("Match the display or cap generated output at up to 4×. This does not cap the game itself.",
                                                 "按屏幕或指定上限补帧，最多 4×，不限制游戏自身帧率。")
            gameGoal.target = self
            gameGoal.action = #selector(gameOptionChanged(_:))
            let goal = row(EnhancementText.t("Game output", "游戏输出"), gameGoal)
            gameGoalRow = goal
            adaptForecast.title = EnhancementText.t("Auto", "自适应")
            adaptForecast.controlSize = .small
            adaptForecast.toolTip = EnhancementText.t("Use the slider as a ceiling. Reduce forecasts on turns and when busy.",
                                                       "以滑杆为上限，转向或负载升高时减少预测。")
            adaptForecast.target = self
            adaptForecast.action = #selector(gameOptionChanged(_:))
            neuralSearch.target = self
            neuralSearch.action = #selector(gameOptionChanged(_:))
            neuralSearch.toolTip = EnhancementText.t("Try motion search with Core ML. Switch back to Metal when needed.",
                                                      "尝试用 Core ML 搜索运动。设备不支持或耗时过高时回到 Metal。")
            let search = row(EnhancementText.t("Core ML search (Beta)", "Core ML 运动搜索（测试版）"), neuralSearch)
            neuralSearchRow = search
            let blend = NSStackView(views: [predictionSlider, predictionValue, adaptForecast])
            blend.alignment = .centerY
            blend.spacing = 6
            let prediction = row(EnhancementText.t("Prediction target", "目标预测占比"), blend)
            predictionRow = prediction
            let warp = row(EnhancementText.t("Mouse turn assist", "鼠标转向补偿"), mouseWarpSwitch)
            mouseWarpRow = warp
            let latency = row(EnhancementText.t("Measure click delay", "测量点击至画面延迟"), mouseLatencySwitch)
            mouseLatencyRow = latency
            gameMetricsLabel.font = WorkbenchStyle.captionFont
            gameMetricsLabel.textColor = .secondaryLabelColor
            gameMetricsLabel.maximumNumberOfLines = 0
            gameMetricsLabel.toolTip = EnhancementText.t(
                "Original to screen includes queueing after capture. P95 is the time within which about 95% of samples arrived. Processing counts added frames only.",
                "原画上屏时间包含接收画面后的排队时间。P95 表示约 95% 的样本在这个时间内完成。补帧处理只统计新增帧。")
            gameMetricsLabel.isHidden = true
            let processing = row(EnhancementText.t("Interpolation detail", "补帧细节"), lowLatencySizePopup)
            lowLatencySizeRow = processing
            let fixedRate = row(EnhancementText.t("Target FPS", "目标帧率"), fpsPopup)
            targetRateRow = fixedRate
            let customRate = row(EnhancementText.t("Custom FPS", "自定义帧率"), pair(fpsNum, fpsDen, joinedBy: "/"))
            fpsNum.setAccessibilityLabel(EnhancementText.t("FPS numerator", "帧率分子"))
            fpsDen.setAccessibilityLabel(EnhancementText.t("FPS denominator", "帧率分母"))
            customRateRow = customRate
            let multiplier = row(EnhancementText.t("Frame rate", "帧率"), multiplierControl)
            multiplierRow = multiplier
            phaseLabel.maximumNumberOfLines = 0
            phaseLabel.font = WorkbenchStyle.captionFont
            phaseLabel.textColor = .secondaryLabelColor
            compatibilityButton.target = self
            compatibilityButton.action = #selector(useFrameRateConversion)
            detailsToggle.bezelStyle = .regularSquare
            detailsToggle.isBordered = false
            detailsToggle.imagePosition = .imageLeading
            detailsToggle.alignment = .left
            detailsToggle.font = .systemFont(ofSize: 13, weight: .regular)
            detailsToggle.contentTintColor = .labelColor
            detailsToggle.target = self
            detailsToggle.action = #selector(toggleDetails)
            detailsToggle.lineBreakMode = .byTruncatingTail
            detailsValue.textColor = .secondaryLabelColor
            detailsValue.lineBreakMode = .byTruncatingTail
            detailsValue.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let detailSpace = NSView()
            detailSpace.setContentHuggingPriority(.init(1), for: .horizontal)
            for view in [detailSpace, detailsValue] {
                view.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(toggleDetails)))
            }
            let disclosure = NSStackView(views: [detailsToggle, detailSpace, detailsValue])
            disclosure.alignment = .centerY
            let engine = row(EnhancementText.t("Engine", "引擎"), enginePopup)
            engineRow = engine
            let priority = row(EnhancementText.t("Playback priority", "播放偏好"), filePriorityPopup)
            filePriorityRow = priority
            filePriorityHint.font = WorkbenchStyle.captionFont
            filePriorityHint.textColor = .secondaryLabelColor
            filePriorityHint.maximumNumberOfLines = 0
            let frames = column([multiplier, fixedRate, customRate, priority, filePriorityHint, content, goal, prediction, phaseLabel,
                                 warp, latency, gameMetricsLabel, FormRow(disclosure),
                                 engine, frameQuality, processing, search, compatibilityButton], spacing: 0)
            frames.setCustomSpacing(6, after: filePriorityHint)
            frames.setCustomSpacing(6, after: phaseLabel)
            frames.setCustomSpacing(6, after: gameMetricsLabel)
            framesBody = frames
            let qualityRow = row(EnhancementText.t("Denoising", "降噪"), scaleQualityPopup)
            scaleQualityRow = qualityRow
            srInputHelp.bezelStyle = .helpButton
            srInputHelp.setAccessibilityLabel(EnhancementText.t("SR input size help", "超分输入尺寸帮助"))
            let srRow = row(EnhancementText.t("SR input size", "超分输入尺寸"), srInputPopup, help: srInputHelp)
            srInputRow = srRow
            srInputHint.stringValue = EnhancementText.t("Larger inputs are reduced before super resolution; detail may be lost.", "大于输入尺寸的画面会先缩小，可能损失细节。")
            srInputHint.font = WorkbenchStyle.captionFont
            srInputHint.textColor = .secondaryLabelColor
            srInputHint.maximumNumberOfLines = 0
            sourceWindowHelp.bezelStyle = .helpButton
            sourceWindowHelp.setAccessibilityLabel(EnhancementText.t("Source window size help", "来源窗口尺寸帮助"))
            sourceWindowHelp.toolTip = EnhancementText.t("The selected window is resized before capture. The video must fill that window for the video itself to be 720p; browser toolbars and borders are not video. Requires Accessibility permission and a resizable window. Try 720p first; final clarity depends on the source and engine.", "开始时会调整所选来源窗口，再采集画面。视频须铺满该窗口，视频本身才可能是720p；浏览器工具栏和边框不是视频。需要辅助功能权限且窗口可调整大小。建议先从720p试起，最终清晰度取决于片源与引擎。")
            let windowRow = row(EnhancementText.t("Source window", "来源窗口尺寸"), sourceWindowPopup, help: sourceWindowHelp)
            sourceWindowRow = windowRow
            sourceWindowHint.stringValue = EnhancementText.t("Use a dedicated or picture-in-picture video window; the video must fill the captured window.", "请使用独立或画中画视频窗口；视频须铺满采集画面。")
            sourceWindowHint.font = WorkbenchStyle.captionFont
            sourceWindowHint.textColor = .secondaryLabelColor
            sourceWindowHint.maximumNumberOfLines = 0
            let dimensions = row("W×H", pair(widthField, heightField, joinedBy: "×"))
            dimensionRow = dimensions
            let scale = column([row(EnhancementText.t("Technology", "技术"), scalePopup), qualityRow,
                                srRow, windowRow, sourceWindowHint,
                                row(EnhancementText.t("Output size", "输出尺寸"), sizePopup),
                                dimensions, srInputHint], spacing: 0)
            scale.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 8, right: 0)
            scale.setCustomSpacing(8, after: sourceWindowHint)
            scaleBody = scale
            tierHint.font = WorkbenchStyle.captionFont
            tierHint.textColor = .secondaryLabelColor
            tierRows = [row(EnhancementText.t("Performance", "性能档位"), tierPopup), FormRow(tierHint)]
            let check = gameCheckRow()
            checkRow = check
            let tiers = formGroup(tierRows + [check])
            tierGroup = tiers
            items.append(tiers)
            items += [formGroup([sectionHeader(EnhancementText.t("Frame generation", "补帧"), interpolationSwitch), frames]),
                      formGroup([sectionHeader(EnhancementText.t("Scale", "缩放 / 超分"), scaleSwitch), scale])]
            items.append(liveLookGroup())
        }
        items.append(outputGroup())
        if p0ControlsEnabled { items.append(p0Controls()) }
        return column(items, spacing: WorkbenchStyle.groupSpacing)
    }

    private func liveLookGroup() -> NSView {
        for control in [lookSwitch, lookHDR, lookCRT, lookLines, lookGrid, lookSharpness] as [NSControl] {
            control.target = self
            control.action = #selector(liveLookChanged(_:))
        }
        lookSharpness.isContinuous = true
        lookSharpness.setContentHuggingPriority(.defaultLow, for: .horizontal)
        lookValue.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        lookValue.alignment = .right
        lookValue.widthAnchor.constraint(equalToConstant: 46).isActive = true
        let sharpness = NSStackView(views: [lookSharpness, lookValue])
        sharpness.alignment = .centerY
        sharpness.spacing = 6

        let textures = NSStackView(views: [lookCRT, lookLines, lookGrid])
        textures.alignment = .centerY
        textures.spacing = 8
        lookHint.font = WorkbenchStyle.captionFont
        lookHint.textColor = .secondaryLabelColor
        lookHint.maximumNumberOfLines = 0
        let body = column([
            row(EnhancementText.t("Sharpness", "锐度"), sharpness),
            row(EnhancementText.t("Filters", "滤镜"), textures),
            row(EnhancementText.t("SDR to HDR", "SDR 转 HDR"), lookHDR),
            lookHint
        ], spacing: 0)
        body.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 8, right: 0)
        let group = formGroup([sectionHeader(LiveLook.title, lookSwitch), body])
        lookGroup = group
        lookBody = body
        localizeLiveLook()
        refreshLiveLook()
        return group
    }

    private func localizeLiveLook() {
        lookSwitch.setAccessibilityLabel(LiveLook.title)
        lookSharpness.setAccessibilityLabel(EnhancementText.t("Sharpness", "锐度"))
        lookHDR.setAccessibilityLabel(EnhancementText.t("SDR to HDR", "SDR 转 HDR"))
        lookLines.title = EnhancementText.t("Scanlines", "扫描线")
        lookGrid.title = EnhancementText.t("Grid", "网格")
        lookCRT.toolTip = EnhancementText.t("CRT display effect", "模拟显像管屏幕")
    }

    var currentLiveLook: LiveLook { profile.liveLook ?? LiveLook() }

    private func refreshLiveLook() {
        let look = currentLiveLook
        lookGroup?.isHidden = profile.sourceKind == "file"
        lookSwitch.state = look.enabled ? .on : .off
        lookBody?.isHidden = !look.enabled
        lookSharpness.integerValue = look.strength
        lookValue.stringValue = "\(look.strength)%"
        lookCRT.state = look.crt ? .on : .off
        lookLines.state = look.scanlines ? .on : .off
        lookGrid.state = look.grid ? .on : .off
        lookHDR.state = look.hdr ? .on : .off
        updateLiveLookHint()
    }

    private func updateLiveLookHint() {
        let look = currentLiveLook
        guard profile.sourceKind != "file", look.enabled else { return }
        let message: String
        if !look.active {
            message = EnhancementText.t("Raise sharpness, choose a filter or turn on HDR.", "调高锐度、选择滤镜或开启 HDR。")
        } else if !look.hdr {
            message = EnhancementText.t("Combine filters and adjust them while playing.", "可叠加滤镜，播放时随时调整。")
        } else if !capture.running || !applied.hasLiveLook || applied.liveLook?.hdr != true || outputPreview.window == nil {
            message = EnhancementText.t("HDR needs a compatible display. Other screens keep SDR.",
                                        "HDR 需显示器支持，其他屏幕保留 SDR。")
        } else if outputPreview.hdrActive {
            message = EnhancementText.t("HDR is active on this display.", "当前显示器已启用 HDR。")
        } else if !outputPreview.hdrSupported {
            message = EnhancementText.t("This display does not support HDR. Using SDR.", "当前显示器不支持 HDR，正在使用 SDR。")
        } else {
            message = EnhancementText.t("Using SDR until HDR brightness is available.", "当前亮度余量不足，暂用 SDR。")
        }
        if lookHint.stringValue != message { lookHint.stringValue = message }
    }

    private func renderLiveLook(_ selection: LiveLook?) {
        let look = selection ?? LiveLook()
        let on = look.active
        outputPreview.setLiveLookCRT(on && look.crt, scanlines: on && look.scanlines, grid: on && look.grid,
                                     sharpness: on ? Double(look.strength) / 100 : 0, hdr: on && look.hdr)
    }

    @objc private func liveLookChanged(_ sender: NSControl) {
        var look = currentLiveLook
        look.enabled = lookSwitch.state == .on
        look.sharpness = Int(lookSharpness.doubleValue.rounded())
        look.crt = lookCRT.state == .on
        look.scanlines = lookLines.state == .on
        look.grid = lookGrid.state == .on
        look.hdr = lookHDR.state == .on
        if sender === lookSharpness && NSApp.currentEvent?.type == .leftMouseDragged {
            lookValue.stringValue = "\(look.strength)%"
            if isEnhancing { renderLiveLook(look) }
            return
        }
        setLiveLook(look)
    }

    /// Both controls and the in-game menu edit just this pass. Updating it
    /// never restarts the game capture or commits unrelated pending options.
    func setLiveLook(_ look: LiveLook) {
        guard profile.sourceKind != "file" else { return }
        cancelCountdown()
        let live = isEnhancing
        profile.liveLook = look
        pendingApply?.liveLook = look
        if live {
            applied.liveLook = look
            renderLiveLook(look)
            // A still game menu may not send another capture. The same-view
            // redraw displays the last pair without counting an extra frame.
            processor.setViewMode(liveViewMode)
        }
        refreshLiveLook()
        persist()
        if live, !appRules.paused, quickWindow == nil, selectedAppIsMemorable,
           let rule = appRules.rule(for: activeSourceBundle), rule.quality.liveLook != look {
            var updated = rule.quality
            updated.liveLook = look
            if updated.hasEnhancement {
                var rules = appRules
                rules.set(AppRule(bundle: rule.bundle, name: rule.name, profile: updated))
                setAppRules(rules)
            }
        }
        refreshPlanLabel()
    }

    /// Where and how the result is shown: display, fullscreen and the FPS overlay.
    private func outputGroup() -> NSView {
        fpsSwitch.state = FPSPreference.enabled(in: .standard) ? .on : .off
        fpsSwitch.target = self
        fpsSwitch.action = #selector(fpsVisibilityChanged)
        fpsSwitch.controlSize = .small
        fpsSwitch.setAccessibilityLabel(EnhancementText.t("Show FPS", "显示帧率"))
        var rows: [NSView] = []
        if !SPRifeExperiments.airBeta {
            let title = EnhancementText.t("Window output", "窗口输出")
            windowPresentationPopup.setAccessibilityLabel(title)
            windowPresentationPopup.target = self
            windowPresentationPopup.action = #selector(windowPresentationChanged)
            let placement = row(title, windowPresentationPopup)
            windowPresentationRow = placement
            windowPresentationHint.font = WorkbenchStyle.captionFont
            windowPresentationHint.textColor = .secondaryLabelColor
            windowPresentationHint.maximumNumberOfLines = 0
            rows.append(placement)
            let display = row(EnhancementText.t("Output to", "输出到"), displayPopup)
            displayRow = display
            fullscreenCheck.controlSize = .small
            let fullscreen = row(EnhancementText.t("Fullscreen", "全屏播放"), fullscreenCheck)
            fullscreenRow = fullscreen
            rows += [display, fullscreen, windowPresentationHint]
        }
        rows.append(sectionHeader(EnhancementText.t("Show FPS", "显示帧率"), fpsSwitch))
        compareSwitch.target = self
        compareSwitch.action = #selector(compareChanged)
        compareSwitch.controlSize = .small
        rows.append(sectionHeader(EnhancementText.t("Compare side by side", "左右对比"), compareSwitch))
        return formGroup(rows)
    }

    private func p0Controls() -> NSView {
        let opaque = NSButton(title: "", target: self, action: #selector(toggleP0OpaqueFromMain))
        let focus = NSButton(title: "", target: self, action: #selector(toggleP0ActivationFromMain))
        let cap = NSButton(title: "", target: self, action: #selector(toggleP0CaptureCapFromMain))
        opaque.identifier = NSUserInterfaceItemIdentifier("p0.main.opaque")
        focus.identifier = NSUserInterfaceItemIdentifier("p0.main.focus")
        cap.identifier = NSUserInterfaceItemIdentifier("p0.main.capture")
        for item in [opaque, focus, cap] { item.bezelStyle = .rounded }
        p0MainOpaqueButton = opaque
        p0MainActivateButton = focus
        p0MainCaptureButton = cap
        refreshP0ControlTitles()
        return column([opaque, focus, cap])
    }

    private func airBetaInspector() -> NSView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.addArrangedSubview(heading(EnhancementText.t("Runtime status", "运行状态")))
        airBetaStatusLabel.font = .systemFont(ofSize: 12)
        airBetaStatusLabel.maximumNumberOfLines = 10
        airBetaStatusLabel.stringValue = EnhancementText.t("Choose a window to see runtime details.", "选择窗口后显示运行状态。")
        airBetaReasonLabel.font = .systemFont(ofSize: 12)
        airBetaReasonLabel.maximumNumberOfLines = 6
        airBetaReasonLabel.textColor = .secondaryLabelColor
        stack.addArrangedSubview(airBetaStatusLabel)
        stack.addArrangedSubview(airBetaReasonLabel)
        for label in [airBetaStatusLabel, airBetaReasonLabel] {
            label.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return stack
    }

    private func runPanel() -> NSView {
        let start = button(EnhancementText.t("Enhance Selected Window", "增强所选窗口"), #selector(start), primary: true)
        let delayedStart = button(EnhancementText.t("Delayed Enhancement", "延迟增强"), #selector(startDelayedWindow))
        let stop = button(EnhancementText.t("Stop Enhancement", "停止增强"), #selector(stop), primary: true)
        delayedStart.controlSize = .large
        stop.controlSize = .large
        startButton = start
        delayedStartButton = delayedStart
        stopButton = stop
        stop.isHidden = true
        statusLabel.font = .systemFont(ofSize: 13, weight: .medium)
        statusLabel.lineBreakMode = .byWordWrapping
        statusLabel.maximumNumberOfLines = 2
        statusLabel.cell?.truncatesLastVisibleLine = true
        for label in [statsLabel, budgetLabel] {
            label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            label.textColor = .secondaryLabelColor
            label.lineBreakMode = .byTruncatingTail
            label.allowsExpansionToolTips = true
            label.isHidden = label.stringValue.isEmpty
        }
        statsLabel.cell?.usesSingleLineMode = false
        statsLabel.maximumNumberOfLines = 2
        let statusColumn = column([statusLabel, statsLabel, budgetLabel], spacing: 2)
        statusIcon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
        statusIcon.setAccessibilityElement(false)
        statusIcon.widthAnchor.constraint(equalToConstant: 18).isActive = true
        let status = NSStackView(views: [statusIcon, statusColumn])
#if !SP_APP_STORE
        if let privacy = SPActivityPrivacy.shared {
            let feedback = NSButton(title: "", target: nil, action: nil)
            feedback.bezelStyle = .inline
            feedback.controlSize = .small
            feedback.setContentHuggingPriority(.required, for: .horizontal)
            feedback.setContentCompressionResistancePriority(.required, for: .horizontal)
            feedback.widthAnchor.constraint(lessThanOrEqualToConstant: 134).isActive = true
            privacy.attachFeedbackButton(feedback)
            qualityReportButton = feedback
            status.addArrangedSubview(feedback)
        }
#endif
        statusIcon.unregisterDraggedTypes()
        status.spacing = 8
        status.alignment = .centerY
        status.distribution = .fill
        // The status column takes the spare width, even when the inline
        // feedback button first appears while the workbench is narrow.
        statusColumn.setHuggingPriority(.init(1), for: .horizontal)
        statusColumn.setContentHuggingPriority(.init(1), for: .horizontal)
        status.setVisibilityPriority(.mustHold, for: statusColumn)
        delayedStart.image = NSImage(systemSymbolName: "timer", accessibilityDescription: nil)
        delayedStart.imagePosition = .imageLeading
        stop.image = NSImage(systemSymbolName: "stop.fill", accessibilityDescription: nil)
        stop.imagePosition = .imageLeading
        let actions = NSStackView(views: [delayedStart, start, stop])
        actions.orientation = .horizontal
        actions.distribution = .fill
        actions.spacing = 10
        actions.detachesHiddenViews = true
        actionButtons = actions
        for field in [statusLabel, statsLabel, budgetLabel] {
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            field.allowsExpansionToolTips = true
        }
        status.setContentHuggingPriority(.init(1), for: .horizontal)
        for button in [delayedStart, start, stop] {
            button.setContentHuggingPriority(.defaultHigh, for: .horizontal)
            button.setContentCompressionResistancePriority(.init(751), for: .horizontal)
            button.imageHugsTitle = true
        }
        footerStack.addArrangedSubview(status)
        footerStack.addArrangedSubview(actions)
        footerStack.distribution = .fill
        footerStack.spacing = 10
        footerStack.alignment = .centerY
        let fill = status.widthAnchor.constraint(equalTo: footerStack.widthAnchor)
        fill.priority = .init(480)
        fill.isActive = true
        return footerStack
    }

    private final class TopDownDocument: NSView {
        nonisolated override var isFlipped: Bool { true }
    }

    private func scrolled(_ view: NSView, inset: CGFloat = 4) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let document = TopDownDocument()
        document.translatesAutoresizingMaskIntoConstraints = false
        view.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(view)
        scroll.documentView = document
        let clip = scroll.contentView
        NSLayoutConstraint.activate([
            document.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
            document.topAnchor.constraint(equalTo: clip.topAnchor),
            document.widthAnchor.constraint(equalTo: clip.widthAnchor),
            view.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: inset),
            view.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -inset),
            view.topAnchor.constraint(equalTo: document.topAnchor, constant: inset),
            view.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -inset),
        ])
        return scroll
    }

    private func libraryColumn() -> NSView {
        let title = NSTextField(labelWithString: EnhancementText.t("Technology Library", "技术库"))
        title.font = WorkbenchStyle.titleFont
        let motion = heading(EnhancementText.t("Frame generation", "补帧"))
        let upscale = heading(EnhancementText.t("Super resolution", "超分"))
        let supportsLowLatency = LiveEngineSelection.defaultSelection.engine == "apple.lowlatency"
        let supportsFRC: Bool
        if #available(macOS 15.4, *) { supportsFRC = SPFRCEngine.availabilityIfResolved() != 0 }
        else { supportsFRC = false }
        let engines = formGroup([
            libraryRow(EnhancementText.t("Apple low latency", "Apple 低延迟"),
                       supportsLowLatency
                       ? EnhancementText.t("2× or 4× for live capture, plus 3× for games. Local videos support 2×.",
                                           "窗口与显示器支持 2×、4×，游戏还支持 3×。本地视频支持 2×。")
                       : EnhancementText.t("Requires a supported Mac with macOS 26 or later.",
                                           "需要 macOS 26 或更新版本及硬件支持。"),
                       "apple.lowlatency|vt.llfi.temporal.1", symbol: "bolt.fill", color: .systemBlue, enabled: supportsLowLatency),
            libraryRow("ODF-VFI",
                       EnhancementText.t("For 8-bit SDR video. Try Fast first. Balanced and Quality are experimental.",
                                         "8 位 SDR 视频建议用「流畅优先」。「均衡」和「画质优先」仍在实验中。"),
                       "rife.metal|rife-v4.25", symbol: "square.stack.3d.forward.dottedline", color: .systemIndigo),
            libraryRow(EnhancementText.t("Apple frame-rate conversion", "Apple 帧率转换"),
                       supportsFRC
                       ? EnhancementText.t("Choose a target frame rate for films. May add delay.",
                                           "看电影时可指定目标帧率。偏重画质，可能增加延迟。")
                       : EnhancementText.t("Requires a supported Mac with macOS 15.4 or later.",
                                           "需要 macOS 15.4 或更新版本及硬件支持。"),
                       "apple.frc|vt.frc.normal", symbol: "film", color: .systemTeal, enabled: supportsFRC)
        ])
        let scalers = formGroup([
            libraryRow(ScalerSelection.title("apple.low-sr"),
                       EnhancementText.t("Enlarge smaller videos as they play. Works with frame generation.",
                                         "边播放边放大低分辨率视频，可同时补帧。"),
                       "scale|apple.low-sr", symbol: "arrow.up.left.and.arrow.down.right", color: .systemGreen,
                       enabled: SPAppleLowLatencySR.isSupported()),
            libraryRow(ScalerSelection.title("apple.video-sr"),
                       EnhancementText.t("May need a model download. Turn off frame generation for windows and displays. Switches to the real-time one if this Mac can't keep up.",
                                         "首次使用可能需要下载模型。增强窗口或显示器时，请先关闭补帧。这台 Mac 跟不上播放时，会改用苹果实时超分。"),
                       "scale|apple.video-sr", symbol: "video", color: .systemIndigo, enabled: SPAppleVideoSR.isSupported()),
            libraryRow(ScalerSelection.title(ScalerSelection.animation),
                       SPAppleLowLatencySR.isSupported()
                           ? EnhancementText.t("Keeps the lines of cartoons and anime clean. Switches to Apple real-time super resolution if this Mac can't keep up.",
                                               "让动画的线条更干净。这台 Mac 跟不上播放时，会改用苹果实时超分。")
                           : EnhancementText.t("Keeps the lines of cartoons and anime clean. If this Mac can't keep up, the picture keeps its size.",
                                               "让动画的线条更干净。这台 Mac 跟不上播放时，画面保持原尺寸。"),
                       "scale|" + ScalerSelection.animation, symbol: "paintbrush.pointed", color: .systemPink,
                       enabled: SPArtCNNSR.isPackagedForThisSystem()),
            libraryRow(ScalerSelection.title(ScalerSelection.metalFX),
                       EnhancementText.t("Enlarge a movie, window or display. Works with frame generation.",
                                         "放大视频文件、窗口或显示器画面，可同时补帧。"),
                       "scale|" + ScalerSelection.metalFX, symbol: "bolt", color: .systemBlue,
                       enabled: ScalerSelection.supportsMetalFX),
            libraryRow(ScalerSelection.title(ScalerSelection.lanczos),
                       EnhancementText.t("Resize a movie, window or display with a classic filter. No model download.",
                                         "用经典滤镜缩放视频文件、窗口或显示器画面，无需下载模型。"),
                       "scale|" + ScalerSelection.lanczos, symbol: "viewfinder", color: .systemTeal, enabled: true),
            libraryRow(ScalerSelection.title(ScalerSelection.integer),
                       EnhancementText.t("Doubles each pixel without blending. Suits retro games.",
                                         "将每个像素原样放大为 2×2，适合像素风游戏。"),
                       "scale|" + ScalerSelection.integer, symbol: "square.grid.3x3", color: .systemIndigo,
                       enabled: profile.sourceKind != "file"),
            libraryRow(ScalerSelection.title(ScalerSelection.bilinear),
                       EnhancementText.t("A lightweight filter for games. Fine details can look softer.",
                                         "适合需要节省显卡算力的游戏，细节会偏柔和。"),
                       "scale|" + ScalerSelection.bilinear, symbol: "speedometer", color: .systemGreen,
                       enabled: profile.sourceKind != "file"),
            libraryRow(ScalerSelection.title(ScalerSelection.edgeAdaptive),
                       EnhancementText.t("Follows diagonal lines to reduce jagged edges in graphics and animation.",
                                         "顺着斜线方向放大，减轻图形和动画中的锯齿。"),
                       "scale|" + ScalerSelection.edgeAdaptive, symbol: "triangle", color: .systemOrange,
                       enabled: profile.sourceKind != "file"),
            libraryRow(ScalerSelection.title(ScalerSelection.catmullRom),
                       EnhancementText.t("Smooths curves while limiting bright and dark halos around edges.",
                                         "平滑曲线，同时抑制高对比边缘的亮边和暗边。"),
                       "scale|" + ScalerSelection.catmullRom, symbol: "waveform.path", color: .systemPurple,
                       enabled: profile.sourceKind != "file"),
            libraryRow(ScalerSelection.title(ScalerSelection.fsr1),
                       EnhancementText.t("Follows edges and sharpens fine detail in games. Try it with Sharpness off first.",
                                         "沿边缘放大并增强游戏细节。建议先关闭额外锐化。"),
                       "scale|" + ScalerSelection.fsr1, symbol: "scope", color: .systemRed,
                       enabled: profile.sourceKind != "file")
        ])
        let stack = column([title, motion, engines, upscale, scalers], spacing: 8)
        stack.setCustomSpacing(16, after: title)
        stack.setCustomSpacing(20, after: engines)
        return stack
    }

    private func libraryRow(_ title: String, _ detail: String, _ identifier: String,
                            symbol: String, color: NSColor, enabled: Bool = true) -> NSView {
        let action = enabled ? EnhancementText.t("Use", "选用") : EnhancementText.t("Unavailable", "不可用")
        let use = button(action, #selector(useLibrary(_:)))
        use.identifier = NSUserInterfaceItemIdentifier(identifier)
        use.isEnabled = enabled
        if identifier.hasPrefix("scale|") { srLibraryButtons[String(identifier.dropFirst(6))] = use }
        return selectionRow(title, detail, symbol: symbol, color: enabled ? color : .secondaryLabelColor, action: use)
    }

    @objc private func showStage() { showPage(0) }
    @objc private func showSourcePage() { showPage(1) }

    private func showPage(_ next: Int) {
        page = next
        stageHost.isHidden = next != 0
        sourceHost.isHidden = next != 1
        libraryHost.isHidden = next != 2
        pageControl.selectedSegment = next
        if next == 0 {
            redrawPreview()
            if guideStep != nil { DispatchQueue.main.async { [weak self] in self?.showGuideStep() } }
        } else {
            guidePopover?.close()
        }
    }

    private func redrawPreview() {
        updateFileCompare()
        if profile.sourceKind == "file" { return }
        applyAirBetaPreset(&profile)
        processor.setViewMode(liveViewMode)
    }

    private var liveViewMode: SPLiveViewMode { comparing ? .compare : .enhanced }

    @objc private func compareChanged() {
        if comparing && (isInteractiveMode(applied.windowOutputMode) || isInteractiveMode(profile.windowOutputMode)
                          || pendingApply?.windowOutputMode == "absolute") {
            resetWindowPresentation("comparison")
        }
        redrawPreview()
        updateComparePanels()
        updateCompareCommand()
    }

    private func updateCompareCommand() {
        compareSwitch.setAccessibilityLabel(EnhancementText.t("Compare side by side", "左右对比"))
        (comparePanels?.line.contentView as? CompareDivider)?.localize()
        comparedPlayer?.workbenchDivider?.localize()
    }

    private func updateFileCompare() {
        let player = comparing && profile.sourceKind == "file" && fileApplied != nil ? selectedFilePlayer() : nil
        if comparedPlayer !== player { comparedPlayer?.workbenchSetCompare(nil) { _ in } }
        comparedPlayer = player
        player?.workbenchSetCompare(compareSplit) { [weak self] split in
            self?.compareSplit = split
            self?.updateFileCompare()
        }
    }

    /// Keeps the divider on the enhanced picture above another app's window.
    private func updateComparePanels() {
        guard comparing, profile.sourceKind != "file", let output = outputWindow, output.isVisible, output.alphaValue >= 0.99 else {
            comparePanels?.line.orderOut(nil)
            comparePanels?.grip.orderOut(nil)
            return
        }
        let panels = comparePanels ?? {
            let line = overlayPanel(), grip = overlayPanel()
            for panel in [line, grip] {
                panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
                panel.isOpaque = false
                panel.backgroundColor = .clear
            }
            line.contentView = CompareDivider()
            let handle = CompareGrip()
            handle.onDrag = { [weak self] in self?.dragCompare(to: $0) }
            grip.contentView = handle
            // A fully clear window would let the pointer through.
            grip.backgroundColor = NSColor(white: 1, alpha: 0.01)
            grip.ignoresMouseEvents = false
            comparePanels = (line, grip)
            return (line, grip)
        }()
        outputPreview.compareSplit = compareSplit
        for (panel, frame) in [(panels.line, CompareDivider.frame(compareSplit, in: output.frame)),
                               (panels.grip, CompareDivider.gripFrame(compareSplit, in: output.frame))] {
            if panel.frame != frame { panel.setFrame(frame, display: true) }
            if !panel.isVisible { panel.orderFrontRegardless() }
        }
    }

    private func dragCompare(to x: CGFloat) {
        guard let output = outputWindow else { return }
        compareSplit = CompareDivider.split(at: x, in: output.frame)
        updateComparePanels()
        // A still picture brings no new frame that would move the line.
        guard !compareRedrawing else { return }
        compareRedrawing = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self else { return }
            compareRedrawing = false
            processor.setViewMode(liveViewMode)
        }
    }

    /// Only this part of the window or display is captured and enhanced.
    @objc private func toggleRegion() {
        if capture.region != nil { setRegion(nil); return }
        guard let target = capture.target, let content = capture.sourceContentBounds() else {
            statusLabel.stringValue = EnhancementText.t("The target has closed; choose it again.", "目标已关闭，请重新选择来源。")
            statusLabel.textColor = .systemRed
            return
        }
        let area = nativeFrame(content)
        guard !area.isEmpty else { return }
        cancelCountdown()
        if case let .window(_, owner) = target { NSRunningApplication(processIdentifier: owner)?.activate(options: []) }
        else { window?.orderOut(nil) }
        regionTarget = target
        RegionPicker.show(over: area) { [weak self] region in
            guard let self else { return }
            if !isEnhancing { showWorkbench() }
            else if case .display = target { appBelow()?.activate(options: []) }
            guard let region, capture.target == target else { return }
            setRegion(region)
        }
    }

    /// A display is enhanced only behind another app, and none comes forward when the workbench closes.
    private func appBelow() -> NSRunningApplication? {
        let own = ProcessInfo.processInfo.processIdentifier
        let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let owners = rows.filter { $0[kCGWindowLayer as String] as? Int == 0 }.compactMap { $0[kCGWindowOwnerPID as String] as? pid_t }
        return owners.first { $0 != own }.flatMap(NSRunningApplication.init(processIdentifier:))
            ?? NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first
    }

    private func setRegion(_ region: CGRect?) {
        cancelCountdown()
        // The running plan expects the whole window at the size it was given. Capture restarts below.
        let outgrown = region != nil && isEnhancing && applied.sourceWindowResizeActive
        if region != nil { resetWindowPresentation("region") }
        capture.setRegion(region)
        refreshSourceBar()
        applyModeVisibility()
        if outgrown { applyAfterCountdown(snapshot: applied) }
    }

    @objc private func changeWindow() {
        if profile.sourceKind == "window", hasSelectedSource {
            choosingWindow.toggle()
            refreshSourceBar()
            if choosingWindow { windowSelectionList?.reloadWindows() }
            return
        }
        chooseCurrentKind()
    }

    @objc private func chooseCurrentKind() {
        switch profile.sourceKind {
        case "display": chooseDisplay()
        case "file": chooseFile()
        default: chooseWindow()
        }
    }

    private func endPreviousSource() {
#if !SP_APP_STORE
        SPActivityPrivacy.shared?.resetPerformanceDraft()
#endif
        // Stop against the original source, before the new tab changes the controller's routing.
        if profile.sourceKind != "file" || isEnhancing || filePreparing || fileOutputPlayer != nil {
            stopImmediately()
        } else {
            cancelCountdown()
        }
    }

    // The picker can replace a window while the rest of its plan stays
    // active. Never pair the new target PID with the outgoing app's opt-in.
    private func revokeGameInput() {
        processor.disableGameInput()
        unbundledMouseOwner = 0
        applied.clearMouseOptions()
        // An acknowledgement may still arrive for a plan prepared before
        // disableGameInput invalidated its input monitor.
        pendingApply?.clearMouseOptions()
    }

    private func startSelectedCapture(filter: SCContentFilter, selection: CaptureSelection) {
        revokeGameInput()
        gameSourceChanging = true
        capture.start(filter: filter, selection: selection)
        // Quick Window owns its selection and intentionally skips onSource.
        if quickWindow?.restore != nil, capture.target == selection.target, activeSourceBundle == selection.bundle {
            gameSourceChanging = false
        }
    }

    private func switchToLiveSource(_ kind: String) {
        if kind == "window" {
            if autoPrevious != nil { stopImmediately() }
            appWatch.cancel()
        }
        guard profile.sourceKind != kind else { return }
        sourceKindControl.selectedSegment = Self.sourceKinds.firstIndex(of: kind) ?? 0
        sourceKindChanged()
    }

    @objc private func sourceKindChanged() {
        let next = Self.sourceKinds[max(0, sourceKindControl.selectedSegment)]
        guard next != profile.sourceKind else { return }
        manualSourceChoice = true
        endPreviousSource()
        choosingWindow = false
        fileApplyError = ""
        statusLabel.stringValue = ""
        statusLabel.textColor = .labelColor
        sourceMetaLabel.stringValue = ""
        statsLabel.stringValue = ""
        budgetLabel.stringValue = ""
        inputRouter?.stop(reason:"source_changed"); interactionArmed = false
        readControls()
        loadRateControls()
        refreshTier()
        reloadQualityItems()
        updateSRCapability()
        refreshSourceBar()
        if sourceKindControl.selectedSegment == 0 { windowSelectionList?.reloadWindows() }
        refreshActions()
        persist()
        refreshPlanLabel()
    }

    private func applyPresetDefaults(_ id: String) {
        profile.efficientScaling = nil
        profile.liveLook = nil
        switch id {
        case "preset:dual", "preset:efficient":
            profile.applyDualPreset(efficient: id == "preset:efficient")
        case "preset:native":
            applyNativeQualityPreset(&profile)
        case "preset:game":
            applyDefaultPreset(&profile)
            profile.srInputPreset = 720
            profile.liveContent = .game
            profile.outputWidth = 0
            profile.outputHeight = 0
        case "preset:film":
            applyDefaultPreset(&profile)
            profile.outputWidth = 0
            profile.outputHeight = 0
        case "preset:anime":
            profile.applyDualPreset(efficient: false)
            profile.tierID = "auto"
            if ScalerSelection.supported(ScalerSelection.animation) {
                profile.liveSpatialScaler = nil
                profile.fileSpatialScaler = nil
                profile.scaleEngineID = ScalerSelection.animation
                profile.srInputPreset = 1080
            }
        default:
            applyDefaultPreset(&profile)
        }
        LiveEngineSelection.normalize(&profile)
    }

    private final class ConfigRenameField: NSTextField {
        var cancelRename: (() -> Void)?
        override func cancelOperation(_ sender: Any?) { cancelRename?() }
    }

    private func rebuildConfigRows() {
        cancelRename()
        configPopup.removeAllItems()
        configPopup.menu = NSMenu()
        configPopup.menu?.autoenablesItems = false
        configActions.removeAllItems()
        guard !SPRifeExperiments.airBeta else { return }
        let active = EnhancementProfileStore.resolvedID(profile)
        let metadata = EnhancementProfileStore.metadata()
        func add(_ id: String, _ title: String, _ symbol: String) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.representedObject = id
            item.identifier = NSUserInterfaceItemIdentifier(id)
            if id == "preset:dual" || id == "preset:efficient" {
                let efficient = id == "preset:efficient"
                item.isEnabled = ScalerSelection.supportsDuo(efficient: efficient,
                    realtime: SPAppleLowLatencySR.isSupported(), metalFX: ScalerSelection.supportsMetalFX)
                if !item.isEnabled {
                    item.toolTip = !efficient
                        ? EnhancementText.t("Requires MetalFX Spatial or Apple real-time super resolution.", "需要设备支持 MetalFX 空间缩放或苹果实时超分。")
                        : EnhancementText.t("Requires Apple real-time super resolution.", "需要设备支持苹果实时超分。")
                } else {
                    item.toolTip = efficient
                        ? EnhancementText.t("Limit upscaling input to 480p to reduce load.", "超分输入最高 480p，减轻处理负担。")
                        : EnhancementText.t("Generate frames and enlarge the picture during playback.", "播放时同时补帧和放大画面。")
                }
            }
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            configPopup.menu?.addItem(item)
            if id == active { configPopup.select(item) }
        }
        if AppRule.isTemporary(active) { add(active, profile.configName, "play.rectangle") }
        for preset in EnhancementProfileStore.presets where !metadata.hiddenPresets.contains(preset.id) {
            add(preset.id, metadata.titles[preset.id] ?? EnhancementText.t(preset.english, preset.name), preset.symbol)
        }
        for name in EnhancementProfileStore.namedNames() {
            let matchesPreset = EnhancementProfileStore.presets.contains { $0.name == name }
            let title = matchesPreset ? name + " · " + EnhancementText.t("Custom", "自定义") : name
            add("custom:" + name, title, "doc.text")
        }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let title = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        title.image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: nil)
        menu.addItem(title)
        let add = NSMenuItem(title: EnhancementText.t("New Config…", "新增配置…"), action: #selector(addConfig), keyEquivalent: "")
        add.target = self
        menu.addItem(add)
        let rename = NSMenuItem(title: EnhancementText.t("Rename…", "重命名…"), action: #selector(renameConfig(_:)), keyEquivalent: "")
        rename.target = self
        rename.representedObject = active
        menu.addItem(rename)
        let delete = NSMenuItem(title: EnhancementText.t("Delete", "删除"), action: #selector(deleteConfig(_:)), keyEquivalent: "")
        delete.target = self
        delete.representedObject = active
        rename.isEnabled = !AppRule.isTemporary(active)
        delete.isEnabled = !AppRule.isTemporary(active) && configPopup.numberOfItems > 1
        menu.addItem(delete)
        if !metadata.hiddenPresets.isEmpty {
            let restore = NSMenuItem(title: EnhancementText.t("Restore presets", "恢复预设"), action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            for preset in EnhancementProfileStore.presets where metadata.hiddenPresets.contains(preset.id) {
                let item = NSMenuItem(title: metadata.titles[preset.id] ?? EnhancementText.t(preset.english, preset.name), action: #selector(restorePreset(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = preset.id
                submenu.addItem(item)
            }
            restore.submenu = submenu
            menu.addItem(restore)
        }
        configActions.menu = menu
        configPopup.setAccessibilityLabel(EnhancementText.t("Profile", "画质方案"))
        configActions.setAccessibilityLabel(EnhancementText.t("Manage configs", "管理配置"))
    }

    @objc private func configPopupChanged(_ sender: NSPopUpButton) {
        cancelCountdown()
        guard let id = sender.selectedItem?.representedObject as? String else { return }
        readControls()
        guard saveCurrentProfile() else { rebuildConfigRows(); return }
        if !activateConfig(id) { rebuildConfigRows() }
    }

    @discardableResult private func activateConfig(_ id: String) -> Bool {
        let previous = profile
        if id.hasPrefix("custom:") {
            guard let loaded = EnhancementProfileStore.loadNamed(String(id.dropFirst(7))) else { return false }
            profile = loaded
        } else {
            guard EnhancementProfileStore.presets.contains(where: { $0.id == id }) else { return false }
            if let saved = EnhancementProfileStore.loadPreset(id) { profile = saved }
            else { applyPresetDefaults(id) }
        }
        profile.configID = id
        if let preset = EnhancementProfileStore.presets.first(where: { $0.id == id }) { profile.configName = preset.name }
        else { profile.configName = String(id.dropFirst(7)) }
        profile.appearance = previous.appearance
        profile.recents = previous.recents
        // A preset changes enhancement options, never the input the viewer just chose.
        profile.sourceKind = previous.sourceKind
        profile.sourceTitle = previous.sourceTitle
        profile.sourceBundleIdentifier = previous.sourceBundleIdentifier
        loadControls()
        guard saveCurrentProfile() else { profile = previous; loadControls(); return false }
        statusLabel.stringValue = isEnhancing && hasPendingFormChanges
            ? EnhancementText.t("Profile changed. Apply when ready.", "方案已切换，尚未应用。")
            : EnhancementText.t("Profile selected", "已选择方案") + " · " + displayName(id)
        statusLabel.textColor = .labelColor
        return true
    }

    private func displayName(_ id: String) -> String {
        if let preset = EnhancementProfileStore.presets.first(where: { $0.id == id }) {
            return EnhancementProfileStore.metadata().titles[id] ?? EnhancementText.t(preset.english, preset.name)
        }
        return id.hasPrefix("custom:") ? String(id.dropFirst(7)) : id
    }

    @objc private func renameConfig(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        beginRename(id)
    }

    private func beginRename(_ id: String) {
        cancelCountdown()
        cancelRename()
        let alert = NSAlert()
        alert.messageText = EnhancementText.t("Rename config", "重命名配置")
        let editor = ConfigRenameField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        editor.stringValue = displayName(id)
        alert.accessoryView = editor
        alert.addButton(withTitle: EnhancementText.t("Rename", "重命名"))
        alert.addButton(withTitle: EnhancementText.t("Cancel", "取消"))
        alert.window.initialFirstResponder = editor
        renameID = id
        renameEditor = editor
        if alert.runModal() == .alertFirstButtonReturn { commitRename(editor) }
        else { cancelRename() }
    }

    private func cancelRename() {
        renameEditor?.delegate = nil
        renameEditor = nil
        renameID = nil
    }

    private func endDimensionEditingBeforeClick(_ event: NSEvent) {
        guard let window, let content = window.contentView,
              let field = [widthField, heightField].first(where: { $0.currentEditor() === window.firstResponder }),
              let editor = field.currentEditor() else { return }
        let point = content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
        let target = content.hitTest(point)
        if let target, target === field || target.isDescendant(of: field) || target === editor || target.isDescendant(of: editor) { return }
        // The original event is still delivered by NSWindow.sendEvent.
        window.makeFirstResponder(nil)
    }

    func controlTextDidBeginEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField,
              field === widthField || field === heightField else { return }
        dimensionEditOriginal[ObjectIdentifier(field)] = field.stringValue
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard let field = control as? NSTextField, field === widthField || field === heightField else { return false }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            textView.string = dimensionEditOriginal[ObjectIdentifier(field)] ?? field.stringValue
            window?.makeFirstResponder(nil)
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            window?.makeFirstResponder(nil)
            return true
        }
        if commandSelector == #selector(NSResponder.insertTab(_:)), field === widthField, heightField.isEditable {
            return window?.makeFirstResponder(heightField) ?? false
        }
        if commandSelector == #selector(NSResponder.insertBacktab(_:)), field === heightField, widthField.isEditable {
            return window?.makeFirstResponder(widthField) ?? false
        }
        return false // Other key-view navigation remains with AppKit.
    }

    func controlTextDidChange(_ notification: Notification) {
        if let field = notification.object as? NSTextField, field === enhancementDelayField,
           let seconds = Int(field.stringValue), (1...20).contains(seconds) {
            enhancementDelayStepper.integerValue = seconds
        }
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        if let field = notification.object as? NSTextField, field === enhancementDelayField {
            let seconds = Int(field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) ?? EnhancementDelayPreference.seconds(in: .standard)
            saveEnhancementDelay(seconds)
            return
        }
        if let field = notification.object as? NSTextField, field === widthField || field === heightField {
            let previous = dimensionEditOriginal.removeValue(forKey: ObjectIdentifier(field))
            let fallback = field === widthField ? profile.outputWidth : profile.outputHeight
            let maximum = field === widthField ? WorkbenchDimensionPolicy.maxWidth : WorkbenchDimensionPolicy.maxHeight
            let value = WorkbenchDimensionPolicy.value(field.stringValue, maximum: maximum) ??
                previous.flatMap { WorkbenchDimensionPolicy.value($0, maximum: maximum) } ?? (fallback >= 2 ? fallback : (field === widthField ? 1920 : 1080))
            field.stringValue = String(value)
            controlChanged()
            return
        }
        guard let editor = notification.object as? ConfigRenameField, editor === renameEditor else { return }
        let movement = (notification.userInfo?["NSTextMovement"] as? NSNumber)?.intValue
        if movement == NSReturnTextMovement { commitRename(editor) }
        else { cancelRename() }
    }

    @objc private func commitRename(_ sender: NSTextField) {
        guard sender === renameEditor, let id = renameID else { return }
        let name = sender.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if name == displayName(id) { cancelRename(); return }
        let check = EnhancementProfileStore.checkRename(name, excluding: id)
        guard check == .valid else {
            cancelRename()
            let alert = NSAlert()
            alert.messageText = check == .duplicate ? EnhancementText.t("A config with this name already exists.", "配置名称已存在。") : EnhancementText.t("Invalid config name", "配置名称无效")
            alert.informativeText = EnhancementText.t("Use a nonempty name of at most 80 characters; custom names cannot contain / or :.", "名称不能为空且最多 80 个字；自定义名称不能包含 / 或 :。")
            alert.runModal()
            return
        }
        readControls()
        guard saveCurrentProfile() else { return }
        do {
            if id.hasPrefix("preset:") {
                var meta = EnhancementProfileStore.metadata()
                meta.titles[id] = name
                try EnhancementProfileStore.saveMetadata(meta)
            } else if id.hasPrefix("custom:") {
                let oldName = String(id.dropFirst(7))
                let directory = EnhancementProfileStore.namedDirectory()
                let oldURL = directory.appendingPathComponent(oldName + ".json")
                let newURL = directory.appendingPathComponent(name + ".json")
                let original = try Data(contentsOf: oldURL)
                let previous = profile
                let newID = "custom:" + name
                try EnhancementProfileStore.renameNamed(oldName, to: name)
                do {
                    if EnhancementProfileStore.resolvedID(profile) == id {
                        profile.configName = name; profile.configID = newID
                        try EnhancementProfileStore.save(profile)
                    }
                } catch {
                    profile = previous
                    do {
                        try original.write(to: newURL, options: .atomic)
                        try EnhancementProfileStore.moveNamedFile(newURL, to: oldURL)
                    } catch let rollback {
                        throw NSError(domain: "OpenDuckFrame.ConfigRename", code: 2, userInfo: [NSLocalizedDescriptionKey: "重命名未完成，回退也失败；请检查 \(newURL.path)：\(rollback.localizedDescription)"])
                    }
                    throw error
                }
            }
            cancelRename()
            rebuildConfigRows()
            statusLabel.stringValue = EnhancementText.t("Config renamed.", "配置已重命名。")
            statusLabel.textColor = .labelColor
        } catch {
            statusLabel.stringValue = error.localizedDescription
            statusLabel.textColor = .systemRed
        }
    }

    @objc private func deleteConfig(_ sender: NSMenuItem) {
        cancelCountdown()
        cancelRename()
        guard let id = sender.representedObject as? String else { return }
        let meta = EnhancementProfileStore.metadata()
        let visible = EnhancementProfileStore.presets.filter { !meta.hiddenPresets.contains($0.id) }.map(\.id) + EnhancementProfileStore.namedNames().map { "custom:" + $0 }
        guard visible.contains(id), visible.count > 1 else {
            let alert = NSAlert(); alert.messageText = EnhancementText.t("Keep at least one config.", "请至少保留一个配置。"); alert.runModal(); return
        }
        readControls()
        guard saveCurrentProfile() else { return }
        // Persist a valid replacement before removing the active entry. Later edits,
        // switches and restart can no longer save the removed identity again.
        if EnhancementProfileStore.resolvedID(profile) == id {
            guard let fallback = visible.first(where: { $0 != id }), activateConfig(fallback) else { return }
        }
        do {
            if id.hasPrefix("preset:") {
                var changed = meta
                if !changed.hiddenPresets.contains(id) { changed.hiddenPresets.append(id) }
                try EnhancementProfileStore.saveMetadata(changed)
            } else if id.hasPrefix("custom:") {
                let name = String(id.dropFirst(7))
                let url = EnhancementProfileStore.namedDirectory().appendingPathComponent(name + ".json")
                _ = try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            }
            rebuildConfigRows()
            statusLabel.stringValue = id.hasPrefix("preset:")
                ? EnhancementText.t("Preset hidden. Use Restore presets to bring it back.", "预设已隐藏，可通过“恢复预设”找回。")
                : EnhancementText.t("Config moved to Trash.", "配置已移到废纸篓。")
            statusLabel.textColor = .labelColor
        } catch {
            statusLabel.stringValue = error.localizedDescription
            statusLabel.textColor = .systemRed
        }
    }

    @objc private func restorePreset(_ sender: NSMenuItem) {
        cancelCountdown()
        guard let id = sender.representedObject as? String else { return }
        var meta = EnhancementProfileStore.metadata()
        meta.hiddenPresets.removeAll { $0 == id }
        do { try EnhancementProfileStore.saveMetadata(meta); rebuildConfigRows() }
        catch { statusLabel.stringValue = error.localizedDescription; statusLabel.textColor = .systemRed }
    }

    @objc private func addConfig() {
        cancelCountdown()
        let alert = NSAlert()
        alert.messageText = EnhancementText.t("Add config", "新增配置")
        alert.informativeText = EnhancementText.t("Enter a name for the current settings.", "为当前设置输入名称。")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        alert.accessoryView = field
        alert.addButton(withTitle: EnhancementText.t("Create", "创建"))
        alert.addButton(withTitle: EnhancementText.t("Cancel", "取消"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let result = EnhancementProfileStore.checkNewName(name)
        guard result != .invalid else {
            let error = NSAlert()
            error.messageText = EnhancementText.t("Invalid config name", "配置名称无效")
            error.informativeText = EnhancementText.t("Enter a nonempty name without / or : (up to 80 characters).", "名称不能为空、不能包含 / 或 :，最多 80 个字。")
            error.runModal()
            return
        }
        guard result != .duplicate else {
            let error = NSAlert()
            error.messageText = EnhancementText.t("A config with this name already exists.", "配置名称已存在。")
            error.runModal()
            return
        }
        readControls()
        guard saveCurrentProfile() else { return }
        var created = profile
        created.configName = name
        created.configID = "custom:" + name
        do {
            try EnhancementProfileStore.saveNamed(created)
            profile = created
            guard saveCurrentProfile() else { return }
            rebuildConfigRows()
            statusLabel.stringValue = EnhancementText.t("Config created and selected.", "已创建并选择配置。")
            statusLabel.textColor = .labelColor
        } catch {
            statusLabel.stringValue = error.localizedDescription
            statusLabel.textColor = .systemRed
        }
    }

    @objc private func useLibrary(_ sender: NSButton) {
        cancelCountdown()
        let parts = (sender.identifier?.rawValue ?? "").split(separator: "|").map(String.init)
        guard let id = parts.first, !id.isEmpty else { return }
        if id == "scale", parts.count > 1 {
            guard ScalerSelection.supported(parts[1], source: profile.sourceKind) else { return }
            profile.scaleEnabled = true
            profile.selectedScaler = parts[1]
            if !profile.usesSpatialScaler {
                profile.outputWidth = 0; profile.outputHeight = 0
                if profile.selectedScaler != "apple.low-sr" { profile.efficientScaling = nil }
            }
            loadControls()
            persist()
            refreshPlanLabel()
            showPage(0)
            statusLabel.stringValue = EnhancementText.t("Scale selected. Apply changes to use it.", "已选择缩放技术，应用更改后生效。")
            return
        }
        profile.interpolationEnabled = true
        if LiveEngineSelection.engines.contains(id) { profile.interpolationEngineID = id }
        LiveEngineSelection.normalize(&profile)
        loadControls()
        persist()
        showPage(0)
        statusLabel.stringValue = EnhancementText.t("Engine selected. Press Start to apply it.", "已选择引擎。按开始后生效。")
        statusLabel.textColor = .labelColor
    }

    @objc private func useFrameRateConversion() {
        cancelCountdown()
        profile.interpolationEngineID = "apple.frc"
        LiveEngineSelection.normalize(&profile)
        profile.interpolationEnabled = true
        loadControls()
        persist()
        statusLabel.stringValue = EnhancementText.t("Engine selected. Press Start to apply it.", "已选择引擎。按开始后生效。")
        statusLabel.textColor = .labelColor
    }

    private func heading(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.textColor = .labelColor
        return label
    }

    private func button(_ title: String, _ action: Selector, primary: Bool = false) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = primary ? .push : .rounded
        button.controlSize = primary ? .large : .regular
        if primary { button.bezelColor = .controlAccentColor }
        if action == #selector(start) { button.keyEquivalent = "\r" }
        return button
    }

    private func showSourceTitle(_ title: String) {
        activeSourceTitle = title
        refreshSourceBar()
    }

    private func refreshSourceBar() {
        refreshGameCheck()
        updateGameControls()
        let file = profile.sourceKind == "file"
        let player = file ? selectedFilePlayer() : nil
        let selected = file ? player != nil : hasSelectedSource
        let target = selectedAppWindow
        rememberApp.isHidden = !selected || target == nil || (target?.namesMovies == true && !AppWindow.isMovie(activeSourceTitle)) ||
            SPRifeExperiments.airBeta
        if !rememberApp.isHidden {
            rememberApp.title = EnhancementText.t("Remember \(selectedAppName)", "记住 \(selectedAppName)")
            rememberApp.toolTip = EnhancementText.t(
                "Next time \(selectedAppName) plays a video or runs a game in front, enhancement starts by itself with these settings and stops when playback pauses. Pause it in the menu bar.",
                "下次 \(selectedAppName) 在前台放视频或玩游戏时，自动用当前设置增强，暂停播放就停。可在菜单栏暂停。")
            rememberApp.state = appRules.rule(for: activeSourceBundle) == nil ? .off : .on
        }
        updateRememberCommand()
        regionButton.isHidden = file || !selected || capture.target == nil || SPRifeExperiments.airBeta
        regionButton.title = capture.region == nil ? EnhancementText.t("Select Area", "框选区域")
            : EnhancementText.t("Whole Picture", "恢复整幅")
        regionButton.toolTip = EnhancementText.t("Enhance only one part of the picture, such as the video on a web page.",
                                                 "只增强画面里的一块，比如网页中间的视频。")
        let title = player?.openMediaPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? activeSourceTitle
        displayedFilePath = player?.openMediaPath
        sourceLabel.stringValue = selected ? title : EnhancementText.t("No source", "未选择来源")
        sourceStripLabel.stringValue = selected ? title : (file
            ? EnhancementText.t("Drop a video here", "拖入视频文件")
            : EnhancementText.t("Choose a display to enhance", "选择要增强的显示器"))
        sourceStripLabel.toolTip = selected ? title : nil
        let symbol = file ? (selected ? "film" : "square.and.arrow.down") : (profile.sourceKind == "window" ? "macwindow" : "display")
        sourceSymbol.image = !selected && file ? NSApp.applicationIconImage
            : NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        // A failed row is still navigable, but cannot be scrubbed or enhanced.
        let previous = filePlayer ?? playlistView.player
        let listOwner = player ?? (file && previous?.playlist.failed == true ? previous : nil)
        let showList = listOwner != nil && !SPRifeExperiments.airBeta
        sourceSummary.isHidden = showList
        playlistView.isHidden = !showList
        playlistView.bind(showList ? listOwner : nil)
        playbackRow?.isHidden = player == nil
        scrubber.update(player: player)
        if file {
            previewBack.toolTip = EnhancementText.t("Previous video", "上一个视频")
            previewNext.toolTip = EnhancementText.t("Next video", "下一个视频")
            previewBack.setAccessibilityLabel(previewBack.toolTip)
            previewNext.setAccessibilityLabel(previewNext.toolTip)
            showPlayerButton.title = EnhancementText.t("Show Player", "回到播放器")
            updateFileMetadata(player)
        } else if !selected {
            sourceMetaLabel.stringValue = ""
        }
        sourceLabel.textColor = .labelColor
        sourceStripLabel.textColor = .labelColor
        let choose: String
        let change: String
        switch profile.sourceKind {
        case "file":
            choose = EnhancementText.t("Choose File", "选择文件")
            change = EnhancementText.t("Change File", "更换文件")
        case "display":
            choose = EnhancementText.t("Choose Display", "选择显示器")
            change = EnhancementText.t("Change Display", "更换显示器")
        default:
            choose = EnhancementText.t("Choose Window", "选择窗口")
            change = EnhancementText.t("Change Window", "更换窗口")
        }
        sourceActionButton?.title = selected ? change : choose
        if choosingWindow && profile.sourceKind == "window" && selected {
            sourceActionButton?.title = EnhancementText.t("Done", "完成")
        }
        emptySourceButton?.title = choose
        updateSourceChrome(hasSource: selected)
        if guideStep == .source && page == 0 {
            DispatchQueue.main.async { [weak self] in self?.showGuideStep() }
        }
    }

    @objc private func toggleFilePlayback() {
        guard let player = selectedFilePlayer() else { return }
        player.workbenchTogglePlayback()
        updateFileMetadata(player)
    }
    @objc private func previousVideo() { selectedFilePlayer()?.playPreviousMedia() }
    @objc private func nextVideo() { selectedFilePlayer()?.playNextMedia() }
    @objc private func revealPlayer() { selectedFilePlayer()?.view.window?.makeKeyAndOrderFront(nil) }

    private func updateFileMetadata(_ player: PlayerViewController?) {
        if let player {
            let playing = player.workbenchIsPlaying
            let title = player.workbenchPlaybackEnded ? EnhancementText.t("Replay", "重新播放")
                : (playing ? EnhancementText.t("Pause", "暂停") : EnhancementText.t("Play", "播放"))
            if previewPlay.toolTip != title {
                let glyph = player.workbenchPlaybackEnded ? "arrow.counterclockwise" : (playing ? "pause.fill" : "play.fill")
                previewPlay.image = NSImage(systemSymbolName: glyph, accessibilityDescription: title)?
                    .withSymbolConfiguration(.init(pointSize: 17, weight: .medium))
                previewPlay.toolTip = title
                previewPlay.setAccessibilityLabel(title)
            }
        }
        let size = player?.workbenchSourceSize ?? (0, 0)
        let fps = player?.workbenchSourceFPS ?? 0
        var details: [String] = []
        if size.0 > 0 && size.1 > 0 { details.append("\(size.0)×\(size.1)") }
        if fps.isFinite && fps > 0 { details.append(WorkbenchRate.formatted(fps) + " FPS") }
        let text = player == nil ? "MP4, MKV, MOV, WebM…" : details.joined(separator: "  ·  ")
        if sourceMetaLabel.stringValue != text { sourceMetaLabel.stringValue = text }
        sourceMetaLabel.isHidden = text.isEmpty
    }

    private var quickWindowKey: String? {
        Self.windowShortcut.isRegistered ? Self.windowShortcut.displayString : nil
    }

    private func presentActions(selected: Bool, running: Bool) {
        guard let start = startButton, let delay = delayedStartButton, let stop = stopButton else { return }
        let file = profile.sourceKind == "file"
        let waiting = countdown.active || delayedWindowSelection || startImmediatelyAfterPreparation
        let pending = pendingApply != nil || filePreparing
        let idle = !running && !waiting && !pending
        let canEnhance = profile.hasEnhancement
        let allowed = profile.sourceKind != "window" || windowSelectionList?.hasWindowAccess == true
        let seconds = EnhancementDelayPreference.seconds(in: .standard)
        if !delay.isHidden && !delayedWindowSelection && !startImmediatelyAfterPreparation {
            if !start.isHidden && !stop.isHidden { delay.title = EnhancementText.t("Delay", "延迟") }
            delay.title += " · \(seconds)" + EnhancementText.t("s", " 秒")
        }
        if idle && !canEnhance {
            start.isEnabled = false
            delay.isEnabled = false
        }
        if file && selected && !waiting && !pending, case .fixedFPS = profile.rate,
           let fps = selectedFilePlayer()?.workbenchSourceFPS, fps > 0, profile.interpolationEnabled,
           !WorkbenchRate.fileAllows(profile.rate, input: fps) {
            start.isEnabled = false
            start.toolTip = fps * 5 > WorkbenchRate.fileFPSLimit
                ? EnhancementText.t("Fixed FPS limit", "固定帧率上限") + "  \(Int(WorkbenchRate.fileFPSLimit)) FPS"
                : EnhancementText.t("Choose up to 5× the source FPS.", "固定帧率不能超过片源帧率的 5 倍。")
        }
        let invalidOutput = !waiting && !pending && !WorkbenchDimensionPolicy.canStart(profile)
        if invalidOutput {
            start.isEnabled = false
            delay.isEnabled = false
            start.toolTip = WorkbenchDimensionPolicy.advice
            delay.toolTip = start.toolTip
        } else if start.isEnabled && !waiting && !pending {
            start.toolTip = EnhancementText.t("Start immediately with ⌘Return", "按 ⌘回车跳过倒计时")
        }
        let primary = !start.isHidden && start.isEnabled
        start.keyEquivalent = primary ? "\r" : ""
        let delayedPrimary = !primary && !delay.isHidden && delay.isEnabled && allowed && !running
        start.bezelColor = primary ? .controlAccentColor : nil
        delay.bezelColor = delayedPrimary ? .controlAccentColor : nil
        stop.bezelColor = nil
        stop.contentTintColor = nil
        let warning = statusLabel.textColor == .systemOrange || statusLabel.textColor == .systemRed
        if !warning {
            if !invalidOutput && statusLabel.stringValue == WorkbenchDimensionPolicy.advice {
                statusLabel.stringValue = planLabel.stringValue
            }
            if invalidOutput {
                statusLabel.stringValue = WorkbenchDimensionPolicy.advice
            } else if idle, !capture.running, let app = quickReturnName {
                statusLabel.stringValue = EnhancementText.t("Continues when you return to \(app)", "切回 \(app) 就接着补帧")
            } else if idle && !canEnhance && capture.running &&
                        statusLabel.stringValue == EnhancementText.t("Picture effects on", "画面效果已开启") {
                statusLabel.stringValue = EnhancementText.t("Previewing the original", "正在预览原画面")
            } else if idle && !canEnhance && !capture.running {
                statusLabel.stringValue = file
                    ? EnhancementText.t("Turn on frame generation or upscaling.", "请开启补帧或超分。")
                    : EnhancementText.t("Turn on frame generation, upscaling or picture effects.", "请开启补帧、超分或画面效果。")
            } else if idle && !selected && !capture.running {
                if file {
                    statusLabel.stringValue = EnhancementText.t("Choose a video to start", "等待选择视频")
                } else if profile.sourceKind == "display" {
                    statusLabel.stringValue = EnhancementText.t("Choose a display to start.", "先选择要增强的显示器。")
                } else {
                    if !allowed { statusLabel.stringValue = EnhancementText.t("Access needed", "等待录屏授权") }
                    else if let key = quickWindowKey {
                        statusLabel.stringValue = EnhancementText.t("Press \(key) in the video window", "在视频窗口按 \(key) 补帧")
                    } else { statusLabel.stringValue = EnhancementText.t("Choose a window", "等待选择窗口") }
                }
            } else if idle && file && fileApplyError.isEmpty && fileOutputPlayer == nil {
                let player = selectedFilePlayer()
                let playback = player?.workbenchPlaybackEnded == true ? EnhancementText.t("Playback finished", "播放结束")
                    : (player?.workbenchIsPlaying == true ? EnhancementText.t("Playing · Original", "播放中 · 原画")
                        : EnhancementText.t("Paused · Original", "已暂停 · 原画"))
                statusLabel.stringValue = start.isEnabled ? playback : start.toolTip ?? ""
            } else if running && hasPendingFormChanges && !pending && !waiting {
                statusLabel.stringValue = EnhancementText.t("Changes not applied yet", "设置已更改，尚未应用")
            } else if !file && running && !pending && !waiting && !capture.paused && liveApplyFailure.isEmpty
                        && processor.resolvedPlan.committed && (processor.resolvedPlan.unavailableReason ?? "").isEmpty {
                let plan = processor.resolvedPlan
                // Changing sources clears the processed sequence before the previous plan is retired.
                let current = selected && LiveFPSOverlay.fresh(stats: lastStats, now: ProcessInfo.processInfo.systemUptime,
                    receipt: lastStatsReceipt, generation: capture.currentGeneration, config: plan.configVersion,
                    running: capture.running, paused: capture.paused) && (lastStats["pumpedInputSequence"] as? UInt64 ?? 0) > 0
                let automatic = plan.interpolationActive && applied.usesAutomaticVideoCadence
                let detecting = automatic && (!current || (!LiveFPSOverlay.usingCaptureTiming(lastStats) &&
                    WorkbenchRate.liveInput(lastStats, automatic: true) == nil))
                let native = current && (lastStats["nativeBudgetActive"] as? Bool == true
                    || lastStats["rateEffectiveMultiplier"] as? Int == 1)
                if awaitingView {
                    statusLabel.stringValue = profile.sourceKind == "window"
                        ? EnhancementText.t("On. Switch to \(selectedAppName) to see it", "已开启，切到 \(selectedAppName) 看效果")
                        : EnhancementText.t("On. Switch to your video to see it", "已开启，切到要看的画面看效果")
                } else if current && lastStats["gameScalePaused"] as? Bool == true {
                    statusLabel.stringValue = EnhancementText.gameOriginalSize
                } else if plan.sourceDetailPreserved {
                    statusLabel.stringValue = EnhancementText.originalSizeStatus(
                        interpolating: plan.interpolationActive && !native, detecting: detecting, note: plan.scaleNote)
                } else if current && plan.scaleActive && plan.scaleEngineID == ScalerSelection.metalFX && applied.canUseSpatialFallback {
                    let scaler = EnhancementText.t("MetalFX spatial upscaling", "MetalFX 空间缩放")
                    let frames = detecting ? EnhancementText.t("Detecting frame rate", "正在识别帧率")
                        : plan.interpolationActive && !native ? EnhancementText.t("Frame generation", "正在补帧") : ""
                    statusLabel.stringValue = [frames, scaler].filter { !$0.isEmpty }.joined(separator: " · ")
                } else if current && detecting {
                    statusLabel.stringValue = EnhancementText.t("Detecting frame rate…", "正在识别帧率…")
                } else if current && plan.interpolationActive && !native,
                          lastStats["favorsLatency"] as? Bool == true,
                          let requested = lastStats["rateRequestedMultiplier"] as? Int, (3...4).contains(requested),
                          lastStats["rateEffectiveMultiplier"] as? Int == 2 {
                    statusLabel.stringValue = EnhancementText.t("Using 2× for now. Will retry \(requested)×.", "暂用 2× 补帧，稳定后重试 \(requested)×。")
                } else if current && plan.interpolationActive && !native && applied.usesGamePrediction {
                    if lastStats["predictionEnabled"] as? Bool != true {
                        statusLabel.stringValue = EnhancementText.runtime("游戏预测已停止，已恢复普通游戏补帧")
                    } else if lastStats["gameMixedRelief"] as? Bool == true {
                        statusLabel.stringValue = EnhancementText.t("High load · Adding fewer frames", "负载较高，暂时减少插帧")
                    } else {
                        let predicted = lastStats["recentPredictedPresented"] as? Int ?? 0
                        let interpolated = lastStats["recentInterpolatedPresented"] as? Int ?? 0
                        statusLabel.stringValue = predicted + interpolated > 0
                            ? String(format: EnhancementText.t("Last 2s · %ld predicted · %ld interpolated",
                                                               "近 2 秒上屏 · 预测 %ld 帧 · 插值 %ld 帧"), predicted, interpolated)
                            : EnhancementText.t("Waiting for predictable motion", "正在等待可预测的运动")
                    }
                } else if current && plan.interpolationActive && !native {
                    statusLabel.stringValue = plan.scaleActive
                        ? ScalerSelection.status(EnhancementText.t("Generating frames and upscaling", "正在补帧和超分"),
                                                 running: plan.scaleEngineID, chosen: applied.selectedScaler)
                        : EnhancementText.t("Frame generation on", "正在补帧")
                } else if current && plan.scaleActive {
                    statusLabel.stringValue = ScalerSelection.status(EnhancementText.t("Upscaling", "正在超分"),
                                                                     running: plan.scaleEngineID, chosen: applied.selectedScaler)
                } else if native && plan.interpolationActive {
                    statusLabel.stringValue = EnhancementText.t("Native frame rate", "原帧率播放")
                } else if current && applied.hasLiveLook {
                    statusLabel.stringValue = EnhancementText.t("Picture effects on", "画面效果已开启")
                }
            }
        }
        let suspended = file && running && selectedFilePlayer()?.workbenchIsPlaying == false
        let activeSymbol = suspended ? "pause.circle.fill" : "play.circle.fill"
        let symbol = warning ? "exclamationmark.triangle.fill" :
            (waiting ? "timer" : (pending ? "hourglass" : (running ? activeSymbol : "info.circle")))
        if statusIcon.identifier?.rawValue != symbol {
            statusIcon.identifier = NSUserInterfaceItemIdentifier(symbol)
            statusIcon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        }
        statusIcon.contentTintColor = warning ? statusLabel.textColor : (waiting || (running && hasPendingFormChanges)
            ? .systemOrange : (running && !suspended ? .systemGreen : .secondaryLabelColor))
    }

    private var isEnhancing: Bool {
        if profile.sourceKind == "file" {
            guard let player = selectedFilePlayer() else { return false }
            return player.workbenchMotionPlusRequested || player.workbenchFileLanczosActive || player.workbenchSourceDetailPreserved
        }
        let plan = processor.resolvedPlan
        return capture.running && (plan.interpolationActive || plan.scaleActive ||
            (plan.committed && (plan.sourceDetailPreserved || applied.hasLiveLook)) || (applied.sourceKind == "window" && applied.windowOutputMode != "follow"))
    }

    private func refreshActions() {
        let enhancing = isEnhancing
        let pendingStart = profile.sourceKind != "file" && pendingApply != nil && !enhancing
        startButton?.isHidden = enhancing && !hasPendingFormChanges && !countdown.active
            && !delayedWindowSelection && !startImmediatelyAfterPreparation
        let delayedBusy = delayedWindowSelection || startImmediatelyAfterPreparation
        delayedStartButton?.isHidden = profile.sourceKind != "window"
        delayedStartButton?.isEnabled = delayedBusy || (!countdown.active && !filePreparing && !pendingStart)
        delayedStartButton?.title = delayedBusy ? EnhancementText.t("Cancel", "取消") : EnhancementText.t("Delayed Enhancement", "延迟增强")
        delayedStartButton?.toolTip = delayedBusy ? nil
            : EnhancementText.t("Switch to the video window before the countdown ends.", "倒计时结束前，请切到视频窗口。")
        let canCancel = (countdown.active && !delayedBusy) || pendingStart
        let selected = hasSelectedSource
        let canStart = selected && !filePreparing && !delayedBusy && !pendingStart
        startButton?.isEnabled = canCancel || canStart
        startButton?.toolTip = canCancel || canStart ? nil : (delayedBusy
            ? EnhancementText.t("Cancel delayed enhancement first", "请先取消延迟增强")
            : EnhancementText.t("Choose a source first", "请先选择来源"))
        if profile.sourceKind == "window" && delayedBusy {
            startButton?.title = EnhancementText.t("Enhance Selected Window", "增强所选窗口")
        } else {
            let startTitle = profile.sourceKind == "window"
                ? EnhancementText.t("Enhance Selected Window", "增强所选窗口")
                : EnhancementText.t("Start Enhancement", "开始增强")
            if countdown.active {
                startButton?.title = sourceWindowPreparing ? EnhancementText.t("Cancel", "取消")
                    : String(format: EnhancementText.t("Cancel (%d)", "取消（%d）"), countdown.remaining)
            } else if pendingStart {
                startButton?.title = EnhancementText.t("Cancel", "取消")
            } else {
                startButton?.title = filePreparing ? EnhancementText.t("Preparing…", "准备中…")
                    : (enhancing ? EnhancementText.t("Apply Changes", "应用更改") : startTitle)
            }
        }
        // Source preview and a failed initial plan still own a live capture.
        let liveCaptureRunning = profile.sourceKind != "file" && capture.running
        stopButton?.isHidden = !enhancing && !filePreparing && !liveCaptureRunning && quickReturnName == nil
        let originalOnly = processor.resolvedPlan.committed && processor.resolvedPlan.sourceDetailPreserved && !applied.hasLiveLook &&
            !processor.resolvedPlan.interpolationActive && !(applied.sourceKind == "window" && applied.windowOutputMode != "follow")
        stopButton?.title = filePreparing && !enhancing
            ? EnhancementText.t("Cancel", "取消")
            : (liveCaptureRunning && (!enhancing || originalOnly)
                ? EnhancementText.t("Stop Capture", "停止采集")
                : EnhancementText.t("Stop Enhancement", "停止增强"))
        presentActions(selected: selected, running: enhancing)
        // Keep room for all three actions when a running source has pending edits.
#if !SP_APP_STORE
        let feedbackVisible = qualityReportButton?.isHidden == false
#else
        let feedbackVisible = false
#endif
        let stacked = feedbackVisible || (stopButton?.isHidden == false && startButton?.isHidden == false)
            || statusLabel.textColor == .systemOrange || statusLabel.textColor == .systemRed
            || (profile.sourceKind == "window" && !EnhancementText.chinese)
        let orientation: NSUserInterfaceLayoutOrientation = stacked ? .vertical : .horizontal
        if footerStack.orientation != orientation {
            footerStack.orientation = orientation
            footerStack.alignment = stacked ? .trailing : .centerY
        }
    }

    /// Form controls share one trailing column; switches keep their native size.
    private func row(_ title: String, _ control: NSView, help: NSButton? = nil) -> NSView {
        let label = NSTextField(labelWithString: title)
        label.lineBreakMode = .byTruncatingTail
        label.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        label.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(751), for: .horizontal)
        formLabels.append((label, control))
        help?.setContentHuggingPriority(.required, for: .horizontal)
        let spacer = NSView()
        spacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        control.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        if !(control is NSSwitch) {
            let width = control.widthAnchor.constraint(equalToConstant: WorkbenchStyle.controlWidth)
            width.priority = .defaultHigh
            width.isActive = true
        }
        // Long names truncate inside their pop-up buttons before the row label does.
        for popup in ([control] + control.subviews).compactMap({ $0 as? NSPopUpButton }) where !popup.pullsDown {
            popup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        var views: [NSView] = [label]
        if let help { views.append(help) }
        views += [spacer, control]
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.distribution = .fill
        stack.spacing = 8
        if help != nil { stack.setCustomSpacing(4, after: label) }
        return FormRow(stack)
    }

    private func pair(_ a: NSTextField, _ b: NSTextField, joinedBy symbol: String) -> NSView {
        let join = NSTextField(labelWithString: symbol)
        join.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [a, join, b])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        join.setContentHuggingPriority(.required, for: .horizontal)
        a.widthAnchor.constraint(equalTo: b.widthAnchor).isActive = true
        return stack
    }

    private func localizeLiveInterpolation() {
        predictionSlider.setAccessibilityLabel(EnhancementText.t("Prediction target", "目标预测占比"))
        predictionSlider.toolTip = EnhancementText.t("Only the first added frame after each original can be predicted. Lower the target if fast turns distort the picture.",
                                                     "预测占比只针对每组第一张新增帧。快速转向时画面变形，可以降低占比。")
        mouseWarpSwitch.setAccessibilityLabel(EnhancementText.t("Mouse turn assist", "鼠标转向补偿"))
        mouseLatencySwitch.setAccessibilityLabel(EnhancementText.t("Measure click delay", "测量点击至画面延迟"))
        contentPopup.setAccessibilityLabel(EnhancementText.t("Content", "内容"))
        contentPopup.removeAllItems()
        for content in LiveContent.allCases {
            contentPopup.addItem(withTitle: content.title)
            contentPopup.lastItem?.representedObject = content.rawValue
        }
        contentPopup.toolTip = EnhancementText.t(
            "Video detects the frame rate and buffers for even motion. Game shows each picture as early as this Mac can. If video lags behind its audio, choose Other.",
            "「视频」会识别帧率，用缓冲换平稳。「游戏」让每张画面尽早出现，操作更跟手。视频画面跟不上声音时，可以选「其他」。")
        lowLatencySizePopup.setAccessibilityLabel(EnhancementText.t("Interpolation detail", "补帧细节"))
        lowLatencySizePopup.removeAllItems()
        lowLatencySizePopup.addItems(withTitles: [
            EnhancementText.t("Automatic", "自动"),
            EnhancementText.t("720p limit", "720p 上限")
        ])
        lowLatencySizePopup.toolTip = EnhancementText.t(
            "Automatic preserves detail in added frames for Video and Other. Games may reduce detail to keep up. The 720p limit only affects how added frames are calculated.",
            "自动档在「视频」和「其他」模式下优先保留补帧细节，游戏可按负载降低细节。720p 上限只限制新增帧的计算尺寸。")
    }

    private func localizeScaleAndPriority() {
        // The engine library has room for the full names. The narrow menu keeps both Apple options legible.
        for (index, id) in ScalerSelection.ids.enumerated() {
            let item = scalePopup.item(at: index)
            let full = ScalerSelection.title(id)
            item?.toolTip = full
            switch id {
            case "apple.low-sr" where !EnhancementText.chinese: item?.title = "Apple real-time SR"
            case "apple.video-sr" where !EnhancementText.chinese: item?.title = "Apple video SR"
            default: item?.title = full
            }
        }
        for (index, id) in ["balanced", "quality", "smooth"].enumerated() {
            filePriorityPopup.item(at: index)?.title = EnhancementProfile.filePriorityTitle(id)
        }
        filePriorityPopup.setAccessibilityLabel(EnhancementText.t("Playback priority", "播放偏好"))
    }

    private func configurePopups() {
        enginePopup.addItems(withTitles: ["ODF-VFI", EnhancementText.t("Apple low latency", "Apple 低延迟"),
                                          EnhancementText.t("Apple frame-rate conversion", "Apple 帧率转换")])
        enginePopup.target = self
        enginePopup.action = #selector(engineChanged)
        qualityPopup.addItems(withTitles: ["fast", "balanced", "hq"])
        localizeLiveInterpolation()
        fpsPopup.addItems(withTitles: WorkbenchRate.presets.map(String.init) + [EnhancementText.t("Custom", "自定义")])
        fpsPopup.selectItem(withTitle: "60")
        scalePopup.autoenablesItems = false
        scalePopup.addItems(withTitles: ScalerSelection.ids)
        filePriorityPopup.addItems(withTitles: ["balanced", "quality", "smooth"])
        localizeScaleAndPriority()
        filePriorityPopup.target = self
        filePriorityPopup.action = #selector(filePriorityChanged)
        scaleQualityPopup.addItems(withTitles: [EnhancementText.t("Off", "不降噪"), EnhancementText.t("Low", "轻度"), EnhancementText.t("Medium", "中等"), EnhancementText.t("Strong", "强")])
        srInputPopup.autoenablesItems = false
        sizePopup.autoenablesItems = false
        srInputPopup.addItems(withTitles: [EnhancementText.t("Source size", "保持采集尺寸"), "480p (≤854×480)", "720p (≤1280×720)", "1080p (≤1920×1080)"])
        srInputPopup.addItem(withTitle: EnhancementText.t("Auto (adaptive)", "自动（按负载调整）"))
        sourceWindowPopup.addItems(withTitles: [EnhancementText.t("Keep current size", "保持当前尺寸"), "480p (854×480)", "720p (1280×720)", "1080p (1920×1080)"])
        sizePopup.addItems(withTitles: [
            EnhancementText.t("Source size", "与来源相同"),
            "1280×720", "1920×1080", "2560×1440", EnhancementText.t("Custom", "自定义"), EnhancementText.t("2× source size", "来源的 2×"),
        ])
        sizePopup.addItem(withTitle: EnhancementText.t("Efficient (480p input cap)", "轻量（输入上限 480p）"))
        sizePopup.item(at: 5)?.isEnabled = false
        multiplierControl.target = self
        multiplierControl.action = #selector(controlChanged)
        tierPopup.target = self
        tierPopup.action = #selector(tierChanged)
        appearanceControl.target = self
        appearanceControl.action = #selector(appearanceChanged)
        for control in [contentPopup, qualityPopup, lowLatencySizePopup, fpsPopup, scalePopup, scaleQualityPopup, srInputPopup, sourceWindowPopup, sizePopup, displayPopup] {
            control.target = self
            control.action = #selector(controlChanged)
        }
        fpsNum.stringValue = "60"
        fpsDen.stringValue = "1"
        widthField.stringValue = "1920"
        heightField.stringValue = "1080"
        for field in [fpsNum, fpsDen, widthField, heightField] {
            if field === widthField || field === heightField { field.delegate = self }
            else { field.formatter = NumberFormatter() }
            field.target = self
            field.action = #selector(controlChanged)
            field.translatesAutoresizingMaskIntoConstraints = false
            field.widthAnchor.constraint(greaterThanOrEqualToConstant: 72).isActive = true
            field.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        predictionSlider.isContinuous = true
        predictionSlider.target = self
        predictionSlider.action = #selector(predictionChanged)
        for control in [mouseWarpSwitch, mouseLatencySwitch] {
            control.controlSize = .small
            control.target = self
            control.action = #selector(mouseOptionChanged(_:))
        }
        interpolationSwitch.target = self
        interpolationSwitch.action = #selector(controlChanged)
        scaleSwitch.target = self
        scaleSwitch.action = #selector(controlChanged)
        fullscreenCheck.target = self
        fullscreenCheck.action = #selector(controlChanged)
        fullscreenCheck.setAccessibilityLabel(EnhancementText.t("Fullscreen", "全屏播放"))
        appearanceControl.setLabel(EnhancementText.t("System", "系统"), forSegment: 0)
        appearanceControl.setLabel(EnhancementText.t("Light", "浅色"), forSegment: 1)
        appearanceControl.setLabel(EnhancementText.t("Dark", "深色"), forSegment: 2)
    }

    private func wire() {
        exitShortcut.onExit = { [weak self] in
            guard let self, self.profile.sourceKind != "file", self.capture.running else { return }
            self.stop()
        }
        exitShortcut.onChange = { [weak self] in
            self?.gameShortcut.syncRegistration()
            self?.refreshWindowPresentation()
            self?.updateTargetPanels()
            if Self.windowShortcut.enabled { Self.windowShortcut.retryRegistration() }
            self?.refreshActions()
        }
        Self.windowShortcut.onChange = { [weak self] in
            self?.gameShortcut.syncRegistration()
            if Self.windowShortcut.enabled { Self.windowShortcut.retryRegistration() }
            self?.refreshActions()
        }
        gameShortcut.onExit = { [weak self] in self?.toggleGameControls() }
        processor.preview = nil
        processor.outputPreview = outputPreview
        processor.installPresentationHooks()
        if PixelDiagnosticsPolicy.enabled(CommandLine.arguments) { processor.enablePixelDiagnostics() }
        visibilityTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                if self?.quickWindow == nil { self?.checkApps(); self?.resumeQuickWindow() }
                if let self, RegionPicker.isShown, self.capture.target != self.regionTarget || self.capture.sourceContentBounds() == nil {
                    RegionPicker.cancel()
                }
                self?.outputPreview.refreshVisibilitySnapshot()
                self?.updateTargetPanels()
                self?.updateFPSOverlay()
                self?.reportOutcome()
#if !SP_APP_STORE
                if let self {
                    self.libraryPlayback.update(self.profile.sourceKind != "file" && self.capture.running &&
                                                !self.capture.paused && self.isEnhancing)
                }
#endif
                guard let self, self.profile.sourceKind == "file" else { return }
                let now = ProcessInfo.processInfo.systemUptime
                let updateStats = now - self.lastFileStatsUpdate >= 1
                let timelineVisible = self.page == 0 && self.window?.occlusionState.contains(.visible) == true
                guard updateStats || timelineVisible else { return }
                let player = self.selectedFilePlayer()
                if timelineVisible { self.scrubber.update(player: player) }
                guard updateStats else { return }
                self.lastFileStatsUpdate = now
                self.updateSRCapability()
                if player?.openMediaPath != self.displayedFilePath {
                    if let path = player?.openMediaPath, player === self.filePlayer {
                        let url = URL(fileURLWithPath: path)
                        self.fileURL = url
                        self.profile.sourceTitle = url.lastPathComponent
                        self.activeSourceTitle = url.lastPathComponent
                    }
                    self.cancelCountdown()
                    self.statusLabel.textColor = .labelColor
                    self.fileApplied = nil
                    self.fileApplyError = ""
                    self.statsLabel.stringValue = ""
                    self.budgetLabel.stringValue = ""
                    self.refreshSourceBar()
                }
                if let player {
                    self.updateFileMetadata(player)
                    self.updateFileCompare()
                    self.rematchFile(player)
                    let fps = player.workbenchPresentedFPS
                    let rate = fps.isFinite && fps > 0 && player.workbenchFPSVisible ? String(format: EnhancementText.t("Output %.1f FPS", "实际输出 %.1f FPS"), fps) : ""
                    let guided = player.workbenchFileMotionGuideActive
                    let coverage = player.workbenchMotionPlusActive && player.workbenchIsPlaying
                        ? FooterMetrics.fileCoverage(player.workbenchInterpolationCoverage, guided: guided,
                                                     reduced: player.workbenchReducedFPS, source: player.workbenchSourceFPS) : ""
                    let lag = player.workbenchFileLanczosActive && player.workbenchVideoDelayMs >= 0
                        ? String(format: EnhancementText.t("Video delay ≈ %.0f ms", "视频延后约 %.0f 毫秒"), player.workbenchVideoDelayMs) : ""
                    let size = player.workbenchFileLanczosSize
                    let preserved = player.workbenchSourceDetailPreserved
                    let sizeTitle = preserved ? EnhancementText.t("Original", "原片") : EnhancementText.t("Output", "输出")
                    let output = (player.workbenchFileLanczosActive || preserved) && size.0 > 0 && size.1 > 0
                        ? "\(sizeTitle) \(size.0)×\(size.1)" : ""
                    let processing = player.workbenchMotionPlusRequested
                        ? FooterMetrics.processing(player.workbenchFileInferenceSize, source: player.workbenchSourceSize) : ""
                    let font = self.statsLabel.font ?? .systemFont(ofSize: 11)
                    let stats = FooterMetrics.fileLines(output: output, processing: processing, rate: rate, coverage: coverage, lag: lag) {
                        ($0 as NSString).size(withAttributes: [.font: font]).width <= self.statsLabel.bounds.width - 4
                    }
                    if self.statsLabel.stringValue != stats.text { self.statsLabel.stringValue = stats.text }
                    let note = processing.isEmpty ? "" : EnhancementText.t(
                        "Only the intermediate frames are generated at a smaller size. Moving edges may look softer.",
                        "仅中间帧采用较小尺寸计算，运动边缘可能略柔和。")
                    let guideNote = guided && !coverage.isEmpty ? EnhancementText.t(
                        "Apple generates the midpoint. Metal uses it with the two original frames to estimate motion at other times.",
                        "Apple 生成正中间的一帧，Metal 结合它和前后两张原画，计算其他时刻的画面。") : ""
                    let detail = [stats.detail, note, guideNote].filter { !$0.isEmpty }.joined(separator: "\n")
                    self.statsLabel.toolTip = detail.isEmpty ? nil : detail
                    self.budgetLabel.stringValue = self.fpsSwitch.state == .on && player.workbenchFPSVisible
                        ? FooterMetrics.timing(player.workbenchFrameIntervals) : ""
                    self.budgetLabel.textColor = .secondaryLabelColor
                    let scaleState = "\(output) \(player.workbenchFileScalerID) \(player.workbenchScaleTooSlow) \(player.workbenchScalerRetrying)"
                    if player.workbenchReducedFPS != self.shownReducedFPS || scaleState != self.shownFileScale {
                        self.shownReducedFPS = player.workbenchReducedFPS
                        self.shownFileScale = scaleState
                        self.refreshPlanLabel()
                        self.updateRateSummary()
                    }
                    let warning = player.workbenchMotionPlusStatus
                    if !self.fileApplyError.isEmpty {
                        self.statusLabel.stringValue = self.fileApplyError
                        self.statusLabel.textColor = .systemOrange
                    } else if self.fileOutputPlayer != nil {
                        self.statusLabel.stringValue = EnhancementText.t("Applying display output…", "正在切换输出…")
                        self.statusLabel.textColor = .labelColor
                    } else if player.workbenchMotionPlusRequested && player.workbenchMotionPlusAwaitingScan {
                        if player.workbenchPlaybackEnded {
                            self.statusLabel.stringValue = EnhancementText.t("Playback finished", "播放结束")
                        } else if !player.workbenchIsPlaying {
                            self.statusLabel.stringValue = EnhancementText.t("Resume to check frame generation", "继续播放后确认能否补帧")
                        } else {
                            self.statusLabel.stringValue = EnhancementText.t("Original rate · Waiting for a keyframe", "暂用原帧率，等待关键帧")
                        }
                        self.statusLabel.textColor = .labelColor
                    } else if !self.countdown.active && !self.filePreparing &&
                        (player.workbenchMotionPlusActive || (!player.workbenchMotionPlusRequested && (player.workbenchFileLanczosActive || preserved))) {
                        if player.workbenchPlaybackEnded {
                            self.statusLabel.stringValue = EnhancementText.t("Playback finished", "播放结束")
                        } else if !player.workbenchIsPlaying {
                            self.statusLabel.stringValue = EnhancementText.t("Playback paused", "已暂停播放")
                        } else {
                            let adding = player.workbenchReducedFPS == 0 || player.workbenchReducedFPS > player.workbenchSourceFPS
                            let interpolating = player.workbenchMotionPlusActive && adding
                            self.statusLabel.stringValue = EnhancementText.movieStatus(
                                scaling: player.workbenchFileLanczosActive ? ScalerSelection.fileScaleStatus(
                                    interpolating: interpolating, running: player.workbenchFileScalerID,
                                    chosen: (self.fileApplied ?? self.profile).selectedScaler, source: player.workbenchSourceSize, output: size) : "",
                                interpolating: interpolating, originalSize: preserved, note: self.fileScaleNote, rate: self.fileRateNote)
                        }
                        self.statusLabel.textColor = .labelColor
                    } else if player.workbenchMotionPlusRequested && !warning.isEmpty {
                        self.statusLabel.stringValue = EnhancementText.runtime(warning)
                        self.statusLabel.textColor = player.workbenchMotionPlusActive ? .labelColor : .systemOrange
                    }
                    if self.fileApplyError.isEmpty && self.fileOutputPlayer == nil && !player.workbenchFileLanczosStatus.isEmpty {
                        self.statusLabel.stringValue = EnhancementText.runtime(player.workbenchFileLanczosStatus)
                        self.statusLabel.textColor = .systemRed
                    }
                    self.refreshActions()
                }
            }
        }
        processor.statsHandler = { [weak self] stats in self?.render(stats: stats) }
        processor.statusHandler = { [weak self] text, failed, requestID in
            guard let self, self.profile.sourceKind != "file" else { return }
            guard requestID == 0 ? self.liveApply.pending == nil : requestID == self.liveApply.serial else { return }
            let budget = LiveRuntimeStatus.budgetWarnings.contains(text)
            if budget && self.nativePassthroughIsCurrent() {
                self.clearObsoleteBudgetWarningIfNeeded()
                return
            }
            self.statusLabel.stringValue = EnhancementText.runtime(text)
            self.statusLabel.textColor = budget ? .systemOrange : (failed ? .systemRed : .labelColor)
            self.refreshActions()
        }
        processor.planHandler = { [weak self] state, engine, model, reason, requestID in
            guard let self else { return }
            let matched = self.liveApply.resolve(requestID, state: state)
            let event: [String: Any] = ["requestID": requestID, "ackState": state,
                "ackEngine": engine, "ackModel": model, "ackReason": reason, "ackMatched": matched]
            guard matched else { self.recordPlanEvent("ack", extra: event); return }
            if state == 2, let pending = self.pendingApply {
#if !SP_APP_STORE
                SPActivityPrivacy.shared?.resetPerformanceDraft()
#endif
                self.inputRouter?.stop(reason:"configuration_changed")
                if self.isInteractiveMode(pending.windowOutputMode) && self.viewerActive {
                    self.viewerActive = false; self.viewerReturnPID = nil
                    (self.outputWindow as? TargetPanel)?.viewerKeyboard = false
                    self.outputWindow?.orderOut(nil); self.viewerControlsPanel?.orderOut(nil)
                }
                self.applied = pending
                self.renderLiveLook(pending.liveLook)
                self.updateLiveLookHint()
                // The plan carries the view it was requested with.
                self.processor.setViewMode(self.liveViewMode)
                self.interactionArmed = self.isInteractiveMode(pending.windowOutputMode) && pending.sourceKind == "window"
                self.interactionObstructionWait.reset()
                self.interactionRequestGeneration = self.capture.currentGeneration
                self.interactionRequestConfig = self.processor.resolvedPlan.configVersion
                self.interactionFocusAcquired = false
                self.interactionFocusDeadline = ProcessInfo.processInfo.systemUptime + 5
                self.interactionFailure = ""
                self.interactionGeometryWaitAt = 0
                self.cadenceRefreshHz = -1
                self.syncRawCadenceEnvironment()
                self.viewerFollowOverride = false
                self.pendingApply = nil
                self.pendingSourceGeneration = nil
                self.liveApplyFailure = ""
                self.failure = nil
                if self.reportsPlan {
                    self.outcome = pending.interpolationEnabled ? LiveOutcome() : nil
                    self.awaitingView = true
                    self.reportsPlan = false
                } else if self.autoPrevious != nil { self.outcome = nil }
                if self.quickWindow == nil, !self.appRules.paused, let rule = self.appRules.rule(for: self.activeSourceBundle),
                   self.selectedAppIsMemorable, pending.hasEnhancement {
                    let updated = AppRule(bundle: rule.bundle, name: rule.name, profile: pending)
                    if rule != updated {
                        var rules = self.appRules
                        rules.set(updated)
                        self.setAppRules(rules)
                    }
                }
            } else if state == 0 {
#if !SP_APP_STORE
                if self.pendingSourceGeneration == self.capture.currentGeneration,
                   let pending = self.pendingApply, let source = ActivitySource(rawValue: pending.sourceKind),
                   source != .file {
                    SPActivityPrivacy.shared?.note(.init(source: source, code: .liveEnhancement,
                                                         cause: EnhancementFailure(reason).cause))
                }
#endif
                let requested = Self.engineDisplayName(engine, model: model)
                let active = Self.engineDisplayName(self.processor.resolvedPlan.engineID ?? "", model: self.processor.resolvedPlan.modelID ?? "")
                let w = self.lastStats["sourceWidth"] as? Int ?? 0, h = self.lastStats["sourceHeight"] as? Int ?? 0
                let size = w > 0 && h > 0 ? " \(w)×\(h)" : ""
                let request = self.pendingApply ?? self.profile
                var advice = EnhancementFailure(reason).advice(
                    engineID: engine, source: request.sourceKind == "display" ? .display : .window,
                    interpolates: request.interpolationEnabled, scales: request.scaleEnabled)
                if self.quickWindow == nil, self.processor.resolvedPlan.committed {
                    advice = (advice.en + " · Still active \(active)", advice.zh + " · 继续生效 \(active)")
                }
                let message = self.explain(advice, detail: requested + size + " · " + EnhancementText.runtime(reason))
                if self.quickWindow != nil {
                    self.recordPlanEvent("ack", extra: event)
                    self.stopQuickWindow()
                    self.liveApplyFailure = message
                    self.statusLabel.stringValue = message
                    self.statusLabel.textColor = .systemRed
                    self.refreshPlanLabel()
                    self.showQuickNotice(message, duration: 6)
                    return
                }
                self.reportsPlan = false
                self.outcome = nil
                self.liveApplyFailure = message
                self.statusLabel.stringValue = self.liveApplyFailure
                self.statusLabel.textColor = .systemRed
                self.pendingApply = nil
                self.pendingSourceGeneration = nil
            }
            self.recordPlanEvent("ack", extra: event)
            self.refreshPlanLabel()
        }
        processor.outputSurfaceHandler = { [weak self] generation, config, token in
            guard let self, let panel = self.outputWindow else { return }
            let targetReady = self.capture.running && !self.capture.paused && self.capture.target != nil && self.targetFrontmost && panel.isVisible
            if token == self.outputWarmupToken && targetReady && generation == self.capture.currentGeneration &&
                config != self.processor.resolvedPlan.configVersion {
                self.outputWarmupToken &+= 1
                self.processor.awaitOutputSurface(withToken: self.outputWarmupToken, minimumCaptureHost: self.outputMinimumCaptureHost)
                return
            }
            guard TargetOverlayPolicy.canReveal(token: token, currentToken: self.outputWarmupToken,
                    generation: generation, currentGeneration: self.capture.currentGeneration,
                    config: config, currentConfig: self.processor.resolvedPlan.configVersion, targetReady: targetReady) else { return }
            self.recordPlanEvent("output_surface_ready", extra: ["generation": generation, "config": config, "token": token])
            if let session = self.quickWindow {
                guard self.capture.target == session.target else { self.stopQuickWindow(); return }
                guard self.targetWindowState(session.target).front else { self.leaveQuickWindow(); return }
                if !session.visible {
                    session.visible = true
                    let note = self.processor.resolvedPlan.scaleNote
                    self.showQuickNotice(session.resuming ? self.resumedNotice : EnhancementText.t("Window active", "已接入当前窗口")
                        + (note.isEmpty ? "" : " · " + EnhancementText.runtime(note))
                        + (self.quickWindowKey.map { EnhancementText.t(" · \($0) to stop", " · \($0) 停止") } ?? ""))
                }
            }
            panel.alphaValue = 1
            self.awaitingView = false
            self.recordPlanEvent("reveal_alpha_1")
            self.outputPreview.refreshVisibilitySnapshot()
            self.outputWarmupStartedAt = 0
            self.lastStatsReceipt = 0
            self.processor.resetFPSObservations()
        }
        capture.excludedWindowIDs = { [weak self] in self?.excludedIDs() ?? [] }
        capture.onGeneration = { [weak self, weak capture] generation in
            let revision = capture?.selectionRevision
            DispatchQueue.main.async {
                guard let self, revision == self.capture.selectionRevision, generation == self.capture.currentGeneration else { return }
                self.inputRouter?.stop(reason:"source_changed")
                self.interactionArmed = false
                if self.windowPresentationTarget != self.capture.target {
                    self.resetWindowPresentation("source_changed")
                }
                if self.countdown.active && !self.delayedWindowSelection && generation != self.countdownSourceGeneration { self.cancelCountdown() }
                if let pending = self.pendingSourceGeneration, generation != pending {
                    self.recordPlanEvent("source_supersedes_request")
                    self.liveApply.cancel(); self.pendingApply = nil; self.pendingSourceGeneration = nil
                }
                self.r7Health.reset()
                self.r7LastHealthAt = 0
                self.r7Visibility = ""
                self.targetWasOnscreen = false
                self.viewerActive = false
                self.viewerFollowOverride = false
                self.viewerReturnPID = nil
                self.viewerControlsPanel?.orderOut(nil)
                (self.outputWindow as? TargetPanel)?.viewerKeyboard = false
                self.outputWarmupToken &+= 1
                self.outputMinimumCaptureHost = 0
                self.outputWindow?.orderOut(nil)
                self.targetHUD?.orderOut(nil)
                self.targetCountdownHUD?.orderOut(nil)
                self.outputPreview.refreshVisibilitySnapshot()
                self.lastStats = [:]
                self.lastStatsReceipt = 0
                self.updateFPSOverlay()
                self.updateRateSummary()
                self.updateDetails()
                self.generation = generation
                self.syncRawCadenceEnvironment()
                self.processor.adoptSourceGeneration(generation)
                self.outputPreview.setGeneration(generation)
                guard self.profile.sourceKind != "file", self.capture.target != nil else { return }
                let active = self.processor.resolvedPlan.interpolationActive || self.processor.resolvedPlan.scaleActive ||
                    (self.processor.resolvedPlan.committed && (self.processor.resolvedPlan.sourceDetailPreserved || self.applied.hasLiveLook))
                self.statusLabel.stringValue = active
                    ? EnhancementText.t("Source changed; waiting for the new frame.", "已换源，等待新画面。")
                    : EnhancementText.t("Waiting for the new source frame.", "等待新来源画面。")
                self.statusLabel.textColor = .labelColor
                self.updateSourceChrome(hasSource: true)
            }
        }
        capture.onDiagnostic = { [weak self] text in
            DispatchQueue.main.async { self?.diagnosticLabel.stringValue = text }
        }
        capture.onSource = { [weak self, weak capture] kind, title, bundle in
            let revision = capture?.selectionRevision
            DispatchQueue.main.async {
                guard let self, self.capture.selectionRevision == revision, self.quickWindow?.restore == nil else { return }
                // Another source chosen by hand replaces the window the shortcut session would return to.
                if self.quickWindow == nil, self.autoPrevious == nil { self.quickReturn = nil }
                if bundle == AppWindow.iina && self.capture.target == nil { return }
                if self.profile.sourceKind == "file" { self.endPreviousSource() }
#if !SP_APP_STORE
                SPActivityPrivacy.shared?.resetPerformanceDraft()
#endif
                self.choosingWindow = false
                self.activeSourceKind = kind
                self.activeSourceBundle = bundle
                self.gameSourceChanging = false
                let sourceTypeChanged = self.profile.sourceKind != kind
                self.profile.sourceKind = kind
                if sourceTypeChanged { self.reloadDisplays() }
                self.profile.sourceTitle = self.autoPrevious == nil ? title : self.profile.configName
                self.profile.sourceBundleIdentifier = bundle
                self.sourceKindControl.selectedSegment = Self.sourceKinds.firstIndex(of: kind) ?? 0
                self.showSourceTitle(title)
                LiveEngineSelection.normalize(&self.profile)
                self.loadRateControls()
                self.reloadQualityItems()
                self.applyModeVisibility()
                self.showPage(0)
                self.refreshActions()
                self.persist()
            }
        }
#if !SP_APP_STORE
        capture.onStreamFailure = { display, code in
            guard let issue = ProductIssue.captureFailure(source: display ? .display : .window, streamCode: code) else { return }
            DispatchQueue.main.async { SPActivityPrivacy.shared?.note(issue) }
        }
#endif
        capture.onStatus = { [weak self, weak capture] text, failed in
            // A failed picker has a new selection revision but may never commit a generation.
            let revision = capture?.selectionRevision
            DispatchQueue.main.async {
                guard let self, self.capture.selectionRevision == revision, self.profile.sourceKind != "file" else { return }
                if failed { self.revokeGameInput() }
                var message = EnhancementText.runtime(text)
                if failed, text.hasPrefix("捕获没有开始：") {
                    message = self.explain(ScreenCapturePermission.shared.hasAccess
                        ? ("Couldn't capture the picture. Choose the window or display again.", "没能采集到画面，请重新选择窗口或显示器。")
                        : ("Screen Recording access is off. Allow it in System Settings, then try again.", "录屏权限没有打开，请在系统设置里允许后再试。"),
                        detail: message)
                }
                if let session = self.quickWindow, session.restore != nil {
                    // A fullscreen video's own window closes with it, and the video goes on where it was.
                    // While that window is still in front, something else ended the capture. Don't start it again.
                    if failed {
                        if session.id != session.home, !self.targetWindowState(session.target).front { self.leaveQuickWindow() }
                        else { self.stopQuickWindow(message) }
                    }
                    return
                }
                if failed { self.cancelCountdown(); self.outcome = nil }
                // A stream-start acknowledgement can arrive after engine preparation or a warning.
                let started = !failed && (text == "正在捕获" || text == "正在捕获（BGRA，将转换）")
                if !started || (self.capture.running && !self.capture.paused && !self.isEnhancing
                    && self.pendingApply == nil && !self.countdown.active && self.liveApplyFailure.isEmpty
                    && self.statusLabel.textColor != .systemRed && self.statusLabel.textColor != .systemOrange) {
                    self.statusLabel.stringValue = message
                    self.statusLabel.textColor = failed ? .systemRed : .labelColor
                }
                if !failed, self.capture.running { self.rememberRunningSource() }
                self.refreshActions()
            }
        }
        let sink = CaptureProcessorSink(processor)
        capture.onNote = { code in sink.processor.noteCaptureStatus(code) }
        capture.onGeometry = { geometry, generation in sink.processor.observeCaptureGeometry(geometry, generation: generation) }
        capture.onRawFrame = { ptsNum, ptsDen, host, width, height, generation in
            sink.processor.noteRawCapture(ptsNum: ptsNum, ptsDen: ptsDen, host: host,
                                          width: width, height: height, generation: generation)
        }
        capture.onPoolPressure = { generation in sink.processor.noteCapturePoolPressure(forGeneration: generation) }
        capture.onFrame = { buffer, ptsNum, ptsDen, captureHost, readyHost, generation in
            sink.processor.push(buffer, ptsNum: ptsNum, ptsDen: ptsDen, host: captureHost, readyHost: readyHost, generation: generation)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(motionChanged(_:)), name: .odfMotionPlusChanged, object: nil)
#if !SP_APP_STORE
        NotificationCenter.default.addObserver(self, selector: #selector(updateAvailabilityChanged), name: SPSoftwareUpdater.availabilityChanged, object: nil)
#endif
        NotificationCenter.default.addObserver(self, selector: #selector(displayParametersChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(foregroundApplicationChanged(_:)), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(applicationEnded(_:)), name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(pendingTextChanged(_:)), name: NSControl.textDidChangeNotification, object: nil)
        DistributedNotificationCenter.default.addObserver(self, selector: #selector(appearanceChanged), name: Notification.Name("AppleInterfaceThemeChangedNotification"), object: nil)
        reloadDisplays()
        reloadRecents()
    }

    @objc private func applicationEnded(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        appWatch.processEnded(app.processIdentifier)
        if quickReturn?.session.owner == app.processIdentifier { forgetQuickReturn() }
    }

    @objc private func foregroundApplicationChanged(_ note: Notification) {
        if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
            if let session = quickWindow, app.processIdentifier != session.owner {
                leaveQuickWindow()
                return
            }
            if let session = quickReturn?.session, app.processIdentifier == session.owner {
                quickReturnCheck = 0
                resumeQuickWindow()
            }
            if autoPrevious != nil, case let .window(_, owner) = capture.target, app.processIdentifier != owner {
                stopImmediately()
                return
            }
        }
        updateTargetPanels()
        updateFPSOverlay()
    }

    private func updateSRCapability() {
        if SPRifeExperiments.airBeta { applyModeVisibility(); return }
        for (index, id) in ScalerSelection.ids.enumerated() {
            let supported = ScalerSelection.supported(id, source: profile.sourceKind)
            scalePopup.item(at: index)?.isEnabled = supported
            scalePopup.item(at: index)?.isHidden = profile.sourceKind == "file" && !ScalerSelection.file.contains(id)
            if let button = srLibraryButtons[id] {
                button.isEnabled = supported
                button.title = supported ? EnhancementText.t("Use", "选用") : EnhancementText.t("Unavailable", "不可用")
            }
        }
        applyModeVisibility()
    }

    private func loadOutputSize() {
        sizePopup.item(at: 6)?.isHidden = profile.selectedScaler != "apple.low-sr"
        if profile.usesSpatialScaler {
            sizePopup.selectItem(at: 5)
        } else if profile.usesEfficientScaling {
            sizePopup.selectItem(at: 6)
        } else {
            selectOutputSize(profile.outputWidth, profile.outputHeight)
        }
    }

    private func selectOutputSize(_ w: Int, _ h: Int) {
        switch (w,h) {
        case (0,0): sizePopup.selectItem(at: 5)
        case (1280,720): sizePopup.selectItem(at: 1)
        case (1920,1080): sizePopup.selectItem(at: 2)
        case (2560,1440): sizePopup.selectItem(at: 3)
        default: sizePopup.selectItem(at: 4); widthField.stringValue = "\(w)"; heightField.stringValue = "\(h)"
        }
    }

    private func nativePassthroughIsCurrent() -> Bool {
        LiveRuntimeStatus.nativePassthroughIsCurrent(stats: lastStats, now: ProcessInfo.processInfo.systemUptime,
            receipt: lastStatsReceipt, generation: capture.currentGeneration, config: processor.resolvedPlan.configVersion,
            running: capture.running, paused: capture.paused, committed: processor.resolvedPlan.committed,
            interpolation: processor.resolvedPlan.interpolationActive, pending: liveApply.pending != nil)
    }

    private func clearObsoleteBudgetWarningIfNeeded() {
        if LiveRuntimeStatus.budgetWarnings.contains(where: {
            LiveRuntimeStatus.shouldClearDisplayedWarning(statusLabel.stringValue, localizedWarning: EnhancementText.runtime($0),
                                                          nativeCurrent: nativePassthroughIsCurrent())
        }) {
            statusLabel.stringValue = EnhancementText.t("Enhancement running", "增强运行")
            statusLabel.textColor = .labelColor
        }
    }

    private func render(stats: [String: Any]) {
        guard profile.sourceKind != "file" else { return }
        if quickWindow?.restore == nil && capture.currentGeneration == lastQuickGeneration { return }
        if let incoming = stats["sourceGeneration"] as? UInt64, incoming != capture.currentGeneration { return }
#if !SP_APP_STORE
        // Preserve a newly detected rate even if the user stops immediately
        // after it appears, before the next periodic feedback sample.
        let detected = stats["detectedVideoFPS"] as? Int ?? 0
        let lockedNow = detected > 0 && detected != (lastStats["detectedVideoFPS"] as? Int ?? 0)
#endif
        lastStats = stats
        lastStatsReceipt = ProcessInfo.processInfo.systemUptime
        liveHealth.observe(stats, now: lastStatsReceipt)
#if !SP_APP_STORE
        // Sample the existing, main-queue summary. Never ask the processor to produce a second snapshot.
        if lockedNow || lastStatsReceipt - lastQualityObservation >= 2, let privacy = SPActivityPrivacy.shared,
           capture.running, let source = ActivitySource(rawValue: applied.sourceKind), source != .file {
            lastQualityObservation = lastStatsReceipt
            let plan = processor.resolvedPlan
            let fresh = LiveFPSOverlay.fresh(stats: stats, now: lastStatsReceipt, receipt: lastStatsReceipt,
                generation: capture.currentGeneration, config: plan.configVersion, running: true, paused: capture.paused)
            privacy.observePerformance(stats, now: lastStatsReceipt, visible: fpsOutputObservable && fresh,
                active: plan.committed && applied.interpolationEnabled &&
                    (stats["configVersion"] as? UInt64) == plan.configVersion,
                source: source, scaleActive: plan.scaleActive && stats["gameScalePaused"] as? Bool != true)
        }
#endif
#if ODF_AIR_BETA_DIAGNOSTIC
        betaRecorder?.observeReadyStats(stats)
#endif
        clearObsoleteBudgetWarningIfNeeded()
        updateSRCapability()
        updateFPSOverlay()
        refreshPlanLabel()
    }

    private func updateStatsText(_ stats: [String: Any]) {
        updateAirBetaStatus(stats)
        let healthNow = ProcessInfo.processInfo.systemUptime
        if healthNow - r7LastHealthAt >= 1 {
            r7LastHealthAt = healthNow
            observeR7Health()
        }
        if let width = stats["sourceWidth"] as? Int, let height = stats["sourceHeight"] as? Int, width > 0 {
            let fps = stats["callbackFPS"] as? Double ?? 0
            let label = EnhancementText.t("Capture", "采集回调")
            sourceMetaLabel.stringValue = fps > 1 && (r7Diagnostics || p0ControlsEnabled) ? "\(width)×\(height) · \(label) \(String(format: "%.0f", fps)) fps" : "\(width)×\(height)"
            sourceMetaLabel.isHidden = !hasSelectedSource
        }
        if SPRifeExperiments.airBeta { return }
        let plan = processor.resolvedPlan
        guard LiveFPSOverlay.fresh(stats: stats, now: healthNow, receipt: lastStatsReceipt,
                  generation: capture.currentGeneration, config: plan.configVersion,
                  running: capture.running, paused: capture.paused),
              stats["pumpedInputSequence"] as? UInt64 != 0 else {
            // A paused source may send no more snapshots to refresh the controls.
            if !statsLabel.stringValue.isEmpty { updateRateSummary() }
            statsLabel.stringValue = ""
            budgetLabel.stringValue = ""
            return
        }
        let presented = (stats["epochPhysicalSynthetic"] as? Int) ?? 0
        let scheduled = LiveCoverage.modelScheduled(total: (stats["epochScheduled"] as? Int) ?? 0,
                                                     held: (stats["epochStaticHoldPhases"] as? Int) ?? 0)
        let limited = processor.resolvedPlan.presentationLimited
        let budgetSkipped = (stats["nativeBudgetSkippedPhases"] as? Int) ?? 0
        let attempted = max(0, scheduled - budgetSkipped)
        // A missing presentation clock alone is not evidence of a low output rate.
        let untimed = (stats["outputPresentationUntimed"] as? Bool) == true
        let short = !untimed && fpsOutputObservable && liveHealth.missed >= 0.05
        let lowest = stats["favorsLatency"] as? Bool == true && stats["rateRequestedMultiplier"] as? Int == 2
        let hint = limited
            ? EnhancementText.t(" Requested rate exceeds the display refresh rate.", " 请求帧率超过显示器刷新率。")
            : short && lowest ? EnhancementText.t(" Output is below the requested rate. Use Select Area to enhance only a part.", " 实际输出低于请求。可用「框选区域」只增强一部分。")
            : (short ? EnhancementText.t(" Output is below the requested rate. Reduce the multiplier, or use Select Area to enhance only a part.", " 实际输出低于请求。可降低倍率，或用「框选区域」只增强一部分。") : "")
        let output = FPSPresentation.rate(stats["overlayPresentedFPS"] as? Double, observing: fpsOutputObservable,
                                          now: ProcessInfo.processInfo.systemUptime, receipt: lastStatsReceipt)
        let rate = FooterMetrics.output(output, untimed: untimed)
        let targetText = LiveFPSOverlay.target(stats, active: plan.committed && plan.interpolationActive,
            automatic: applied.usesAutomaticVideoCadence, chinese: EnhancementText.chinese, compact: true)
        let coverage = attempted > 0 ? "\(EnhancementText.t("Synthesized", "合成")) \(presented)/\(attempted)" : ""
        let budget = budgetSkipped > 0 ? "\(EnhancementText.t("Display budget skipped", "显示上限跳过")) \(budgetSkipped)" : ""
        let generatedFPS = stats["r9GeneratedFPS"] as? Double ?? -1
        let onTimeFPS = stats["r9OnTimeSyntheticFPS"] as? Double ?? -1
        let generationRates = processor.resolvedPlan.interpolationActive && generatedFPS >= 0 && onTimeFPS >= 0
            ? String(format: EnhancementText.t("Generated %.1f/s · on-time %.1f/s", "生成 %.1f/秒 · 按期合成 %.1f/秒"), generatedFPS, onTimeFPS) : ""
        let requiredBudget = stats["r9RequiredBudgetMs"] as? Double ?? 0
        let allowedBudget = stats["r9AllowedBudgetMs"] as? Double ?? 0
        let budgetLimited = (stats["r9BudgetLimited"] as? Bool) == true
            ? String(format: EnhancementText.t("FRC budget limited (needs %.0f ms, allows %.0f ms)", "插帧预算不足（需要 %.0f ms，可用 %.0f ms）"), requiredBudget, allowedBudget) : ""
        let outputStalled = r7Health.stallSeconds >= 3
            ? EnhancementText.t("Capture continues; output has not presented", "采集持续，输出尚未呈现") : ""
        let modelOverdue = (stats["r7OldestJobAgeMs"] as? Double ?? -1) > 1000
            ? EnhancementText.t("Enhancement job delayed", "增强任务超时") : ""
        let holds = ((stats["epochStaticHoldPhases"] as? Int) ?? 0) > 0
            ? EnhancementText.t("Identical frames held", "静止画面保持原图") : ""
        // Coverage counts, scheduler rates and the size chain are for diagnosis;
        // everyday use sees the output rate, the target and actionable warnings.
        let diagnostics = r7Diagnostics || p0ControlsEnabled
        let timing = fpsSwitch.state == .on && output != nil ? FooterMetrics.timing(stats) : ""
        let lines = FooterMetrics.lines(target: targetText, output: rate, generation: diagnostics ? generationRates : "",
            budget: budgetLimited, stalled: outputStalled, overdue: modelOverdue,
            supplemental: diagnostics ? [coverage, budget, holds, sizeChainLabel.stringValue, hint.trimmingCharacters(in: .whitespaces)]
                : [hint.trimmingCharacters(in: .whitespaces)])
        statsLabel.toolTip = nil
        statsLabel.stringValue = capture.running ? lines.primary : ""
        budgetLabel.stringValue = capture.running ? (lines.secondary.isEmpty ? timing : lines.secondary) : ""
        budgetLabel.textColor = budgetLimited.isEmpty ? .secondaryLabelColor : .systemOrange
    }

    private func updateAirBetaStatus(_ stats: [String: Any]) {
        guard SPRifeExperiments.airBeta else { return }
        guard capture.running else {
            airBetaStatusLabel.stringValue = EnhancementText.t("Choose a window to see runtime details.", "选择窗口后显示运行状态。")
            airBetaReasonLabel.stringValue = ""
            statsLabel.stringValue = ""
            budgetLabel.stringValue = ""
            return
        }
        guard LiveFPSOverlay.fresh(stats: stats, now: ProcessInfo.processInfo.systemUptime, receipt: lastStatsReceipt,
                generation: capture.currentGeneration, config: processor.resolvedPlan.configVersion,
                running: capture.running, paused: capture.paused),
              let runtime = stats["airBeta"] as? [String: Any] else {
            airBetaStatusLabel.stringValue = EnhancementText.t("Waiting for runtime details…", "正在等待运行数据…")
            airBetaReasonLabel.stringValue = ""
            statsLabel.stringValue = EnhancementText.t("Output — FPS", "输出 — FPS")
            budgetLabel.stringValue = ""
            return
        }
        func pixels(_ key: String) -> String {
            guard let value = runtime[key] as? [Int], value.count == 2, value[0] > 0, value[1] > 0 else { return "—" }
            return "\(value[0])×\(value[1])"
        }
        let keeper = runtime["keeper"] as? String ?? ""
        let keeperText: String
        switch keeper {
        case "active": keeperText = EnhancementText.t("Active", "运行中")
        case "stopping": keeperText = EnhancementText.t("Stopping", "停止中")
        case "inactive": keeperText = EnhancementText.t("Inactive", "未运行")
        case "failed": keeperText = EnhancementText.t("Failed", "失败")
        case "preparing": keeperText = EnhancementText.t("Preparing", "准备中")
        default: keeperText = "—"
        }
        let factor = runtime["effectiveFactor"] as? Int
        let factorText = factor.map { "\($0)×" } ?? "—"
        let fps = FPSPresentation.rate(runtime["fps"] as? Double ?? stats["overlayPresentedFPS"] as? Double,
            observing: fpsOutputObservable, now: ProcessInfo.processInfo.systemUptime, receipt: lastStatsReceipt)
        let fpsText = fps.map { String(format: "%.1f FPS", $0) } ?? "— FPS"
        statsLabel.stringValue = EnhancementText.t("Output", "输出") + " " + fpsText
        budgetLabel.stringValue = ""
        airBetaStatusLabel.stringValue = [
            EnhancementText.t("Capture", "采集") + "  " + pixels("capturePixels"),
            EnhancementText.t("Processing", "处理") + "  " + pixels("processingPixels"),
            EnhancementText.t("Format", "格式") + "  " + (runtime["format"] as? String ?? "—"),
            EnhancementText.t("GPU keep-alive", "算力维持") + "  " + keeperText,
            EnhancementText.t("Active factor", "当前倍率") + "  " + factorText,
            EnhancementText.t("Output", "输出") + "  " + fpsText,
        ].joined(separator: "\n")
        airBetaReasonLabel.stringValue = runtime["reason"] as? String ?? ""
        airBetaReasonLabel.textColor = factor == 1 ? .systemOrange : .secondaryLabelColor
    }

    @objc private func captureCapChanged() {
        cancelCountdown()
        let previous = profile.captureLimit
        readControls()
        capture.captureCapFPS = profile.effectiveCaptureLimit
        syncRawCadenceEnvironment()
        persist()
        if capture.running && previous != profile.captureLimit {
            if capture.restart() { applied.captureLimit = profile.captureLimit }
        }
        refreshPlanLabel()
    }

    private func startLiveLogIfNeeded() {
        guard liveLogTimer == nil, let path = Self.liveLogPath else { return }
        let url = URL(fileURLWithPath: path)
#if ODF_AIR_BETA_DIAGNOSTIC
        if Self.betaSessionRecordingEnabled {
            if betaLiveLogWriter == nil { betaLiveLogWriter = SPAirBetaLiveLogWriter(url: url) }
            if betaRecorder == nil {
                let directory = url.deletingLastPathComponent().appendingPathComponent(url.deletingPathExtension().lastPathComponent + "-sessions", isDirectory: true)
                betaRecorder = SPAirBetaSessionRecorder(processor: processor, source: capture, preview: outputPreview, directory: directory)
            }
        } else {
            prepareLiveLogFile(url)
        }
#else
        prepareLiveLogFile(url)
#endif
        liveLogTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.writeLiveLog(to: path) }
        }
    }

    private func prepareLiveLogFile(_ url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
    }

#if ODF_AIR_BETA_DIAGNOSTIC
    private func betaAllowsSessionChange() -> Bool {
        if Self.betaSessionRecordingEnabled {
            if betaFinishInProgress || betaRecorder?.isFinishing == true {
                statusLabel.stringValue = EnhancementText.t("Saving session logs…", "正在保存会话日志…")
                return false
            }
            if let recorder = betaRecorder, !recorder.canArm && !recorder.isActive {
                statusLabel.stringValue = EnhancementText.t("Log export is incomplete. Reopen AirBeta to continue.", "日志导出未完成，请重新打开 AirBeta 后继续。")
                return false
            }
        }
        return true
    }

    private func armBetaSessionIfNeeded() {
        guard Self.betaSessionRecordingEnabled, !betaFinishInProgress,
              case let .window(id, owner) = capture.target else { return }
        startLiveLogIfNeeded()
        guard let recorder = betaRecorder, recorder.canArm || recorder.isActive else { return }
        betaSessionFinished = false
        betaLogWritesPaused = false
        recorder.arm(windowID: id, ownerPID: owner, generation: capture.currentGeneration)
        recorder.observeReadyStats(lastStats)
    }

    func finishBetaSession(reason: String, completion: @escaping () -> Void) {
        guard Self.betaSessionRecordingEnabled else { completion(); return }
        cancelCountdown()
        if betaSessionFinished {
            if capture.running { stopImmediately() }
            completion()
            return
        }
        betaFinishCompletions.append(completion)
        guard !betaFinishInProgress else { return }
        betaFinishInProgress = true
        let token = UUID()
        betaFinishToken = token
        betaFinishPhase = "export"
        let deadline = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.completeBetaFinish(token: token, incompleteReason: "session_finish_38s_timeout_\(self.betaFinishPhase)")
        }
        betaFinishDeadline = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + 38, execute: deadline)
        betaLogWritesPaused = true
        liveLogTimer?.invalidate(); liveLogTimer = nil
        guard let recorder = betaRecorder else {
            stopImmediately()
            completeBetaFinish(token: token)
            return
        }
        recorder.finish(reason: reason) { [weak self] report in
            guard let self, self.betaFinishToken == token else { return }
            self.stopImmediately(stopPipeline: false)
            if let path = Self.liveLogPath {
                self.writeLiveLog(to: path, event: "beta_session_export_finished", extra: ["betaSessionExport": report], force: true)
            }
            guard let writer = self.betaLiveLogWriter else {
                self.betaFinishPhase = "final_marker"
                recorder.recordFinalLiveLogReceipt(["complete": false, "firstError": "live_log_writer_missing"]) { [weak self] in self?.completeBetaFinish(token: token) }
                return
            }
            self.betaFinishPhase = "live_log_flush"
            writer.flush { [weak self] receipt in
                DispatchQueue.main.async {
                    guard let self, self.betaFinishToken == token else { return }
                    self.betaFinishPhase = "final_marker"
                    recorder.recordFinalLiveLogReceipt(receipt.jsonObject) { [weak self] in self?.completeBetaFinish(token: token) }
                }
            }
        }
        outputWindow?.orderOut(nil)
        targetHUD?.orderOut(nil)
        targetCountdownHUD?.orderOut(nil)
        statusLabel.stringValue = EnhancementText.t("Saving session logs…", "正在保存会话日志…")
    }

    func forceBetaTerminationIncomplete() {
        betaLogWritesPaused = true
        liveLogTimer?.invalidate(); liveLogTimer = nil
        if let token = betaFinishToken {
            completeBetaFinish(token: token, incompleteReason: "application_termination_60s_timeout")
        } else {
            betaRecorder?.forceIncomplete(reason: "application_termination_60s_timeout")
        }
    }

    private func completeBetaFinish(token: UUID, incompleteReason: String? = nil) {
        guard betaFinishInProgress, betaFinishToken == token else { return }
        betaFinishToken = nil
        betaFinishDeadline?.cancel(); betaFinishDeadline = nil
        betaFinishInProgress = false
        betaSessionFinished = true
        let completions = betaFinishCompletions
        betaFinishCompletions.removeAll()
        if let incompleteReason {
            betaRecorder?.forceIncomplete(reason: incompleteReason)
            stopImmediately(stopPipeline: false)
            statusLabel.stringValue = EnhancementText.t("Log export is incomplete. Reopen AirBeta to continue.", "日志导出未完成，请重新打开 AirBeta 后继续。")
        }
        for completion in completions { completion() }
    }
#endif

    private func observeR7Health() {
        let captureStats = capture.diagnostics()
        let stats = processor.stats
        let accepted = (captureStats["accepted"] as? NSNumber)?.uint64Value ?? 0
        let presented = (stats["outputPresentedValidTime"] as? NSNumber)?.uint64Value ?? 0
        let visible = outputWindow?.isVisible == true && outputWindow?.alphaValue == 1 && targetFrontmost
        let state = "\(visible):\(targetDecisionReason):\(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0)"
        if state != r7Visibility {
            r7Visibility = state
            recordPlanEvent("visibility_changed")
        }
        let generation = capture.currentGeneration
        let config = processor.resolvedPlan.configVersion
        // Cached stats can briefly belong to a retired source or plan.
        guard (stats["sourceGeneration"] as? NSNumber)?.uint64Value == generation,
              (stats["configVersion"] as? NSNumber)?.uint64Value == config else {
            r7Health.reset()
            return
        }
        let evidence = stats["r7ContentChange"] as? [String: Any] ?? [:]
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let contentFresh = R7ContentChangeEvidence.isFresh(now: mach_absolute_time(),
            host: (evidence["host"] as? NSNumber)?.uint64Value ?? 0, numer: timebase.numer, denom: timebase.denom,
            generation: generation, config: config, epoch: (stats["measurementEpoch"] as? NSNumber)?.uint64Value ?? 0,
            evidenceGeneration: (evidence["generation"] as? NSNumber)?.uint64Value ?? 0,
            evidenceConfig: (evidence["configVersion"] as? NSNumber)?.uint64Value ?? 0,
            evidenceEpoch: (evidence["measurementEpoch"] as? NSNumber)?.uint64Value ?? 0,
            snapshotStale: (stats["snapshotStale"] as? Bool) == true)
        // Only a sustained, visible, GPU-completed run on an untimed display
        // provides this signal. The normal recovery path still detects a
        // frozen sequence, and physical timing counters remain untouched.
        let untimedSequence = (stats["visibleUntimedSequence"] as? NSNumber)?.uint64Value ?? 0
        let result = r7Health.observe(generation: generation, config: config,
            running: capture.running && !capture.paused, visible: visible,
            accepted: accepted, presented: presented, changingContent: contentFresh, untimedSequence: untimedSequence)
        if result.firstStall {
            recordPlanEvent("capture_advancing_present_stalled", extra: ["observationSeconds": r7Health.stallSeconds])
        }
        if result.rearm {
            // Re-arm only this presenter; preserve capture and in-flight work.
            outputWarmupToken &+= 1
            outputMinimumCaptureHost = Int64(mach_absolute_time())
            outputWindow?.orderOut(nil)
            outputPreview.refreshVisibilitySnapshot()
            recordPlanEvent("presenter_rearm")
            updateTargetPanels()
        }
    }

    private func recordPlanEvent(_ event: String, extra: [String: Any] = [:]) {
        guard let path = Self.liveLogPath else { return }
        writeLiveLog(to: path, event: event, extra: extra)
    }

    private func writeLiveLog(to path: String, event: String? = nil, extra: [String: Any] = [:], force: Bool = false) {
#if ODF_AIR_BETA_DIAGNOSTIC
        if Self.betaSessionRecordingEnabled && betaLogWritesPaused && !force { return }
#endif
        var line: [String: Any] = [
            "t": Date().timeIntervalSince1970,
            "monotonicSeconds": ProcessInfo.processInfo.systemUptime,
            "machAbsolute": mach_absolute_time(),
            "r8ProcessID": ProcessInfo.processInfo.processIdentifier,
            "r7Passthrough": r7Flag("--odf-r7-passthrough"),
            "r7Opaque": r7Flag("--odf-r7-opaque"),
            "r7Activate": r7Flag("--odf-r7-activate"),
            "r7FullscreenGeometry": r7Flag("--odf-r7-fullscreen-geometry"),
            "p0ControlsEnabled": p0ControlsEnabled,
            "p0RequestedCaptureCap": capture.captureCapFPS,
            "realWindowCapture": capture.running,
            "screenCaptureAccess": ScreenCapturePermission.shared.hasAccess,
            "capturePaused": capture.paused,
            "sourceKind": activeSourceKind.isEmpty ? profile.sourceKind : activeSourceKind,
            "sourceTitle": activeSourceTitle,
            "profileSourceTitle": profile.sourceTitle,
            "sourceBundle": activeSourceBundle,
            "capture": capture.diagnostics(),
            "processor": processor.stats,
            "sharedGeometry": outputPreview.sharedGeometrySnapshot(),
            "presentationLimited": processor.resolvedPlan.presentationLimited,
            "countdownActive": countdown.active,
            "countdownRemaining": countdown.remaining,
            "countdownToken": countdown.token,
            "delayedWindowSelection": delayedWindowSelection,
            "screenCountdownPanelCount": screenCountdownPanels.count,
            "screenCountdownClickThrough": screenCountdownPanels.allSatisfy(\.ignoresMouseEvents),
            "screenCountdownCanBecomeKey": screenCountdownPanels.contains(where: { $0.canBecomeKey }),
            "selectedConfigID": EnhancementProfileStore.resolvedID(profile),
            "showFPS": fpsSwitch.state == .on,
            "selectedEngine": profile.interpolationEngineID,
            "selectedModel": profile.modelID,
            "pendingEngine": pendingApply?.interpolationEngineID ?? "",
            "pendingModel": pendingApply?.modelID ?? "",
            "pendingRequestID": liveApply.pending ?? 0,
            "appliedEngine": applied.interpolationEngineID,
            "appliedModel": applied.modelID,
            "targetIgnoredWindows": targetDecision["targetIgnoredWindows"] ?? [],
            "targetOnscreen": targetOnscreen,
            "targetFrontmostMatch": targetDecisionReason == "matched",
            "outputTargetReady": targetFrontmost,
            "diagnosticOwnActivated": viewerActive && r7Flag("--odf-r7-activate"),
            "targetOverlayFrame": [targetFrame.origin.x, targetFrame.origin.y, targetFrame.width, targetFrame.height],
            "targetContentRectVerified": targetContentRectVerified,
            "outputPanelVisible": outputWindow?.isVisible ?? false,
            "outputPanelOnActiveSpace": outputWindow?.isOnActiveSpace ?? false,
            "hudPanelOnActiveSpace": targetHUD?.isOnActiveSpace ?? false,
            "outputPanelAlpha": outputWindow?.alphaValue ?? 0,
            "outputMinimumCaptureHost": outputMinimumCaptureHost,
            "outputPanelIsOpaque": outputWindow?.isOpaque ?? false,
            "outputLayerIsOpaque": outputPreview.layer?.isOpaque ?? false,
            "outputFollowsWindow": outputFollowsWindow,
            "outputFullscreenApplied": applied.sourceKind == "display" ? false : applied.outputFullscreen,
            "requestedWindowOutputMode": profile.windowOutputMode,
            "appliedWindowOutputMode": applied.windowOutputMode,
            "inputRoute": inputRouter?.diagnostics() ?? ["active": false, "reason": "not_started"],
            "inputListenPermission": isInteractiveMode(profile.windowOutputMode) ? LiveInputRouter.Permission.preflight().listen : false,
            "inputPostPermission": isInteractiveMode(profile.windowOutputMode) ? LiveInputRouter.Permission.preflight().post : false,
            "inputAccessibilityTrusted": isInteractiveMode(profile.windowOutputMode) ? LiveInputRouter.Permission.preflight().accessibility : false,
            "effectiveMode": (outputWindow?.isVisible != true) ? "hidden" :
                (r7Flag("--odf-r7-fullscreen-geometry") && activeSourceKind == "window" ? "diagnostic_fullscreen_input_blocked" :
                 (outputFollowsWindow ? "source_aligned_interactive" : (isInteractiveMode(applied.windowOutputMode) ?
                    (inputRouter?.ready == true ? "fullscreen_interaction_\(applied.windowOutputMode)" : "fullscreen_interaction_preparing") : "fullscreen_viewer_input_blocked"))),
            "effectiveViewMode": profile.viewMode,
            "outputPanelIsKey": outputWindow?.isKeyWindow ?? false,
            "frontProcessActualPID": NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0,
            "hudPanelVisible": targetHUD?.isVisible ?? false,
            "countdownPanelVisible": targetCountdownHUD?.isVisible ?? false,
            "outputPanelClickThrough": outputWindow?.ignoresMouseEvents ?? true,
            "hudPanelClickThrough": targetHUD?.ignoresMouseEvents ?? true,
            "countdownPanelClickThrough": targetCountdownHUD?.ignoresMouseEvents ?? true,
            "outputPanelCanBecomeKey": outputWindow?.canBecomeKey ?? false,
            "hudPanelCanBecomeKey": targetHUD?.canBecomeKey ?? false,
            "countdownPanelCanBecomeKey": targetCountdownHUD?.canBecomeKey ?? false,
            "outputPanelCanBecomeMain": outputWindow?.canBecomeMain ?? false,
            "hudPanelCanBecomeMain": targetHUD?.canBecomeMain ?? false,
            "countdownPanelCanBecomeMain": targetCountdownHUD?.canBecomeMain ?? false,
        ]
        if let event { line["event"] = event }
        line.merge(extra) { _, new in new }
        if profile.sourceKind == "file", let player = selectedFilePlayer() { line["fileScaler"] = player.workbenchFileScalerDiagnostics }
        if let rect = outputWindow?.frame { line["outputPanelFrame"] = [rect.minX, rect.minY, rect.width, rect.height] }
        if let rect = targetHUD?.frame { line["hudPanelFrame"] = [rect.minX, rect.minY, rect.width, rect.height] }
        if let rect = targetCountdownHUD?.frame { line["countdownPanelFrame"] = [rect.minX, rect.minY, rect.width, rect.height] }
        if let rect = capture.latestScreenRect() { line["captureScreenRect"] = [rect.origin.x, rect.origin.y, rect.width, rect.height] }
        switch capture.target {
        case let .window(id, owner): line["targetWindowID"] = id; line["targetOwnerPID"] = owner
        case let .display(id): line["targetDisplayID"] = id
        case nil: break
        }
        if r7Diagnostics {
            line["interactionGuardFirst"] = interactionGuardFirst ?? NSNull()
            line["interactionGuardLast"] = interactionGuardLast ?? NSNull()
        }
        line.merge(targetDecision) { _, new in new }
        line["targetMatchReason"] = targetDecisionReason
        line["outputHiddenReason"] = outputHiddenReason
        line["hudHiddenReason"] = hudHiddenReason
        line["note"] = "counts are capture callbacks and drawable presents; complete is not the output rate"
        guard JSONSerialization.isValidJSONObject(line),
              var data = try? JSONSerialization.data(withJSONObject: line) else { return }
        data.append(0x0A)
#if ODF_AIR_BETA_DIAGNOSTIC
        if Self.betaSessionRecordingEnabled { betaLiveLogWriter?.append(data); return }
#endif
        guard let handle = FileHandle(forWritingAtPath: path) else { return }
        defer { try? handle.close() }
        handle.seekToEndOfFile()
        try? handle.write(contentsOf: data)
    }

    @objc private func chooseWindow() {
#if ODF_AIR_BETA_DIAGNOSTIC
        guard betaAllowsSessionChange() else { return }
#endif
        cancelCountdown(); inputRouter?.stop(reason:"source_changed"); interactionArmed = false
        switchToLiveSource("window")
        choosingWindow = true
        showPage(0)
        refreshSourceBar()
        windowSelectionList?.refreshFromUser()
    }
    @objc private func chooseDisplay() {
#if ODF_AIR_BETA_DIAGNOSTIC
        guard betaAllowsSessionChange() else { return }
#endif
        cancelCountdown(); inputRouter?.stop(reason:"source_changed"); interactionArmed = false
        revokeGameInput()
        capture.presentPicker(windows: false)
    }

    @objc func chooseFile() {
#if ODF_AIR_BETA_DIAGNOSTIC
        guard betaAllowsSessionChange() else { return }
#endif
        cancelCountdown()
        inputRouter?.stop(reason:"source_changed"); interactionArmed = false
        let panel = NSOpenPanel()
        panel.allowedContentTypes = WorkbenchVideoDrop.videoTypes
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = !SPRifeExperiments.airBeta
        panel.begin { [weak self] response in
            guard response == .OK, !panel.urls.isEmpty, let self else { return }
#if ODF_AIR_BETA_DIAGNOSTIC
            guard self.betaAllowsSessionChange() else { return }
#endif
            self.openWorkbenchVideo(panel.urls)
        }
    }

    private func openWorkbenchVideo(_ urls: [URL]) {
        guard let url = urls.first, let delegate = NSApp.delegate as? AppDelegate else {
            urls.forEach(spReleaseSecurityScopedGrant)
            return
        }
        endPreviousSource()
        quickReturn = nil
        fileURL = url
        fileApplied = nil
        fileApplyError = ""
        profile.sourceKind = "file"
        profile.sourceTitle = url.lastPathComponent
        profile.sourceBundleIdentifier = ""
        activeSourceKind = "file"
        activeSourceBundle = ""
        activeSourceTitle = profile.sourceTitle
        statsLabel.stringValue = ""
        budgetLabel.stringValue = ""
        statusLabel.stringValue = ""
        statusLabel.textColor = .labelColor
        let player = delegate.openPlayerFileFromWorkbench(url)
        filePlayer = player
        player.acceptAdditionalVideos(urls)
        loadControls()
        showPage(0)
        persist()
        window?.makeKeyAndOrderFront(nil)
    }

    @objc private func refreshShareable() {
        shareStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let message = FittingLabel(wrappingLabelWithString: "")
        message.textColor = .secondaryLabelColor
        shareStack.addArrangedSubview(message)
        message.widthAnchor.constraint(equalTo: shareStack.widthAnchor).isActive = true
        guard ScreenCapturePermission.shared.ensureAccess() else {
            message.stringValue = EnhancementText.t(
                "Allow Screen Recording for OpenDuckFrame in System Settings, then refresh the list.",
                "请在系统设置中允许 OpenDuckFrame 录制屏幕，再刷新列表。")
            return
        }
        message.stringValue = EnhancementText.t("Loading sources…", "正在获取来源…")
        capture.refreshShareable { [weak self, weak message] result in
            // Each refresh replaces its loading message. A previous response must not retarget new buttons.
            guard let self, let message, self.shareStack.arrangedSubviews.contains(message) else { return }
            switch result {
            case let .success(content):
                let bundle = Bundle.main.bundleIdentifier
                self.ownCaptureApplications = content.applications.filter { $0.bundleIdentifier == bundle }
                self.shareableWindows = content.windows.filter { $0.owningApplication?.bundleIdentifier != bundle }.map {
                    SCWindowBox(title: $0.title ?? $0.owningApplication?.applicationName ?? EnhancementText.t("Untitled Window", "未命名窗口"),
                                bundle: $0.owningApplication?.bundleIdentifier ?? "", window: $0)
                }
                self.shareableDisplays = content.displays.map { display in
                    let screen = NSScreen.screens.first {
                        ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display.displayID
                    }
                    let name = screen?.localizedName ?? EnhancementText.t("Display", "显示器")
                    return SCDisplayBox(title: "\(name)  ·  \(display.width)×\(display.height)", display: display)
                }
                self.rebuildShareList()
            case let .failure(error):
                message.stringValue = EnhancementText.t("Couldn’t load sources. Check Screen Recording access and try again.",
                                                       "无法获取来源，请检查录屏权限后重试。")
                message.toolTip = error.localizedDescription
            }
        }
    }

    private func rebuildShareList() {
        shareStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        var occurrences: [String: Int] = [:]
        func add(_ title: String, kind: String, id: UInt32) {
            occurrences[title, default: 0] += 1
            let index = occurrences[title, default: 1]
            let label = index == 1 ? title : "\(index)  ·  \(title)"
            let button = NSButton(title: label, target: self, action: #selector(pickShareable(_:)))
            button.bezelStyle = .recessed
            button.identifier = NSUserInterfaceItemIdentifier(kind)
            button.tag = Int(id)
            button.image = NSImage(systemSymbolName: kind == "window" ? "macwindow" : "display", accessibilityDescription: nil)
            button.imagePosition = .imageLeading
            button.alignment = .left
            button.toolTip = label
            truncate(button)
            shareStack.addArrangedSubview(button)
            button.widthAnchor.constraint(equalTo: shareStack.widthAnchor).isActive = true
        }
        for item in shareableWindows {
            guard let window = item.window as? SCWindow else { continue }
            let app = window.owningApplication?.applicationName ?? ""
            let name = item.title.isEmpty ? EnhancementText.t("Untitled Window", "未命名窗口") : item.title
            let title = app.isEmpty || app == name ? name : "\(app)  ·  \(name)"
            add(title, kind: "window", id: window.windowID)
        }
        for item in shareableDisplays {
            guard let display = item.display as? SCDisplay else { continue }
            add(item.title, kind: "display", id: display.displayID)
        }
        if shareStack.arrangedSubviews.isEmpty {
            let empty = NSTextField(labelWithString: EnhancementText.t("No shared sources found. Refresh to try again.", "没有可选来源，请刷新重试。"))
            empty.textColor = .secondaryLabelColor
            shareStack.addArrangedSubview(empty)
        }
    }

    @objc private func pickShareable(_ sender: NSButton) {
#if ODF_AIR_BETA_DIAGNOSTIC
        guard betaAllowsSessionChange() else { return }
#endif
        // Titles are neither unique nor stable. Ignore buttons left over from a prior refresh.
        guard shareStack.arrangedSubviews.contains(sender), let id = UInt32(exactly: sender.tag) else { return }
        switch sender.identifier?.rawValue {
        case "display":
            guard let box = shareableDisplays.first(where: { ($0.display as? SCDisplay)?.displayID == id }),
                  let display = box.display as? SCDisplay else { return }
            cancelCountdown()
            switchToLiveSource("display")
            profile.sourceTitle = box.title
            profile.sourceBundleIdentifier = ""
            startSelectedCapture(filter: SCContentFilter(display: display, excludingApplications: ownCaptureApplications, exceptingWindows: []),
                          selection: CaptureSelection(display: display))
        case "window":
            guard let box = shareableWindows.first(where: { ($0.window as? SCWindow)?.windowID == id }),
                  let window = box.window as? SCWindow else { return }
            cancelCountdown()
            switchToLiveSource("window")
            profile.sourceTitle = box.title
            profile.sourceBundleIdentifier = box.bundle
            startSelectedCapture(filter: SCContentFilter(desktopIndependentWindow: window), selection: CaptureSelection(window: window))
        default:
            return
        }
        showSourceTitle(profile.sourceTitle)
        showPage(0)
        persist()
    }

    private func rememberRunningSource() {
        guard autoPrevious == nil, !activeSourceTitle.isEmpty else { return }
        let recent = RecentEnhancementSource(kind: activeSourceKind, title: activeSourceTitle, bundleIdentifier: activeSourceBundle)
        profile.recents.removeAll { $0 == recent }
        profile.recents.insert(recent, at: 0)
        profile.recents = Array(profile.recents.prefix(8))
        refreshSourceBar()
        reloadRecents()
        persist()
    }

    private func reloadRecents() {
        recentStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        recentStack.isHidden = profile.recents.isEmpty
        guard !profile.recents.isEmpty else { return }
        recentStack.addArrangedSubview(heading(EnhancementText.t("Recently used", "最近使用")))
        for recent in profile.recents {
            let label = NSTextField(labelWithString: recent.title)
            label.textColor = .secondaryLabelColor
            label.toolTip = recent.title
            truncate(label)
            recentStack.addArrangedSubview(label)
            label.widthAnchor.constraint(equalTo: recentStack.widthAnchor).isActive = true
        }
    }

    @objc private func start() {
#if ODF_AIR_BETA_DIAGNOSTIC
        guard betaAllowsSessionChange() else { return }
#endif
        if countdown.active || delayedWindowSelection || startImmediatelyAfterPreparation {
            cancelCountdown()
            statusLabel.stringValue = EnhancementText.t("Cancelled", "已取消")
            statusLabel.textColor = .labelColor
            return
        }
        if profile.sourceKind != "file", pendingApply != nil, !isEnhancing {
            stop()
            statusLabel.stringValue = EnhancementText.t("Cancelled", "已取消")
            statusLabel.textColor = .labelColor
            return
        }
        guard hasSelectedSource else { chooseCurrentKind(); return }
        guard WorkbenchDimensionPolicy.canStart(profile) else { return }
        startSelectedSource()
    }

    @objc private func startDelayedWindow() {
#if ODF_AIR_BETA_DIAGNOSTIC
        guard betaAllowsSessionChange() else { return }
#endif
        if delayedWindowSelection || startImmediatelyAfterPreparation {
            cancelCountdown()
            statusLabel.stringValue = EnhancementText.t("Cancelled", "已取消")
            statusLabel.textColor = .labelColor
            return
        }
        guard profile.sourceKind == "window", WorkbenchDimensionPolicy.output(profile) != nil else { return }
        beginDelayedWindowSelection()
    }

    private func hideScreenCountdown() {
        for panel in screenCountdownPanels { panel.close() }
        screenCountdownPanels.removeAll()
        screenCountdownLabels.removeAll()
    }

    private func showScreenCountdown() {
        hideScreenCountdown()
        for screen in NSScreen.screens {
            let panel = overlayPanel()
            panel.level = .screenSaver
            panel.backgroundColor = NSColor.black.withAlphaComponent(0.12)
            panel.isOpaque = false
            panel.sharingType = .none
            panel.setFrame(screen.frame, display: false)
            let host = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
            let digit = NSTextField(labelWithString: "\(countdown.remaining)")
            digit.font = .monospacedDigitSystemFont(ofSize: 96, weight: .semibold)
            digit.textColor = .white
            digit.alignment = .center
            digit.wantsLayer = true
            digit.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.72).cgColor
            digit.layer?.cornerRadius = 16
            digit.translatesAutoresizingMaskIntoConstraints = false
            host.addSubview(digit)
            NSLayoutConstraint.activate([
                digit.centerXAnchor.constraint(equalTo: host.centerXAnchor),
                digit.centerYAnchor.constraint(equalTo: host.centerYAnchor),
                digit.widthAnchor.constraint(equalToConstant: 160),
                digit.heightAnchor.constraint(equalToConstant: 132),
            ])
            panel.contentView = host
            screenCountdownPanels.append(panel)
            screenCountdownLabels.append(digit)
            panel.orderFrontRegardless()
        }
    }

    private func beginDelayedWindowSelection() {
        guard !countdown.active && !filePreparing else { return }
        if !ScreenCapturePermission.shared.hasAccess {
            windowSelectionList?.refreshFromUser()
            guard ScreenCapturePermission.shared.hasAccess else { return }
        }
        stop()
        // Ending an automatic session may have restored an empty file or
        // display tab. Delayed selection always operates on windows.
        switchToLiveSource("window")
        readControls()
        let seconds = EnhancementDelayPreference.seconds(in: .standard)
        guard let ticket = countdown.begin(seconds: seconds) else { return }
        delayedWindowSelection = true
        statusLabel.stringValue = String(format: EnhancementText.t("Switch to the window to enhance. It will be selected in %d seconds.", "请切到要增强的窗口，%d 秒后自动选定并增强。"), seconds)
        statusLabel.textColor = .secondaryLabelColor
        showScreenCountdown()
        updateCountdownDisplay()
        recordPlanEvent("focused_window_countdown_started", extra: ["delaySeconds": seconds])
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.delayedWindowSelection,
                      let remaining = self.countdown.tick(ticket) else { return }
                self.updateCountdownDisplay()
                if remaining == 0 {
                    self.countdownTimer?.invalidate(); self.countdownTimer = nil
                    // Freeze identity at zero, before the asynchronous shareable-content lookup.
                    let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
                    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
                    let focusedBounds = frontPID.flatMap { TargetOverlayPolicy.focusedWindowBounds(pid: $0) }
                    let target = TargetOverlayPolicy.focusedWindow(windows, frontPID: frontPID, ownPID: ProcessInfo.processInfo.processIdentifier, focusedBounds: focusedBounds, displays: TargetOverlayPolicy.displayBounds)
                    self.hideScreenCountdown()
                    self.selectFocusedWindow(target, ticket: ticket)
                }
            }
        }
        countdownTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func failDelayedSelection(_ message: String) {
        cancelCountdown()
        statusLabel.stringValue = message
        statusLabel.textColor = .systemRed
    }

    private func selectFocusedWindow(_ target: TargetOverlayPolicy.WindowMetadata?, ticket: UInt64) {
        guard let target else {
            failDelayedSelection(EnhancementText.t("No active app window. Try again and switch to the window to enhance.", "未找到聚焦的应用窗口，请重试并切到要增强的窗口。"))
            return
        }
        guard ScreenCapturePermission.shared.ensureAccess() else {
            failDelayedSelection(EnhancementText.t("Allow Screen Recording in System Settings, then restart the app.", "请在系统设置中允许录屏，然后重新打开应用。"))
            return
        }
        statusLabel.stringValue = EnhancementText.t("Preparing the active window…", "正在准备聚焦窗口…")
        capture.refreshShareable { [weak self] result in
            guard let self, self.delayedWindowSelection, self.countdown.token == ticket else { return }
            switch result {
            case .failure(let error):
                self.failDelayedSelection(EnhancementText.t("Cannot capture the active window. Check Screen Recording permission: ", "无法采集聚焦窗口，请检查屏幕录制权限：") + error.localizedDescription)
            case .success(let content):
                guard let window = content.windows.first(where: { $0.windowID == target.id && $0.owningApplication?.processID == target.owner }) else {
                    self.failDelayedSelection(EnhancementText.t("The active window is no longer available. Try again.", "聚焦窗口已不可用，请重试。"))
                    return
                }
                self.recordPlanEvent("focused_window_selected", extra: ["windowID": target.id, "ownerPID": target.owner])
                self.startSelectedCapture(filter: SCContentFilter(desktopIndependentWindow: window), selection: CaptureSelection(window: window))
                let generation = self.capture.currentGeneration
                let started = ProcessInfo.processInfo.systemUptime
                let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, self.delayedWindowSelection, self.countdown.token == ticket else { return }
                        guard self.capture.currentGeneration == generation else { self.cancelCountdown(); return }
                        if ProcessInfo.processInfo.systemUptime - started > 10 {
                            self.failDelayedSelection(EnhancementText.t("The active window did not provide a frame. Try again.", "聚焦窗口未提供有效画面，请重试。"))
                            return
                        }
                        guard self.capture.running, self.capture.latestFrameGeometrySnapshot() != nil else { return }
                        self.countdownTimer?.invalidate(); self.countdownTimer = nil
                        self.delayedWindowSelection = false
                        self.startSelectedSource(immediate: true)
                    }
                }
                self.countdownTimer = timer
                RunLoop.main.add(timer, forMode: .common)
            }
        }
    }

    private func startSelectedSource(immediate: Bool = false) {
        guard !countdown.active && !filePreparing else { return }
        autoStarting = nil
        quickReturn = nil
        refreshActions()
        readControls()
        guard WorkbenchDimensionPolicy.canStart(profile) else { refreshActions(); return }
        let selectedFile = selectedFilePlayer()?.openMediaPath
        if profile.sourceKind == "file" {
            guard selectedFile != nil else { chooseFile(); return }
        } else {
            guard !activeSourceTitle.isEmpty, activeSourceKind == profile.sourceKind else { chooseCurrentKind(); return }
            guard let target = capture.target else {
                statusLabel.stringValue = EnhancementText.t("This source does not provide a window or display identity; choose it again.", "无法确定目标窗口或显示器，请重新选择来源。")
                statusLabel.textColor = .systemRed
                return
            }
            let targetState = targetWindowState(target)
            guard targetState.exists else {
                statusLabel.stringValue = EnhancementText.t("The target has closed; choose it again.", "目标已关闭，请重新选择来源。")
                statusLabel.textColor = .systemRed
                return
            }
            targetOnscreen = targetState.onscreen
            targetWasOnscreen = targetState.onscreen
            if capture.paused {
                statusLabel.stringValue = EnhancementText.t("Resume the source before applying.", "请先继续来源再应用。")
                statusLabel.textColor = .systemRed
                return
            }
            if !capture.running && !capture.restart() { chooseCurrentKind(); return }
        }
        let snapshot = profile
        guard mayShowWindowFullscreen(snapshot) else { return }
        if resizesSource(snapshot) {
            guard [480,720,1080].contains(snapshot.sourceWindowPreset) else {
                statusLabel.stringValue = EnhancementText.t("The source window size is invalid.", "来源窗口尺寸无效。")
                statusLabel.textColor = .systemRed; return
            }
            guard ScalerSelection.supported(snapshot.selectedScaler, source: snapshot.sourceKind) else {
                statusLabel.stringValue = EnhancementText.t("This Mac can't use the selected upscaler. Choose another, or turn off upscaling.", "这台 Mac 用不了所选的超分，请换一种，或关掉超分。")
                statusLabel.textColor = .systemRed; return
            }
        }
        guard let ticket = countdown.begin() else { return }
        startImmediatelyAfterPreparation = immediate
        let selectedKind = profile.sourceKind
        let selectedGeneration = capture.currentGeneration
        countdownSourceGeneration = selectedKind == "file" ? nil : selectedGeneration
        if resizesSource(snapshot) {
            guard let target = capture.target else { cancelCountdown(); return }
            prepareSourceWindow(snapshot: snapshot, target: target, generation: selectedGeneration, ticket: ticket, selectedFile: selectedFile)
            return
        }
        beginStartCountdown(snapshot: snapshot, selectedKind: selectedKind, selectedGeneration: selectedGeneration, selectedFile: selectedFile, ticket: ticket)
    }

    /// A chosen area already sets how much of the source is captured.
    private func resizesSource(_ profile: EnhancementProfile) -> Bool {
        profile.sourceWindowResizeActive && capture.region == nil
    }

    private func prepareSourceWindow(snapshot: EnhancementProfile, target: CaptureTarget, generation: UInt64, ticket: UInt64, selectedFile: String?) {
        guard case let .window(id, owner) = target else { cancelCountdown(); return }
        guard capture.running, let frame = capture.latestFrameGeometrySnapshot(),
              let rect = frame.geometry["screenRect"] as? [CGFloat], rect.count == 4,
              let scale = frame.geometry["scaleFactor"] as? Double else {
            sourceWindowPreparing = true; updateCountdownDisplay()
            statusLabel.stringValue = EnhancementText.t("Waiting for the source window…", "正在等待来源窗口画面…")
            statusLabel.textColor = .secondaryLabelColor
            let started = ProcessInfo.processInfo.systemUptime
            let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.countdown.active, self.countdown.token == ticket else { return }
                    guard self.capture.currentGeneration == generation, self.capture.target == target else { self.cancelCountdown(); return }
                    if ProcessInfo.processInfo.systemUptime-started > 10 {
                        self.recordPlanEvent("source_window_resize_failed", extra: ["ticket":ticket, "generation":generation, "windowID":id, "reason":"source_frame_timeout"])
                        self.cancelCountdown(); self.statusLabel.stringValue = EnhancementText.t("Source window did not provide a valid frame.", "来源窗口未提供有效画面。")
                        self.statusLabel.textColor = .systemRed; return
                    }
                    guard self.capture.running, let frame = self.capture.latestFrameGeometrySnapshot(),
                          let rect = frame.geometry["screenRect"] as? [CGFloat], rect.count == 4,
                          frame.geometry["scaleFactor"] is Double else { return }
                    self.countdownTimer?.invalidate(); self.countdownTimer = nil
                    self.prepareSourceWindow(snapshot: snapshot, target: target, generation: generation, ticket: ticket, selectedFile: selectedFile)
                }
            }
            countdownTimer = timer; RunLoop.main.add(timer, forMode: .common); return
        }
        let bounds = targetWindowState(target).observedWindowBounds
        let displays = TargetOverlayPolicy.displayBounds
        let displayBounds = displays.max { a,b in
            let x=a.intersection(bounds), y=b.intersection(bounds)
            return (x.isNull ? 0 : x.width*x.height) < (y.isNull ? 0 : y.width*y.height)
        } ?? .null
        guard !displayBounds.isNull, displayBounds.intersects(bounds) else {
            cancelCountdown(); statusLabel.stringValue = EnhancementText.t("The selected window is not on an identifiable display.", "无法确定所选窗口所在的显示器。")
            statusLabel.textColor = .systemRed; return
        }
        let screenRect = CGRect(x: rect[0], y: rect[1], width: rect[2], height: rect[3])
        let width = snapshot.sourceWindowPreset == 480 ? 854 : (snapshot.sourceWindowPreset == 720 ? 1280 : 1920)
        let desired = CGSize(width: width, height: snapshot.sourceWindowPreset)
        sourceWindowPreparing = true; updateCountdownDisplay()
        recordPlanEvent("source_window_resize_requested", extra: ["ticket":ticket, "generation":generation, "windowID":id, "pid":owner, "sourceWidth":width, "sourceHeight":snapshot.sourceWindowPreset, "beforeCaptureHost":frame.host, "scaleFactor":scale])
        statusLabel.stringValue = EnhancementText.t("Preparing the selected source window…", "正在准备所选来源窗口…")
        statusLabel.textColor = .secondaryLabelColor
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let selected = SourceWindowResize.find(pid: owner, windowID: id)
            DispatchQueue.main.async {
                guard let self, self.countdown.active, self.countdown.token == ticket,
                      self.capture.currentGeneration == generation, self.capture.target == target else { return }
                let result: Result<Void, SourceWindowResize.Failure>
                switch selected {
                case .success(let selected):
                    result = SourceWindowResize.setSize(selected, target: desired, screenRect: screenRect, scale: scale, expectedBounds: bounds, displayBounds: displayBounds)
                    if case .success = result { self.sourceWindowConfirmedSelection = selected }
                case .failure(let failure): result = .failure(failure)
                }
                if case .failure(let failure) = result {
                    self.recordPlanEvent("source_window_resize_failed", extra: ["ticket":ticket, "generation":generation, "windowID":id, "reason":String(describing:failure)])
                    self.cancelCountdown()
                    switch failure {
                    case .denied: self.statusLabel.stringValue = EnhancementText.t("Accessibility permission is required to resize the selected window.", "调整来源窗口需要辅助功能权限。")
                    case .unavailable: self.statusLabel.stringValue = EnhancementText.t("Exact window identification is unavailable on this system or build.", "当前系统或版本无法精确识别来源窗口。")
                    case .windowMissing, .ambiguous: self.statusLabel.stringValue = EnhancementText.t("The selected window could not be identified exactly; choose it again.", "无法精确匹配所选窗口，请重新选择。")
                    case .notResizable: self.statusLabel.stringValue = EnhancementText.t("The selected window does not allow resizing.", "所选窗口不允许调整大小。")
                    case .geometry: self.statusLabel.stringValue = EnhancementText.t("The selected window's capture geometry is not ready for resizing.", "所选窗口的采集几何信息不满足调整条件。")
                    case .failed: self.statusLabel.stringValue = EnhancementText.t("The size or position change did not complete; the source window may already have moved or resized.", "尺寸或位置调整未完成；来源窗口可能已经移动或改变大小。")
                    }
                    self.statusLabel.textColor = .systemRed; return
                }
                let after = mach_absolute_time(), started = ProcessInfo.processInfo.systemUptime
                self.recordPlanEvent("source_window_resize_set", extra: ["ticket":ticket, "generation":generation, "windowID":id, "afterHost":after])
                self.sourceWindowConfirmedAfter = after; self.sourceWindowConfirmedStarted = started; self.sourceWindowConfirmedTarget = target
                let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, self.countdown.active, self.countdown.token == ticket else { return }
                        guard self.capture.currentGeneration == generation, self.capture.target == target else { self.cancelCountdown(); return }
                        if ProcessInfo.processInfo.systemUptime - started > 10 {
                            self.recordPlanEvent("source_window_resize_failed", extra: ["ticket":ticket, "generation":generation, "windowID":id, "reason":"capture_size_timeout"])
                            self.cancelCountdown(); self.statusLabel.stringValue = EnhancementText.t("The window did not produce the requested capture size; enhancement was not started.", "窗口未产生指定的采集尺寸，增强未启动。")
                            self.statusLabel.textColor = .systemRed; return
                        }
                        guard self.sourceWindowFrameMatches(snapshot: snapshot, target: target, generation: generation, after: after, started: started),
                              let newFrame = self.capture.latestFrameGeometrySnapshot() else { return }
                        self.countdownTimer?.invalidate(); self.countdownTimer = nil
                        self.recordPlanEvent("source_window_size_confirmed", extra: ["ticket":ticket, "generation":generation, "sourceWidth": width, "sourceHeight": snapshot.sourceWindowPreset, "captureHost": newFrame.host, "windowID": id, "geometry":newFrame.geometry])
                        self.beginStartCountdown(snapshot: snapshot, selectedKind: "window", selectedGeneration: generation, selectedFile: selectedFile, ticket: ticket)
                    }
                }
                self.countdownTimer = timer; RunLoop.main.add(timer, forMode: .common)
            }
        }
    }

    private func sourceWindowFrameMatches(snapshot: EnhancementProfile, target: CaptureTarget, generation: UInt64, after: UInt64, started: TimeInterval) -> Bool {
        guard case let .window(id, owner) = target, capture.currentGeneration == generation, capture.target == target,
              let selected = sourceWindowConfirmedSelection,
              let frame = capture.latestFrameGeometrySnapshot() else { return false }
        let g = frame.geometry
        let width = snapshot.sourceWindowPreset == 480 ? 854 : (snapshot.sourceWindowPreset == 720 ? 1280 : 1920)
        guard let frameGeneration = g["generation"] as? UInt64, let frameWindow = g["windowID"] as? UInt32,
              SourceWindowSizePolicy.freshFrame(host: frame.host, after: after, frameGeneration: frameGeneration,
                  currentGeneration: generation, frameWindow: frameWindow, targetWindow: id),
              (g["pid"] as? Int32) == owner, (g["bufferWidth"] as? Int) == width,
              (g["bufferHeight"] as? Int) == snapshot.sourceWindowPreset,
              let content = g["contentRect"] as? [CGFloat], content.count == 4,
              let screen = g["screenRect"] as? [CGFloat], screen.count == 4,
              let factor = g["scaleFactor"] as? Double, let contentScale = g["contentScale"] as? Double,
              factor.isFinite, contentScale.isFinite, abs(contentScale - 1) <= 0.002,
              abs(content[0]) <= 0.01, abs(content[1]) <= 0.01,
              abs(content[2]*factor-Double(width)) <= 1, abs(content[3]*factor-Double(snapshot.sourceWindowPreset)) <= 1,
              (lastStats["sourceWidth"] as? Int) == width, (lastStats["sourceHeight"] as? Int) == snapshot.sourceWindowPreset,
              (lastStats["sourceGeneration"] as? UInt64) == generation, lastStatsReceipt >= started else { return false }
        let cgBounds = targetWindowState(target).observedWindowBounds
        let captured = CGRect(x:screen[0],y:screen[1],width:screen[2],height:screen[3])
        return SourceWindowResize.verify(selected, captureRect: captured, scale: factor,
            target: CGSize(width: width, height: snapshot.sourceWindowPreset), cgBounds: cgBounds)
    }

    private func beginStartCountdown(snapshot: EnhancementProfile, selectedKind: String, selectedGeneration: UInt64, selectedFile: String?, ticket: UInt64) {
        sourceWindowPreparing = false
        if startImmediatelyAfterPreparation {
            startImmediatelyAfterPreparation = false
            countdown.cancel()
            countdownSourceGeneration = nil
            updateCountdownDisplay()
            sourceWindowConfirmedTarget = nil; sourceWindowConfirmedSelection = nil
            applyAfterCountdown(snapshot: snapshot, reports: true)
            return
        }
        recordPlanEvent("countdown_started", extra: ["selectedEngine": snapshot.interpolationEngineID, "selectedModel": snapshot.modelID])
        statusLabel.stringValue = selectedKind == "file"
            ? EnhancementText.t("Starting in 3 seconds.", "3 秒后开始。")
            : (selectedKind == "display"
                ? EnhancementText.t("Starting in 3 seconds. Switch to the app you want to enhance now.", "3 秒后开始，请切到要增强的应用。")
                : EnhancementText.t("Starting in 3 seconds. Switch to the source window now.", "3 秒后开始，请切到来源窗口。"))
        statusLabel.textColor = .secondaryLabelColor
        updateCountdownDisplay()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.countdown.active, self.countdown.token == ticket else { return }
                guard self.profile.sourceKind == selectedKind,
                      selectedKind == "file" || self.capture.currentGeneration == selectedGeneration else { self.cancelCountdown(); return }
                if selectedKind == "file" {
                    let currentFile = self.selectedFilePlayer()?.openMediaPath
                    guard currentFile == selectedFile else { self.cancelCountdown(); return }
                }
                guard let remaining = self.countdown.tick(ticket) else { return }
                self.updateCountdownDisplay()
                if remaining == 0 {
                    self.countdownTimer?.invalidate(); self.countdownTimer = nil; self.countdownSourceGeneration = nil
                    if selectedKind != "file" && !self.capture.running {
                        self.statusLabel.stringValue = EnhancementText.t("Source is not ready; choose it again.", "来源尚未就绪，请重新选择。")
                        self.statusLabel.textColor = .systemRed
                        return
                    }
                    if self.resizesSource(snapshot) {
                        guard let target = self.sourceWindowConfirmedTarget,
                              self.sourceWindowFrameMatches(snapshot: snapshot, target: target, generation: selectedGeneration,
                                  after: self.sourceWindowConfirmedAfter, started: self.sourceWindowConfirmedStarted) else {
                            self.recordPlanEvent("source_window_resize_failed", extra: ["ticket":ticket, "generation":selectedGeneration, "reason":"size_changed_before_apply"])
                            self.sourceWindowConfirmedTarget = nil; self.sourceWindowConfirmedSelection = nil
                            self.statusLabel.stringValue = EnhancementText.t("The source window size changed before enhancement started.", "增强开始前来源窗口尺寸已改变，请重试。")
                            self.statusLabel.textColor = .systemRed; return
                        }
                    }
                    self.sourceWindowConfirmedTarget = nil; self.sourceWindowConfirmedSelection = nil
                    self.applyAfterCountdown(snapshot: snapshot, reports: true)
                }
            }
        }
        countdownTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }


    /// A start the user asked for reports what it did to the picture. Automatic ones stay quiet.
    private func applyAfterCountdown(snapshot: EnhancementProfile, reports: Bool = false) {
        guard mayShowWindowFullscreen(snapshot) else { return }
        if snapshot.sourceKind == "file" {
            startedFromPlayer = false
            applyFileRequest()
            return
        }
        guard let request = planRequest(snapshot) else {
            if quickWindow != nil { stopQuickWindow(WorkbenchDimensionPolicy.advice) }
            else if autoPrevious != nil { stopImmediately(suppressAuto: true) }
            else { statusLabel.stringValue = WorkbenchDimensionPolicy.advice }
            return
        }
        if capture.captureCapFPS != snapshot.effectiveCaptureLimit {
            capture.captureCapFPS = snapshot.effectiveCaptureLimit
            if capture.running { _ = capture.restart() }
        }
        // Queue the selected generation before the explicit plan request. The
        // picker/source callback may arrive on main after this action returns.
        processor.adoptSourceGeneration(capture.currentGeneration)
        placeOutput()
        reportsPlan = reports
        pendingApply = snapshot
        liveApplyFailure = ""
        pendingSourceGeneration = capture.currentGeneration
        let requestID = liveApply.begin()
        request.requestID = requestID
#if ODF_AIR_BETA_DIAGNOSTIC
        armBetaSessionIfNeeded()
#endif
        recordPlanEvent("submit", extra: ["requestID": requestID, "submittedEngine": request.engineID,
            "submittedModel": request.modelID, "submittedRateKind": request.rateKind == .multiplier ? "multiplier" : "fixedFPS",
            "submittedMultiplier": request.multiplier, "submittedScaleEnabled": request.scaleEnabled,
            "submittedInterpolationEnabled": request.interpolationEnabled,
            "requiredSourceWidth": request.requiredSourceWidth, "requiredSourceHeight": request.requiredSourceHeight,
            "requiredSourceWindowID": request.requiredSourceWindowID, "requiredSourcePID": request.requiredSourcePID,
            "requiredSourceAfterHost": request.requiredSourceAfterHost])
        processor.update(request)
        persist()
        refreshPlanLabel()
    }

    @objc private func apply() { start() }

    @objc private func stop() {
#if ODF_AIR_BETA_DIAGNOSTIC
        if Self.betaSessionRecordingEnabled { finishBetaSession(reason: "stop") {}; return }
#endif
        let left = quickReturn?.session
        quickReturn = nil
        stopImmediately(suppressAuto: true)
        if let left { holdAutomaticStart(for: left) }
    }

    private func stopImmediately(stopPipeline: Bool = true, suppressAuto: Bool = false) {
        gameShortcut.setActive(false)
        hideGameControls()
        if applied.liveLook != nil {
            applied.liveLook = nil
            renderLiveLook(nil)
        }
        revokeGameInput()
        gameSourceChanging = false
#if !SP_APP_STORE
        libraryPlayback.update(false)
#endif
        let shortcut = quickWindow
        if shortcut?.restore != nil { lastQuickGeneration = capture.currentGeneration }
        quickWindow = nil
        quickNotice?.orderOut(nil)
        outcome = nil
        reportsPlan = false
        awaitingView = false
        let previous = autoPrevious
        cancelAppWatch(stopping: suppressAuto ? selectedAppWindow : nil)
        autoPrevious = nil
        competingWindow = nil
        autoStarting = nil
        recordPlanEvent("stop")
        resetWindowPresentation("stopped")
        inputRouter?.stop(reason:"stopped")
        interactionArmed = false
        r7Health.reset()
        r7LastHealthAt = 0
        r7Visibility = ""
        cancelCountdown()
        RegionPicker.cancel()
        if profile.sourceKind == "file" {
            fileApplyError = ""
            applyingFileSettings = true
            fileOutputToken &+= 1
            selectedFilePlayer()?.workbenchCancelFileOutput()
            _ = selectedFilePlayer()?.workbenchCommitFilePlan(interpolation: false, rife: false, cadence: 2, numerator: 0, denominator: 1, scaler: false)
            applyingFileSettings = false
            fileApplied = nil
            updateFileCompare()
            statsLabel.stringValue = ""
            budgetLabel.stringValue = ""
            statusLabel.stringValue = EnhancementText.t("Stopped", "已停止")
            statusLabel.textColor = .labelColor
            if !capture.running && pendingApply == nil {
                refreshPlanLabel()
                return
            }
        }
        if stopPipeline { capture.stop() }
        if let restore = shortcut?.restore { restore() }
        if let previous {
            clearAutomaticSource()
            if AppRule.isTemporary(profile.configID) {
                let selected = sourceKindControl.selectedSegment
                profile = previous
                loadControls()
                if selected != 0 { sourceKindControl.selectedSegment = selected }
            }
        }
        exitShortcut.setActive(false)
        viewerActive = false; viewerFollowOverride = false; viewerReturnPID = nil
        viewerControlsPanel?.orderOut(nil)
        (outputWindow as? TargetPanel)?.viewerKeyboard = false
        liveApply.cancel(); pendingApply = nil; pendingSourceGeneration = nil
        capture.paused = false
        outputWarmupToken &+= 1
        outputMinimumCaptureHost = 0
        outputWindow?.orderOut(nil)
        targetHUD?.orderOut(nil)
        targetCountdownHUD?.orderOut(nil)
        updateComparePanels()
        outputPreview.refreshVisibilitySnapshot()
        if stopPipeline { processor.stop() }
        lastStats = [:]
        lastStatsReceipt = 0
        updateFPSOverlay()
        updateRateSummary()
        updateDetails()
        statusLabel.stringValue = EnhancementText.t("Stopped", "已停止")
        statusLabel.textColor = .labelColor
        statsLabel.stringValue = ""
        budgetLabel.stringValue = ""
        refreshActions()
        refreshPlanLabel()
    }

    @objc private func showLibrary() { showPage(2) }

    @objc private func engineChanged() {
        let previousInput = profile.effectiveSRInput
        readEngineSelection()
        // Unlike the other controls, this handler commits its engine before readControls.
        // A manual output may now have a different temporary value for Automatic input.
        if previousInput != profile.effectiveSRInput, let index = ScalerSelection.inputSizes.firstIndex(of: profile.effectiveSRInput) {
            srInputPopup.selectItem(at: index)
        }
        reloadQualityItems()
        loadRateControls()
        controlChanged()
        recordPlanEvent("engine_selected")
    }

    @objc private func filePriorityChanged() {
        guard profile.canChooseFilePriority else { return }
        switch filePriorityPopup.indexOfSelectedItem {
        case 1: profile.filePriorityID = "quality"
        case 2: profile.filePriorityID = "smooth"
        default: profile.filePriorityID = nil
        }
        controlChanged()
    }

    @objc private func controlChanged() {
        cancelCountdown()
        inputRouter?.stop(reason:"configuration_changed"); interactionArmed = false
        if !fileApplyError.isEmpty { statusLabel.textColor = .labelColor }
        fileApplyError = ""
        let selectedEngine = scalePopup.indexOfSelectedItem
        let chosenWindowPreset = [0,480,720,1080][max(0,min(3,sourceWindowPopup.indexOfSelectedItem))]
        let windowPresetChanged = sourceKindControl.selectedSegment == 0 && chosenWindowPreset != profile.sourceWindowPreset
        let windowResizeSelected = sourceKindControl.selectedSegment == 0 && scaleSwitch.state == .on && chosenWindowPreset > 0
        if windowResizeSelected && windowPresetChanged && !profile.usesEfficientScaling &&
            ScalerSelection.ids.indices.contains(selectedEngine) {
            selectOutputSize(0, 0)
        }
        let engineID = ScalerSelection.fromPopup(selectedEngine)
        let scaleJustEnabled = scaleSwitch.state == .on && !profile.scaleEnabled
        sizePopup.item(at: 5)?.isEnabled = true
        sizePopup.item(at: 0)?.isEnabled = false
        if engineID != profile.selectedScaler || (scaleJustEnabled && !profile.usesEfficientScaling) {
            sizePopup.selectItem(at: 5)
        }
        readControls()
        loadRateControls()
        refreshTier()
        updateSRCapability()
        processor.setViewMode(liveViewMode)
        persist()
        refreshPlanLabel()
    }

    private func gameCheckRow() -> FormRow {
        gameCheckSpinner.style = .spinning
        gameCheckSpinner.controlSize = .small
        gameCheckSpinner.isDisplayedWhenStopped = false
        gameCheckHint.font = WorkbenchStyle.captionFont
        gameCheckHint.textColor = .secondaryLabelColor
        gameCheckHint.maximumNumberOfLines = 0
        gameCheckHint.isHidden = true
        useCheckButton.isHidden = true
        let space = NSView()
        space.setContentHuggingPriority(.init(1), for: .horizontal)
        let actions = NSStackView(views: [gameCheckButton, gameCheckSpinner, space, useCheckButton])
        actions.alignment = .centerY
        actions.spacing = 8
        let check = FormRow(column([actions, gameCheckHint], spacing: 6))
        check.separated = profile.followsTiers
        return check
    }

    private var canCheckGame: Bool {
        profile.sourceKind != "file" && !capture.running && !countdown.active && !filePreparing &&
            pendingApply == nil && !sourceWindowPreparing && !delayedWindowSelection && quickWindow == nil
    }

    private func clearGameCheck() {
        gameCheck?.job.cancel()
        gameCheck = nil
        gameCheckSpinner.stopAnimation(nil)
        gameCheckHint.isHidden = true
        useCheckButton.isHidden = true
        gameCheckButton.title = EnhancementText.t("Test this Mac", "测试本机性能")
    }

    private func refreshGameCheck() {
        if let check = gameCheck,
           !canCheckGame || check.profile != profile || check.hz != cadenceScreen(for: profile)?.maximumFramesPerSecond {
            clearGameCheck()
        }
        gameCheckButton.isEnabled = canCheckGame
        gameCheckButton.toolTip = canCheckGame
            ? EnhancementText.t("Test game enhancement with synthetic 1080p frames. No screen recording.",
                                "用合成的 1080p 画面测试游戏增强，无需录屏。")
            : EnhancementText.t("Stop capture before testing.", "停止采集后可测试。")
    }

    @objc private func checkGamePerformance() {
        if let check = gameCheck, !check.job.isFinished {
            clearGameCheck()
            return
        }
        clearGameCheck()
        guard canCheckGame else { return }
        guard let hz = cadenceScreen(for: profile)?.maximumFramesPerSecond, hz > 0 else {
            gameCheckHint.stringValue = EnhancementText.t("Choose a connected display to run this test.", "请先选择已连接的显示器。")
            gameCheckHint.isHidden = false
            return
        }
        let job = SPGameBenchmark(displayHz: hz)
        gameCheck = (job, profile, hz)
        gameCheckButton.title = EnhancementText.t("Cancel test", "取消测试")
        gameCheckHint.stringValue = EnhancementText.t("Testing 1080p game frames locally…", "正在本机测试 1080p 游戏画面…")
        gameCheckHint.isHidden = false
        gameCheckSpinner.startAnimation(nil)
        job.completionBlock = { [weak self, weak job] in
            DispatchQueue.main.async {
                guard let self, let job, self.gameCheck?.job === job else { return }
                self.refreshGameCheck()
                guard self.gameCheck != nil, !job.isCancelled else { return }
                self.showGameCheck(job)
            }
        }
        gameCheckQueue.addOperation(job)
    }

    private func showGameCheck(_ job: SPGameBenchmark) {
        gameCheckSpinner.stopAnimation(nil)
        gameCheckButton.title = EnhancementText.t("Test again", "重新测试")
        let scaler = job.scalerID == ScalerSelection.metalFX ? "MetalFX" : "Lanczos"
        let items = [("predict", EnhancementText.t("Prediction", "预测补帧")),
                     ("interpolate", EnhancementText.t("Interpolation", "插值补帧")),
                     ("scale", scaler + " 4K"),
                     ("duo", EnhancementText.t("Prediction + ", "预测 + ") + scaler + " 4K")]
        var lines = items.compactMap { key, name -> String? in
            guard let values = job.timings[key] else { return nil }
            return name + String(format: "  %.1f / %.1f ms", values[0].doubleValue, values[1].doubleValue)
        }
        if lines.isEmpty {
            gameCheckHint.stringValue = EnhancementText.t("No test completed. Close demanding apps and retry.",
                                                          "没有项目完成测试。请关闭高负载应用后重试。")
            return
        }
        let target = job.targetFPS
        lines.insert(EnhancementText.t("1080p · Target \(target) FPS · 20 samples · Median / P95",
                                       "1080p · 目标 \(target) 帧 · 20 次采样 · 中位数 / P95"), at: 0)
        lines.append(EnhancementText.t("Processing per input frame. Capture and display are excluded.",
                                       "每张输入画面的处理耗时，不含采集和显示。"))
        var plan: [String] = []
        if job.usePrediction { plan.append(EnhancementText.t("2× prediction (Beta)", "2× 游戏预测（测试版）")) }
        if job.useInterpolation { plan.append(EnhancementText.t("2× interpolation", "2× 游戏插值")) }
        if job.useScaling { plan.append(scaler) }
        useCheckButton.isHidden = plan.isEmpty
        lines.append(plan.isEmpty
            ? EnhancementText.t("Try a smaller window or lower the game resolution.", "建议缩小游戏窗口或降低游戏分辨率。")
            : EnhancementText.t("Suggested · ", "建议使用 ") + plan.joined(separator: " + "))
        gameCheckHint.stringValue = lines.joined(separator: "\n")
    }

    @objc private func useGameCheck() {
        refreshGameCheck()
        guard let check = gameCheck, check.job.isFinished, !check.job.isCancelled,
              !useCheckButton.isHidden else { return }
        let job = check.job
        clearGameCheck()
        // Fill the draft only. Existing source, output and input permissions
        // stay with the user, and no capture or resize starts here.
        if job.usePrediction || job.useInterpolation {
            // Do not re-enable a dormant mouse option by changing the mode.
            if !profile.usesMouseWarp { profile.mouseWarpEnabled = nil }
            if !profile.measuresMouseLatency { profile.measureMouseLatency = nil }
            profile.interpolationEnabled = true
            profile.interpolationEngineID = "apple.lowlatency"
            profile.liveContent = job.usePrediction ? .predictiveGame : .game
            profile.tierID = "custom"
            profile.rate = .multiplier(2)
            profile.gameAdaptiveRate = nil
            profile.gameTargetFPS = nil
            profile.automaticPrediction = nil
            profile.neuralMotion = nil
            profile.predictionPercent = job.usePrediction ? 100 : nil
            profile.lowLatencyProcessingPreset = 0
            LiveEngineSelection.normalize(&profile)
        } else {
            profile.interpolationEnabled = false
        }
        profile.scaleEnabled = job.useScaling
        if job.useScaling {
            profile.selectedScaler = job.scalerID
            profile.sourceWindowPreset = 0
        }
        loadControls()
    }

    @objc private func tierChanged() {
        guard let id = tierPopup.selectedItem?.representedObject as? String else { return }
        profile.tierID = id
        loadControls()
        controlChanged()
    }

    /// "Custom" appears only while the rate was chosen by hand.
    private func refreshTier() {
        tierGroup?.isHidden = profile.sourceKind == "file"
        tierRows.forEach { $0.isHidden = !profile.followsTiers }
        checkRow?.separated = profile.followsTiers
        refreshGameCheck()
        guard profile.followsTiers else { return }
        var choices = [("auto", EnhancementText.t("Automatic (\(PerformanceTier.detected.title))", "自动（\(PerformanceTier.detected.title)）"))]
        choices += PerformanceTier.allCases.map { ($0.rawValue, $0.title) }
        if profile.tier == nil { choices.append(("custom", EnhancementText.t("Custom", "自定义"))) }
        if tierPopup.itemTitles != choices.map(\.1) {
            tierPopup.removeAllItems()
            for (id, title) in choices {
                tierPopup.addItem(withTitle: title)
                tierPopup.lastItem?.representedObject = id == "custom" ? nil : id
            }
        }
        tierPopup.selectItem(at: choices.firstIndex { $0.0 == (profile.tier == nil ? "custom" : profile.tierID) } ?? 0)
        tierHint.stringValue = profile.tier?.summary
            ?? EnhancementText.t("You chose the frame rate. Automatic fits it to this Mac.", "帧率由你指定。选“自动”会按这台 Mac 调整。")
    }

    @objc private func toggleDetails() {
        detailsExpanded.toggle()
        applyModeVisibility()
        if detailsExpanded, let engineRow { engineRow.scrollToVisible(engineRow.bounds) }
    }

    private final class GameLimitField: NSTextField {
        weak var confirm: NSButton?
        var fps: Int? { EnhancementProfile.gameLimitValue(stringValue) }

        override func textDidChange(_ notification: Notification) {
            super.textDidChange(notification)
            confirm?.isEnabled = fps != nil
        }
    }

    private func gameLimitEditor() -> (NSAlert, GameLimitField) {
        let alert = NSAlert()
        alert.messageText = EnhancementText.t("Game output limit", "游戏输出上限")
        alert.informativeText = EnhancementText.t(
            "Enter a whole number from 30 to 240 FPS. The limit applies to added frames. The game can still run faster.",
            "输入 30 到 240 之间的整数。此上限控制补帧后的目标帧率，游戏自身帧率可以更高。")
        let field = GameLimitField(frame: NSRect(x: 0, y: 0, width: 86, height: 24))
        field.setAccessibilityLabel(alert.messageText)
        field.integerValue = profile.adaptiveGameTarget.flatMap { $0 > 0 ? $0 : nil } ?? 60
        let unit = NSTextField(labelWithString: "FPS")
        let input = NSStackView(views: [field, unit])
        input.alignment = .firstBaseline
        input.spacing = 6
        field.widthAnchor.constraint(equalToConstant: 86).isActive = true
        input.setFrameSize(input.fittingSize)
        alert.accessoryView = input
        field.confirm = alert.addButton(withTitle: EnhancementText.t("Set Limit", "设定上限"))
        alert.addButton(withTitle: EnhancementText.t("Cancel", "取消"))
        alert.window.initialFirstResponder = field
        return (alert, field)
    }

    private func selectGameGoal() {
        let target = profile.adaptiveGameTarget
        let index = target.flatMap { EnhancementProfile.gameTargets.firstIndex(of: $0) }
        let custom = index == nil ? target : nil
        let title = custom.map { EnhancementText.t("Up to ", "上限 ") + String($0) + " FPS…" }
            ?? EnhancementText.t("Custom limit…", "自定上限…")
        if gameGoal.lastItem?.title != title { gameGoal.lastItem?.title = title }
        let selected = custom == nil ? (index.map { $0 + 1 } ?? 0) : gameGoal.numberOfItems - 1
        if gameGoal.indexOfSelectedItem != selected { gameGoal.selectItem(at: selected) }
    }

    @objc private func gameOptionChanged(_ sender: NSControl) {
        if sender === gameGoal {
            if gameGoal.indexOfSelectedItem == gameGoal.numberOfItems - 1 {
                selectGameGoal()
                guard let window else { return }
                cancelCountdown()
                let (alert, field) = gameLimitEditor()
                let source = profile.sourceKind, id = profile.configID
                alert.beginSheetModal(for: window) { [weak self] response in
                    guard response == .alertFirstButtonReturn, let fps = field.fps, let self,
                          self.profile.sourceKind == source, self.profile.configID == id,
                          self.profile.usesLowestLatency, self.profile.adaptiveGameTarget != fps else { return }
                    self.profile.chooseGameOutput(fps)
                    self.loadRateControls()
                    self.controlChanged()
                }
                return
            }
            let chosen = gameGoal.indexOfSelectedItem - 1
            profile.chooseGameOutput(EnhancementProfile.gameTargets.indices.contains(chosen)
                ? EnhancementProfile.gameTargets[chosen] : nil)
            loadRateControls()
        } else if sender === adaptForecast {
            profile.automaticPrediction = adaptForecast.state == .on ? true : nil
        } else if sender === neuralSearch {
            profile.neuralMotion = neuralSearch.state == .on ? true : nil
        }
        controlChanged()
    }

    @objc private func predictionChanged() {
        predictionValue.stringValue = "\(Int(predictionSlider.doubleValue.rounded()))%"
        // Avoid saving the profile repeatedly while dragging the slider.
        if NSApp.currentEvent?.type != .leftMouseDragged { controlChanged() }
    }

    private var gameWindowOwner: Int32 {
        guard !gameSourceChanging, activeSourceKind == "window", case let .window(id, owner) = capture.target,
              id != 0, owner > 0, owner != ProcessInfo.processInfo.processIdentifier else { return 0 }
        return owner
    }

    private func mouseSettingsMatch(_ settings: EnhancementProfile) -> Bool {
        guard gameWindowOwner > 0 else { return false }
        if !activeSourceBundle.isEmpty { return settings.mouseSettingsBundle == activeSourceBundle }
        return settings.mouseSettingsBundle == nil && unbundledMouseOwner == gameWindowOwner
    }

    @objc private func mouseOptionChanged(_ sender: NSSwitch) {
        guard sender.isEnabled, profile.usesLowestLatency, profile.sourceKind == "window", gameWindowOwner > 0 else { return }
        // Only an explicit change in this window can opt an app in.
        if !mouseSettingsMatch(profile) { profile.clearMouseOptions() }
        if sender === mouseWarpSwitch { profile.mouseWarpEnabled = sender.state == .on ? true : nil }
        if sender === mouseLatencySwitch { profile.measureMouseLatency = sender.state == .on ? true : nil }
        let revokeWarp = !profile.usesMouseWarp
        let revokeMeasurement = !profile.measuresMouseLatency
        if revokeWarp && revokeMeasurement {
            revokeGameInput()
            profile.clearMouseOptions()
        } else {
            profile.mouseSettingsBundle = activeSourceBundle.isEmpty ? nil : activeSourceBundle
            unbundledMouseOwner = activeSourceBundle.isEmpty ? gameWindowOwner : 0
            if sender.state != .on {
                // Only intersect existing opt-ins. A newly checked draft
                // option must wait for Apply even if its sibling is revoked.
                processor.disableGameInput(warp: revokeWarp, measurement: revokeMeasurement)
                applied.clearMouseOptions(warp: revokeWarp, measurement: revokeMeasurement)
                pendingApply?.clearMouseOptions(warp: revokeWarp, measurement: revokeMeasurement)
            }
        }
        if sender.state != .on, let rule = appRules.rule(for: activeSourceBundle),
           rule.quality.mouseSettingsBundle == activeSourceBundle {
            var saved = rule.quality
            saved.clearMouseOptions(warp: revokeWarp, measurement: revokeMeasurement)
            // Keep the opt-out in memory even if the settings file cannot be written.
            appRules.set(AppRule(bundle: rule.bundle, name: rule.name, profile: saved))
            setAppRules(appRules)
        }
        controlChanged()
    }

    private func updateGameControls() {
        let game = profile.usesLowestLatency
        let prediction = game && profile.liveContent == .predictiveGame
        let window = game && profile.sourceKind == "window"
        let selected = window && gameWindowOwner > 0
        if gameWindowOwner != unbundledMouseOwner { unbundledMouseOwner = 0 }
        let optedIn = selected && mouseSettingsMatch(profile)
        mouseWarpSwitch.state = optedIn && profile.usesMouseWarp ? .on : .off
        mouseLatencySwitch.state = optedIn && profile.measuresMouseLatency ? .on : .off
        gameGoalRow?.isHidden = !game
        if game { selectGameGoal() }
        adaptForecast.state = profile.automaticPrediction == true ? .on : .off
        adaptForecast.isEnabled = profile.usesGamePrediction
        neuralSearchRow?.isHidden = !detailsExpanded || !profile.usesGamePrediction
        neuralSearch.state = profile.neuralMotion == true ? .on : .off
        predictionRow?.isHidden = !prediction
        mouseWarpRow?.isHidden = !window || !prediction
        mouseLatencyRow?.isHidden = !window
        mouseWarpSwitch.isEnabled = selected && profile.usesGamePrediction
        mouseLatencySwitch.isEnabled = selected
        let choose = EnhancementText.t("Select the game window first.", "请先选择游戏窗口。")
        mouseWarpSwitch.toolTip = selected
            ? EnhancementText.t("Uses relative mouse motion only while the selected game is in front. Requires prediction above 0%.",
                                "只在所选游戏位于前台时使用鼠标相对移动量。预测占比需大于 0%。") : choose
        mouseLatencySwitch.toolTip = selected
            ? EnhancementText.t("Times the next original frame after a click. When a still scene changes clearly, also estimates when that change appears. Ongoing motion or rapid clicks may leave no estimate.",
                                "计时到点击后下一张原画上屏。平静画面出现明显变化时，也估算变化上屏的时间。持续运动或连续点击时可能没有估值。") : choose
        let fresh = game && applied.usesLowestLatency && activeSourceKind == profile.sourceKind &&
            processor.resolvedPlan.interpolationActive && LiveFPSOverlay.fresh(stats: lastStats,
                now: ProcessInfo.processInfo.systemUptime, receipt: lastStatsReceipt,
                generation: capture.currentGeneration, config: processor.resolvedPlan.configVersion,
                running: capture.running, paused: capture.paused)
        var lines: [String] = []
        if window && !selected {
            lines.append(choose)
        } else if optedIn && (profile.measuresMouseLatency || profile.usesMouseWarp) {
            lines.append(EnhancementText.t("Samples mouse events only while the selected game is in front.",
                                           "仅在所选游戏位于前台时采样鼠标事件。"))
        }
        if fresh {
            var notes: [String] = []
            if applied.adaptiveGameTarget != nil {
                if lastStats["gameAdaptiveAvailable"] as? Bool == false {
                    notes.append(EnhancementText.t("Adaptive unavailable · 2×", "暂不支持自适应，使用 2×"))
                } else if let hz = lastStats["gameAdaptiveFPS"] as? Double, hz > 0 {
                    notes.append(EnhancementText.t("Target", "目标") + " " + WorkbenchRate.formatted(hz) + " FPS")
                }
            }
            if applied.usesGamePrediction && lastStats["predictionEnabled"] as? Bool == true {
                if applied.adaptiveGameTarget != nil && lastStats["gameAdaptivePredicting"] as? Bool == false {
                    notes.append(EnhancementText.t("Prediction paused at this rate", "当前倍率暂停预测"))
                } else {
                    if applied.adaptPrediction, let value = lastStats["predictionCurrentTarget"] as? Int {
                        notes.append(EnhancementText.t("Prediction target", "当前预测目标") + " " + String(value) + "%")
                    }
                    if applied.useNeuralMotion, let engine = lastStats["motionBackend"] as? String {
                        if engine == "coreml" { notes.append("Core ML") }
                        if engine == "metal" { notes.append(EnhancementText.t("Using Metal", "当前使用 Metal")) }
                    }
                    if applied.usesMouseWarp, mouseSettingsMatch(applied), let state = lastStats["mouseTurnState"] as? String {
                        switch state {
                        case "learning": notes.append(EnhancementText.t("Learning turn speed", "正在学习转向速度"))
                        case "tracking": notes.append(EnhancementText.t("Turn assist active", "转向补偿生效中"))
                        case "cursor": notes.append(EnhancementText.t("Turn assist paused", "画面未跟随鼠标，暂停补偿"))
                        case "turning": notes.append(EnhancementText.t("Turn protection", "急转保护中"))
                        default: break
                        }
                    }
                }
            }
            if !notes.isEmpty { lines.append(notes.joined(separator: " · ")) }
            let text = GameFrameMetrics.text(lastStats, measure: applied.measuresMouseLatency && mouseSettingsMatch(applied))
            if !text.isEmpty { lines.append(text) }
        }
        let detail = lines.joined(separator: "\n")
        if gameMetricsLabel.stringValue != detail { gameMetricsLabel.stringValue = detail }
        gameMetricsLabel.isHidden = detail.isEmpty
    }

    private func updateDetails() {
        updateGameControls()
        let low = profile.interpolationEngineID == "apple.lowlatency"
        engineRow?.isHidden = !detailsExpanded
        interpolationQualityRow?.isHidden = !detailsExpanded || qualityPopup.numberOfItems < 2
        lowLatencySizeRow?.isHidden = !detailsExpanded || !low || profile.sourceKind == "file" || profile.usesGamePrediction
        let label = EnhancementText.t("Engine & quality", "引擎与画质")
        let engine = enginePopup.titleOfSelectedItem ?? ""
        let quality: String
        if low { quality = profile.sourceKind != "file" && !profile.usesGamePrediction && profile.lowLatencyProcessingPreset == 720 ? "720p" : "" }
        else { quality = qualityPopup.titleOfSelectedItem ?? "" }
        let summary = [engine, quality].filter { !$0.isEmpty }.joined(separator: " · ")
        let value = detailsExpanded ? "" : summary
        if detailsToggle.title != label || detailsValue.stringValue != value || detailsToggle.state != (detailsExpanded ? .on : .off) {
            detailsToggle.title = label
            detailsToggle.state = detailsExpanded ? .on : .off
            detailsValue.stringValue = value
            detailsToggle.image = NSImage(systemSymbolName: detailsExpanded ? "chevron.down" : "chevron.right", accessibilityDescription: nil)
            detailsToggle.setAccessibilityLabel([label, value].filter { !$0.isEmpty }.joined(separator: ", "))
            detailsToggle.setAccessibilityExpanded(detailsExpanded)
        }
        let phase = low ? lowLatencyPhaseText() : (profile.interpolationEngineID == "apple.frc"
            ? EnhancementText.t("Frame-rate conversion can add delay.", "帧率转换可能增加延迟。") : "")
        if phaseLabel.stringValue != phase { phaseLabel.stringValue = phase }
        if phaseLabel.isHidden != phase.isEmpty { phaseLabel.isHidden = phase.isEmpty }
    }

    /// What the upscaler would get: the size captured now, or the movie's own.
    private func scaleSourceSize() -> (width: Int, height: Int)? {
        if profile.sourceKind == "file" {
            guard let size = selectedFilePlayer()?.workbenchSourceSize, size.0 > 0, size.1 > 0 else { return nil }
            return size
        }
        guard capture.running, activeSourceKind == profile.sourceKind, !resizesSource(profile),
              let geometry = capture.latestFrameGeometrySnapshot()?.geometry,
              let w = geometry["bufferWidth"] as? Int, let h = geometry["bufferHeight"] as? Int, w > 0, h > 0 else { return nil }
        return (w, h)
    }

    /// Disable incompatible sizes while keeping the saved choice visible.
    private func refreshScaleChoices() {
        let source = scaleSourceSize()
        let realtime = profile.selectedScaler == "apple.low-sr" && SPAppleLowLatencySR.isSupported()
        let fileMetalFX = profile.sourceKind == "file" && profile.selectedScaler == ScalerSelection.metalFX
        let key = "\(EnhancementText.chinese) \(realtime) \(fileMetalFX) \(source?.width ?? 0)×\(source?.height ?? 0) \(profile.sourceKind) \(profile.manualSRInput)"
        guard key != scaleChoicesKey else { return }
        scaleChoicesKey = key
        let shape = source ?? (1920, 1080)
        func input(_ preset: Int) -> NSSize {
            SPAppleLowLatencySR.inputSize(width: Int32(shape.width), height: Int32(shape.height), preset: Int32(preset))
        }
        func choose(_ item: NSMenuItem?, _ possible: Bool) {
            item?.isEnabled = possible
            item?.toolTip = possible ? nil : (fileMetalFX
                ? EnhancementText.t("Keep the original aspect ratio and choose 1× to 2×.", "请保持原画比例，选择 1 到 2 倍的尺寸。")
                : EnhancementText.t("The real-time upscaler can't do this size here.", "实时超分在这里做不了这个尺寸。"))
        }
        for (index, preset) in [0, 480, 720, 1080].enumerated() {
            let size = input(preset)
            // Before a source is chosen, its own size is unknown.
            choose(srInputPopup.item(at: index), !realtime || (preset == 0 && source == nil)
                || SPAppleLowLatencySR.automaticOutput(width: Int32(size.width), height: Int32(size.height)).width > 0)
        }
        // A movie goes in whole when the output size is set by hand. Setting it also ends Efficient's smaller input.
        let from = profile.sourceKind == "file" ? NSSize(width: shape.width, height: shape.height)
            : input(profile.manualSRInput)
        for (index, size) in [(1, NSSize(width: 1280, height: 720)), (2, NSSize(width: 1920, height: 1080)), (3, NSSize(width: 2560, height: 1440))] {
            if fileMetalFX, let source {
                choose(sizePopup.item(at: index), ScalerSelection.allowsFileMetalFX(
                    source: source, width: Int(size.width), height: Int(size.height)))
                continue
            }
            let factor = size.width / max(from.width, 1)
            choose(sizePopup.item(at: index), !realtime || (from.height * factor == size.height
                && SPAppleLowLatencySR.sessionWidth(width: Int32(from.width), height: Int32(from.height), scale: Float(factor)) > 0))
        }
    }

    private func realtimeScaleHint() -> String {
        let efficient = profile.usesEfficientScaling
        let file = profile.sourceKind == "file"
        let preserve = profile.preservesAppleSRInput
        let auto = profile.outputWidth == 0 && profile.outputHeight == 0
        let fallback: String
        if efficient {
            fallback = EnhancementText.t("Up to 480p input. Saves GPU work at the cost of detail.", "输入最高 480p，降低显卡负担，细节会减少。")
        } else if preserve && auto {
            fallback = file
                ? EnhancementText.t("Upscales from the original size. If this Mac can't keep up, playback keeps the original size.",
                                    "从原片尺寸尝试超分。若跟不上播放，保留原尺寸。")
                : EnhancementText.t("Uses the captured size, aligned to 4 pixels. Skips upscaling if needed.",
                                    "用采集原图尝试超分，宽高按 4 像素对齐。必要时保留原尺寸。")
        } else {
            fallback = EnhancementText.t("Automatic keeps the original size when upscaling would add no pixels.", "自动模式仅在能放大时超分，否则保留原尺寸。")
        }
        guard profile.scaleEnabled else { return fallback }
        let spatialFallback = profile.canUseSpatialFallback && ScalerSelection.supportsMetalFX
        if spatialFallback, capture.running, applied.canUseSpatialFallback,
           processor.resolvedPlan.committed, processor.resolvedPlan.scaleActive,
           processor.resolvedPlan.scaleEngineID == ScalerSelection.metalFX {
            return EnhancementText.t("Apple super resolution couldn't keep up. Using MetalFX spatial upscaling.",
                                     "苹果超分跟不上播放，已改用 MetalFX 空间缩放。")
        }
        guard let source = scaleSourceSize() else {
            if preserve && spatialFallback {
                return EnhancementText.t("Uses the captured size, aligned to 4 pixels. May switch to MetalFX if Apple SR can't keep up.",
                                         "用采集原图尝试超分，宽高按 4 像素对齐。若跟不上播放，可改用 MetalFX。")
            }
            return !preserve && profile.effectiveSRInput == -1
                ? EnhancementText.t("Automatic may reduce the captured size to keep up. Some detail may be lost.",
                                    "自动档可按负载缩小超分输入，细节可能减少。")
                : fallback
        }
        func automatic(_ preset: Int) -> (input: NSSize, output: NSSize) {
            let input = SPAppleLowLatencySR.inputSize(width: Int32(source.0), height: Int32(source.1), preset: Int32(preset))
            let width = Int32(input.width), height = Int32(input.height)
            return (input, efficient ? SPAppleLowLatencySR.efficientOutput(width: width, height: height)
                                     : SPAppleLowLatencySR.automaticOutput(width: width, height: height))
        }
        // File SR keeps the decoded dimensions exactly. Live SR accepts 4-pixel alignment.
        // Neither protected path may substitute a smaller preset during preflight.
        let size = "\(source.0)×\(source.1)"
        let original = EnhancementText.t("Keeping \(size). Upscaling will be skipped.", "保留 \(size)，自动跳过超分。")
        if preserve && auto {
            let (input, output) = automatic(0)
            if file && (source.0 > 1920 || source.1 > 1080 || Int(input.width) != source.0 || Int(input.height) != source.1) {
                return original
            }
            guard Int(output.width) > source.0 || Int(output.height) > source.1 else { return original }
            let from = "\(Int(input.width))×\(Int(input.height))", to = "\(Int(output.width))×\(Int(output.height))"
            let alignment = Int(input.width) == source.0 && Int(input.height) == source.1
                ? "" : EnhancementText.t("Aligned to 4 pixels. ", "宽高按 4 像素对齐。")
            return alignment + (spatialFallback
                ? EnhancementText.t("Tries \(from) → \(to). May switch to MetalFX if Apple SR can't keep up.",
                                    "尝试 \(from) → \(to)。若跟不上播放，可改用 MetalFX。")
                : EnhancementText.t("Tries \(from) → \(to). Keeps the original size if Apple SR can't keep up.",
                                    "尝试 \(from) → \(to)。若跟不上播放，保留原尺寸。"))
        }
        var wanted = profile.effectiveSRInput
        if wanted == -1 {
            let standard = automatic(720).output, larger = automatic(1080).output
            wanted = standard.width <= CGFloat(source.0) && standard.height <= CGFloat(source.1)
                && (larger.width > CGFloat(source.0) || larger.height > CGFloat(source.1)) ? 1080 : 720
        }
        let presets = efficient ? [wanted] : [wanted, 1080, 720].filter { wanted == 0 || $0 <= wanted }
        let (input, output) = auto ? presets.lazy.map(automatic).first { $0.output.width > 0 } ?? automatic(wanted)
            : (file ? NSSize(width: source.0, height: source.1) : automatic(wanted).input,
               NSSize(width: profile.outputWidth, height: profile.outputHeight))
        guard input.width > 0, input.height > 0 else { return fallback }
        guard output.width > 0 && output.height > 0 else {
            return EnhancementText.t("This picture size can't be upscaled.", "这个画面尺寸不能超分。")
        }
        if auto && !efficient && Int(output.width) <= source.0 && Int(output.height) <= source.1 { return original }
        let width = Int32(input.width), height = Int32(input.height)
        let from = "\(width)×\(height)", to = "\(Int(output.width))×\(Int(output.height))"
        if spatialFallback && wanted == 1080 {
            return EnhancementText.t("Tries \(from) → \(to). May use MetalFX spatial upscaling if Apple super resolution is too slow.",
                                     "尝试从 \(from) 放大到 \(to)。若苹果超分跟不上播放，可改用 MetalFX 空间缩放。")
        }
        // Two halves for each picture may be too much. Then a smaller input or the original size follows.
        if auto && !efficient && SPAppleLowLatencySR.sessionWidth(width: width, height: height, scale: Float(output.width / input.width)) < width {
            return EnhancementText.chinese
                ? "按 \(from) 放大到 \(to)。这台 Mac 跟不上播放时，会改用更小的输入，或保留原尺寸。"
                : "Upscales \(from) to \(to). If this Mac can't keep up, it uses a smaller input or keeps the original size."
        }
        if Int(width) < source.0 || Int(height) < source.1 {
            if preserve {
                return EnhancementText.t("Aligned to 4 pixels. SR input → target  \(from) → \(to)", "宽高按 4 像素对齐。超分输入与目标  \(from) → \(to)")
            }
            return EnhancementText.chinese
                ? "先缩至 \(from)，再放大到 \(to)，细节会减少。"
                : "Reduced to \(from) before upscaling to \(to). Some detail is lost."
        }
        return EnhancementText.t("SR input → target", "超分输入与目标") + "  \(from) → \(to)"
    }

    private func applyModeVisibility() {
        lookGroup?.isHidden = profile.sourceKind == "file"
        let liveLowLatency = profile.interpolationEngineID == "apple.lowlatency" && profile.sourceKind != "file"
        contentRow?.isHidden = !liveLowLatency
        // Turning interpolation on goes through controlChanged, not reloadQualityItems.
        contentPopup.isEnabled = profile.interpolationEnabled
        lowLatencySizePopup.isEnabled = profile.interpolationEnabled
        captureCapPopup.isEnabled = !profile.usesAutomaticVideoCadence
        captureCapPopup.selectItem(at: profile.usesAutomaticVideoCadence ? 2 : (["auto": 0, "30": 1, "60": 2][profile.captureLimit] ?? 0))
        sizePopup.item(at: 6)?.isHidden = profile.selectedScaler != "apple.low-sr"
        sizePopup.isEnabled = profile.selectedScaler != ScalerSelection.animation && !profile.usesSpatialScaler
        refreshScaleChoices()
        srInputPopup.lastItem?.title = profile.preservesLiveVideoDetail
            ? EnhancementText.t("Auto (preserve detail)", "自动（保留细节）")
            : EnhancementText.t("Auto (adaptive)", "自动（按负载调整）")
        srInputPopup.lastItem?.isHidden = !profile.allowsAutomaticInput
        srInputRow?.isHidden = profile.sourceKind == "file" || profile.usesEfficientScaling || profile.usesSpatialScaler
        if WorkbenchDimensionPolicy.output(profile) == nil {
            srInputHint.stringValue = WorkbenchDimensionPolicy.advice
        } else if profile.hasFileSpatialScaler {
            if profile.selectedScaler == ScalerSelection.metalFX, profile.outputWidth > 0 {
                if let source = scaleSourceSize(), !ScalerSelection.allowsFileMetalFX(
                    source: source, width: profile.outputWidth, height: profile.outputHeight) {
                    srInputHint.stringValue = EnhancementText.t("This size won’t work. Keep the original aspect ratio and choose 1× to 2×, up to 3840×2160.",
                                                                "该尺寸不可用。请保持原画比例，选择 1 到 2 倍尺寸，最高 3840×2160。")
                } else {
                    srInputHint.stringValue = EnhancementText.t("Keep the original aspect ratio and choose 1× to 2×, up to 3840×2160.",
                                                                "保持原画比例，可选 1 到 2 倍尺寸，最高 3840×2160。")
                }
            } else {
                srInputHint.stringValue = EnhancementText.t("Automatic enlarges up to 2× within 3840×2160. Larger pictures stay at their original size.",
                                                            "自动放大最高 2 倍，输出不超过 3840×2160。已达到上限时保留原尺寸。")
            }
        } else if profile.selectedScaler == ScalerSelection.integer {
            srInputHint.stringValue = EnhancementText.t("Doubles pixels without blending. Keeps the original size if 2× exceeds 3840×2160.",
                                                       "按整数放大 2 倍，像素之间不混色。超过 3840×2160 时保留原尺寸。")
        } else if profile.usesSpatialScaler {
            srInputHint.stringValue = EnhancementText.t("Uses the captured picture at full size and enlarges it up to 2× within 3840×2160.",
                                                        "直接用采集原图放大，最大 2 倍，输出不超过 3840×2160。")
        } else if profile.selectedScaler == "apple.video-sr" {
            // A size set by hand is kept, so only automatic sizes can switch.
            let automatic = profile.outputWidth == 0 && profile.outputHeight == 0
            srInputHint.stringValue = (profile.sourceKind == "file" ? "" : EnhancementText.t("Turn off frame generation first. ", "请先关闭补帧。"))
                + EnhancementText.t("May reduce large inputs and download a system model.", "可能先缩小大画面、下载系统模型。")
                + (automatic ? EnhancementText.t(" Switches to Apple real-time super resolution if this Mac can't keep up.", "这台 Mac 跟不上播放时，会改用苹果实时超分。") : "")
        } else if profile.selectedScaler == ScalerSelection.animation {
            srInputHint.stringValue = EnhancementText.t("Enlarges to 2×. A picture that is already large enough keeps its size. Switches to Apple real-time super resolution if this Mac can't keep up.",
                                                        "放大到 2 倍，画面已经够大时保留原尺寸。这台 Mac 跟不上播放时，会改用苹果实时超分。")
        } else {
            srInputHint.stringValue = realtimeScaleHint()
        }
        windowShortcutGroup?.isHidden = profile.sourceKind != "window"
        sourceWindowRow?.isHidden = profile.sourceKind != "window" || capture.region != nil
        sourceWindowPopup.isEnabled = profile.sourceKind == "window" && profile.scaleEnabled
        sourceWindowHint.isHidden = profile.sourceKind != "window" || capture.region != nil || (profile.scaleEnabled && profile.sourceWindowPreset == 0)
        sourceWindowHint.stringValue = profile.scaleEnabled
            ? EnhancementText.t("Use a dedicated or picture-in-picture video window; the video must fill the captured window.", "请使用独立或画中画视频窗口；视频须铺满采集画面。")
            : EnhancementText.t("Scaling is off; the saved window size is not applied.", "缩放已关闭；已保存的窗口尺寸不会应用。")
        srInputPopup.isEnabled = profile.sourceKind != "file"
        let help = profile.preservesAppleSRInput
            ? EnhancementText.t("Apple SR starts from the captured size, aligned to 4 pixels. A manual input cap can reduce detail in original frames.",
                                "苹果实时超分从采集尺寸开始，宽高按 4 像素对齐。手动限制超分输入可能减少原帧细节。")
            : EnhancementText.t("This sets the captured size used for scaling. Smaller inputs can reduce detail in original frames.",
                                "此选项设置缩放前的采集画面尺寸。输入越小，原帧细节可能越少。")
        srInputHelp.toolTip = help
        srInputPopup.toolTip = help
        fullscreenRow?.isHidden = profile.sourceKind != "file"
        fullscreenCheck.isEnabled = profile.sourceKind == "file"
        fullscreenCheck.state = profile.outputFullscreen ? .on : .off
        let editable = WorkbenchDimensionPolicy.editable(sizeIndex: sizePopup.indexOfSelectedItem, scaleEnabled: scaleSwitch.state == .on)
        for (field, value) in [(widthField, profile.outputWidth), (heightField, profile.outputHeight)] {
            if field.isEditable != editable { field.isEditable = editable }
            if field.isSelectable != editable { field.isSelectable = editable }
            if field.currentEditor() == nil { field.stringValue = WorkbenchDimensionPolicy.text(value) }
        }
        // Width and height are only entered for a custom output size; presets name their size.
        dimensionRow?.isHidden = !editable
        sizePopup.item(at: 0)?.title = EnhancementText.t("Automatic", "自动")
        sizePopup.item(at: 5)?.title = profile.usesSpatialScaler || profile.hasFileSpatialScaler
            ? EnhancementText.t("Automatic (up to 2×)", "自动（最高 2 倍）")
            : EnhancementText.t("Automatic (supported factor)", "自动（支持的倍率）")
        let showDenoising = profile.scaleEnabled && profile.selectedScaler == ScalerSelection.metalFX
        scaleQualityRow?.isHidden = !showDenoising
        if showDenoising {
            // An automatic plan already at the 4K limit keeps the source,
            // so there is no MetalFX pass to filter. Keep the saved level.
            let automatic = profile.usesSpatialScaler || (profile.outputWidth == 0 && profile.outputHeight == 0)
            let capped = automatic && (scaleSourceSize().map { $0.width >= 3840 || $0.height >= 2160 } ?? false)
            scaleQualityPopup.isEnabled = !capped
            scaleQualityPopup.toolTip = capped ? srInputHint.stringValue : nil
        }
        scaleQualityPopup.selectItem(at: ScalerSelection.denoisingLevels.firstIndex(of: profile.metalFXDenoising) ?? 0)
        filePriorityRow?.isHidden = !profile.canChooseFilePriority
        filePriorityHint.isHidden = !profile.canChooseFilePriority
        if profile.canChooseFilePriority {
            let hint: String
            switch profile.filePriority {
            case "quality":
                filePriorityPopup.selectItem(at: 1)
                hint = EnhancementText.t("Keeps detail in added frames and limits display matching to 2×.", "优先保留补帧细节，匹配屏幕时最多补到 2 倍帧率。")
            case "smooth":
                filePriorityPopup.selectItem(at: 2)
                hint = EnhancementText.t("Added frames may use a lower resolution to keep up. Scaling is set separately.", "为保持流畅，补帧可降低新增帧的计算分辨率。原帧按缩放设置处理。")
            default:
                filePriorityPopup.selectItem(at: 0)
                hint = EnhancementText.t("Keeps detail in added frames and adjusts to the playback load.", "优先保留补帧细节，按播放负载自动调整。")
            }
            filePriorityPopup.toolTip = hint
            filePriorityHint.stringValue = hint
        }
        refreshWindowPresentation()
        let fixed = multiplierControl.selectedSegment >= 0
            && multiplierControl.tag(forSegment: multiplierControl.selectedSegment) == WorkbenchRate.fixedTag
        targetRateRow?.isHidden = !fixed
        customRateRow?.isHidden = !fixed || fpsPopup.indexOfSelectedItem != WorkbenchRate.presets.count
        multiplierRow?.isHidden = multiplierControl.segmentCount == 1 || profile.adaptiveGameTarget != nil
        updateDetails()
        updateRateSummary()
        scaleBody?.isHidden = scaleSwitch.state != .on
        framesBody?.isHidden = interpolationSwitch.state != .on
        refreshFormLabels()
    }

    @objc private func pendingTextChanged(_ notification: Notification) {
        guard (countdown.active || delayedWindowSelection || filePreparing), let field = notification.object as? NSTextField,
              [widthField, heightField, fpsNum, fpsDen].contains(where: { $0 === field }) else { return }
        cancelCountdown()
    }

    @objc private func openProjectLink(_ sender: Any) {
        guard let key = (sender as? NSUserInterfaceItemIdentification)?.identifier?.rawValue,
              let value = Bundle.main.object(forInfoDictionaryKey: key) as? String,
              var components = URLComponents(string: value), components.scheme == "https" else { return }
        if key == "ODFFeedbackURL" {
            var context = URLComponents()
            context.queryItems = [
                URLQueryItem(name: "version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String),
                URLQueryItem(name: "system", value: ProcessInfo.processInfo.operatingSystemVersionString),
                URLQueryItem(name: "lang", value: EnhancementText.chinese ? "zh" : "en"),
            ]
            components.percentEncodedFragment = context.percentEncodedQuery
        }
        if let url = components.url { NSWorkspace.shared.open(url) }
    }

#if !SP_APP_STORE
    private let automaticUpdateControl = NSSwitch()
    private let checkUpdateButton = NSButton()
    private let installedVersionLabel = NSTextField(labelWithString: "")
    private let latestVersionLabel = NSTextField(labelWithString: "")
    private let lastCheckLabel = NSTextField(labelWithString: "")

    private func updateSettingsGroup() -> NSView {
        checkUpdateButton.bezelStyle = .rounded
        checkUpdateButton.target = self
        checkUpdateButton.action = #selector(checkForUpdates)
        automaticUpdateControl.controlSize = .small
        automaticUpdateControl.target = self
        automaticUpdateControl.action = #selector(automaticChecksChanged)
        let automatic = NSTextField(labelWithString: EnhancementText.t("Automatically check for updates", "自动检查更新"))
        for field in [installedVersionLabel, latestVersionLabel, lastCheckLabel] {
            field.lineBreakMode = .byTruncatingTail
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        for field in [latestVersionLabel, lastCheckLabel] {
            field.font = WorkbenchStyle.captionFont
            field.textColor = .secondaryLabelColor
        }
        func row(_ title: NSTextField, _ detail: NSTextField, _ action: NSView) -> NSView {
            let fields = column([title, detail], spacing: 3)
            let line = NSStackView(views: [fields, action])
            line.alignment = .centerY
            line.distribution = .fill
            fields.setHuggingPriority(.init(1), for: .horizontal)
            action.setContentHuggingPriority(.required, for: .horizontal)
            action.setContentCompressionResistancePriority(.required, for: .horizontal)
            return FormRow(line, padding: 9)
        }
        return formGroup([row(installedVersionLabel, latestVersionLabel, checkUpdateButton),
                          row(automatic, lastCheckLabel, automaticUpdateControl)])
    }

    private func refreshUpdateSettings() {
        guard SPSoftwareUpdater.isConfigured, checkUpdateButton.superview != nil else { return }
        installedVersionLabel.stringValue = EnhancementText.t("Current version", "当前版本") + " " + SPSoftwareUpdater.currentVersion
        let available = SPSoftwareUpdater.hasAvailableUpdate
        if let latest = SPSoftwareUpdater.latestVersion {
            latestVersionLabel.stringValue = EnhancementText.t("Latest version", "最新版本") + " " + latest
        } else {
            latestVersionLabel.stringValue = EnhancementText.t("Latest version unknown", "最新版本未知")
        }
        latestVersionLabel.textColor = available ? .labelColor : .secondaryLabelColor
        if SPSoftwareUpdater.isChecking {
            lastCheckLabel.stringValue = EnhancementText.t("Checking for updates…", "正在检查更新…")
        } else if let date = SPSoftwareUpdater.lastCheckDate {
            let result = SPSoftwareUpdater.lastCheckFailed
                ? EnhancementText.t("Check failed", "检查失败") : EnhancementText.t("Last checked", "上次检查")
            lastCheckLabel.stringValue = result + " " + DateFormatter.localizedString(from: date, dateStyle: .short, timeStyle: .short)
        } else {
            lastCheckLabel.stringValue = SPSoftwareUpdater.lastCheckFailed
                ? EnhancementText.t("Check failed", "检查失败") : EnhancementText.t("Never checked", "尚未检查")
        }
        for field in [installedVersionLabel, latestVersionLabel, lastCheckLabel] { field.toolTip = field.stringValue }
        checkUpdateButton.title = available ? EnhancementText.t("View Update…", "查看更新…")
            : EnhancementText.t("Check for Updates…", "检查更新…")
        checkUpdateButton.isEnabled = SPSoftwareUpdater.canCheckForUpdates
        automaticUpdateControl.setAccessibilityLabel(EnhancementText.t("Automatically check for updates", "自动检查更新"))
        automaticUpdateControl.state = SPSoftwareUpdater.automaticChecksEnabled ? .on : .off
    }

    @objc private func automaticChecksChanged() {
        SPSoftwareUpdater.setAutomaticChecks(automaticUpdateControl.state == .on)
        refreshUpdateSettings()
    }
#endif

    @objc private func showSettings() {
        if settingsWindow == nil {
            let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 484, height: 260),
                                 styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            let stack = settingsContent()
            let scroll = scrolled(stack, inset: WorkbenchStyle.edge)
            scroll.translatesAutoresizingMaskIntoConstraints = true
            scroll.autoresizingMask = [.width, .height]
            panel.contentView = scroll
            settingsStack = stack
            settingsWindow = panel
            // The login item can also change in System Settings.
            NotificationCenter.default.addObserver(self, selector: #selector(refreshBackgroundControls),
                                                   name: NSWindow.didBecomeKeyNotification, object: panel)
        }
        settingsWindow?.title = EnhancementText.t("Settings", "设置")
        settingsWindow?.appearance = window?.appearance
        refreshSettingsLanguage()
        let seconds = EnhancementDelayPreference.seconds(in: .standard)
        enhancementDelayCustomSelected = !EnhancementDelayPreference.presets.contains(seconds)
        refreshEnhancementDelayControls()
        if settingsWindow?.isVisible == false { settingsWindow?.center() }
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func settingsContent() -> NSStackView {
        func setting(_ title: String, symbol: String, control: NSView, detail: NSView? = nil) -> NSView {
            let icon = NSImageView()
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            icon.symbolConfiguration = .init(pointSize: 14, weight: .regular)
            icon.contentTintColor = .secondaryLabelColor
            icon.widthAnchor.constraint(equalToConstant: 20).isActive = true
            icon.setAccessibilityElement(false)

            let label = NSTextField(labelWithString: title)
            if let segments = control as? NSSegmentedControl {
                segments.segmentDistribution = .fillEqually
                segments.segmentStyle = .rounded
                segments.widthAnchor.constraint(equalToConstant: 276).isActive = true
            }
            let line = NSStackView(views: [icon, label, NSView(), control])
            line.alignment = .centerY
            line.spacing = 8
            let body = detail.map { column([line, $0], spacing: 8) } ?? line
            return FormRow(body, padding: 10)
        }

        enhancementDelayControl.target = self
        enhancementDelayControl.action = #selector(enhancementDelayChanged)
        enhancementDelayField.alignment = .right
        enhancementDelayField.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        enhancementDelayField.widthAnchor.constraint(equalToConstant: 48).isActive = true
        enhancementDelayField.delegate = self
        enhancementDelayStepper.minValue = 1
        enhancementDelayStepper.maxValue = 20
        enhancementDelayStepper.increment = 1
        enhancementDelayStepper.target = self
        enhancementDelayStepper.action = #selector(enhancementDelayStepped)
        let customLabel = NSTextField(labelWithString: EnhancementText.t("Seconds (1–20)", "秒数（1–20）"))
        customLabel.textColor = .secondaryLabelColor
        customLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        enhancementDelayCustomRow.orientation = .horizontal
        enhancementDelayCustomRow.alignment = .centerY
        enhancementDelayCustomRow.spacing = 8
        for view in [NSView(), customLabel, enhancementDelayField, enhancementDelayStepper] {
            enhancementDelayCustomRow.addArrangedSubview(view)
        }
        languageDetail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        languageDetail.textColor = .secondaryLabelColor
        languageDetail.alignment = .right

        let interface = formGroup([
            setting(EnhancementText.t("Appearance", "外观"), symbol: "circle.lefthalf.filled", control: appearanceControl),
            setting(EnhancementText.t("Language", "语言"), symbol: "globe", control: languageControl, detail: languageDetail),
        ])
        let countdown = formGroup([
            setting(EnhancementText.t("Countdown", "倒计时"), symbol: "timer", control: enhancementDelayControl, detail: enhancementDelayCustomRow),
        ])
        viewerModeControl.target = self
        viewerModeControl.action = #selector(viewerModeChanged)
        viewerModeDetail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        viewerModeDetail.textColor = .secondaryLabelColor
        viewerModeDetail.alignment = .right
        let overlay = formGroup([
            setting(EnhancementText.t("Control bar", "右上角控制条"), symbol: "rectangle.topthird.inset.filled",
                    control: viewerModeControl, detail: viewerModeDetail),
            setting(EnhancementText.t("Game controls", "游戏控制"), symbol: "gamecontroller", control: gameShortcut.makeSettingsControl()),
            setting(EnhancementText.t("Exit shortcut", "退出增强快捷键"), symbol: "keyboard", control: exitShortcut.makeSettingsControl(), detail: EnhancementExitShortcut.shortcutGuide()),
        ])
        for (control, action) in [(loginControl, #selector(loginLaunchChanged)), (dockControl, #selector(dockIconChanged))] {
            control.controlSize = .small
            control.target = self
            control.action = action
        }
        let background = formGroup([
            setting(EnhancementText.t("Open at login", "登录时打开"), symbol: "power", control: loginControl),
            setting(EnhancementText.t("Hide Dock icon when no window is open", "没有窗口时隐藏程序坞图标"), symbol: "dock.rectangle", control: dockControl),
        ])
        var sections: [NSView] = [interface, background, countdown, overlay]
#if !SP_APP_STORE
        if SPSoftwareUpdater.isConfigured { sections.insert(updateSettingsGroup(), at: 1) }
        if SPActivityPrivacy.shared != nil {
            let privacy = button(L("privacy.activity.manage"), #selector(openPrivacy))
            privacy.image = NSImage(systemSymbolName: "hand.raised", accessibilityDescription: "")
            privacy.setAccessibilityLabel(privacy.title)
            privacy.imagePosition = .imageLeading
            let row = NSStackView(views: [privacy, NSView()])
            sections.append(row)
        }
#endif
        sections.append(settingsAboutRow())
        return column(sections, spacing: WorkbenchStyle.groupSpacing)
    }

#if !SP_APP_STORE
    @objc private func openPrivacy() {
        SPActivityPrivacy.shared?.showPrivacy(in: settingsWindow)
    }
#endif

    private func settingsAboutRow() -> NSView {
        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.wantsLayer = true
        icon.layer?.cornerRadius = 8
        icon.layer?.cornerCurve = .continuous
        icon.layer?.masksToBounds = true
        icon.setAccessibilityElement(false)
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 36),
            icon.heightAnchor.constraint(equalToConstant: 36),
        ])
        let name = NSTextField(labelWithString: "OpenDuckFrame")
        name.font = WorkbenchStyle.brandFont
        let version = NSTextField(labelWithString: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
        version.font = WorkbenchStyle.captionFont
        version.textColor = .secondaryLabelColor
        let about = column([name, version], spacing: 1)
#if !SP_APP_STORE
        version.isHidden = SPSoftwareUpdater.isConfigured
#endif
        let footer = NSStackView(views: [icon, about, NSView()])
        footer.alignment = .centerY
        footer.spacing = 6
        for (title, key) in [(EnhancementText.t("Website", "官网"), "ODFWebsiteURL"),
                             ("GitHub", "ODFRepositoryURL"),
                             (EnhancementText.t("Feedback", "反馈"), "ODFFeedbackURL")] {
            let link = button(title, #selector(openProjectLink(_:)))
            link.controlSize = .small
            link.identifier = NSUserInterfaceItemIdentifier(key)
            footer.addArrangedSubview(link)
        }
        return footer
    }

    @objc private func refreshBackgroundControls() {
        loginControl.state = LoginLaunch.enabled ? .on : .off
        dockControl.state = DockIcon.hidesWithoutWindows ? .on : .off
        loginControl.setAccessibilityLabel(EnhancementText.t("Open at login", "登录时打开"))
        dockControl.setAccessibilityLabel(EnhancementText.t("Hide Dock icon when no window is open", "没有窗口时隐藏程序坞图标"))
    }

    @objc private func loginLaunchChanged() {
        do {
            if try !LoginLaunch.set(loginControl.state == .on) {
                showQuickNotice(EnhancementText.t("Allow OpenDuckFrame under Login Items to finish.", "请在「登录项」里允许小黄鸭"), duration: 5)
            }
        } catch {
            showQuickNotice(EnhancementText.t("Couldn't change this setting. Move OpenDuckFrame to Applications and try again.",
                                              "没能改成。请先把小黄鸭放进「应用程序」再试"), duration: 5)
        }
        refreshBackgroundControls()
    }

    @objc private func dockIconChanged() { DockIcon.hidesWithoutWindows = dockControl.state == .on }

    private func fitSettingsWindow() {
        guard let panel = settingsWindow, let content = panel.contentView, let stack = settingsStack else { return }
        content.layoutSubtreeIfNeeded()
        let height = ceil(stack.fittingSize.height) + 2 * WorkbenchStyle.edge
        var frame = panel.frameRect(forContentRect: NSRect(x: 0, y: 0, width: content.frame.width, height: height))
        let screen = panel.screen ?? window?.screen ?? NSScreen.main
        if let screen { frame.size.height = min(frame.height, screen.visibleFrame.height) }
        guard frame.height != panel.frame.height else { return }
        frame.origin = NSPoint(x: panel.frame.minX, y: panel.frame.maxY - frame.height)
        panel.setFrame(panel.constrainFrameRect(frame, to: screen), display: true)
    }

    private func refreshEnhancementDelayControls() {
        let seconds = EnhancementDelayPreference.seconds(in: .standard)
        enhancementDelayControl.selectedSegment = enhancementDelayCustomSelected ? 3 : (EnhancementDelayPreference.presets.firstIndex(of: seconds) ?? 3)
        enhancementDelayField.stringValue = String(seconds)
        enhancementDelayStepper.integerValue = seconds
        enhancementDelayCustomRow.isHidden = !enhancementDelayCustomSelected
        fitSettingsWindow()
    }

    private func saveEnhancementDelay(_ seconds: Int) {
        cancelCountdown()
        EnhancementDelayPreference.set(seconds, in: .standard)
        refreshEnhancementDelayControls()
    }

    @objc private func enhancementDelayChanged() {
        let index = enhancementDelayControl.selectedSegment
        settingsWindow?.makeFirstResponder(nil)
        enhancementDelayCustomSelected = index == 3
        if enhancementDelayCustomSelected {
            refreshEnhancementDelayControls()
            settingsWindow?.makeFirstResponder(enhancementDelayField)
            enhancementDelayField.selectText(nil)
        } else if EnhancementDelayPreference.presets.indices.contains(index) {
            saveEnhancementDelay(EnhancementDelayPreference.presets[index])
        }
    }

    @objc private func enhancementDelayStepped() {
        saveEnhancementDelay(enhancementDelayStepper.integerValue)
    }

    @objc private func viewerModeChanged() {
        let index = viewerModeControl.selectedSegment
        guard ViewerControlMode.allCases.indices.contains(index) else { return }
        viewerControlMode = ViewerControlMode.allCases[index]
        viewerControlMode.save()
        refreshViewerControlSettings()
        if capture.running { updateTargetPanels() }
    }

    private func refreshViewerControlSettings() {
        viewerModeControl.setAccessibilityLabel(EnhancementText.t("Top-right control bar", "右上角控制条"))
        viewerModeControl.setLabel(EnhancementText.t("Always", "常显"), forSegment: 0)
        viewerModeControl.setLabel(EnhancementText.t("Auto-hide", "半隐藏"), forSegment: 1)
        viewerModeControl.setLabel(EnhancementText.t("Hidden", "完全隐藏"), forSegment: 2)
        viewerModeControl.selectedSegment = ViewerControlMode.allCases.firstIndex(of: viewerControlMode) ?? 1
        switch viewerControlMode {
        case .always:
            viewerModeDetail.stringValue = EnhancementText.t("Keep the controls visible in the top right.", "增强时，控制条始终显示在右上角。")
        case .corner:
            viewerModeDetail.stringValue = EnhancementText.t("Hover over the top-right tab to show controls.", "移到右上角的小箭头展开控制条，移开后自动收起。")
        case .hidden:
            viewerModeDetail.stringValue = EnhancementText.t("If the shortcut is unavailable, the corner tab stays visible.", "使用快捷键退出增强。快捷键不可用时，右上角会保留小箭头。")
        }
    }

    private func refreshSettingsLanguage() {
#if !SP_APP_STORE
        refreshUpdateSettings()
#endif
        refreshViewerControlSettings()
        refreshBackgroundControls()
        let code = AppLanguage.current
        for (index, seconds) in EnhancementDelayPreference.presets.enumerated() {
            enhancementDelayControl.setLabel(EnhancementText.t("\(seconds) s", "\(seconds) 秒"), forSegment: index)
        }
        enhancementDelayControl.setLabel(EnhancementText.t("Custom", "自定义"), forSegment: 3)
        appearanceControl.setAccessibilityLabel(EnhancementText.t("Appearance", "外观"))
        languageControl.setAccessibilityLabel(EnhancementText.t("Language", "语言"))
        enhancementDelayControl.setAccessibilityLabel(EnhancementText.t("Countdown", "倒计时"))
        enhancementDelayField.setAccessibilityLabel(EnhancementText.t("Custom countdown in seconds, 1 to 20", "自定义倒计时秒数，1 到 20"))
        enhancementDelayStepper.setAccessibilityLabel(EnhancementText.t("Adjust countdown", "调整倒计时秒数"))
        languageDetail.isHidden = code == nil || code == "en" || code == "zh-Hans"
        languageControl.setLabel(EnhancementText.t("More…", "更多…"), forSegment: 2)
        languageControl.selectedSegment = code != nil && code != "en" && code != "zh-Hans" ? 2 : (EnhancementText.chinese ? 0 : 1)
        let effective = AppLanguage.effectiveLanguage(for: code) ?? "en"
        let name = AppLanguage.displayName(for: effective)
        languageDetail.stringValue = EnhancementText.chinese
            ? "播放器使用 \(name)，工作台使用简体中文。"
            : "The player uses \(name). The workbench uses English."
        fitSettingsWindow()
    }

    @objc private func selectMoreLanguage(_ sender: NSMenuItem) {
        let code = sender.representedObject as? String
        let effective = AppLanguage.effectiveLanguage(for: code) ?? "en"
        EnhancementText.setLanguage(effective.hasPrefix("zh") ? "zh" : "en", in: .standard)
        applyPlayerLanguage(code)
        translateWorkbench()
        refreshSettingsLanguage()
    }

    private func applyPlayerLanguage(_ code: String?) {
        let item = NSMenuItem()
        item.representedObject = code
        (NSApp.delegate as? AppDelegate)?.languageAction(item)
    }

    @objc private func appearanceChanged() {
        cancelCountdown()
        readControls()
        applyAppearance()
        persist()
    }

    @objc private func languageChanged() {
        if languageControl.selectedSegment == 2 {
            let menu = NSMenu()
            let system = NSMenuItem(title: L("settings.language.system"), action: #selector(selectMoreLanguage(_:)), keyEquivalent: "")
            system.target = self
            system.state = AppLanguage.current == nil ? .on : .off
            menu.addItem(system)
            menu.addItem(.separator())
            for code in AppLanguage.supported where code != "en" && code != "zh-Hans" {
                let item = NSMenuItem(title: AppLanguage.displayName(for: code), action: #selector(selectMoreLanguage(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = code
                item.state = AppLanguage.current == code ? .on : .off
                menu.addItem(item)
            }
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: 0), in: languageControl)
            refreshSettingsLanguage()
            return
        }
        let chinese = languageControl.selectedSegment == 0
        EnhancementText.setLanguage(chinese ? "zh" : "en", in: .standard)
        applyPlayerLanguage(chinese ? "zh-Hans" : "en")
        translateWorkbench()
        refreshSettingsLanguage()
    }

    private func translateWorkbench() {
        func translate(_ text: String) -> String {
            EnhancementText.translated(text, chinese: EnhancementText.chinese)
        }
        func visit(_ view: NSView) {
            if view === configPopup || view === configActions || view === recentStack || view === shareStack || view === languageControl { return }
            if let popup = view as? NSPopUpButton {
                if popup !== displayPopup {
                    for item in popup.itemArray { item.title = translate(item.title) }
                }
            } else if let segments = view as? NSSegmentedControl {
                for index in 0..<segments.segmentCount {
                    if let label = segments.label(forSegment: index) { segments.setLabel(translate(label), forSegment: index) }
                }
            } else if let button = view as? NSButton {
                button.title = translate(button.title)
            } else if let field = view as? NSTextField, !field.isEditable,
                      field !== sourceLabel, field !== sourceStripLabel, field !== sourceMetaLabel,
                      field !== diagnosticLabel, field !== planLabel, field !== statsLabel, field !== budgetLabel,
                      field !== fileLimitLabel, field !== statusLabel {
                field.stringValue = field.identifier?.rawValue == "brand-quality"
                    ? (EnhancementText.chinese ? "画质" : "Quality") : translate(field.stringValue)
            }
            for child in view.subviews { visit(child) }
        }
        if let root = window?.contentView { visit(root) }
        // Stack views can detach the live controls while the file page is
        // selected, or while the effects switch is off.
        if let lookGroup, lookGroup.superview == nil { visit(lookGroup) }
        if let lookBody, lookBody.superview == nil { visit(lookBody) }
        if let root = settingsWindow?.contentView { visit(root) }
        settingsWindow?.title = EnhancementText.t("Settings", "设置")
        window?.title = "OpenDuckFrame"
        if let window { installToolbar(on: window) }
        installWorkbenchMenuEntries()
        OfflineExportController.relocalize()
        outputWindow?.title = EnhancementText.t("Enhanced output", "增强输出")
        if let first = displayPopup.item(at: 0) { first.title = EnhancementText.t("Main display", "主显示器") }
        windowPresentationPopup.setAccessibilityLabel(EnhancementText.t("Window output", "窗口输出"))
        statusLabel.stringValue = EnhancementText.runtime(translate(statusLabel.stringValue))
        if let failure {
            func swap(_ text: String) -> String {
                for old in [failure.en, failure.zh] where text.hasPrefix(old) {
                    return EnhancementText.t(failure.en, failure.zh) + text.dropFirst(old.count)
                }
                return text
            }
            statusLabel.stringValue = swap(statusLabel.stringValue)
            fileApplyError = swap(fileApplyError)
            liveApplyFailure = swap(liveApplyFailure)
        }
        windowSelectionList?.localizeSearch()
        labelSources()
        reloadRecents()
        sourceKindControl.setAccessibilityLabel(EnhancementText.t("Source", "画面来源"))
        fpsNum.setAccessibilityLabel(EnhancementText.t("FPS numerator", "帧率分子"))
        fpsDen.setAccessibilityLabel(EnhancementText.t("FPS denominator", "帧率分母"))
        interpolationSwitch.setAccessibilityLabel(EnhancementText.t("Frame generation", "补帧"))
        scaleSwitch.setAccessibilityLabel(EnhancementText.t("Scale", "缩放 / 超分"))
        fpsSwitch.setAccessibilityLabel(EnhancementText.t("Show FPS", "显示帧率"))
        updateCompareCommand()
        fullscreenCheck.setAccessibilityLabel(EnhancementText.t("Fullscreen", "全屏播放"))
        localizeLiveInterpolation()
        localizeScaleAndPriority()
        localizeLiveLook()
        updateLiveLookHint()
        loadRateControls()
        rebuildConfigRows()
        reloadQualityItems()
        applyModeVisibility()
        refreshSourceBar()
        refreshActions()
        if profile.sourceKind != "file" && !lastStats.isEmpty { updateStatsText(lastStats) }
        refreshPlanLabel()
        experimentComparisonPanel?.refresh()
    }

    @objc private func motionChanged(_ notification: Notification) {
        guard profile.sourceKind == "file", !applyingFileSettings,
              let player = selectedFilePlayer(), notification.object as? PlayerViewController === player else { return }
        cancelCountdown()
        profile.interpolationEnabled = player.workbenchMotionPlusRequested
        fileApplied?.interpolationEnabled = player.workbenchMotionPlusRequested
        LiveEngineSelection.normalize(&profile)
        loadControls()
        refreshPlanLabel()
    }

    private func explain(_ advice: (en: String, zh: String), detail: String) -> String {
        failure = (advice.en, advice.zh, detail)
        statusLabel.toolTip = detail
        return EnhancementText.t(advice.en, advice.zh)
    }

    /// The player moved to a display with another refresh rate since its enhancement began.
    private func rematchFile(_ player: PlayerViewController) {
        guard let active = fileApplied, active.interpolationEnabled, active.matchesDisplay, player.workbenchMotionPlusRequested,
              !filePreparing, fileOutputPlayer == nil, !countdown.active,
              let hz = player.view.window?.screen?.maximumFramesPerSecond, hz != rematchHz, let fileRate,
              filePlanRate(active, player: player, hz: hz) != fileRate else { return }
        rematchHz = hz
        applyFileRequest(rematching: (active, hz))
    }

    /// Rematching keeps the running plan, whatever the form holds. Then, or after a click in the player,
    /// the player stays where it is. Otherwise it goes to the chosen display.
    private func applyFileRequest(rematching: (plan: EnhancementProfile, hz: Int)? = nil) {
        LiveEngineSelection.normalize(&profile)
        let request = rematching?.plan ?? profile
        let stays = rematching != nil || startedFromPlayer
        func unchanged() -> Bool { rematching != nil || profile == request }
        guard let player = selectedFilePlayer() else {
            fileApplyError = EnhancementText.t("Open a video before applying file settings.", "请先打开视频，再应用文件设置。")
            statusLabel.stringValue = fileApplyError; statusLabel.textColor = .systemRed; return
        }
        guard stays || outputScreen(for: request.outputDisplayID) != nil else {
            fileApplyError = EnhancementText.t("The selected display is unavailable.", "所选显示器不可用。")
            statusLabel.stringValue = fileApplyError; statusLabel.textColor = .systemRed; return
        }
        guard !request.scaleEnabled || ScalerSelection.file.contains(request.selectedScaler) else {
            fileApplyError = EnhancementText.t("This scaler is not connected to file playback yet.", "这个缩放引擎尚未接入文件播放。")
            statusLabel.stringValue = fileApplyError; statusLabel.textColor = .systemRed; return
        }
        guard !request.interpolationEnabled || ["apple.frc", "rife.metal", "apple.lowlatency", "distildrba.coreml"].contains(request.interpolationEngineID) else {
            fileApplyError = EnhancementText.t("This interpolation engine is not connected to file playback yet.", "这个插帧引擎尚未接入文件播放。")
            statusLabel.stringValue = fileApplyError; statusLabel.textColor = .systemRed; return
        }
        if request.interpolationEnabled && request.interpolationEngineID == "apple.frc" && request.interpolationQuality != "normal" {
            fileApplyError = EnhancementText.t("File playback currently supports the normal FRC setting.", "文件播放目前支持 Apple 帧率转换的标准档。")
            statusLabel.stringValue = fileApplyError; statusLabel.textColor = .systemRed; return
        }
        let mode: Int, numerator: Int64, denominator: Int64
        var pictures = 1.0 // for each one in the movie
        let screen = stays ? player.view.window?.screen : selectedScreen()
        let planned = filePlanRate(request, player: player, hz: rematching?.hz ?? screen?.maximumFramesPerSecond ?? 0)
        if !request.interpolationEnabled {
            mode = 2; numerator = 0; denominator = 1
        } else {
            switch planned {
            case .multiplier(let value): mode = value; numerator = 0; denominator = 1; pictures = Double(value)
            case .fixedFPS(let n, let d):
                guard WorkbenchRate.fileAllows(planned, input: player.workbenchSourceFPS) else {
                    fileApplyError = player.workbenchSourceFPS * 5 > WorkbenchRate.fileFPSLimit
                        ? EnhancementText.t("Fixed FPS limit", "固定帧率上限") + "  \(Int(WorkbenchRate.fileFPSLimit)) FPS"
                        : EnhancementText.t("For file playback choose a fixed rate up to 5× the source rate.", "文件固定帧率最多为来源帧率的 5 倍。")
                    statusLabel.stringValue = fileApplyError; statusLabel.textColor = .systemRed; return
                }
                mode = 1; numerator = n; denominator = d
                pictures = Double(n) / Double(d) / player.workbenchSourceFPS
            }
        }
        if request.interpolationEnabled && request.interpolationEngineID == "distildrba.coreml" {
            guard case .multiplier(2) = request.rate else {
                fileApplyError = EnhancementText.t("This file interpolation engine currently supports X2 midpoint only.", "此文件插帧引擎当前仅支持 X2 中点。")
                statusLabel.stringValue = fileApplyError; statusLabel.textColor = .systemRed; return
            }
        }
        let sourcePath = player.openMediaPath
        let invalidOutput = WorkbenchDimensionPolicy.output(request) == nil
        if invalidOutput && !request.interpolationEnabled {
            fileApplyError = WorkbenchDimensionPolicy.advice
            statusLabel.stringValue = fileApplyError; statusLabel.textColor = .systemRed; return
        }
        let useRife = request.interpolationEnabled && request.interpolationEngineID == "rife.metal"
        let useLowLatency = request.interpolationEnabled && request.interpolationEngineID == "apple.lowlatency"
        let useDistil = request.interpolationEnabled && request.interpolationEngineID == "distildrba.coreml"
        fileApplyError = ""
        filePrepareToken &+= 1
        let token = filePrepareToken
        filePreparing = true; filePreparingPlayer = player; refreshActions()
        statusLabel.stringValue = EnhancementText.t("Preparing file enhancement…", "正在准备文件增强…")
        statusLabel.textColor = .labelColor

        var scaleFailure = invalidOutput ? SPScaleNoteOutput : ""
        func finish(_ ready: Bool, _ message: String) {
            guard self.filePreparing, self.filePrepareToken == token else { return }
            self.filePreparing = false; self.filePreparingPlayer = nil; self.refreshActions()
            let failure = EnhancementFailure(message)
            guard ready, unchanged(), self.selectedFilePlayer() === player, player.openMediaPath == sourcePath else {
#if !SP_APP_STORE
                if !ready, !failure.interrupted, unchanged(), self.selectedFilePlayer() === player, player.openMediaPath == sourcePath {
                    SPActivityPrivacy.shared?.note(.init(source: .file, code: .fileEnhancement,
                                                         cause: failure.cause))
                }
#endif
                player.workbenchCancelFileLanczosPreparation(); player.workbenchCancelFileRifePreparation()
                if failure.interrupted { self.startedFromPlayer = false }
                self.fileApplyError = message.isEmpty ? EnhancementText.t("File settings changed; the previous plan remains.", "文件设置已改变，保留原方案。")
                    : self.explain(failure.interrupted
                        ? ("Preparation was interrupted. Click Start Enhancement again.", "准备被打断了，请再点一次「开始增强」。")
                        : failure.advice(engineID: request.interpolationEngineID, source: .file,
                                         interpolates: request.interpolationEnabled, scales: request.scaleEnabled),
                        detail: EnhancementText.runtime(message))
                self.statusLabel.stringValue = self.fileApplyError; self.statusLabel.textColor = .systemRed; return
            }
            guard stays || self.outputScreen(for: request.outputDisplayID) != nil else {
                player.workbenchCancelFileLanczosPreparation(); player.workbenchCancelFileRifePreparation()
                self.fileApplyError = EnhancementText.t("The selected display is unavailable; the previous plan remains.", "所选显示器不可用，保留原方案。")
                self.statusLabel.stringValue = self.fileApplyError; self.statusLabel.textColor = .systemRed; return
            }
            self.applyingFileSettings = true
            let committed = player.workbenchCommitFilePlan(interpolation: request.interpolationEnabled, rife: useRife || useLowLatency || useDistil, cadence: mode, numerator: numerator, denominator: denominator,
                                                             scaler: request.scaleEnabled && scaleFailure.isEmpty)
            self.applyingFileSettings = false
            guard committed else {
#if !SP_APP_STORE
                SPActivityPrivacy.shared?.note(.init(source: .file, code: .fileEnhancement))
#endif
                player.workbenchCancelFileLanczosPreparation(); player.workbenchCancelFileRifePreparation()
                // Seeking since the engines got ready also ends up here, so don't blame the engine first.
                self.fileApplyError = self.explain(("Enhancement wasn't applied. Click Start Enhancement again, or choose another engine if it keeps failing.",
                                                    "这次没有应用上。请再点一次「开始增强」，还不行就换一个引擎。"),
                    detail: EnhancementText.t("The player did not accept the plan.", "播放器没有接受这份方案。"))
                self.statusLabel.stringValue = self.fileApplyError; self.statusLabel.textColor = .systemRed; return
            }
            var active = request
            active.outputDisplayID = self.fileApplied?.outputDisplayID ?? 0
            active.outputFullscreen = self.fileApplied?.outputFullscreen ?? false
            self.fileRate = planned
            self.fileScaleFailure = scaleFailure
            self.fileApplied = active; self.persist(); self.refreshActions(); self.refreshPlanLabel()
            self.rematchHz = 0
            if stays {
                self.startedFromPlayer = false
                self.statusLabel.stringValue = self.fileStatus(); self.statusLabel.textColor = .labelColor; return
            }
            self.fileOutputToken &+= 1
            let outputToken = self.fileOutputToken
            self.fileOutputPlayer = player
            self.statusLabel.stringValue = EnhancementText.t("Applying display output…", "正在切换输出…")
            self.statusLabel.textColor = .labelColor
            player.workbenchApplyFileOutput(displayID: request.outputDisplayID, fullscreen: request.outputFullscreen) { [weak self, weak player] ok, message in
                guard let self, let player, self.fileOutputToken == outputToken, self.selectedFilePlayer() === player else { return }
                self.fileOutputPlayer = nil
                if ok {
                    self.startedFromPlayer = false
                    self.fileApplied?.outputDisplayID = request.outputDisplayID
                    self.fileApplied?.outputFullscreen = request.outputFullscreen
                    self.fileApplyError = ""; self.statusLabel.stringValue = self.fileStatus(); self.statusLabel.textColor = .labelColor
                } else {
                    self.fileApplyError = EnhancementText.t("Enhancement applied; display output could not be changed: ", "增强已应用，输出切换失败：") + EnhancementText.runtime(message)
                    self.statusLabel.stringValue = self.fileApplyError; self.statusLabel.textColor = .systemOrange
                }
                self.refreshPlanLabel()
            }
        }
        func prepareScaler(_ completion: @escaping (Bool, String) -> Void) {
            guard self.filePreparing, self.filePrepareToken == token else { return }
            guard request.scaleEnabled && !invalidOutput else { completion(true, ""); return }
            player.workbenchPrepareFileScaler(engine: request.selectedScaler, variant: request.fileScaleVariant,
                                              width: request.outputWidth, height: request.outputHeight,
                                              pictures: pictures, priority: request.filePriority) { ready, message in
                // Frame generation does not depend on upscaling. Start it alone and say why.
                let interrupted = EnhancementFailure(message).interrupted || message.isEmpty
                guard !ready, request.interpolationEnabled, !interrupted else { completion(ready, message); return }
                scaleFailure = switch EnhancementFailure(message).cause {
                case .unsupported: SPScaleNoteUnsupported
                case .format: SPScaleNoteFormat
                case _ where request.outputWidth > 0 || request.outputHeight > 0: SPScaleNoteOutput
                case .size, .settings: SPScaleNoteSize
                case .resources, .engine: SPScaleNoteFailed
                }
                completion(true, "")
            }
        }
        func afterInterpolation(_ ready: Bool, _ message: String) {
            guard self.filePreparing, self.filePrepareToken == token else { return }
            if ready { prepareScaler(finish) } else { finish(false, message) }
        }
        if useLowLatency && request.scaleEnabled && request.selectedScaler != "apple.video-sr" {
            // Both engines warm up on independent queues and reply on the main thread.
            // A synchronous provider failure also prevents starting the scaler.
            enum Stage { case interpolation, scaler }
            var pending: Set<Stage> = [.interpolation, .scaler]
            func prepared(_ stage: Stage, _ ready: Bool, _ message: String) {
                guard self.filePreparing, self.filePrepareToken == token, pending.remove(stage) != nil else { return }
                if !ready || pending.isEmpty { finish(ready, message) }
            }
            player.workbenchPrepareFileLowLatency(pictures: pictures, preserveDetail: request.filePriorityID != "smooth") { prepared(.interpolation, $0, $1) }
            prepareScaler { prepared(.scaler, $0, $1) }
        } else if useRife {
            player.workbenchPrepareFileRife(modelID: request.modelID, quality: request.interpolationQuality, completion: afterInterpolation)
        } else if useLowLatency {
            player.workbenchPrepareFileLowLatency(pictures: pictures, preserveDetail: request.filePriorityID != "smooth", completion: afterInterpolation)
        } else if useDistil {
            player.workbenchPrepareFileDistil(completion: afterInterpolation)
        } else { prepareScaler(finish) }
    }

    /// The saved rate, or the one that fits this movie and its display.
    private func filePlanRate(_ profile: EnhancementProfile, player: PlayerViewController, hz: Int) -> RateRequest {
        let fps = player.workbenchSourceFPS
        let matched = profile.matchesDisplay ? Self.displayTarget(source: fps, for: profile, hz: hz) : nil
        return profile.fileRate(matching: matched, input: fps)
    }

    /// Why this movie plays without the upscaling it was asked for.
    private var fileScaleNote: String {
        guard let active = fileApplied, active.scaleEnabled else { return "" }
        guard let player = selectedFilePlayer(), player.workbenchScaleTooSlow else { return fileScaleFailure }
        if player.workbenchScalerRetrying {
            return EnhancementText.t("Retrying upscaling", "正在重试超分")
        }
        if active.matchesDisplay, active.canChooseFilePriority, active.filePriority != "quality",
           let rate = fileRate, case .fixedFPS = rate,
           let target = WorkbenchRate.target(rate, input: player.workbenchSourceFPS),
           player.workbenchSourceFPS > 0, target > 2 * player.workbenchSourceFPS {
            return EnhancementText.t("Original size · High load. Will retry. Try Favor detail for 2×.",
                                     "保留原尺寸 · 负载高，稍后自动重试。可改用画质优先，按 2 倍补帧。")
        }
        return EnhancementText.t("Original size · Will retry when load drops", "保留原尺寸 · 负载降低后自动重试")
    }

    /// Why this movie runs below the rate it was asked for.
    private var fileRateNote: String {
        guard let player = selectedFilePlayer(), player.workbenchReducedFPS > 0, case let .fixedFPS(n, d) = fileRate else { return "" }
        return EnhancementText.reducedRate(from: Double(n) / Double(d), to: player.workbenchReducedFPS, source: player.workbenchSourceFPS)
    }

    private func fileStatus() -> String {
        if !fileApplyError.isEmpty { return fileApplyError }
        if profile.scaleEnabled && !ScalerSelection.file.contains(profile.selectedScaler) { return EnhancementText.t("This scaler is not connected to file playback yet.", "这个缩放引擎尚未接入文件播放。") }
        if profile.interpolationEnabled && !["apple.frc", "rife.metal", "apple.lowlatency", "distildrba.coreml"].contains(profile.interpolationEngineID) {
            return EnhancementText.t("This interpolation engine is not connected to file playback yet; current playback is unchanged.", "这个插帧引擎尚未接入文件播放，当前播放保持不变。")
        }
        let player = selectedFilePlayer()
        if let warning = player?.workbenchFileLanczosStatus, !warning.isEmpty { return EnhancementText.runtime(warning) }
        let active = fileApplied ?? profile
        let size = player?.workbenchFileLanczosSize ?? (0, 0)
        var details: [String] = []
        if player?.workbenchMotionPlusRequested == true {
            let name = Self.engineDisplayName(active.interpolationEngineID, model: active.modelID)
            switch fileRate ?? active.rate {
            case _ where !fileRateNote.isEmpty: details.append(name + " · " + fileRateNote)
            case .multiplier(let value): details.append("\(name) \(value)×")
            case let .fixedFPS(n, d): details.append("\(name) \(WorkbenchRate.formatted(Double(n) / Double(d))) FPS")
            }
        }
        if player?.workbenchFileLanczosActive == true {
            details.append("\(ScalerSelection.title(player?.workbenchFileScalerID ?? "")) \(size.0)×\(size.1)")
        } else if player?.workbenchSourceDetailPreserved == true {
            let sizeText = "\(size.0)×\(size.1)"
            details.append(player?.workbenchScaleTooSlow == true ? sizeText : EnhancementText.t("Original size", "保留原尺寸") + " " + sizeText)
        }
        if !fileScaleNote.isEmpty { details.append(EnhancementText.runtime(fileScaleNote)) }
        if let fps = player?.workbenchPresentedFPS, fps > 0 { details.append(String(format: "%.1f FPS", fps)) }
        return details.joined(separator: " · ")
    }

    private func selectedFilePlayer() -> PlayerViewController? {
        // NSApp.windows is unordered. When the workbench takes focus it must
        // not replace the front movie with a different player from that list.
        let players = NSApp.windows.compactMap { $0.contentViewController as? PlayerViewController }.filter { $0.workbenchHasVideo }
        if let filePlayer, players.contains(where: { $0 === filePlayer }) { return filePlayer }
        if let selected = fileURL?.standardizedFileURL.path {
            return players.first { $0.openMediaPath.map { URL(fileURLWithPath: $0).standardizedFileURL.path == selected } ?? false }
        }
        let displayed = players.first { $0.openMediaPath != nil && $0.openMediaPath == displayedFilePath }
        if let displayed, countdown.active || filePreparing || fileOutputPlayer != nil ||
                displayed.workbenchMotionPlusRequested || displayed.workbenchFileLanczosActive || displayed.workbenchSourceDetailPreserved {
            return displayed
        }
        if players.count <= 1 { return players.first }
        return NSApp.orderedWindows.lazy.compactMap { $0.contentViewController as? PlayerViewController }
            .first(where: { $0.workbenchHasVideo }) ?? displayed
    }

    private func planRequest(_ snapshot: EnhancementProfile) -> SPLivePlanRequest? {
        var profile = snapshot
        applyAirBetaPreset(&profile)
        LiveEngineSelection.normalize(&profile)
        ScalerSelection.normalize(&profile)
        guard let output = WorkbenchDimensionPolicy.output(profile) else { return nil }
        let request = SPLivePlanRequest()
        if profile.sourceKind == "file" {
            request.captureSourceKind = .file
        } else {
            switch capture.target {
            case .window?: request.captureSourceKind = .window
            case .display?: request.captureSourceKind = .display
            case nil: request.captureSourceKind = .unknown
            }
        }
        let engine = profile.interpolationEngineID
        request.engineID = engine
        request.modelID = profile.modelID
        request.qualityID = profile.interpolationQuality
        request.rifeStreamEnabled = profile.rifeStreamEnabled
        request.automaticVideoCadence = profile.usesAutomaticVideoCadence
        request.favorsLatency = profile.usesLowestLatency
        request.predictsGameFrames = profile.usesGamePrediction
        request.predictionPercent = Int32(profile.effectivePredictionPercent)
        request.gameAdaptiveRate = profile.adaptiveGameTarget != nil
        request.gameTargetFPS = Int32(profile.adaptiveGameTarget ?? 0)
        request.automaticPrediction = profile.adaptPrediction
        request.neuralMotion = profile.useNeuralMotion
        let mouse = profile.mouseOptions(owner: mouseSettingsMatch(profile) ? gameWindowOwner : 0)
        request.gameTargetPID = mouse.pid
        request.mouseWarpEnabled = mouse.warp
        request.measureMouseLatency = mouse.measure
        request.interpolateDuringStartup = quickWindow?.submitted == true
        request.lowLatencyProcessingPreset = profile.sourceKind != "file" && !profile.usesGamePrediction ? Int32(profile.lowLatencyProcessingPreset) : 0
        request.interpolationEnabled = profile.interpolationEnabled && (engine == "apple.frc" || engine == "apple.lowlatency" || engine == "rife.metal" || engine == "distildrba.coreml")
        request.displayRefreshHz = Double(cadenceScreen(for: profile)?.maximumFramesPerSecond ?? 60)
        request.startsLight = profile.startsLight
        request.followsDisplayRate = !profile.usesGamePrediction && profile.followsDisplayRate
        request.matchesDisplayRate = profile.matchesDisplay && profile.sourceKind != "file"
        request.displayMatchRatio = profile.displayMatchRatio
        let rate = profile.rate(onDisplayHz: request.displayRefreshHz)
        if engine == "apple.lowlatency" {
            request.modelID = WorkbenchRate.lowLatencyModel(for: rate)
        }
        request.quality = profile.interpolationQuality == "quality" ? 2 : 1
        switch rate {
        case let .fixedFPS(numerator, denominator):
            request.rateKind = .fixedFPS
            request.fpsNumerator = numerator
            request.fpsDenominator = denominator
        case let .multiplier(value):
            request.rateKind = .multiplier
            request.multiplier = value
        }
        request.scaleEnabled = profile.scaleEnabled
        request.scaleQualityID = profile.metalFXDenoising
        request.scaleEngine = switch profile.selectedScaler {
        case ScalerSelection.metalFX: .metalFX
        case ScalerSelection.lanczos: .lanczos
        case ScalerSelection.integer: .integer
        case ScalerSelection.bilinear: .bilinear
        case ScalerSelection.edgeAdaptive: .edgeAdaptive
        case ScalerSelection.catmullRom: .catmullRom
        case ScalerSelection.fsr1: .FSR1
        case "apple.video-sr": .appleVideoSR
        case ScalerSelection.animation: .artCNN16
        default: .appleLowLatencySR
        }
        request.srInputPreset = Int32(profile.sourceKind == "file" ? 0 : profile.effectiveSRInput)
        request.efficientSuperResolution = profile.usesEfficientScaling
        if resizesSource(profile), case let .window(id, owner) = capture.target {
            request.requiredSourceWidth = Int32(profile.sourceWindowPreset == 480 ? 854 : (profile.sourceWindowPreset == 720 ? 1280 : 1920))
            request.requiredSourceHeight = Int32(profile.sourceWindowPreset)
            request.requiredSourceWindowID = id; request.requiredSourcePID = owner
            request.requiredSourceAfterHost = sourceWindowConfirmedAfter
        }
        // The output size belongs to upscaling, and its control is hidden while that is off.
        request.outputWidth = output.width
        request.outputHeight = output.height
        request.viewMode = liveViewMode
        request.captureCapFPS = Int32(profile.effectiveCaptureLimit)
        return request
    }

    private func cadenceScreen(for output: EnhancementProfile) -> NSScreen? {
        if output.windowFullscreen { return outputScreen(for: output.presentationDisplayID) }
        if capture.target != nil && !targetFrame.isEmpty {
            let screens = NSScreen.screens
            if let index = TargetOverlayPolicy.screenIndex(target: targetFrame, screens: screens.map(\.frame)) { return screens[index] }
        }
        return outputScreen(for: output.presentationDisplayID) ?? NSScreen.screens.first
    }

    private func syncRawCadenceEnvironment() {
        let output = processor.resolvedPlan.committed ? applied : profile
        let screen = cadenceScreen(for: output)
        let hz = Double(screen?.maximumFramesPerSecond ?? 60)
        let displayID = (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
        let limit = capture.captureCapFPS
        guard cadenceRefreshHz != hz || cadenceCaptureLimit != limit || cadenceDisplayID != displayID else { return }
        cadenceRefreshHz = hz; cadenceCaptureLimit = limit; cadenceDisplayID = displayID
        processor.setRawCadence(refreshHz: hz, captureLimit: Int32(limit), displayID: UInt64(displayID))
        processor.updateDisplayRefreshHz(hz)
        processor.updateCaptureLimitFPS(Int32(limit))
        if profile.followsTiers { loadRateControls() }
    }

    @objc private func displayParametersChanged() {
        if (applied.windowFullscreen && outputScreen(for: applied.presentationDisplayID) == nil)
            || isInteractiveMode(applied.windowOutputMode) || pendingApply?.windowFullscreen == true {
            resetWindowPresentation("display_changed")
        }
        reloadDisplays()
        inputRouter?.stop(reason:"display_changed"); interactionArmed = false
        outputPreview.invalidateSharedGeometry()
        cadenceRefreshHz = -1
        syncRawCadenceEnvironment()
    }

    private func refreshPlanLabel() {
        updateAirBetaStatus(lastStats)
        let screenHz = outputHz
        let effectiveRate = profile.rate(onDisplayHz: Double(screenHz))
        let rate: String
        let adaptiveGoal = profile.gameGoalLabel(displayHz: screenHz)
        switch effectiveRate {
        case _ where adaptiveGoal != nil: rate = adaptiveGoal ?? ""
        case _ where profile.matchesDisplay: rate = EnhancementText.t("Match display", "匹配屏幕")
        case let .fixedFPS(numerator, denominator): rate = "\(numerator)/\(denominator) fps"
        case let .multiplier(value): rate = "X\(value)"
        }
        let current = profile.sourceKind != "file" && activeSourceKind == profile.sourceKind &&
            LiveFPSOverlay.fresh(stats: lastStats, now: ProcessInfo.processInfo.systemUptime,
                receipt: lastStatsReceipt, generation: capture.currentGeneration,
                config: processor.resolvedPlan.configVersion, running: capture.running, paused: capture.paused)
        let input = current ? WorkbenchRate.liveInput(lastStats, automatic: profile.usesAutomaticVideoCadence) : nil
        let liveTarget = current && profile.matchesDisplay && !hasPendingFormChanges
            ? LiveFPSOverlay.matchedTarget(lastStats) : nil
        let target = liveTarget ?? WorkbenchRate.target(effectiveRate, input: input)
        let fixedFallback = current && !hasPendingFormChanges && lastStats["gameAdaptiveAvailable"] as? Bool == false
        let limited = (adaptiveGoal == nil || fixedFallback) && profile.interpolationEnabled &&
            screenHz > 0 && (target ?? 0) > Double(screenHz) + 1
        let reason = EnhancementText.runtime(processor.resolvedPlan.unavailableReason ?? "")
        let liveEngine = processor.resolvedPlan.engineID ?? ""
        let liveModel = processor.resolvedPlan.modelID ?? ""
        let scaleEngine = processor.resolvedPlan.scaleEngineID ?? ""
        let scaleName = ScalerSelection.contains(scaleEngine) ? ScalerSelection.title(scaleEngine) : scaleEngine
        let parts = [processor.resolvedPlan.interpolationActive ? "\(liveEngine) \(liveModel)" : "",
                     processor.resolvedPlan.scaleActive ? scaleName : "",
                     applied.hasLiveLook ? LiveLook.title : ""].filter { !$0.isEmpty }.joined(separator: " + ")
        let live: String
        if profile.sourceKind == "file" {
            let player = selectedFilePlayer()
            if player?.workbenchMotionPlusActive == true {
                let selected = fileApplied ?? profile
                let name = Self.engineDisplayName(selected.interpolationEngineID, model: selected.modelID)
                    + (selected.interpolationEngineID == "rife.metal" ? " · \(selected.interpolationQuality)" : "")
                live = [EnhancementText.t("Active", "生效") + " " + name, EnhancementText.runtime(fileScaleNote), fileRateNote].filter { !$0.isEmpty }.joined(separator: " · ")
            } else if player?.workbenchMotionPlusRequested == true {
                live = EnhancementText.t("Preparing or waiting for compatible frames", "正在准备或等待兼容画面")
            } else if let player, player.workbenchFileLanczosActive {
                live = ScalerSelection.fileScaleStatus(interpolating: false, running: player.workbenchFileScalerID,
                                                       chosen: (fileApplied ?? profile).selectedScaler,
                                                       source: player.workbenchSourceSize, output: player.workbenchFileLanczosSize)
            } else if player?.workbenchSourceDetailPreserved == true {
                live = EnhancementText.originalSizeStatus(interpolating: false, note: fileScaleNote)
            } else {
                live = EnhancementText.t("Not running", "未运行")
            }
        } else if !liveApplyFailure.isEmpty {
            live = liveApplyFailure
        } else if !reason.isEmpty {
            let retained = capture.running && processor.resolvedPlan.committed
                ? " · " + EnhancementText.t("Still active", "继续生效") + " \(parts)" : ""
            live = EnhancementText.t("Failed", "失败") + " " + reason + retained
        } else if current && lastStats["gameScalePaused"] as? Bool == true {
            live = EnhancementText.gameOriginalSize
        } else if capture.running && processor.resolvedPlan.committed && processor.resolvedPlan.sourceDetailPreserved {
            live = EnhancementText.originalSizeStatus(interpolating: processor.resolvedPlan.interpolationActive,
                                                      note: processor.resolvedPlan.scaleNote)
        } else if capture.running && processor.resolvedPlan.committed && (processor.resolvedPlan.interpolationActive || processor.resolvedPlan.scaleActive || applied.hasLiveLook) {
            let output = processor.resolvedPlan.scaleActive && processor.resolvedPlan.outputWidth > 0 && processor.resolvedPlan.outputHeight > 0
                ? " · " + EnhancementText.t("Active output", "实际输出") + " \(processor.resolvedPlan.outputWidth)×\(processor.resolvedPlan.outputHeight)" : ""
            live = EnhancementText.t("Active", "生效") + " \(parts)" + output
        } else if capture.running {
            live = EnhancementText.t("Previewing the original", "正在预览原画面")
        } else {
            live = EnhancementText.t("Not running", "未运行")
        }
        let baseline = profile.sourceKind == "file" ? (fileApplied ?? EnhancementProfile()) : applied
        let formDiffers = profile.interpolationEngineID != baseline.interpolationEngineID
            || (profile.sourceKind != "file" && capture.running && profile.effectiveCaptureLimit != capture.captureCapFPS)
            || (profile.interpolationEngineID == "apple.lowlatency" && profile.sourceKind != "file" && profile.liveContent != baseline.liveContent)
            || (profile.interpolationEngineID == "apple.lowlatency" && profile.sourceKind != "file" && profile.interpolationEnabled && profile.lowLatencyProcessingPreset != baseline.lowLatencyProcessingPreset)
            || profile.effectivePredictionPercent != baseline.effectivePredictionPercent
            || profile.adaptiveGameTarget != baseline.adaptiveGameTarget
            || profile.adaptPrediction != baseline.adaptPrediction
            || profile.useNeuralMotion != baseline.useNeuralMotion
            || ((profile.usesMouseWarp && mouseSettingsMatch(profile)) != (baseline.usesMouseWarp && mouseSettingsMatch(baseline)))
            || ((profile.measuresMouseLatency && mouseSettingsMatch(profile)) != (baseline.measuresMouseLatency && mouseSettingsMatch(baseline)))
            || profile.interpolationEnabled != baseline.interpolationEnabled
            || (profile.sourceKind != "file" && (profile.hasLiveLook || baseline.hasLiveLook) && profile.liveLook != baseline.liveLook)
            || profile.modelID != baseline.modelID
            || ((profile.followsTiers || (profile.canMatchDisplay && profile.interpolationEnabled)) && profile.tierID != baseline.tierID)
            || profile.rate != baseline.rate
            || profile.interpolationQuality != baseline.interpolationQuality
            || (profile.interpolationEngineID == "rife.metal" && profile.rifeStreamEnabled != baseline.rifeStreamEnabled)
            || profile.scaleEnabled != baseline.scaleEnabled
            || profile.selectedScaler != baseline.selectedScaler
            || (profile.canChooseFilePriority && profile.filePriority != baseline.filePriority)
            || (profile.scaleEnabled && profile.metalFXDenoising != baseline.metalFXDenoising)
            || profile.srInputPreset != baseline.srInputPreset
            || (profile.scaleEnabled && profile.usesEfficientScaling != baseline.usesEfficientScaling)
            || profile.sourceWindowPreset != baseline.sourceWindowPreset
            || profile.outputWidth != baseline.outputWidth
            || profile.outputHeight != baseline.outputHeight
            || profile.windowOutputDiffers(from: baseline)
            || (profile.sourceKind == "file" && profile.outputDisplayID != baseline.outputDisplayID)
            || (profile.sourceKind == "file" && profile.outputFullscreen != baseline.outputFullscreen)
        hasPendingFormChanges = formDiffers
        refreshActions()
        let awaitingStart = profile.sourceKind != "file" && capture.running && !isEnhancing
            && pendingApply == nil && !countdown.active && liveApplyFailure.isEmpty && reason.isEmpty
            && statusLabel.textColor != .systemRed && statusLabel.textColor != .systemOrange
            && profile.hasEnhancement && WorkbenchDimensionPolicy.canStart(profile)
        let pendingFeatures = [
            profile.interpolationEnabled ? "\(profile.usesGamePrediction ? LiveContent.predictiveGame.title : Self.engineDisplayName(profile.interpolationEngineID, model: profile.modelID)) \(rate)" : "",
            profile.scaleEnabled ? ScalerSelection.title(profile.selectedScaler) : "",
            profile.canChooseFilePriority ? EnhancementProfile.filePriorityTitle(profile.filePriority) : "",
            profile.hasLiveLook ? LiveLook.title : ""
        ].filter { !$0.isEmpty }.joined(separator: " + ")
        let pending = (formDiffers || awaitingStart)
            ? [EnhancementText.t("Pending", "待应用"), pendingFeatures].filter { !$0.isEmpty }.joined(separator: " ") : ""
        if awaitingStart {
            statusLabel.stringValue = [live, pending].filter { !$0.isEmpty }.joined(separator: " · ")
            statusLabel.textColor = .secondaryLabelColor
        }
        let sizeChain = profile.sourceKind != "file" && capture.running && processor.resolvedPlan.committed
            ? LiveSizeChain.text(lastStats, generation: capture.currentGeneration, config: processor.resolvedPlan.configVersion) : ""
        if !sizeChain.isEmpty, let chain = lastStats["sizeChain"] as? [String: Any], let w = chain["srInputWidth"] as? Int, let h = chain["srInputHeight"] as? Int, w > 0, h > 0 {
            sizeChainLabel.stringValue = sizeChain + " · " + EnhancementText.t("SR input", "超分输入") + " \(w)×\(h)"
        } else { sizeChainLabel.stringValue = sizeChain }
        planLabel.stringValue = [live, pending, limited ? EnhancementText.t("Display is \(screenHz) Hz", "显示器 \(screenHz) Hz，不能完整呈现该帧率") : "", profile.sourceKind == "file" ? fileStatus() : ""].filter { !$0.isEmpty }.joined(separator: " · ")
        if let failure, [failure.en, failure.zh].contains(where: statusLabel.stringValue.hasPrefix) {
            statusLabel.toolTip = failure.detail
        } else {
            statusLabel.toolTip = [planLabel.stringValue, sizeChainLabel.stringValue].filter { !$0.isEmpty }.joined(separator: " · ")
        }
        if statusLabel.stringValue.isEmpty { statusLabel.stringValue = live }
        updateWindowOptimizationStatus(lastStats)
        fileLimitLabel.stringValue = profile.sourceKind == "file" && hasSelectedSource ? fileStatus() : ""
        fileLimitLabel.isHidden = fileLimitLabel.stringValue.isEmpty
    }

    private func updateWindowOptimizationStatus(_ stats: [String: Any]) {
        guard !SPRifeExperiments.airBeta, profile.sourceKind != "file",
              pendingApply == nil, liveApplyFailure.isEmpty,
              LiveFPSOverlay.fresh(stats: stats, now: ProcessInfo.processInfo.systemUptime, receipt: lastStatsReceipt,
                  generation: capture.currentGeneration, config: processor.resolvedPlan.configVersion,
                  running: capture.running, paused: capture.paused),
              let runtime = stats["airWindowOptimization"] as? [String: Any],
              runtime["requestEligible"] as? Bool == true,
              runtime["enabled"] as? Bool == true else {
            if !lastWindowOptimizationStatus.isEmpty, statusLabel.stringValue == lastWindowOptimizationStatus {
                statusLabel.stringValue = ""
            }
            lastWindowOptimizationStatus = ""
            return
        }
        guard processor.resolvedPlan.unavailableReason.isEmpty,
              statusLabel.textColor != .systemRed, statusLabel.textColor != .systemOrange, !awaitingView else { return }
        let active = runtime["active"] as? Bool == true
        let reason = EnhancementText.runtime((runtime["reason"] as? String) ?? "")
        let message = reason.isEmpty
            ? EnhancementText.t(active ? "RIFE window optimization is active" : "Preparing RIFE window optimization…",
                                active ? "RIFE窗口优化已生效" : "正在准备RIFE窗口优化…")
            : reason
        lastWindowOptimizationStatus = message
        statusLabel.stringValue = message
        statusLabel.textColor = active ? .labelColor : .secondaryLabelColor
    }

    private static func engineDisplayName(_ engine: String, model: String) -> String {
        switch engine {
        case "apple.lowlatency": return EnhancementText.t("Apple low latency", "Apple 低延迟")
        case "apple.frc": return EnhancementText.t("Apple frame-rate conversion", "Apple 帧率转换")
        case "rife.metal": return model == "rife-v4.26" ? "RIFE 4.26" : "ODF-VFI"
        case "distildrba.coreml": return "DistilDRBA"
        default: return engine
        }
    }

    private func loadControls() {
        applyAirBetaPreset(&profile)
        refreshLiveLook()
        LiveEngineSelection.normalize(&profile)
        ScalerSelection.normalize(&profile)
        interpolationSwitch.state = profile.interpolationEnabled ? .on : .off
        gameGoal.removeAllItems()
        gameGoal.addItem(withTitle: EnhancementText.t("Fixed multiplier", "固定倍率"))
        for fps in EnhancementProfile.gameTargets {
            gameGoal.addItem(withTitle: fps == 0 ? EnhancementText.t("Match display", "自适应 · 匹配屏幕")
                : EnhancementText.t("Up to ", "上限 ") + String(fps) + " FPS")
        }
        gameGoal.addItem(withTitle: EnhancementText.t("Custom limit…", "自定上限…"))
        predictionSlider.integerValue = profile.predictionTarget
        predictionValue.stringValue = "\(profile.predictionTarget)%"
        enginePopup.selectItem(at: LiveEngineSelection.engines.firstIndex(of: profile.interpolationEngineID) ?? 0)
        reloadQualityItems()
        refreshTier()
        sourceKindControl.selectedSegment = Self.sourceKinds.firstIndex(of: profile.sourceKind) ?? 0
        loadRateControls()
        scaleSwitch.state = profile.scaleEnabled ? .on : .off
        sourceWindowPopup.selectItem(at: [0,480,720,1080].firstIndex(of: profile.sourceWindowPreset) ?? 0)
        srInputPopup.selectItem(at: ScalerSelection.inputSizes.firstIndex(of: profile.effectiveSRInput) ?? 2)
        updateSRCapability()
        scalePopup.selectItem(at: ScalerSelection.popupIndex(profile.selectedScaler))
        sizePopup.item(at: 5)?.isEnabled = true
        sizePopup.item(at: 0)?.isEnabled = false
        loadOutputSize()
        fullscreenCheck.state = profile.outputFullscreen ? .on : .off
        if windowPresentationTarget == nil || windowPresentationTarget != capture.target || profile.sourceKind != "window" {
            profile.windowOutputMode = "follow"
        }
        appearanceControl.selectedSegment = ["system": 0, "light": 1, "dark": 2][profile.appearance] ?? 0
        captureCapPopup.selectItem(at: ["auto": 0, "30": 1, "60": 2][profile.captureLimit] ?? 0)
        captureCapPopup.isEnabled = !profile.usesAutomaticVideoCadence
        if profile.usesAutomaticVideoCadence { captureCapPopup.selectItem(at: 2) }
        if !capture.running { capture.captureCapFPS = profile.effectiveCaptureLimit }
        refreshP0ControlTitles()
        refreshSourceBar()
        reloadDisplays()
        if !capture.running { syncRawCadenceEnvironment() }
        rebuildConfigRows()
        applyModeVisibility()
        refreshPlanLabel()
    }

    private func loadRateControls() {
        let tags = WorkbenchRate.segments(engine: profile.interpolationEngineID, source: profile.sourceKind,
                                          matching: profile.canMatchDisplay, game: profile.liveContent.isGame)
        multiplierControl.segmentCount = tags.count
        for (index, tag) in tags.enumerated() {
            multiplierControl.setTag(tag, forSegment: index)
            multiplierControl.setLabel(tag == WorkbenchRate.fixedTag ? "FPS"
                : tag == WorkbenchRate.displayTag ? EnhancementText.t("Match display", "匹配屏幕") : "\(tag)×", forSegment: index)
            multiplierControl.setToolTip(tag == WorkbenchRate.displayTag
                ? EnhancementText.t("Makes as many frames as this display shows evenly, such as 60 from a 24 FPS movie.",
                                    "按屏幕刷新率补帧，画面间隔均匀。例如 24 帧影片在 60 赫兹屏幕上补到 60 帧。") : nil, forSegment: index)
        }
        multiplierControl.setAccessibilityLabel(EnhancementText.t("Frame rate", "帧率"))
        if tags.last == WorkbenchRate.fixedTag {
            multiplierControl.setToolTip(EnhancementText.t("Set a target frame rate", "指定目标帧率"), forSegment: tags.count - 1)
        }
        shownRate = profile.rate(onDisplayHz: Double(outputHz))
        shownMatch = profile.matchesDisplay
        if shownMatch {
            multiplierControl.selectedSegment = 0
            return
        }
        switch shownRate {
        case .multiplier(let value):
            multiplierControl.selectedSegment = tags.firstIndex(of: value) ?? 0
        case let .fixedFPS(numerator, denominator):
            multiplierControl.selectedSegment = tags.firstIndex(of: WorkbenchRate.fixedTag) ?? 0
            fpsNum.stringValue = "\(numerator)"
            fpsDen.stringValue = "\(denominator)"
            let presets = WorkbenchRate.presets
            fpsPopup.selectItem(at: denominator == 1 ? (presets.firstIndex(of: numerator) ?? presets.count) : presets.count)
        }
    }

    private func updateRateSummary() {
        rateSummary.isHidden = !profile.interpolationEnabled
        guard profile.interpolationEnabled else { return }
        let file = profile.sourceKind == "file"
        let current = !file && activeSourceKind == profile.sourceKind &&
            LiveFPSOverlay.fresh(stats: lastStats, now: ProcessInfo.processInfo.systemUptime,
                receipt: lastStatsReceipt, generation: capture.currentGeneration,
                config: processor.resolvedPlan.configVersion, running: capture.running, paused: capture.paused)
        let source = file ? selectedFilePlayer()?.workbenchSourceFPS
            : (current ? WorkbenchRate.liveInput(lastStats, automatic: profile.usesAutomaticVideoCadence) : nil)
        let fps = source.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let hz = outputHz
        let rate = profile.rate(onDisplayHz: Double(hz))
        var matched = profile.matchesDisplay ? fps.flatMap { Self.displayTarget(source: $0, for: profile, hz: hz) } : nil
        if file, let fps, matched != nil { matched = profile.fileRate(matching: matched, input: fps) }
        var target = matched.map { WorkbenchRate.target($0, input: fps) ?? 0 } ?? WorkbenchRate.target(rate, input: fps)
        if current, profile.matchesDisplay, !hasPendingFormChanges, processor.resolvedPlan.committed,
           processor.resolvedPlan.interpolationActive, let live = LiveFPSOverlay.matchedTarget(lastStats) {
            target = live
        }
        let reduced = file && fileRate == matched ?? rate ? selectedFilePlayer()?.workbenchReducedFPS ?? 0 : 0
        if reduced > 0 { target = reduced }
        let goal = EnhancementText.t("Target", "目标")
        var label = ""
        if let target {
            let from = fps.map { (file ? "" : "≈") + WorkbenchRate.formatted($0) + " → " } ?? ""
            label = "\(goal)  \(from)\(WorkbenchRate.formatted(target)) FPS"
        } else if case .multiplier(let value) = rate {
            let detecting = current && profile.usesAutomaticVideoCadence && processor.resolvedPlan.committed &&
                processor.resolvedPlan.interpolationActive && lastStats["automaticVideoCadence"] as? Bool == true &&
                lastStats["pumpedInputSequence"] as? UInt64 != 0 && !LiveFPSOverlay.usingCaptureTiming(lastStats)
            label = LiveFPSOverlay.multiplierLabel(value, detecting: detecting, chinese: EnhancementText.chinese)
            if profile.matchesDisplay {
                label = goal + " " + EnhancementText.t("Match display", "匹配屏幕") +
                    (detecting ? EnhancementText.t(" · Detecting…", " · 识别中…") : "")
            }
        }
        if let goal = profile.gameGoalLabel(displayHz: hz) {
            let useLive = current && !hasPendingFormChanges && lastStats["gameAdaptiveRate"] as? Bool == true
            if !useLive || lastStats["gameAdaptiveAvailable"] as? Bool != false {
                label = goal
                if useLive, let actual = lastStats["gameAdaptiveFPS"] as? Double, actual > 0 {
                    label = EnhancementText.t("Adaptive", "自适应") + " · " + WorkbenchRate.formatted(actual) + " FPS"
                }
                target = nil
            }
        }
        let limited = hz > 0 && (target ?? 0) > Double(hz) + 1
        if let fps, file, !WorkbenchRate.fileAllows(profile.rate, input: fps) {
            label = EnhancementText.t("Fixed FPS limit", "固定帧率上限") + "  \(WorkbenchRate.formatted(min(fps * 5, WorkbenchRate.fileFPSLimit))) FPS"
            rateSummary.textColor = .systemOrange
        } else {
            if limited { label += "  ·  " + EnhancementText.t("Display", "屏幕") + " \(hz) Hz" }
            rateSummary.textColor = .labelColor
        }
        rateSummary.isHidden = label.isEmpty
        if label != rateSummary.stringValue { rateSummary.stringValue = label }
        rateSummary.toolTip = reduced > 0 ? fileRateNote : EnhancementText.t("Requested rate. Actual output depends on the source, processing speed and display.",
                                                 "这里显示请求的帧率，实际输出取决于片源、处理速度和显示器。")
    }

    /// The highest even rate this display and the selected source can use.
    private static func displayTarget(source fps: Double, for profile: EnhancementProfile, hz: Int) -> RateRequest? {
        func match(_ ratio: Double) -> RateRequest? {
            var numerator: Int64 = 0, denominator: Int64 = 0
            guard SPDisplayMatchRate(fps, Double(hz), ratio, &numerator, &denominator) else { return nil }
            return .fixedFPS(numerator: numerator, denominator: denominator)
        }
        guard let target = match(profile.displayMatchRatio) else { return nil }
        guard profile.sourceKind == "file", !WorkbenchRate.fileAllows(target, input: fps) else { return target }
        // Remove the matcher's 1% tolerance on retry so the grid fits both player limits.
        return match(min(5, WorkbenchRate.fileFPSLimit / fps) / 1.01)
    }

    private func reloadQualityItems() {
        qualityPopup.removeAllItems()
        let choices = LiveEngineSelection.qualities(engine: profile.interpolationEngineID, source: profile.sourceKind)
        for quality in choices {
            let title: String
            switch quality {
            case "normal": title = EnhancementText.t("Standard", "标准")
            case "fast": title = EnhancementText.t("Fast", "流畅优先")
            case "balanced": title = EnhancementText.t("Balanced", "均衡")
            default: title = EnhancementText.t("Quality", "画质优先")
            }
            qualityPopup.addItem(withTitle: title)
            qualityPopup.lastItem?.representedObject = quality
        }
        qualityPopup.selectItem(at: choices.firstIndex(of: profile.interpolationQuality) ?? 0)
        qualityPopup.isEnabled = choices.count > 1
        contentPopup.selectItem(at: LiveContent.allCases.firstIndex(of: profile.liveContent) ?? 0)
        lowLatencySizePopup.selectItem(at: profile.lowLatencyProcessingPreset == 720 ? 1 : 0)
        compatibilityButton.isHidden = true
    }

    private func lowLatencyPhaseText() -> String {
        guard profile.sourceKind != "file" else { return "" }
        let fresh = activeSourceKind == profile.sourceKind && LiveFPSOverlay.fresh(stats: lastStats,
            now: ProcessInfo.processInfo.systemUptime, receipt: lastStatsReceipt,
            generation: capture.currentGeneration, config: processor.resolvedPlan.configVersion,
            running: capture.running, paused: capture.paused)
        var parts: [String] = []
        if profile.usesAutomaticVideoCadence {
            if fresh && lastStats["automaticVideoCadence"] as? Bool == true {
                if let fps = WorkbenchRate.liveInput(lastStats, automatic: true) {
                    parts.append(EnhancementText.t("Detected", "识别到") + " \(Int(fps)) FPS")
                } else if !LiveFPSOverlay.usingCaptureTiming(lastStats) {
                    parts.append(EnhancementText.t("Detecting frame rate…", "正在识别帧率…"))
                }
            } else {
                parts.append(profile.matchesDisplay
                    ? EnhancementText.t("Detects video frame rate", "自动识别视频帧率")
                    : EnhancementText.t("Detects 24, 25 or 30 FPS", "可识别 24、25 或 30 FPS"))
            }
        }
        if profile.usesLowestLatency, profile.scaleEnabled, !profile.usesSpatialScaler,
           profile.tier == nil, profile.rate == .multiplier(3) || profile.rate == .multiplier(4) {
            return EnhancementText.t("For 3× or 4×, turn off scaling or choose a spatial scaler with automatic output size.",
                                     "3× 或 4× 请关闭缩放，或选择自动尺寸的空间缩放。")
        }
        if profile.liveContent == .predictiveGame {
            if profile.predictionTarget == 0 {
                return EnhancementText.t("Using interpolation only.", "只用插值补帧。")
            }
            if !profile.usesGamePrediction {
                return EnhancementText.t("Prediction paused. Turn scaling off or choose a spatial scaler with automatic output size.",
                                         "预测已暂停。请关闭缩放，或选择自动尺寸的空间缩放。")
            }
            if profile.adaptiveGameTarget != nil {
                return EnhancementText.t("At 2×, 3× or 4×, only the first added frame can be predicted. Other added frames use interpolation.",
                                         "2×、3×、4× 时，每组仅首张新增帧可预测，其余新增帧用插值。")
            }
            if profile.rate == .multiplier(3) || profile.rate == .multiplier(4) {
                return EnhancementText.t("The target applies to the first added frame in each group. The rest use interpolation.",
                                         "占比只针对每组第一张新增帧，其余新增帧用插值。")
            }
            if profile.adaptPrediction {
                return EnhancementText.t("Turns and load can lower prediction below the slider limit.",
                                         "滑杆设定预测上限，转向或负载升高时自动降低。")
            }
            return profile.predictionTarget == 100
                ? EnhancementText.t("Predicts motion to reduce waiting. Fast turns may distort the picture.",
                                    "预测运动以减少等待。快速转向时画面可能变形。")
                : EnhancementText.t("Targets a mix of prediction and interpolation. Actual shares may vary.",
                                    "混合预测和插值补帧。实际上屏比例随画面变化。")
        }
        if detailsExpanded, fresh, processor.resolvedPlan.interpolationActive, processor.resolvedPlan.engineID == "apple.lowlatency",
           let width = lastStats["lowLatencyProcessingWidth"] as? Int, width > 0,
           let height = lastStats["lowLatencyProcessingHeight"] as? Int, height > 0 {
            parts.append(EnhancementText.t("Interpolation", "补帧处理") + " \(width)×\(height)")
        }
        if profile.usesAutomaticVideoCadence {
            parts.append(EnhancementText.t("Video may lag behind audio", "画面可能比声音稍慢"))
        }
        return parts.joined(separator: " · ")
    }

    private func readEngineSelection() {
        let selection = LiveEngineSelection.fromPopup(enginePopup.indexOfSelectedItem, quality: profile.interpolationQuality)
        profile.interpolationEngineID = selection.engine
        profile.modelID = selection.model
        LiveEngineSelection.normalize(&profile)
    }

    private func readControls() {
        let previousInput = profile.effectiveSRInput
        let wasAutomaticVideo = !captureCapPopup.isEnabled
        profile.interpolationEnabled = interpolationSwitch.state == .on
        readEngineSelection()
        profile.liveContent = (contentPopup.selectedItem?.representedObject as? String).flatMap(LiveContent.init) ?? .video
        if profile.usesLowestLatency {
            if profile.liveContent == .predictiveGame {
                let target = Int(predictionSlider.doubleValue.rounded())
                if target != profile.predictionTarget { profile.predictionPercent = target }
            }
        }
        profile.lowLatencyProcessingPreset = lowLatencySizePopup.indexOfSelectedItem == 1 ? 720 : 0
        profile.interpolationQuality = (qualityPopup.selectedItem?.representedObject as? String) ?? "fast"
        let previousSource = profile.sourceKind
        profile.sourceKind = Self.sourceKinds[max(0, sourceKindControl.selectedSegment)]
        let rateTag = multiplierControl.tag(forSegment: max(0, multiplierControl.selectedSegment))
        var picked: RateRequest
        if rateTag == WorkbenchRate.displayTag {
            if profile.tier == nil { profile.tierID = "auto" }
            picked = shownRate
        } else if rateTag != WorkbenchRate.fixedTag {
            picked = .multiplier(rateTag)
        } else if fpsPopup.indexOfSelectedItem == WorkbenchRate.presets.count {
            let n = Int64(fpsNum.stringValue) ?? 60
            let d = Int64(fpsDen.stringValue) ?? 1
            picked = .fixedFPS(numerator: max(1, n), denominator: max(1, d))
        } else {
            let presets = WorkbenchRate.presets
            let index = min(max(0, fpsPopup.indexOfSelectedItem), presets.count - 1)
            picked = .fixedFPS(numerator: presets[index], denominator: 1)
        }
        // While matching, any multiplier is a choice by hand, even the one it falls back to.
        if shownMatch && rateTag != WorkbenchRate.displayTag { profile.tierID = "custom" }
        profile.pickRate(picked, shown: shownRate)
        LiveEngineSelection.normalize(&profile)
        loadRateControls()
        profile.scaleEnabled = scaleSwitch.state == .on
        if profile.sourceKind == "window" { profile.sourceWindowPreset = [0,480,720,1080][max(0,min(3,sourceWindowPopup.indexOfSelectedItem))] }
        profile.readScaler(engineIndex: scalePopup.indexOfSelectedItem, inputIndex: srInputPopup.indexOfSelectedItem,
                           displayedFor: previousSource, previousInput: previousInput,
                           denoisingIndex: scaleQualityPopup.indexOfSelectedItem)
        profile.scaleQualityID = "none"
        if profile.usesSpatialScaler || previousSource != profile.sourceKind {
            // The visible controls still describe the source we just left.
            loadOutputSize()
        } else {
            profile.efficientScaling = sizePopup.indexOfSelectedItem == 6 && profile.selectedScaler == "apple.low-sr" ? true : nil
            switch sizePopup.indexOfSelectedItem {
            case 0: profile.outputWidth = 0; profile.outputHeight = 0
            case 1: profile.outputWidth = 1280; profile.outputHeight = 720
            case 2: profile.outputWidth = 1920; profile.outputHeight = 1080
            case 3: profile.outputWidth = 2560; profile.outputHeight = 1440
            case 5, 6: profile.outputWidth = 0; profile.outputHeight = 0
            default:
                profile.outputWidth = WorkbenchDimensionPolicy.value(widthField.stringValue) ?? (profile.outputWidth >= 2 ? profile.outputWidth : 1920)
                profile.outputHeight = WorkbenchDimensionPolicy.value(heightField.stringValue, maximum: WorkbenchDimensionPolicy.maxHeight) ?? (profile.outputHeight >= 2 ? profile.outputHeight : 1080)
            }
        }
        if previousSource != profile.sourceKind {
            rebuildConfigRows()
            scalePopup.selectItem(at: ScalerSelection.popupIndex(profile.selectedScaler))
        }
        if profile.sourceKind != "file", !profile.usesSpatialScaler, !profile.usesEfficientScaling {
            srInputPopup.selectItem(at: ScalerSelection.inputSizes.firstIndex(of: profile.effectiveSRInput) ?? 2)
        }
        if profile.sourceKind == "file" && previousSource == "file" { profile.outputFullscreen = fullscreenCheck.state == .on }
        if profile.sourceKind != "window" { profile.windowOutputMode = "follow" }
        profile.viewMode = "enhanced"
        profile.appearance = ["system", "light", "dark"][max(0, appearanceControl.selectedSegment)]
        if !profile.usesAutomaticVideoCadence && !wasAutomaticVideo { profile.captureLimit = ["auto", "30", "60"][max(0, min(2, captureCapPopup.indexOfSelectedItem))] }
        profile.soundMode = "sourceApplication"
        let displayIndex = displayPopup.indexOfSelectedItem
        if previousSource != profile.sourceKind {
            // The popup still represents the previous tab.
            reloadDisplays()
        } else if displayIDs.indices.contains(displayIndex) {
            if profile.sourceKind == "file" { profile.outputDisplayID = displayIDs[displayIndex] }
            else if profile.windowFullscreen { profile.windowDisplayID = displayIDs[displayIndex] }
        }
        if let pending = pendingApply, pending.windowFullscreen, pending.windowOutputDiffers(from: profile) {
            pendingApply?.windowOutputMode = "follow"
        }
        applyAirBetaPreset(&profile)
    }

    // Window presentation is armed by a manual choice for this target only.
    // Profiles still reopen in follow mode, even on a remembered game.
    @objc private func windowPresentationChanged() {
        guard profile.sourceKind == "window", capture.region == nil,
              case .window = capture.target else { refreshWindowPresentation(); return }
        switch windowPresentationPopup.indexOfSelectedItem {
        case 1: profile.windowOutputMode = "viewer"
        case 2: profile.windowOutputMode = "absolute"
        default: profile.windowOutputMode = "follow"
        }
        windowPresentationTarget = profile.windowFullscreen ? capture.target : nil
        // A previous request may still be preparing. Revoke its mapping
        // even if the user changes back before that acknowledgement arrives.
        pendingApply?.windowOutputMode = "follow"
        controlChanged()
    }

    private func refreshWindowPresentation() {
        guard !SPRifeExperiments.airBeta else { return }
        let window = profile.sourceKind == "window" && capture.region == nil
        let selected = window && hasSelectedSource
        windowPresentationRow?.isHidden = !window
        windowPresentationPopup.isEnabled = selected
        let titles = [EnhancementText.t("Follow window", "跟随窗口"),
                      EnhancementText.t("Fullscreen viewer", "全屏观看"),
                      EnhancementText.t("Fullscreen + mouse (Beta)", "全屏鼠标映射（测试版）")]
        if windowPresentationPopup.itemTitles != titles {
            windowPresentationPopup.removeAllItems()
            windowPresentationPopup.addItems(withTitles: titles)
        }
        windowPresentationPopup.selectItem(at: profile.windowOutputMode == "viewer" ? 1 : profile.windowOutputMode == "absolute" ? 2 : 0)
        displayRow?.isHidden = profile.sourceKind != "file" && !(window && profile.windowFullscreen)
        windowPresentationHint.isHidden = !window || !profile.windowFullscreen
        if profile.windowOutputMode == "viewer" {
            windowPresentationHint.stringValue = EnhancementText.t(
                "Fits the picture without stretching. Input is paused. Press Esc to return to the window.",
                "按原比例铺满屏幕，暂停操作。按 Esc 返回窗口。")
        } else {
            windowPresentationHint.stringValue = String(format: EnhancementText.t(
                "Maps the pointer to this window for this session. Requires Input Monitoring and Accessibility. Press %@ to stop.",
                "仅本次将鼠标映射到所选窗口。需要输入监控和辅助功能权限。按 %@ 停止增强。"), exitShortcut.displayString)
        }
    }

    private func mayShowWindowFullscreen(_ plan: EnhancementProfile) -> Bool {
        guard plan.windowFullscreen else { return true }
        let problem: String
        if capture.region != nil || windowPresentationTarget == nil || windowPresentationTarget != capture.target ||
            quickWindow != nil || autoStarting != nil {
            problem = EnhancementText.t("Select the full window and choose its output again.", "请选择完整窗口，再选择窗口输出方式。")
        } else if outputScreen(for: plan.presentationDisplayID) == nil {
            problem = EnhancementText.t("Choose a connected display.", "请选择已连接的显示器。")
        } else if plan.windowOutputMode == "absolute" && comparing {
            problem = EnhancementText.t("Turn off comparison before mapping the mouse.", "请先关闭左右对比，再使用鼠标映射。")
        } else if plan.windowOutputMode == "absolute" && !LiveInputRouter.Permission.preflight().permits(relative: false) {
            problem = EnhancementText.t("For mouse mapping, enable Input Monitoring and Accessibility in System Settings, or choose Follow window.",
                                        "如需映射鼠标，请在系统设置中开启输入监控和辅助功能，或改选“跟随窗口”。")
        } else { return true }
        statusLabel.stringValue = problem
        statusLabel.textColor = .systemOrange
        return false
    }

    private func resetWindowPresentation(_ reason: String) {
        guard profile.windowFullscreen || applied.windowFullscreen || pendingApply?.windowFullscreen == true else { return }
        inputRouter?.stop(reason: reason)
        interactionArmed = false
        windowPresentationTarget = nil
        applied.windowOutputMode = "follow"
        profile.windowOutputMode = "follow"
        pendingApply?.windowOutputMode = "follow"
        viewerActive = false
        viewerReturnPID = nil
        (outputWindow as? TargetPanel)?.viewerKeyboard = false
        outputPreview.invalidateSharedGeometry()
        outputWindow?.orderOut(nil)
        viewerControlsPanel?.orderOut(nil)
        setInteractionControlsPassthrough(false)
        refreshWindowPresentation()
    }

    private var displayIDs: [UInt32] = [0]
    /// The rate its control displays.
    private var shownRate = RateRequest.multiplier(2)
    private var shownMatch = false
    private var outputHz: Int {
        guard profile.sourceKind == "file" else { return cadenceScreen(for: profile)?.maximumFramesPerSecond ?? 0 }
        // An enhanced player may have been moved off the chosen display.
        let moved = fileApplied?.outputDisplayID == profile.outputDisplayID ? selectedFilePlayer()?.view.window?.screen : nil
        return (moved ?? selectedScreen())?.maximumFramesPerSecond ?? 0
    }

    private func reloadDisplays() {
        displayPopup.removeAllItems()
        displayIDs = [0]
        displayPopup.addItem(withTitle: EnhancementText.t("Main display", "主显示器"))
        for screen in NSScreen.screens {
            let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            let id = number?.uint32Value ?? 0
            displayIDs.append(id)
            displayPopup.addItem(withTitle: "\(screen.localizedName) · \(screen.maximumFramesPerSecond) Hz")
        }
        if let index = displayIDs.firstIndex(of: profile.presentationDisplayID) {
            displayPopup.selectItem(at: index)
        } else {
            displayIDs.append(profile.presentationDisplayID)
            displayPopup.addItem(withTitle: EnhancementText.t("Unavailable display", "显示器不可用"))
            displayPopup.selectItem(at: displayIDs.count - 1)
        }
    }

    private func outputScreen(for id: UInt32) -> NSScreen? {
        if id == 0 { return NSScreen.screens.first ?? NSScreen.main }
        return NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
        }
    }

    private func isInteractiveMode(_ mode: String) -> Bool { mode == "absolute" || mode == "relative" }

    private func isVerifiedInputTarget(_ context: LiveInputRouter.Context, requireGeometry: Bool) -> Bool {
        guard interactionArmed, exitShortcut.isRegistered, windowPresentationTarget == capture.target,
              capture.running, !capture.paused, capture.currentGeneration == context.generation,
              case let .window(id, owner) = capture.target, id == context.windowID, owner == context.sourcePID,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == owner, targetFrontmost, targetDecisionReason == "matched", interactionSourceUnobstructed else { return false }
        if !requireGeometry { return true }
        let geometry = processor.inputGeometrySnapshot()
        return (geometry["valid"] as? Bool) == true && (geometry["version"] as? NSNumber)?.uint64Value == context.version &&
            (geometry["windowID"] as? NSNumber)?.uint32Value == id && (geometry["pid"] as? NSNumber)?.int32Value == owner &&
            (geometry["generation"] as? NSNumber)?.uint64Value == context.generation &&
            (geometry["config"] as? NSNumber)?.uint64Value == context.config &&
            (geometry["measurementEpoch"] as? NSNumber)?.uint64Value == context.epoch
    }

    private func isVerifiedBootstrapTarget(_ context: LiveInputRouter.Context) -> Bool {
        guard interactionArmed, exitShortcut.isRegistered, windowPresentationTarget == capture.target,
              capture.running, !capture.paused, capture.currentGeneration == context.generation,
              processor.resolvedPlan.configVersion == context.config, interactionRequestGeneration == context.generation,
              interactionRequestConfig == context.config, targetFrontmost, targetDecisionReason == "matched",
              interactionSourceUnobstructed, case let .window(id, owner) = capture.target,
              id == context.windowID, owner == context.sourcePID,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == owner else { return false }
        return true
    }

    private func setInteractionControlsPassthrough(_ enabled: Bool) {
        viewerControlsPanel?.ignoresMouseEvents = enabled
        viewerStopButton?.isHidden = enabled
        p0OpaqueButton?.isHidden = enabled
        p0ActivateButton?.isHidden = enabled
        p0CaptureButton?.isHidden = enabled
    }

    private func interactionDisplayMappings() -> [P1DisplayMapping] {
        NSScreen.screens.compactMap { screen in
            guard let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value,
                  CGDisplayIsActive(id) != 0 else { return nil }
            let bounds = CGDisplayBounds(id), frame = screen.frame
            guard bounds.minX.isFinite, bounds.minY.isFinite, bounds.width > 0, bounds.height > 0,
                  frame.minX.isFinite, frame.minY.isFinite, frame.width > 0, frame.height > 0 else { return nil }
            return P1DisplayMapping(quartz: bounds, appKit: frame)
        }
    }
    private func interactionDisplays() -> [CGRect] { interactionDisplayMappings().map(\.quartz) }

    private func investigateSelectedAX(id: CGWindowID, owner: pid_t, source: CGRect, targetBounds: CGRect) {
        guard r7Diagnostics, CommandLine.arguments.contains("--odf-p1-ax-diagnostics"), AXIsProcessTrusted(),
              outputWindow?.isVisible != true, !source.isEmpty, !targetBounds.isEmpty,
              !interactionAXBusy, ProcessInfo.processInfo.systemUptime - interactionAXLastRequest >= 2 else { return }
        let generation = capture.currentGeneration, config = processor.resolvedPlan.configVersion
        let requestAt = ProcessInfo.processInfo.systemUptime, visibilityToken = outputWarmupToken, requestSerial = liveApply.serial
        interactionAXBusy = true; interactionAXLastRequest = requestAt
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let data = P1AXInvestigation.inspect(pid: owner, targetBounds: targetBounds, source: source)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.interactionAXBusy = false
                guard self.capture.running, !self.capture.paused, self.capture.currentGeneration == generation,
                      self.processor.resolvedPlan.configVersion == config, self.liveApply.serial == requestSerial,
                      self.isInteractiveMode(self.profile.windowOutputMode), case let .window(currentID, currentOwner) = self.capture.target,
                      currentID == id, currentOwner == owner, NSWorkspace.shared.frontmostApplication?.processIdentifier == owner,
                      self.outputWindow?.isVisible != true, self.outputWarmupToken == visibilityToken,
                      self.capture.latestScreenRect() == source,
                      var result = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
                result["generation"] = generation; result["config"] = config; result["targetWindowID"] = id
                result["targetPID"] = owner; result["requestMonotonic"] = requestAt
                result["resultMonotonic"] = ProcessInfo.processInfo.systemUptime
                result["requestedTargetBounds"] = [targetBounds.minX,targetBounds.minY,targetBounds.width,targetBounds.height]
                self.recordPlanEvent("interaction_ax_observation", extra: ["interactionAX": result])
            }
        }
    }

    private func ensureInputRouter() -> LiveInputRouter {
        if let inputRouter { return inputRouter }
        let router = LiveInputRouter(mapper: { [weak self] point, version, clamp in
            guard let result = self?.processor.mapQuartzOutputPoint(point, geometryVersion: version, clamp: clamp),
                  let x = result["x"]?.doubleValue, let y = result["y"]?.doubleValue else { return nil }
            return CGPoint(x:x,y:y)
        }, verifyTarget: { [weak self] in self?.isVerifiedInputTarget($0, requireGeometry: true) ?? false },
        verifyBootstrap: { [weak self] in self?.isVerifiedBootstrapTarget($0) ?? false },
        safeReleaseTarget: { [weak self] context in
            guard let self, self.isVerifiedInputTarget(context, requireGeometry: true), let target = self.capture.target else { return false }
            return self.targetWindowState(target).front
        }, stopped: { [weak self] reason in
            guard let self else { return }
            self.interactionArmed = false; self.interactionFailure = reason
            if reason == "emergency_exit" { self.stop() }
            else { self.updateTargetPanels() }
        })
        inputRouter = router
        return router
    }

    private func reconcileInputRouter(target: CaptureTarget, interactive: Bool) {
        guard interactive, interactionArmed, case let .window(id, owner) = target else {
            if inputRouter?.active == true { inputRouter?.stop(reason:"not_interactive") }
            return
        }
        let permission = LiveInputRouter.Permission.preflight()
        guard permission.permits(relative: applied.windowOutputMode == "relative") else {
            if inputRouter?.active == true { inputRouter?.stop(reason:"permission_missing") }
            interactionFailure = !permission.listen ? "input_monitoring_missing" : (!permission.accessibility ? "accessibility_missing" : "event_modification_missing")
            return
        }
        let geometry = processor.inputGeometrySnapshot()
        guard (geometry["valid"] as? Bool) == true, let version = (geometry["version"] as? NSNumber)?.uint64Value, version > 0,
              (geometry["windowID"] as? NSNumber)?.uint32Value == id, (geometry["pid"] as? NSNumber)?.int32Value == owner,
              (geometry["generation"] as? NSNumber)?.uint64Value == capture.currentGeneration,
              let config = (geometry["config"] as? NSNumber)?.uint64Value, config == processor.resolvedPlan.configVersion,
              let epoch = (geometry["measurementEpoch"] as? NSNumber)?.uint64Value, epoch > 0,
              let displayID = (geometry["displayID"] as? NSNumber)?.uint32Value,
              let screen = outputScreen(for: applied.presentationDisplayID),
              let selectedID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              displayID == selectedID.uint32Value else {
            if inputRouter?.ready == true {
                inputRouter?.stop(reason:"geometry_unavailable"); interactionArmed = false
            } else if interactionGeometryWaitAt == 0 { interactionGeometryWaitAt = ProcessInfo.processInfo.systemUptime }
            else if ProcessInfo.processInfo.systemUptime - interactionGeometryWaitAt > 3 { interactionArmed = false }
            if !interactionArmed { inputRouter?.stop(reason:"geometry_unavailable"); outputWindow?.orderOut(nil); viewerControlsPanel?.orderOut(nil); outputPreview.refreshVisibilitySnapshot() }
            interactionFailure = "geometry_unavailable"; return
        }
        let context = LiveInputRouter.Context(sourcePID: owner, windowID: id, generation: capture.currentGeneration,
            config: config, epoch: epoch, version: version, relative: applied.windowOutputMode == "relative",
            exclusions: [], sourceDisplays: interactionDisplayMappings(), outputQuartz: CGDisplayBounds(displayID))
        let router = ensureInputRouter()
        if router.start(context) { interactionFailure = ""; interactionGeometryWaitAt = 0 }
        else if router.reason == "bootstrap_buttons_pending" {
            if interactionGeometryWaitAt == 0 { interactionGeometryWaitAt = ProcessInfo.processInfo.systemUptime }
            interactionFailure = "release_mouse_buttons"
            if ProcessInfo.processInfo.systemUptime - interactionGeometryWaitAt >= 3 {
                router.stop(reason:"bootstrap_buttons_timeout"); interactionArmed = false
                outputWindow?.orderOut(nil); viewerControlsPanel?.orderOut(nil); outputPreview.refreshVisibilitySnapshot()
            }
        } else {
            interactionFailure = router.reason; interactionArmed = false
            router.stop(reason: router.reason)
            outputWindow?.orderOut(nil); viewerControlsPanel?.orderOut(nil); outputPreview.refreshVisibilitySnapshot()
        }
    }

    private func selectedScreen() -> NSScreen? {
        outputScreen(for: profile.outputDisplayID) ?? NSScreen.screens.first
    }

    private final class TargetPanel: NSPanel {
        var viewerKeyboard = false
        var exitViewer: (() -> Void)?
        override var canBecomeKey: Bool { viewerKeyboard }
        override var canBecomeMain: Bool { false }
        override func sendEvent(_ event: NSEvent) {
            if viewerKeyboard && (event.type == .keyDown || event.type == .keyUp || event.type == .flagsChanged) {
                if event.type == .keyDown && event.keyCode == 53 { exitViewer?() }
                return
            }
            super.sendEvent(event)
        }
    }

    private func overlayPanel() -> NSPanel {
        let panel = TargetPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.canHide = false
        panel.isReleasedWhenClosed = false
        panel.hasShadow = false
        return panel
    }

    private func placeOutput() {
        guard outputWindow == nil else { return }
        let panel = overlayPanel()
        panel.isOpaque = false
        panel.backgroundColor = .clear
        outputPreview.layer?.isOpaque = false
        panel.title = EnhancementText.t("Enhanced output", "增强输出")
        panel.contentView = outputPreview
        let controls = NSStackView()
        controls.orientation = .horizontal
        controls.alignment = .centerY
        controls.spacing = 10
        controls.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
        let label = NSTextField(labelWithString: EnhancementText.t("Fullscreen viewer · input paused", "全屏预览 · 输入已暂停"))
        label.textColor = .white
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let back = NSButton(title: EnhancementText.t("Stop enhancement", "停止增强"), target: self, action: #selector(stop))
        back.bezelStyle = .rounded
        back.wantsLayer = true
        back.layer?.backgroundColor = NSColor(white: 0.30, alpha: 1).cgColor
        back.layer?.cornerRadius = 7
        back.font = .systemFont(ofSize: 13, weight: .medium)
        back.setContentCompressionResistancePriority(.required, for: .horizontal)
        viewerStopButton = back
        controls.addArrangedSubview(label)
        if p0ControlsEnabled {
            let opaque = NSButton(title: "", target: self, action: #selector(toggleP0Opaque))
            let focus = NSButton(title: "", target: self, action: #selector(toggleP0Activation))
            let cap = NSButton(title: "", target: self, action: #selector(toggleP0CaptureCap))
            for item in [opaque, focus, cap] { item.bezelStyle = .rounded; controls.addArrangedSubview(item) }
            p0OpaqueButton = opaque; p0ActivateButton = focus; p0CaptureButton = cap
            refreshP0ControlTitles()
        }
        controls.addArrangedSubview(back)
        let controlsPanel = overlayPanel()
        controlsPanel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 2)
        controlsPanel.backgroundColor = .clear
        controlsPanel.isOpaque = false
        controlsPanel.ignoresMouseEvents = false
        back.setAccessibilityLabel(back.title)
        let corner = ViewerCornerControls(controls: controls, shortStopTitle: EnhancementText.t("Stop", "停止"))
        controlsPanel.contentView = corner
        viewerControlsPanel = controlsPanel
        viewerControls = corner
        if let targetPanel = panel as? TargetPanel { targetPanel.exitViewer = { [weak self] in self?.exitFullscreenViewer() } }
        outputWindow = panel
    }

    private func refreshP0ControlTitles() {
        guard p0ControlsEnabled else { return }
        let opaque = r7Flag("--odf-r7-opaque") ? EnhancementText.t("Overlay: opaque", "遮罩：不透明") : EnhancementText.t("Overlay: clear", "遮罩：透明")
        let focus = r7Flag("--odf-r7-activate") ? EnhancementText.t("Focus: output", "焦点：输出") : EnhancementText.t("Focus: source", "焦点：来源")
        let cap = capture.captureCapFPS == 60 ? "60" : (capture.captureCapFPS == 30 ? "30" : "Auto")
        let captureTitle = EnhancementText.t("Capture: \(cap)", "采集：\(cap)")
        for item in [p0OpaqueButton, p0MainOpaqueButton] { item?.title = opaque }
        for item in [p0ActivateButton, p0MainActivateButton] { item?.title = focus }
        for item in [p0CaptureButton, p0MainCaptureButton] { item?.title = captureTitle }
    }

    @objc private func toggleP0OpaqueFromMain() { withP0MainAction { toggleP0Opaque() } }
    @objc private func toggleP0ActivationFromMain() { withP0MainAction { toggleP0Activation() } }
    @objc private func toggleP0CaptureCapFromMain() { withP0MainAction { toggleP0CaptureCap() } }

    private func withP0MainAction(_ action: () -> Void) {
        guard p0ControlsEnabled else { return }
        p0MainActionInProgress = true
        defer { p0MainActionInProgress = false }
        action()
    }

    @objc private func toggleP0Opaque() {
        guard p0ControlsEnabled else { return }
        p0OpaqueOverride = !r7Flag("--odf-r7-opaque")
        refreshP0ControlTitles()
        updateTargetPanels()
        recordPlanEvent("p0_opaque_changed", extra: ["p0ControlSurface": p0MainActionInProgress ? "main" : "overlay"])
    }

    @objc private func toggleP0Activation() {
        guard p0ControlsEnabled else { return }
        let enable = !r7Flag("--odf-r7-activate")
        p0ActivateOverride = enable
        if !enable && viewerActive { exitFullscreenViewer() }
        refreshP0ControlTitles()
        updateTargetPanels()
        recordPlanEvent("p0_activation_changed", extra: ["p0ControlSurface": p0MainActionInProgress ? "main" : "overlay"])
    }

    @objc private func toggleP0CaptureCap() {
        guard p0ControlsEnabled else { return }
        // The stream must restart to apply minimumFrameInterval. Reuse the
        // already-authorized SCContentFilter; no new picker is presented.
        if viewerActive { exitFullscreenViewer() }
        captureCapPopup.selectItem(at: capture.captureCapFPS == 60 ? 0 : 2)
        captureCapChanged()
        refreshP0ControlTitles()
        recordPlanEvent("p0_capture_cap_changed", extra: ["p0ControlSurface": p0MainActionInProgress ? "main" : "overlay"])
    }

    @objc private func exitFullscreenViewer() {
        guard viewerActive else { return }
        viewerActive = false
        viewerFollowOverride = true
        // Applying a change from the in-game panel can complete after Esc.
        // Keep that quality change without re-entering full screen.
        pendingApply?.windowOutputMode = "follow"
        if applied.windowFullscreen {
            profile.windowOutputMode = "follow"
            applied.windowOutputMode = "follow"
            windowPresentationTarget = nil
            refreshWindowPresentation()
        }
        viewerControlsPanel?.orderOut(nil)
        if let panel = outputWindow as? TargetPanel { panel.viewerKeyboard = false; panel.ignoresMouseEvents = true }
        outputWindow?.orderOut(nil)
        if !p0MainActionInProgress, let pid = viewerReturnPID, let app = NSRunningApplication(processIdentifier: pid) { app.activate(options: []) }
        viewerReturnPID = nil
        DispatchQueue.main.async { [weak self] in self?.updateTargetPanels() }
    }

    private func ensureTargetHUD() -> (NSPanel, NSPanel) {
        if let targetHUD, let targetCountdownHUD { return (targetHUD, targetCountdownHUD) }
        let panel = overlayPanel()
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        panel.backgroundColor = .clear
        panel.isOpaque = false
        let countdownPanel = overlayPanel()
        countdownPanel.level = panel.level
        countdownPanel.backgroundColor = .clear
        countdownPanel.isOpaque = false
        let countdownHost = NSView()
        countdownHost.wantsLayer = true
        countdownHost.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
        countdownHost.layer?.cornerRadius = 12
        let plate = NSView()
        plate.wantsLayer = true
        plate.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.62).cgColor
        plate.layer?.cornerRadius = 6
        targetFPS.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        targetFPS.textColor = .white
        targetFPS.maximumNumberOfLines = 0
        targetFPS.lineBreakMode = .byWordWrapping
        targetCountdown.font = .systemFont(ofSize: 54, weight: .bold)
        targetCountdown.textColor = .white
        targetCountdown.alignment = .center
        targetFPS.translatesAutoresizingMaskIntoConstraints = false
        targetCountdown.translatesAutoresizingMaskIntoConstraints = false
        plate.addSubview(targetFPS)
        countdownHost.addSubview(targetCountdown)
        NSLayoutConstraint.activate([
            targetFPS.leadingAnchor.constraint(equalTo: plate.leadingAnchor, constant: 8),
            targetFPS.trailingAnchor.constraint(equalTo: plate.trailingAnchor, constant: -8),
            targetFPS.topAnchor.constraint(equalTo: plate.topAnchor, constant: 4),
            targetFPS.bottomAnchor.constraint(equalTo: plate.bottomAnchor, constant: -4),
            targetCountdown.centerXAnchor.constraint(equalTo: countdownHost.centerXAnchor),
            targetCountdown.centerYAnchor.constraint(equalTo: countdownHost.centerYAnchor),
        ])
        targetCountdown.stringValue = countdown.active ? "\(countdown.remaining)" : ""
        targetCountdown.isHidden = !countdown.active
        plate.isHidden = fpsSwitch.state != .on
        panel.contentView = plate
        countdownPanel.contentView = countdownHost
        targetHUD = panel
        targetCountdownHUD = countdownPanel
        return (panel, countdownPanel)
    }

    private struct TargetWindowState {
        var exists: Bool
        var onscreen: Bool
        var front: Bool
        var frame: NSRect
        var contentRectVerified: Bool
        var verifiedScreenRect: CGRect? = nil
        var screenRectHost: UInt64 = 0
        var observedWindowBounds: CGRect = .null
    }

    private func nativeFrame(_ rect: CGRect) -> NSRect {
        let candidates: [(NSScreen, CGRect)] = NSScreen.screens.compactMap { screen in
            guard let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value else { return nil }
            let cg = CGDisplayBounds(id)
            return cg.width > 0 && cg.height > 0 ? (screen, cg) : nil
        }
        guard let (screen, cg) = candidates.max(by: {
            let a = $0.1.intersection(rect), b = $1.1.intersection(rect)
            let aArea = a.isNull ? 0 : max(0, a.width) * max(0, a.height)
            let bArea = b.isNull ? 0 : max(0, b.width) * max(0, b.height)
            return aArea < bArea
        }) else { return .zero }
        return TargetOverlayPolicy.nativeFrame(rect, cgDisplay: cg, screen: screen.frame)
    }

    private func targetWindowState(_ target: CaptureTarget) -> TargetWindowState {
        targetDecision = [:]
        competingWindow = nil
        let records: [[String: Any]]?
        switch target {
        case let .window(id, _):
            records = TargetOverlayPolicy.targetRecords(id: id) { options, window in
                CGWindowListCopyWindowInfo(options, window) as? [[String: Any]]
            }
        case .display:
            // Only check availability here. Display geometry comes from the display ID.
            records = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]]
        }
        guard let raw = records else {
            targetDecisionReason = "window_list_unavailable"
            return .init(exists: false, onscreen: false, front: false, frame: .zero, contentRectVerified: false)
        }
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if let frontPID { targetDecision["frontProcessPID"] = frontPID }
        func record(_ metadata: TargetOverlayPolicy.WindowMetadata, prefix: String) {
            targetDecision[prefix + "ID"] = metadata.id
            targetDecision[prefix + "OwnerPID"] = metadata.owner
            targetDecision[prefix + "Layer"] = metadata.layer
            if let alpha = metadata.alpha { targetDecision[prefix + "Alpha"] = alpha }
            targetDecision[prefix + "Onscreen"] = metadata.onscreen
            targetDecision[prefix + "Bounds"] = [metadata.bounds.minX, metadata.bounds.minY, metadata.bounds.width, metadata.bounds.height]
        }
        switch target {
        case let .window(id, owner):
            let ordered = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]]
            let decision = TargetOverlayPolicy.evaluateWindow(raw, orderedOnscreen: ordered, id: id, owner: owner, frontPID: frontPID)
            targetDecision["targetIgnoredWindows"] = decision.ignored.map { item -> [String: Any] in
                ["id": item.id, "bounds": [item.bounds.minX, item.bounds.minY, item.bounds.width, item.bounds.height],
                 "layer": item.layer, "alpha": item.alpha as Any? ?? NSNull(), "name": item.name as Any? ?? NSNull()]
            }
            targetDecisionReason = decision.reason
            if decision.reason == "other_window_frontmost" { competingWindow = decision.competing?.id }
            if let target = decision.target { record(target, prefix: "targetCG") }
            if let competing = decision.competing { record(competing, prefix: "competingCG") }
            guard let chosen = decision.target else {
                return .init(exists: decision.reason != "target_missing", onscreen: false, front: false, frame: .zero, contentRectVerified: false)
            }
            guard chosen.owner == owner else { return .init(exists: false, onscreen: false, front: false, frame: .zero, contentRectVerified: false) }
            let rect = chosen.bounds
            let captured = capture.latestScreenRectSnapshot()
            let content = captured.flatMap { value in rect.insetBy(dx: -4, dy: -4).contains(value.rect) ? value.rect : nil }
            return .init(exists: true, onscreen: chosen.onscreen, front: decision.matches,
                         frame: nativeFrame(content ?? rect), contentRectVerified: content != nil, verifiedScreenRect: content,
                         screenRectHost: captured?.host ?? 0, observedWindowBounds: rect)
        case let .display(id):
            guard CGDisplayIsActive(id) != 0 else { targetDecisionReason = "display_unavailable"; return .init(exists: false, onscreen: false, front: false, frame: .zero, contentRectVerified: false) }
            let rect = CGDisplayBounds(id)
            let frontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
            let systemUI: Set<String> = ["com.apple.controlcenter", "com.apple.systemuiserver", "com.apple.loginwindow", "com.apple.SecurityAgent", "com.apple.systempreferences"]
            let front = frontPID != nil && frontPID != ProcessInfo.processInfo.processIdentifier && !systemUI.contains(frontBundle)
            targetDecisionReason = front ? "matched" : (frontPID == nil ? "front_process_unknown" : "workbench_or_system_frontmost")
            guard capture.region != nil else {
                return .init(exists: true, onscreen: true, front: front, frame: nativeFrame(rect), contentRectVerified: true)
            }
            let captured = capture.latestScreenRectSnapshot()
            return .init(exists: true, onscreen: true, front: front, frame: nativeFrame(captured?.rect ?? rect),
                         contentRectVerified: captured != nil)
        }
    }

    private func updateTargetPanels() {
        defer { updateComparePanels(); syncGameControls() }
        if let session = quickWindow {
            guard session.owner == NSWorkspace.shared.frontmostApplication?.processIdentifier else {
                leaveQuickWindow()
                return
            }
            if !session.visible && ProcessInfo.processInfo.systemUptime - session.start > 10 {
                stopQuickWindow(EnhancementText.t("Window not ready. Try again.", "窗口未就绪，请重试"))
                return
            }
            if session.restore == nil { return }
            guard capture.target == session.target else { stopQuickWindow(); return }
        }
        guard profile.sourceKind != "file", let target = capture.target else {
            exitShortcut.setActive(false)
            if inputRouter?.active == true || interactionArmed {
                inputRouter?.stop(reason:"source_closed"); interactionArmed = false; interactionObstructionWait.reset()
            }
            outputPreview.observeVerifiedWindowGeometry(nil)
            viewerActive = false
            viewerReturnPID = nil
            (outputWindow as? TargetPanel)?.viewerKeyboard = false
            targetOnscreen = false
            targetFrontmost = false
            targetFrame = .zero
            targetContentRectVerified = false
            targetDecision = [:]; targetDecisionReason = "no_target"
            outputHiddenReason = "no_target"; hudHiddenReason = "no_target"
            if outputWindow?.isVisible == true { outputWarmupToken &+= 1 }
            outputWindow?.orderOut(nil); targetHUD?.orderOut(nil); targetCountdownHUD?.orderOut(nil); viewerControlsPanel?.orderOut(nil)
            outputPreview.refreshVisibilitySnapshot()
            return
        }
        exitShortcut.setActive(capture.running && isEnhancing)
        let state = targetWindowState(target)
        if let session = quickWindow {
            guard state.exists || session.id != session.home else { stopQuickWindow(); return }
            guard state.front, state.onscreen else { leaveQuickWindow(); return }
            if !session.submitted, capture.running, capture.latestFrameGeometrySnapshot() != nil {
                session.submitted = true
                applyAfterCountdown(snapshot: profile)
            }
        }
        let ownViewerFront = viewerActive && NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
        let targetReady = state.front || (ownViewerFront && state.exists && state.onscreen)
        targetOnscreen = state.onscreen
        targetFrontmost = targetReady
        targetFrame = state.frame
        syncRawCadenceEnvironment()
        targetContentRectVerified = state.contentRectVerified
        if state.onscreen { targetWasOnscreen = true }
        if !delayedWindowSelection && (targetDecisionReason == "target_identity_changed_in_ordered_list" || (targetDecisionReason != "target_metadata_incomplete" && targetDecisionReason != "window_list_unavailable" && TargetOverlayPolicy.shouldCancel(exists: state.exists, onscreen: state.onscreen, wasOnscreen: targetWasOnscreen))) {
            cancelCountdown()
        }
        if interactionArmed && (interactionRequestGeneration != capture.currentGeneration ||
                                interactionRequestConfig != processor.resolvedPlan.configVersion) {
            inputRouter?.stop(reason: "identity_changed"); interactionArmed = false; interactionObstructionWait.reset(); interactionFailure = "target_unavailable"
        }
        if interactionArmed && capture.running && !capture.paused && state.exists && state.onscreen && !state.frame.isEmpty {
            switch P1FocusPolicy.decide(targetReady: targetReady, acquired: interactionFocusAcquired,
                ownFront: NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier,
                now: ProcessInfo.processInfo.systemUptime, deadline: interactionFocusDeadline) {
            case .wait:
                outputPreview.observeVerifiedWindowGeometry(nil)
                outputWindow?.orderOut(nil); viewerControlsPanel?.orderOut(nil); outputPreview.refreshVisibilitySnapshot()
                interactionFailure = "waiting_source_focus"; outputHiddenReason = "waiting_source_focus"; return
            case .ready: interactionFocusAcquired = true
            case .cancel:
                inputRouter?.stop(reason:"target_unavailable"); interactionArmed = false; interactionObstructionWait.reset(); interactionFailure = "target_unavailable"
            }
        }
        guard capture.running && !capture.paused && targetReady && !state.frame.isEmpty else {
            if inputRouter?.active == true || interactionArmed {
                inputRouter?.stop(reason:"target_unavailable"); interactionArmed = false; interactionObstructionWait.reset(); interactionFailure = "target_unavailable"
            }
            outputPreview.observeVerifiedWindowGeometry(nil)
            viewerActive = false
            viewerControlsPanel?.orderOut(nil)
            (outputWindow as? TargetPanel)?.viewerKeyboard = false
            let reason = !capture.running ? "capture_not_running" : (capture.paused ? "paused" : (!targetReady ? targetDecisionReason : "geometry_unavailable"))
            outputHiddenReason = reason; hudHiddenReason = reason
            if outputWindow?.isVisible == true { outputWarmupToken &+= 1 }
            pictureNotice?.orderOut(nil)
            outputWindow?.orderOut(nil); targetHUD?.orderOut(nil); targetCountdownHUD?.orderOut(nil)
            outputPreview.refreshVisibilitySnapshot()
            return
        }
        let planActive = processor.resolvedPlan.committed && (processor.resolvedPlan.interpolationActive || processor.resolvedPlan.scaleActive || applied.hasLiveLook || r7Flag("--odf-r7-passthrough") || (profile.sourceKind == "window" && applied.windowOutputMode != "follow"))
        let windowTarget: Bool
        if case .window = target { windowTarget = true } else { windowTarget = false }
        // The diagnostic viewer still blocks input and never starts mapping.
        let diagnosticFullscreen = windowTarget && r7Flag("--odf-r7-fullscreen-geometry")
        let requestedInteractive = windowTarget && isInteractiveMode(applied.windowOutputMode)
        let permission = requestedInteractive ? LiveInputRouter.Permission.preflight() : nil
        let interactionAvailable = requestedInteractive && interactionArmed && exitShortcut.isRegistered &&
            windowPresentationTarget == target && !comparing && capture.region == nil &&
            permission?.permits(relative: applied.windowOutputMode == "relative") == true
        if requestedInteractive && !interactionAvailable {
            if inputRouter?.active == true { inputRouter?.stop(reason:"interaction_restricted") }
            if !interactionArmed { if interactionFailure.isEmpty { interactionFailure = "apply_to_start" } }
            else if permission?.listen != true { interactionFailure = "input_monitoring_missing" }
            else if permission?.accessibility != true { interactionFailure = "accessibility_missing" }
            else if applied.windowOutputMode == "absolute" && permission?.post != true { interactionFailure = "event_modification_missing" }
            else { interactionFailure = "comparison_unsupported" }
            // Never cover the desktop with no way to stop mapping.
            applied.windowOutputMode = "follow"
            interactionArmed = false
            setInteractionControlsPassthrough(false)
            outputPreview.invalidateSharedGeometry()
            outputWindow?.orderOut(nil); viewerControlsPanel?.orderOut(nil); outputPreview.refreshVisibilitySnapshot()
            if isInteractiveMode(profile.windowOutputMode) {
                statusLabel.stringValue = !exitShortcut.isRegistered
                    ? EnhancementText.t("Choose an available exit shortcut before mapping the mouse.", "请先设置可用的退出增强快捷键，再映射鼠标。")
                    : EnhancementText.t("Mouse mapping stopped. Check the window and permissions, then apply again.",
                                        "鼠标映射已停止。请检查窗口及权限，再重新应用。")
                statusLabel.textColor = .systemOrange
            }
            outputHiddenReason = "interaction_restricted"; return
        }
        if interactionAvailable { setInteractionControlsPassthrough(inputRouter?.ready == true) }
        if interactionAvailable, case let .window(id, owner) = target, let source = state.verifiedScreenRect,
           outputWindow != nil {
            // Exclude only panels this controller will make pass-through after
            // the router starts. Their actual input state is untouched here.
            func windowID(_ window: NSWindow?) -> CGWindowID? {
                guard let window, window.windowNumber > 0 else { return nil }
                return CGWindowID(window.windowNumber)
            }
            let huds = [targetHUD, targetCountdownHUD].compactMap { $0 }
                .filter { $0.ignoresMouseEvents }.compactMap { windowID($0) }
            let passthrough = TargetOverlayPolicy.interactionOwnedPassThrough(
                output: windowID(outputWindow), controls: windowID(viewerControlsPanel), huds: huds)
            let ordered = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
            let displays = interactionDisplays()
            let guardResult = TargetOverlayPolicy.interactionGuard(ordered, id: id, owner: owner, source: source, passthrough: passthrough)
            let pointValidatedAbsolute = applied.windowOutputMode == "absolute"
            interactionSourceUnobstructed = !displays.isEmpty && (pointValidatedAbsolute || guardResult.clear)
            if r7Diagnostics {
                var detail = guardResult.diagnostic
                detail["enforcement"] = pointValidatedAbsolute ? "per_event_exact_window" : "full_source_guard"
                if displays.isEmpty { detail["clear"] = false; detail["reason"] = "active_displays_unavailable" }
                detail["activeDisplaysQuartz"] = displays.map { [$0.minX, $0.minY, $0.width, $0.height] }
                detail["knownOwnedWindowIDs"] = excludedIDs()
                detail["passthroughWindowIDs"] = passthrough.sorted()
                detail["targetWindowID"] = id; detail["targetPID"] = owner
                detail["generation"] = capture.currentGeneration; detail["config"] = processor.resolvedPlan.configVersion
                if interactionGuardFirst == nil && !interactionSourceUnobstructed { interactionGuardFirst = detail }
                if interactionGuardLast.map({ !NSDictionary(dictionary: $0).isEqual(to: detail) }) ?? true {
                    interactionGuardLast = detail
                    recordPlanEvent("interaction_guard_changed")
                }
            }
            if pointValidatedAbsolute && !guardResult.clear && outputWindow?.isVisible != true {
                investigateSelectedAX(id: id, owner: owner, source: source, targetBounds: state.observedWindowBounds)
            }
            if !interactionSourceUnobstructed {
                inputRouter?.stop(reason: "source_obstructed")
                let mayWait = interactionObstructionWait.observe(blocked: true, now: ProcessInfo.processInfo.systemUptime,
                    generation: capture.currentGeneration, config: processor.resolvedPlan.configVersion)
                interactionArmed = mayWait; interactionFailure = mayWait ? "source_obstructed_waiting" : "source_obstructed"
                interactionGeometryWaitAt = 0
                if outputWindow?.isVisible == true { outputWarmupToken &+= 1 }
                outputPreview.invalidateSharedGeometry()
                outputWindow?.orderOut(nil); viewerControlsPanel?.orderOut(nil); outputPreview.refreshVisibilitySnapshot()
                investigateSelectedAX(id: id, owner: owner, source: source, targetBounds: state.observedWindowBounds)
                outputHiddenReason = mayWait ? "source_obstructed_waiting" : "source_obstructed"; return
            }
            guard interactionObstructionWait.observe(blocked: false, now: ProcessInfo.processInfo.systemUptime,
                generation: capture.currentGeneration, config: processor.resolvedPlan.configVersion) else {
                inputRouter?.stop(reason: "obstruction_timeout"); interactionArmed = false; interactionFailure = "source_obstructed"
                outputPreview.invalidateSharedGeometry(); outputWindow?.orderOut(nil); viewerControlsPanel?.orderOut(nil)
                outputPreview.refreshVisibilitySnapshot(); outputHiddenReason = "source_obstructed"; return
            }
            if interactionFailure == "source_obstructed_waiting" { interactionFailure = "" }
        } else {
            interactionSourceUnobstructed = false
            setInteractionControlsPassthrough(false)
        }
        if interactionAvailable && applied.windowOutputMode == "absolute", case let .window(id, owner) = target,
           inputRouter?.active != true {
            let router = ensureInputRouter()
            let outputID = outputScreen(for: applied.presentationDisplayID).flatMap {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
            }
            let outputBounds = outputID.map(CGDisplayBounds) ?? .null
            let preparing = LiveInputRouter.Context(sourcePID: owner, windowID: id, generation: capture.currentGeneration,
                config: processor.resolvedPlan.configVersion, epoch: 0, version: 0, relative: false,
                exclusions: [], sourceDisplays: interactionDisplayMappings(), outputQuartz: outputBounds)
            if !router.startBootstrap(preparing, controlWindowID: viewerControlsPanel?.windowNumber ?? 0, outputQuartz: outputBounds) {
                if router.reason == "bootstrap_buttons_down" {
                    if interactionGeometryWaitAt == 0 { interactionGeometryWaitAt = ProcessInfo.processInfo.systemUptime }
                    if ProcessInfo.processInfo.systemUptime - interactionGeometryWaitAt >= 3 { interactionArmed = false }
                    interactionFailure = "release_mouse_buttons"
                } else { interactionArmed = false; interactionFailure = router.reason }
                outputWindow?.orderOut(nil); viewerControlsPanel?.orderOut(nil); outputPreview.refreshVisibilitySnapshot()
                outputHiddenReason = "bootstrap_unavailable"; return
            }
        }
        let explicitViewer = TargetOverlayPolicy.activeWindowViewer(windowTarget: windowTarget,
            viewerSelected: applied.windowOutputMode == "viewer", viewerFollowOverride: viewerFollowOverride)
        let fullscreen = TargetOverlayPolicy.usesFullscreen(windowTarget: windowTarget, explicitViewer: explicitViewer,
            interactiveAvailable: interactionAvailable, diagnosticFullscreen: diagnosticFullscreen,
            viewerFollowOverride: viewerFollowOverride)
        let screenFrame = fullscreen ? outputScreen(for: applied.presentationDisplayID)?.frame : nil
        let outputFrame = TargetOverlayPolicy.outputFrame(target: state.frame, fullscreen: fullscreen, display: screenFrame)
        let alignedInput = !windowTarget || diagnosticFullscreen || explicitViewer || TargetOverlayPolicy.windowInputAligned(viewMode: profile.viewMode)
        outputHiddenReason = !alignedInput ? "compare_not_input_aligned" : (!planActive ? "no_plan" : (!state.contentRectVerified ? "content_rect_unverified" : (outputFrame == nil ? "output_display_unavailable" : (outputWindow == nil ? "output_not_created" : "none"))))
        if !alignedInput {
            statusLabel.stringValue = EnhancementText.t("Comparison cannot align with source input; output hidden. Choose enhanced or original.", "对比画面无法与来源操作位置对齐，输出已隐藏；请选择增强或原始画面。")
            statusLabel.textColor = .systemOrange
        }
        if planActive && (!state.contentRectVerified || outputFrame == nil) && !targetGeometryWarned {
            targetGeometryWarned = true
            statusLabel.stringValue = outputFrame == nil
                ? EnhancementText.t("The selected output display is unavailable.", "所选输出显示器不可用。")
                : EnhancementText.t("Waiting for the target content position; output remains hidden.", "正在等待目标内容位置，增强画面暂时隐藏。")
            statusLabel.textColor = .systemOrange
        } else if state.contentRectVerified && outputFrame != nil {
            if targetGeometryWarned && planActive && [
                EnhancementText.t("The selected output display is unavailable.", "所选输出显示器不可用。"),
                EnhancementText.t("Waiting for the target content position; output remains hidden.", "正在等待目标内容位置，增强画面暂时隐藏。")
            ].contains(statusLabel.stringValue) {
                statusLabel.stringValue = EnhancementText.t("Enhancement running", "增强运行")
                statusLabel.textColor = .labelColor
            }
            targetGeometryWarned = false
        }
        var hudFrame = state.frame
        if planActive && alignedInput && state.contentRectVerified, let frame = outputFrame, let panel = outputWindow {
            let followsWindow: Bool
            if case .window = target { followsWindow = !fullscreen }
            else { followsWindow = capture.region != nil && !fullscreen }
            outputFollowsWindow = followsWindow
            // Fullscreen viewing already fills the output; avoid transparent-window composition.
            let opaque = interactionAvailable ? false : (explicitViewer || (windowTarget ? r7Flag("--odf-r7-opaque") : true))
            panel.isOpaque = opaque
            panel.backgroundColor = opaque ? .black : .clear
            outputPreview.layer?.isOpaque = opaque
            outputPreview.setFollowTargetContent(followsWindow)
            // A scaled fullscreen picture is not aligned with the source.
            // Absorb pointer input instead of misdirecting it underneath; the
            // aligned follow-window mode retains normal click-through.
            panel.ignoresMouseEvents = !fullscreen || (interactionAvailable && inputRouter?.ready == true)
            let diagnosticActivate = windowTarget && !interactionAvailable && r7Flag("--odf-r7-activate")
            if interactionAvailable {
                viewerActive = false; viewerReturnPID = nil
                (panel as? TargetPanel)?.viewerKeyboard = false
            }
            let enteringViewer = ((!windowTarget && fullscreen) || diagnosticActivate || explicitViewer) && !viewerActive
            if enteringViewer {
                viewerReturnPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
                viewerActive = true
                (panel as? TargetPanel)?.viewerKeyboard = true
            } else if !fullscreen && !diagnosticActivate && viewerActive {
                viewerActive = false
                viewerReturnPID = nil
                (panel as? TargetPanel)?.viewerKeyboard = false
            }
            if (fullscreen || windowTarget), let corner = viewerControls {
                if let label = corner.controls.arrangedSubviews.first as? NSTextField {
                    label.stringValue = interactionAvailable ? (inputRouter?.ready == true ? String(format: EnhancementText.t("Mouse mapped · %@ to stop", "已映射鼠标 · %@ 停止"), exitShortcut.displayString) : String(format: EnhancementText.t("Preparing · %@ to stop", "正在准备 · %@ 停止"), exitShortcut.displayString)) : (diagnosticFullscreen ? EnhancementText.t("Diagnostic fullscreen · input blocked", "诊断全屏 · 输入已阻止") : (explicitViewer ? EnhancementText.t("Fullscreen viewer · input paused", "全屏观看 · 输入已暂停") : (windowTarget ? EnhancementText.t("Aligned to source · interactive", "按来源位置增强 · 可直接操作") : EnhancementText.t("Fullscreen viewer · input paused", "全屏预览 · 输入已暂停"))))
                }
                let mode = viewerControlMode.effective(shortcutAvailable: exitShortcut.isRegistered,
                                                       requiresNotice: interactionAvailable || diagnosticFullscreen || p0OpaqueButton != nil)
                corner.present(in: frame, mode: mode, revealTitle: EnhancementText.t("Show controls", "展开控制条"))
            } else { viewerControlsPanel?.orderOut(nil) }
            hudFrame = frame
            if panel.frame != frame { outputPreview.observeVerifiedWindowGeometry(nil); panel.setFrame(frame, display: true) }
            if !panel.isVisible {
                outputWarmupToken &+= 1
                panel.alphaValue = 0.001
                outputWarmupStartedAt = ProcessInfo.processInfo.systemUptime
                outputWarmupWarningShown = false
                processor.awaitOutputSurface(withToken: outputWarmupToken, minimumCaptureHost: outputMinimumCaptureHost)
                panel.orderFrontRegardless()
                recordPlanEvent("output_enter")
            }
            if enteringViewer {
                NSApp.activate(ignoringOtherApps: true)
                panel.makeKeyAndOrderFront(nil)
            }
            if panel.alphaValue < 1 {
                outputHiddenReason = "warming"
                if !outputWarmupWarningShown && outputWarmupStartedAt > 0 && ProcessInfo.processInfo.systemUptime - outputWarmupStartedAt > 3 {
                    outputWarmupWarningShown = true
                    statusLabel.stringValue = EnhancementText.t("Output is not ready. Stop and try again, or choose another scaler.", "增强画面尚未准备好，请停止后重试或选择其他缩放方式。")
                    statusLabel.textColor = .systemOrange
                }
            }
        } else {
            outputPreview.observeVerifiedWindowGeometry(nil)
            if viewerActive { exitFullscreenViewer() }
            if outputWindow?.isVisible == true { outputWarmupToken &+= 1 }
            outputWindow?.orderOut(nil)
            viewerControlsPanel?.orderOut(nil)
        }
        let showTargetCountdown = countdown.active && !delayedWindowSelection && !startImmediatelyAfterPreparation && !sourceWindowPreparing
        if showTargetCountdown || fpsSwitch.state == .on {
            hudHiddenReason = "none"
            let (fpsPanel, countdownPanel) = ensureTargetHUD()
            if fpsSwitch.state == .on {
                let natural = targetFPS.fittingSize
                let width = min(max(80, hudFrame.width - 24), max(80, natural.width + 16))
                let cellHeight = targetFPS.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width - 16, height: 1000)).height ?? natural.height
                let height = max(30, cellHeight + 8)
                let fpsFrame = NSRect(x: hudFrame.minX + 12, y: hudFrame.maxY - height - 12, width: width, height: height)
                if fpsPanel.frame != fpsFrame { fpsPanel.setFrame(fpsFrame, display: true) }
                if !fpsPanel.isVisible { fpsPanel.orderFrontRegardless() }
            } else { fpsPanel.orderOut(nil) }
            if showTargetCountdown {
                let timerFrame = NSRect(x: hudFrame.midX - 41, y: hudFrame.midY - 41, width: 82, height: 82)
                if countdownPanel.frame != timerFrame { countdownPanel.setFrame(timerFrame, display: true) }
                if !countdownPanel.isVisible { countdownPanel.orderFrontRegardless() }
            } else { countdownPanel.orderOut(nil) }
            let requestedFPSVisible = fpsSwitch.state != .on || fpsPanel.isVisible
            let requestedCountdownVisible = !showTargetCountdown || countdownPanel.isVisible
            if !requestedFPSVisible || !requestedCountdownVisible { hudHiddenReason = "panel_not_visible" }
        } else { targetHUD?.orderOut(nil); targetCountdownHUD?.orderOut(nil); hudHiddenReason = "hud_disabled" }
        outputPreview.refreshVisibilitySnapshot()
        observeOutputGeometry(target: target, state: state, planActive: planActive, alignedInput: alignedInput)
        reconcileInputRouter(target: target, interactive: interactionAvailable)
        if interactionAvailable, let panel = outputWindow {
            let active = TargetOverlayPolicy.interactionCanPassThrough(available: interactionAvailable, routerActive: inputRouter?.ready == true)
            panel.ignoresMouseEvents = active
            setInteractionControlsPassthrough(active)
            if active, let label = viewerControls?.controls.arrangedSubviews.first as? NSTextField {
                label.stringValue = String(format: EnhancementText.t("Mouse mapped · %@ to stop", "已映射鼠标 · %@ 停止"), exitShortcut.displayString)
            }
        }
    }

    private func observeOutputGeometry(target: CaptureTarget, state: TargetWindowState, planActive: Bool, alignedInput: Bool) {
        if case let .window(id, _) = target, !state.observedWindowBounds.isNull,
           (geometryObservedWindow != id || geometryObservedGeneration != capture.currentGeneration || geometryObservedBounds != state.observedWindowBounds) {
            outputPreview.invalidateSharedGeometry()
            geometryObservedWindow = id; geometryObservedGeneration = capture.currentGeneration
            geometryObservedBounds = state.observedWindowBounds; geometryBoundsChangedHost = mach_absolute_time()
        }
        guard case let .window(id, owner) = target, let source = state.verifiedScreenRect,
              state.contentRectVerified, state.screenRectHost > geometryBoundsChangedHost,
              targetFrontmost, planActive, alignedInput, !comparing,
              let panel = outputWindow, panel.isVisible, panel.alphaValue >= 0.99,
              outputPreview.drawableVisibleSnapshot, outputPreview.exposedSnapshot,
              let screen = panel.screen,
              let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value,
              displayID != 0, lastStatsReceipt > 0, ProcessInfo.processInfo.systemUptime - lastStatsReceipt < 1.5,
              (lastStats["snapshotStale"] as? Bool) != true,
              (lastStats["sourceGeneration"] as? NSNumber)?.uint64Value == capture.currentGeneration,
              (lastStats["configVersion"] as? NSNumber)?.uint64Value == processor.resolvedPlan.configVersion,
              let epoch = (lastStats["measurementEpoch"] as? NSNumber)?.uint64Value, epoch > 0 else {
            outputPreview.observeVerifiedWindowGeometry(nil); return
        }
        func rect(_ r: CGRect) -> [CGFloat] { [r.minX, r.minY, r.width, r.height] }
        outputPreview.observeVerifiedWindowGeometry(["generation": capture.currentGeneration, "windowID": id, "pid": owner,
            "config": processor.resolvedPlan.configVersion, "epoch": epoch, "displayID": displayID,
            "screenRect": rect(source), "windowBounds": rect(state.observedWindowBounds),
            "panelFrame": rect(panel.frame), "displayFrame": rect(screen.frame),
            "displayBoundsQuartz": rect(CGDisplayBounds(displayID)),
            "backingScale": panel.backingScaleFactor, "verified": true])
    }

    private func excludedIDs() -> [Int] {
        [window?.windowNumber, outputWindow?.windowNumber, targetHUD?.windowNumber, targetCountdownHUD?.windowNumber, viewerControlsPanel?.windowNumber,
         comparePanels?.line.windowNumber, comparePanels?.grip.windowNumber].compactMap { $0 }.filter { $0 > 0 } + screenCountdownPanels.map(\.windowNumber)
    }

    private func applyAppearance() {
        let appearance = profile.windowAppearance
        window?.appearance = appearance
        window?.backgroundColor = appearance?.name == .aqua ? NSColor(white: 0.963, alpha: 1) : NSColor(white: 0.145, alpha: 1)
        settingsWindow?.appearance = appearance
        experimentComparisonPanel?.window?.appearance = appearance
        OfflineExportController.appearance = appearance
    }

    @discardableResult private func saveCurrentProfile() -> Bool {
        if quickWindow?.restore != nil { return true }
        // Automatic sessions are transient and never replace a manual preset.
        do {
            if AppRule.isTemporary(profile.configID) {
                try AppRules.saveAppearance(profile.appearance, in: &autoPrevious)
                return true
            }
            try EnhancementProfileStore.saveCurrent(profile)
            return true
        } catch {
            statusLabel.stringValue = error.localizedDescription
            statusLabel.textColor = .systemRed
            return false
        }
    }

    private func persist() {
        _ = saveCurrentProfile()
    }

    func windowWillClose(_ notification: Notification) {
        clearGameCheck()
        guidePopover?.close()
        guideStep = nil
        guideStartScheduled = false
#if ODF_AIR_BETA_DIAGNOSTIC
        if Self.betaSessionRecordingEnabled { finishBetaSession(reason: "window_close") {}; return }
#endif
        stop()
    }
}

// MARK: - Remembered apps

extension EnhancementWorkbenchController: NSMenuDelegate {
    private var selectedAppWindow: AppWindow? {
        guard profile.sourceKind == "window", activeSourceKind == "window", !activeSourceBundle.isEmpty,
              case let .window(id, owner) = capture.target else { return nil }
        return AppWindow(id: id, pid: owner, bundle: activeSourceBundle)
    }

    /// The selected window can be remembered. In IINA only a movie window qualifies.
    private var selectedAppIsMemorable: Bool {
        guard let target = selectedAppWindow else { return false }
        guard target.namesMovies else { return target.pid != ProcessInfo.processInfo.processIdentifier }
        guard AppWindow.isMovie(activeSourceTitle), let windows = AppWindow.windows(pid: target.pid) else { return false }
        return target.isMovieWindow(in: windows)
    }

    private var selectedAppName: String {
        NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == activeSourceBundle }?.localizedName
            ?? appRules.rule(for: activeSourceBundle)?.name ?? activeSourceBundle
    }

    private func cancelAppWatch(stopping target: AppWindow?) {
        guard let target, appRules.rule(for: target.bundle) != nil,
              let app = NSRunningApplication(processIdentifier: target.pid) else {
            appWatch.cancel(stopping: target)
            return
        }
        appWatch.cancel(stopping: target, browser: AppActivity.isBrowser(app))
    }

    private func updateRememberCommand() {
        guard let menu = NSApp.mainMenu?.items.compactMap(\.submenu).first(where: {
            $0.identifier?.rawValue == "sp.fileMenu"
        }) else { return }
        let action = #selector(toggleRememberApp)
        let index = menu.indexOfItem(withTarget: self, andAction: action)
        if rememberApp.isHidden {
            if index >= 0 { menu.removeItem(at: index) }
            return
        }
        let item = index >= 0 ? menu.items[index] : NSMenuItem(title: "", action: action, keyEquivalent: "")
        if item.menu == nil {
            item.target = self
            menu.insertItem(item, at: menu.indexOfItem(withTarget: nil, andAction: #selector(AppDelegate.openQualityWorkbenchAction(_:))) + 1)
        }
        item.title = EnhancementText.t("Auto Enhance \(selectedAppName)", "自动增强 \(selectedAppName)")
        item.state = rememberApp.state
    }

    @objc private func toggleRememberApp() {
        if appRules.rule(for: activeSourceBundle) != nil { forget(activeSourceBundle); return }
        defer { refreshSourceBar() }
        guard selectedAppIsMemorable else { return }
        readControls()
        guard profile.hasEnhancement else {
            showNotice(EnhancementText.t("Turn on frame generation, upscaling or picture effects.", "请开启补帧、超分或画面效果。"))
            return
        }
        var rules = appRules
        rules.set(AppRule(bundle: activeSourceBundle, name: selectedAppName, profile: profile))
        setAppRules(rules)
    }

    private func setAppRules(_ new: AppRules) {
        let active = autoPrevious == nil ? nil : activeSourceBundle
        do {
            try AppRules.save(new)
            if appRules.paused != new.paused { appWatch = AppWatch() }
            else if new.apps.map(\.bundle) != appRules.apps.map(\.bundle) { appWatch.retainRules(new) }
            appRules = new
            if new.paused, !delayedWindowSelection, autoPrevious != nil ||
                (selectedAppWindow?.namesMovies == true && selectedAppIsMemorable && new.rule(for: activeSourceBundle) != nil) {
                finishAutomaticSource()
            } else if let active, new.rule(for: active) == nil { stopImmediately() }
            refreshSourceBar()
        } catch {
            // Even if storage is unavailable, honor a stop for this session.
            if new.paused || active.map({ new.rule(for: $0) == nil }) == true {
                appRules.paused = true
                appWatch.cancel()
                if autoPrevious != nil { stopImmediately() }
            }
            showWorkbench()
            statusLabel.stringValue = EnhancementText.t("Couldn't save the automatic enhancement setting. Try again.", "无法保存自动增强设置，请重试。")
            statusLabel.textColor = .systemRed
        }
    }

    @objc private func pauseAutoEnhance() {
        var rules = appRules
        rules.paused.toggle()
        setAppRules(rules)
    }

    @objc private func forgetApp(_ sender: NSMenuItem) {
        if let bundle = sender.representedObject as? String { forget(bundle) }
    }

    private func forget(_ bundle: String) {
        var rules = appRules
        rules.remove(bundle)
        setAppRules(rules)
    }

    @objc private func openWorkbenchForApps() {
        showWorkbench()
        showPage(0)
        if profile.sourceKind != "window" && availableForApps { switchToLiveSource("window") }
        if profile.sourceKind == "window", !hasSelectedSource { windowSelectionList?.reloadWindows() }
    }

    func fillStatusMenu(_ menu: NSMenu) {
        @discardableResult func add(_ title: String, _ action: Selector?) -> NSMenuItem {
            let entry = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            entry.target = self
            entry.isEnabled = action != nil
            return entry
        }
        if let progress = OfflineExportController.existing?.statusTitle {
            add(progress, #selector(showExport))
            menu.addItem(.separator())
        }
        if quickWindow != nil || capture.running || isEnhancing || filePreparing {
            add(quickWindow != nil || isEnhancing || filePreparing ? EnhancementText.t("Stop Enhancement", "停止增强")
                : EnhancementText.t("Stop Capture", "停止采集"), #selector(stopFromStatusMenu))
            if gameSessionActive {
                if canShowGameControls {
                    let shortcut = gameShortcut.isRegistered ? "　" + gameShortcut.displayString : ""
                    add(EnhancementText.t("Game Controls", "游戏控制") + shortcut, #selector(toggleGameControls))
                }
                add(EnhancementText.t("Show FPS", "显示帧率"), #selector(toggleGameFPS)).state = fpsSwitch.state
                add(LiveLook.title, #selector(toggleGameLook)).state = currentLiveLook.active ? .on : .off
            }
            add(EnhancementText.t("Compare side by side", "左右对比"), #selector(compareFromStatusMenu)).state = compareSwitch.state
        } else {
            if let app = quickReturnName {
                add(EnhancementText.t("Continues when you return to \(app)", "切回 \(app) 就接着补帧"), nil)
                add(EnhancementText.t("Stop Enhancement", "停止增强"), #selector(stopFromStatusMenu))
            }
            let entry = add(EnhancementText.t("Enhance Current Window", "给当前窗口补帧"),
                            canStartQuickWindow ? #selector(startFromStatusMenu) : nil)
            if let quickWindowKey { entry.title += "　" + quickWindowKey }
        }
        if !appRules.apps.isEmpty {
            menu.addItem(.separator())
            add(autoStatusText, nil)
            add(appRules.paused ? EnhancementText.t("Resume Auto Enhance", "恢复自动增强")
                : EnhancementText.t("Pause Auto Enhance", "暂停自动增强"), #selector(pauseAutoEnhance))
            for app in appRules.apps {
                add(EnhancementText.t("Forget \(app.name)", "取消记住 \(app.name)"), #selector(forgetApp(_:))).representedObject = app.bundle
            }
        }
        menu.addItem(.separator())
        add(EnhancementText.t("Open Workbench", "打开工作台"), appRules.apps.isEmpty ? #selector(openFromStatusMenu) : #selector(openWorkbenchForApps))
        add(EnhancementText.t("Settings…", "设置…"), #selector(showSettings))
        menu.addItem(.separator())
        menu.addItem(withTitle: EnhancementText.t("Quit OpenDuckFrame", "退出 OpenDuckFrame"),
                     action: #selector(NSApplication.terminate(_:)), keyEquivalent: "").target = NSApp
    }

    @objc private func compareFromStatusMenu() {
        compareSwitch.state = comparing ? .off : .on
        compareChanged()
    }
    @objc private func startFromStatusMenu() { toggleQuickWindow() }
    @objc private func openFromStatusMenu() { showWorkbench() }
    @objc private func stopFromStatusMenu() {
        if let quickWindow { endQuickWindow(quickWindow) } else { stop() }
    }

    private var autoStatusText: String {
        let title = EnhancementText.t("Auto Enhance", "自动增强")
        if appRules.paused { return title + " · " + EnhancementText.t("Paused", "已暂停") }
        if !ScreenCapturePermission.shared.hasAccess {
            return title + " · " + EnhancementText.t("Screen Recording access needed", "需要录屏权限")
        }
        if let rule = appRules.rule(for: activeSourceBundle), autoPrevious != nil || (isEnhancing && selectedAppIsMemorable) {
            return rule.name + " · " + (isEnhancing ? EnhancementText.t("Enhancing", "增强中") : EnhancementText.t("Preparing", "准备中"))
        }
        if let app = appRules.apps.first(where: { app in
            appWatch.needsChoice(NSRunningApplication.runningApplications(withBundleIdentifier: app.bundle).first?.processIdentifier)
        }) {
            return app.name + " · " + EnhancementText.t("Choose a window in the workbench", "请在工作台选择窗口")
        }
        let names = appRules.apps.map(\.name).joined(separator: EnhancementText.t(", ", "、"))
        return names + " · " + EnhancementText.t("Waiting for the next video", "等待下一次播放")
    }

    private var availableForApps: Bool {
        // A remembered empty tab after relaunch isn't an intentional source choice. A window chosen by
        // hand holds its place through startCapture and playback, not after it was stopped.
        quickWindow == nil && (profile.sourceKind == "window" || (!manualSourceChoice && activeSourceKind.isEmpty)) &&
        capture.idleForShortcut &&
        !choosingWindow && !delayedWindowSelection && !startImmediatelyAfterPreparation && !countdown.active &&
        pendingApply == nil && !filePreparing && fileOutputPlayer == nil && selectedFilePlayer() == nil &&
        guideStep == nil && !guideStartScheduled && NSApp.modalWindow == nil && window?.attachedSheet == nil
    }

    private func finishAutomaticSource() {
        stopImmediately()
        if selectedAppWindow != nil { clearAutomaticSource() }
    }

    private func clearAutomaticSource() {
        revokeGameInput()
        gameSourceChanging = false
        capture.discardStoppedWindow()
        activeSourceKind = ""
        activeSourceTitle = ""
        activeSourceBundle = ""
        refreshSourceBar()
    }

    /// Reuse the workbench visibility tick. No scan while disabled, and no
    /// ScreenCaptureKit enumeration until a stable foreground movie is found.
    private func checkApps() {
        // Delayed selection owns the countdown and may still hold the old target.
        guard !delayedWindowSelection, !appRules.paused, !appRules.apps.isEmpty, !SPRifeExperiments.airBeta else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now >= autoNextCheck else { return }
        autoNextCheck = now + (autoStarting == nil ? 0.6 : 0.2)
        let front = NSWorkspace.shared.frontmostApplication
        // Track a manually selected IINA window only while capturing. After a manual
        // stop it must not prevent a different remembered app from starting.
        if let target = selectedAppWindow, autoPrevious != nil || (target.namesMovies && capture.running) {
            if autoPrevious != nil, let front, front.processIdentifier != target.pid {
                stopImmediately()
                return
            }
            // During a playlist change even a player can be titled "IINA".
            // Always check liveness before classifying the new title.
            guard let windows = AppWindow.windows(pid: target.pid) else {
                if autoPrevious != nil { stopImmediately() }
                return
            }
            guard let current = appWatch.track(target, in: windows, competing: competingWindow) else {
                finishAutomaticSource()
                return
            }
            // A manually chosen movie can be on another Space while the user
            // configures it. Only retire it when IINA itself is in front.
            let movieInFront = target.namesMovies && AppWindow.isMovie(activeSourceTitle) &&
                front?.processIdentifier == target.pid
            if !current.onscreen && (autoPrevious != nil || movieInFront) {
                finishAutomaticSource()
                return
            }
            if let title = current.name, !title.isEmpty, activeSourceTitle != title { showSourceTitle(title) }
            guard autoPrevious != nil else { return }
            guard current.layer == 0, !target.namesMovies || AppWindow.isMovie(current.name) else { stopImmediately(); return }
            if let start = autoStarting {
                guard AppWindow.foreground(target.bundle) == .single(target) else { stopImmediately(); return }
                guard now - start < 10 else { stopImmediately(suppressAuto: true); return }
                guard capture.running, capture.latestFrameGeometrySnapshot() != nil else { return }
                autoStarting = nil
                applyAfterCountdown(snapshot: profile)
            } else if !capture.running || (!liveApplyFailure.isEmpty && !isEnhancing) {
                stopImmediately(suppressAuto: true)
            } else if appWatch.ended(playing: isActive(target), now: now, target: target) {
                stopImmediately()
            }
            return
        }
        // Any other window chosen by hand gives way once it has closed.
        if let target = selectedAppWindow, !capture.running, let windows = AppWindow.windows(pid: target.pid),
           !windows.contains(where: { $0.id == target.id }) { clearAutomaticSource() }
        guard autoPrevious == nil, appWatch.ticket == nil else { return }
        guard let bundle = front?.bundleIdentifier, appRules.rule(for: bundle) != nil, availableForApps else { appWatch.cancel(); return }
        guard let target = appWatch.observe(AppWindow.foreground(bundle), frontPID: front?.processIdentifier, bundle: bundle, now: now),
              let ticket = appWatch.ticket else { return }
        let generation = capture.currentGeneration
        capture.refreshShareable { [weak self] result in
            guard let self, self.appWatch.ticket == ticket else { return }
            self.appWatch.cancel()
            guard let rule = self.appRules.rule(for: target.bundle), !self.appRules.paused, self.availableForApps,
                  self.capture.currentGeneration == generation, AppWindow.foreground(target.bundle) == .single(target) else { return }
            guard case let .success(content) = result, let window = content.windows.first(where: target.verifies) else {
                self.autoNextCheck = ProcessInfo.processInfo.systemUptime + 3
                return
            }
            let previous = self.profile
            self.autoPrevious = previous
            if let app = NSRunningApplication(processIdentifier: target.pid), AppActivity.isBrowser(app) {
                self.appWatch.bindBrowser(target)
            }
            self.profile = rule.quality
            self.profile.appearance = previous.appearance
            self.profile.recents = previous.recents
            self.loadControls()
            self.autoStarting = ProcessInfo.processInfo.systemUptime
            self.compareSwitch.state = .off
            self.liveApplyFailure = ""
            self.startSelectedCapture(filter: SCContentFilter(desktopIndependentWindow: window), selection: CaptureSelection(window: window))
            if self.capture.target != .window(id: target.id, owner: target.pid) {
                self.stopImmediately()
                self.appWatch.cancel(stopping: target)
            }
        }
    }

    private func isActive(_ target: AppWindow) -> Bool? {
        guard let app = NSRunningApplication(processIdentifier: target.pid) else { return nil }
        return AppActivity.active(app)
    }
}

// MARK: - Global, window-scoped frame generation

extension EnhancementWorkbenchController {
    /// Register at app launch without constructing a workbench for a file open.
    static func installWindowShortcut() {
        guard !SPRifeExperiments.airBeta else { return }
        windowShortcut.onExit = { shared.toggleQuickWindow() }
        windowShortcut.setActive(windowShortcut.enabled)
    }

    /// A new identity for every press, even when reselecting the same window.
    @MainActor private final class QuickWindow {
        let owner: pid_t
        let id: CGWindowID
        /// Where the shortcut was pressed.
        let home: CGWindowID
        private var newest: CGWindowID
        /// Safari moves a fullscreen video into a window of its own.
        private var video: CGWindowID?
        private var left: TimeInterval = 0
        var target: CaptureTarget { .window(id: id, owner: owner) }
        let start = ProcessInfo.processInfo.systemUptime
        /// The user came back to a window this shortcut was already on for.
        let resuming: Bool
        var restore: (() -> Void)?
        var submitted = false
        var visible = false
        var reassured = false

        init(_ window: TargetOverlayPolicy.WindowMetadata) {
            (owner, id, home, newest, resuming) = (window.owner, window.id, window.id, Self.newestWindow(), false)
        }

        init(continuing session: QuickWindow, in window: CGWindowID) {
            (owner, id, home, newest, resuming) = (session.owner, window, session.home, Self.newestWindow(), true)
            video = session.video
        }

        private static func newestWindow() -> CGWindowID {
            let all = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] ?? []
            return all.compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value }.max() ?? .max
        }

        private static func fillsDisplay(_ bounds: CGRect) -> Bool {
            TargetOverlayPolicy.displayBounds.contains {
                // Beside a notch the picture starts below it.
                abs(bounds.minX - $0.minX) <= 1 && abs(bounds.width - $0.width) <= 1 &&
                    abs(bounds.maxY - $0.maxY) <= 1 && bounds.minY - $0.minY <= 50
            }
        }

        func leave() {
            restore = nil
            left = ProcessInfo.processInfo.systemUptime
            ruleOutNewWindow()
        }

        private func frontWindow() -> TargetOverlayPolicy.WindowMetadata? {
            guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
            else { return nil }
            return TargetOverlayPolicy.focusedWindow(list, frontPID: owner, ownPID: ProcessInfo.processInfo.processIdentifier,
                                                     minimumSize: CGSize(width: 100, height: 80), displays: TargetOverlayPolicy.displayBounds)
        }

        /// A new window that starts out smaller than the display is one the user opened, even if it goes fullscreen next.
        func ruleOutNewWindow() {
            if let front = frontWindow(), front.id > newest, !Self.fillsDisplay(front.bounds) { newest = front.id }
        }

        /// The window this video went fullscreen in. It is made while the original window is being enhanced and takes
        /// over at once. Any other fullscreen window is another picture, which nobody asked to enhance. A new window
        /// beside an original that already fills the display can't be told apart, so it never counts.
        func fullscreenVideo() -> CGWindowID? {
            guard let front = frontWindow(), Self.fillsDisplay(front.bounds) else { return nil }
            if front.id == video { return video }
            guard id == home, front.id > newest, ProcessInfo.processInfo.systemUptime - left < 3,
                  let record = (CGWindowListCopyWindowInfo(.optionIncludingWindow, home) as? [[String: Any]])?.first,
                  let frame = record[kCGWindowBounds as String] as? NSDictionary,
                  let original = CGRect(dictionaryRepresentation: frame), !Self.fillsDisplay(original) else { return nil }
            video = front.id
            return video
        }

        static func focused() -> TargetOverlayPolicy.WindowMetadata? {
            guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
                  let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
            else { return nil }
            return TargetOverlayPolicy.focusedWindow(list, frontPID: pid, ownPID: ProcessInfo.processInfo.processIdentifier,
                                                     focusedBounds: TargetOverlayPolicy.focusedWindowBounds(pid: pid),
                                                     minimumSize: CGSize(width: 100, height: 80), displays: TargetOverlayPolicy.displayBounds)
        }

        func matchesForeground() -> Bool {
            guard let front = Self.focused() else { return false }
            return front.id == id && front.owner == owner
        }
    }

    private var canStartQuickWindow: Bool {
        if let player = selectedFilePlayer(), player.workbenchIsPlaying || player.workbenchMotionPlusRequested ||
            player.workbenchFileLanczosActive || player.workbenchSourceDetailPreserved { return false }
        return capture.idleForShortcut && !isEnhancing && autoPrevious == nil &&
        !countdown.active && !delayedWindowSelection && !sourceWindowPreparing && !startImmediatelyAfterPreparation &&
        !filePreparing && fileOutputPlayer == nil && pendingApply == nil &&
        NSApp.modalWindow == nil && window?.attachedSheet == nil
    }

    private func toggleQuickWindow() {
        if let session = quickWindow {
            // Pressing out of habit right after coming back asks for it on, which it already is. Once more stops it.
            if session.resuming, !session.reassured, !session.visible || ProcessInfo.processInfo.systemUptime - session.start < 1.5 {
                session.reassured = true
                showQuickNotice(resumedNotice)
            } else { endQuickWindow(session) }
            return
        }
        guard canStartQuickWindow else {
            showQuickNotice(EnhancementText.t("Stop the current session first.", "请先停止当前任务"))
            return
        }
        guard ScreenCapturePermission.shared.hasAccess else {
            ScreenCapturePermission.shared.guide()
            showQuickNotice(quickWindowKey.map {
                EnhancementText.t("Allow Screen Recording for OpenDuckFrame, then press \($0) again.", "允许小黄鸭录屏后，再按一次 \($0)")
            } ?? EnhancementText.t("Allow Screen Recording for OpenDuckFrame, then try again.", "允许小黄鸭录屏后，再试一次"), duration: 6)
            return
        }
        guard let front = QuickWindow.focused() else { showQuickNotice(quickWindowUnavailable); return }
        quickReturn = nil
        recordPlanEvent("quick_window_pressed")
        showQuickNotice(EnhancementText.t("Starting frame generation…", "正在开启窗口补帧…"))
        outcome = LiveOutcome()
        startQuickWindow(QuickWindow(front))
    }

    private var quickWindowUnavailable: String {
        EnhancementText.t("Select a window and try again.", "请切到要补帧的窗口再试")
    }

    private func startQuickWindow(_ session: QuickWindow) {
        let revision = capture.selectionRevision
        quickReturn = nil
        quickWindow = session
        appWatch.cancel()
        capture.refreshShareable { [weak self] result in
            guard let self, self.quickWindow === session else { return }
            guard self.canStartQuickWindow, self.capture.selectionRevision == revision,
                  case let .success(content) = result,
                  let window = content.windows.first(where: {
                      $0.windowID == session.id && $0.owningApplication?.processID == session.owner && $0.isOnScreen
                  }), session.resuming ? self.targetWindowState(session.target).front : session.matchesForeground(),
                  let restoreSelection = self.capture.preserveIdleSelection() else {
                if session.resuming, !self.targetWindowState(session.target).front { self.leaveQuickWindow() }
                else { self.stopQuickWindow(self.quickWindowUnavailable) }
                return
            }
            let previous = self.profile
            let source = (self.activeSourceKind, self.activeSourceTitle, self.activeSourceBundle)
            let choosing = self.choosingWindow
            let metadata = self.sourceMetaLabel.stringValue
            session.restore = { [weak self] in
                guard let self else { return }
                restoreSelection()
                self.profile = previous
                (self.activeSourceKind, self.activeSourceTitle, self.activeSourceBundle) = source
                self.choosingWindow = choosing
                self.sourceMetaLabel.stringValue = metadata
                self.loadControls()
            }
            let selection = CaptureSelection(window: window)
            self.choosingWindow = false
            self.activeSourceKind = "window"
            self.activeSourceTitle = selection.title
            self.activeSourceBundle = selection.bundle
            self.profile.sourceKind = "window"
            self.profile.sourceTitle = selection.title
            self.profile.sourceBundleIdentifier = selection.bundle
            self.profile.interpolationEnabled = true
            self.profile.windowOutputMode = "follow"
            self.profile.sourceWindowPreset = 0
            if self.profile.selectedScaler == "apple.video-sr" { self.profile.scaleEnabled = false }
            LiveEngineSelection.normalize(&self.profile)
            self.loadControls()
            self.startSelectedCapture(filter: SCContentFilter(desktopIndependentWindow: window), selection: selection)
            if self.capture.target != session.target { self.stopQuickWindow(self.quickWindowUnavailable) }
        }
    }

    private var resumedNotice: String {
        EnhancementText.t("Frame generation back on", "已接着补帧")
            + (quickWindowKey.map { EnhancementText.t(" · \($0) to stop", " · 再按 \($0) 停止") } ?? "")
    }

    /// A remembered app must not start by itself on a window whose session was just stopped or left.
    private func holdAutomaticStart(for session: QuickWindow) {
        guard let bundle = NSRunningApplication(processIdentifier: session.owner)?.bundleIdentifier else { return }
        cancelAppWatch(stopping: AppWindow(id: session.home, pid: session.owner, bundle: bundle))
    }

    private func endQuickWindow(_ session: QuickWindow) {
        if session.restore == nil { holdAutomaticStart(for: session) }
        stopQuickWindow(session.visible ? EnhancementText.t("Frame generation off", "窗口补帧已停止")
                                       : EnhancementText.t("Cancelled", "已取消补帧"))
    }

    /// Another window came to the front. Nothing keeps running behind it, and coming back continues.
    private func leaveQuickWindow() {
        guard let session = quickWindow else { return }
        if session.restore == nil { holdAutomaticStart(for: session) }
        let owed = outcome
        stopQuickWindow()
        session.leave()
        quickReturn = (session, owed)
        quickReturnCheck = ProcessInfo.processInfo.systemUptime + 0.6
        refreshActions()
    }

    private var quickReturnName: String? {
        quickReturn.map { NSRunningApplication(processIdentifier: $0.session.owner)?.localizedName ?? EnhancementText.t("the window", "原来的窗口") }
    }

    private func forgetQuickReturn() {
        quickReturn = nil
        guard !capture.running, !isEnhancing else { return }
        statusLabel.stringValue = EnhancementText.t("Stopped", "已停止")
        statusLabel.textColor = .labelColor
        refreshActions()
    }

    private func resumeQuickWindow() {
        let now = ProcessInfo.processInfo.systemUptime, own = ProcessInfo.processInfo.processIdentifier
        guard let (session, owed) = quickReturn, quickWindow == nil, now >= quickReturnCheck,
              let front = NSWorkspace.shared.frontmostApplication?.processIdentifier, front == session.owner || front == own else { return }
        quickReturnCheck = now + 0.6
        let home = CaptureTarget.window(id: session.home, owner: session.owner)
        // A remembered app can start by itself on the same window. From then on its own rules apply.
        if capture.running, capture.target == home { quickReturn = nil; return }
        guard canStartQuickWindow, ScreenCapturePermission.shared.hasAccess else { return }
        // The same test that ends a session, so the two never disagree.
        let state = targetWindowState(home)
        guard state.exists else {
            if targetDecisionReason != "window_list_unavailable" { forgetQuickReturn() }
            return
        }
        guard front == session.owner else { return }
        var window = session.home
        if state.onscreen {
            guard state.front else { session.ruleOutNewWindow(); return }
        } else {
            guard let video = session.fullscreenVideo(),
                  targetWindowState(.window(id: video, owner: session.owner)).front else { return }
            window = video
        }
        // Continuing only reports what the first part still owed.
        outcome = owed
        startQuickWindow(QuickWindow(continuing: session, in: window))
    }

    /// Show what the start did, over the picture it did it to.
    private func reportOutcome() {
        guard outcome != nil else { return }
        let plan = processor.resolvedPlan
        guard capture.running, !capture.paused, pendingApply == nil, plan.committed, plan.interpolationActive,
              targetFrontmost, fpsOutputObservable, outputWindow?.alphaValue == 1,
              lastStats["sourceGeneration"] as? UInt64 == capture.currentGeneration,
              lastStats["configVersion"] as? UInt64 == plan.configVersion else { outcome?.pause(); return }
        guard let result = outcome?.observe(lastStats, receipt: lastStatsReceipt,
                                            automatic: applied.usesAutomaticVideoCadence) else { return }
        // Once the picture moves, the start still owes its result.
        if result != .still { outcome = nil }
        recordPlanEvent("outcome", extra: ["result": "\(result)"])
        showQuickNotice(result.text(window: applied.sourceKind == "window", chinese: EnhancementText.chinese), duration: 4)
    }

    private func stopQuickWindow(_ message: String? = nil) {
        guard let session = quickWindow else { return }
        if session.restore != nil { stopImmediately(suppressAuto: true) }
        else { quickWindow = nil; outcome = nil; quickNotice?.orderOut(nil) }
        if let message { showQuickNotice(message) }
    }

    private func showQuickNotice(_ message: String, duration: TimeInterval = 1.8) {
        guard let screen = NSScreen.main else { return }
        quickNotice?.orderOut(nil)
        let panel = overlayPanel()
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.sharingType = .none
        let label = NSTextField(labelWithString: message)
        label.font = .systemFont(ofSize: 14, weight: .medium)
        label.textColor = .white
        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        // Over the enhanced picture, where the user is looking. Without one, at the top of the screen.
        let source = capture.running && outputWindow?.isVisible == true ? outputWindow?.frame ?? .zero : .zero
        let area = source.isEmpty ? screen.visibleFrame
            : (NSScreen.screens.first { $0.frame.contains(NSPoint(x: source.midX, y: source.midY)) } ?? screen).visibleFrame
        let width = min(area.width - 32, ceil(label.fittingSize.width) + 32)
        let box = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 36))
        box.wantsLayer = true
        box.layer?.cornerRadius = 10
        box.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.85).cgColor
        label.frame = box.bounds.insetBy(dx: 12, dy: (36 - label.fittingSize.height) / 2)
        box.addSubview(label)
        panel.contentView = box
        var origin = NSPoint(x: area.midX - width/2, y: area.maxY - 56)
        if !source.isEmpty {
            // Below a browser's toolbar and the frame-rate readout.
            let top = source.maxY - max(source.height * 0.12, (targetHUD?.isVisible == true ? targetHUD!.frame.height : 0) + 24)
            origin = NSPoint(x: min(max(area.minX + 16, source.midX - width/2), area.maxX - 16 - width),
                             y: min(max(area.minY + 16, top - 36), area.maxY - 56))
        }
        panel.setFrame(NSRect(origin: origin, size: NSSize(width: width, height: 36)), display: false)
        panel.orderFrontRegardless()
        quickNotice = panel
        pictureNotice = source.isEmpty ? nil : panel
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self, weak panel] in
            guard let self, self.quickNotice === panel else { return }
            panel?.orderOut(nil)
            self.quickNotice = nil
        }
    }
}

// Kept below the controller: the profile tests compile everything above it without the engines.
extension ScalerSelection {
    static func supported(_ id: String, source: String = "window") -> Bool {
        switch id {
        case metalFX: supportsMetalFX
        case lanczos: true
        case integer, bilinear, edgeAdaptive, catmullRom, fsr1: source != "file"
        case "apple.low-sr": SPAppleLowLatencySR.isSupported()
        case "apple.video-sr": SPAppleVideoSR.isSupported()
        case animation: SPArtCNNSR.isPackagedForThisSystem()
        default: false
        }
    }
}

// MARK: - Game controls

/// Keep the pointer and keyboard with the game outside the small panel.
/// A control never carries over to a different source or an updated plan.
@MainActor private final class GameControlsPanel: NSPanel {
    override var canBecomeMain: Bool { false }
    override var canBecomeKey: Bool { false }
    private var lastUse = ProcessInfo.processInfo.systemUptime
    var timedOut: Bool { ProcessInfo.processInfo.systemUptime - lastUse >= 12 }
    var stillCurrent: (() -> Bool)?
    var onApply: ((Int, Bool) -> Void)?
    var onStop: (() -> Void)?
    var onClose: (() -> Void)?
    var onFPS: (() -> Void)?
    var onEffects: (() -> Void)?

    private let slider = NSSlider(value: 0, minValue: 0, maxValue: 100, target: nil, action: nil)
    private let number = NSTextField(labelWithString: "")
    private let adaptive = NSButton(checkboxWithTitle: EnhancementText.t("Auto", "自适应"), target: nil, action: nil)
    private let applyButton = NSButton(title: EnhancementText.t("Apply", "应用"), target: nil, action: nil)
    let fps = NSButton(checkboxWithTitle: EnhancementText.t("Show FPS", "显示帧率"), target: nil, action: nil)
    let effects = NSButton(checkboxWithTitle: LiveLook.title, target: nil, action: nil)
    private let initial: Int
    private let auto: Bool
    private var percent: Int { Int(slider.doubleValue.rounded()) }

    init(percent: Int, automatic: Bool, blocked: String?) {
        initial = percent
        auto = automatic
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 3)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        appearance = NSAppearance(named: .darkAqua)
        title = EnhancementText.t("Game Controls", "游戏控制")
        let heading = NSTextField(labelWithString: title)
        heading.font = .systemFont(ofSize: 14, weight: .semibold)
        let close = NSButton(title: "", target: self, action: #selector(dismissControls))
        close.isBordered = false
        close.imagePosition = .imageOnly
        close.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: nil)
        close.setAccessibilityLabel(EnhancementText.t("Close game controls", "收起游戏控制"))
        close.widthAnchor.constraint(equalToConstant: 24).isActive = true
        close.heightAnchor.constraint(equalToConstant: 24).isActive = true
        let header = NSStackView(views: [heading, NSView(), close])
        let toggles = NSStackView(views: [fps, NSView(), effects])
        fps.target = self
        fps.action = #selector(fpsChanged)
        effects.target = self
        effects.action = #selector(effectsChanged)
        let stop = NSButton(title: EnhancementText.t("Stop Enhancement", "停止增强"), target: self, action: #selector(stopGame))
        stop.bezelStyle = .rounded
        let footer = NSStackView(views: [stop, NSView()])
        var rows: [NSView] = [header]
        if let blocked {
            let hint = NSTextField(wrappingLabelWithString: blocked)
            hint.textColor = .secondaryLabelColor
            hint.font = .systemFont(ofSize: 12)
            hint.preferredMaxLayoutWidth = 264
            rows.append(hint)
        } else {
            let label = EnhancementText.t("Prediction target", "目标预测占比")
            slider.setAccessibilityLabel(label)
            slider.toolTip = EnhancementText.t("The target applies only to the first added frame after each original.",
                                                "占比只针对每组第一张新增帧。")
            slider.integerValue = percent
            slider.isContinuous = true
            slider.target = self
            slider.action = #selector(predictionChanged)
            number.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
            number.alignment = .right
            adaptive.state = automatic ? .on : .off
            adaptive.target = self
            adaptive.action = #selector(predictionChanged)
            adaptive.toolTip = EnhancementText.t("Use this percentage as a ceiling.", "以设定的百分比为预测上限。")
            let values = NSStackView(views: [NSTextField(labelWithString: label), number, NSView(), adaptive])
            applyButton.target = self
            applyButton.action = #selector(applyPrediction)
            applyButton.bezelStyle = .rounded
            footer.addArrangedSubview(applyButton)
            rows.append(contentsOf: [values, slider])
            predictionChanged()
        }
        rows.append(contentsOf: [toggles, footer])
        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = .init(top: 10, left: 14, bottom: 14, right: 14)
        stack.widthAnchor.constraint(equalToConstant: 292).isActive = true
        for row in rows { row.widthAnchor.constraint(equalToConstant: 264).isActive = true }
        stack.wantsLayer = true
        stack.layer?.cornerRadius = 12
        stack.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.88).cgColor
        setContentSize(stack.fittingSize)
        contentView = stack
    }

    override func sendEvent(_ event: NSEvent) {
        guard stillCurrent?() == true else { onClose?(); return }
        lastUse = ProcessInfo.processInfo.systemUptime
        super.sendEvent(event)
    }

    @objc private func predictionChanged() {
        lastUse = ProcessInfo.processInfo.systemUptime
        number.stringValue = "\(percent)%"
        adaptive.isEnabled = percent > 0
        if percent == 0 { adaptive.state = .off }
        applyButton.isEnabled = percent != initial || (adaptive.state == .on) != auto
    }

    // Buttons can finish tracking after the source changes. Revalidate on
    // release, including actions sent directly by accessibility clients.
    @objc private func applyPrediction() {
        if stillCurrent?() == true { onApply?(percent, adaptive.state == .on) }
    }
    @objc private func stopGame() { if stillCurrent?() == true { onStop?() } }
    @objc private func dismissControls() { onClose?() }
    @objc private func fpsChanged() { if stillCurrent?() == true { onFPS?() } }
    @objc private func effectsChanged() { if stillCurrent?() == true { onEffects?() } }
}

private extension EnhancementWorkbenchController {
    var gameSessionActive: Bool {
        applied.usesLowestLatency && profile.sourceKind == applied.sourceKind && !gameSourceChanging &&
            capture.running && !capture.paused && isEnhancing && processor.resolvedPlan.interpolationActive
    }

    var canShowGameControls: Bool {
        // A remapped pointer must never be forwarded through a panel into the game.
        gameSessionActive && targetFrontmost && outputWindow?.isVisible == true &&
            !isInteractiveMode(applied.windowOutputMode) && !interactionArmed
    }

    var gamePredictionBlock: String? {
        if hasPendingFormChanges || pendingApply != nil || countdown.active || sourceWindowPreparing {
            return EnhancementText.t("Finish the changes in the workbench before adjusting prediction.",
                                     "请先在工作台完成待应用的更改，再调整预测。")
        }
        var test = applied
        test.liveContent = .predictiveGame
        test.predictionPercent = 100
        guard test.usesGamePrediction else {
            return EnhancementText.t("Choose a prediction-compatible mode in the workbench.",
                                     "请在工作台选择支持预测的补帧和缩放方式。")
        }
        return nil
    }

    func hideGameControls() {
        gameControlsPanel?.orderOut(nil)
        gameControlsPanel = nil
    }

    func syncGameControls() {
        gameShortcut.setActive(canShowGameControls)
        guard let panel = gameControlsPanel else { return }
        guard panel.stillCurrent?() == true, !panel.timedOut,
              let output = outputWindow, let screen = output.screen else { hideGameControls(); return }
        panel.fps.state = fpsSwitch.state
        panel.effects.state = currentLiveLook.active ? .on : .off
        let visible = screen.visibleFrame.insetBy(dx: 12, dy: 12)
        let origin = NSPoint(x: max(visible.minX, min(visible.maxX, output.frame.maxX - 12) - panel.frame.width),
                             y: max(visible.minY, min(visible.maxY, output.frame.maxY - 56) - panel.frame.height))
        if panel.frame.origin != origin { panel.setFrameOrigin(origin) }
    }

    @objc func toggleGameControls() {
        if gameControlsPanel != nil { hideGameControls(); return }
        guard canShowGameControls, let source = capture.target else { return }
        let generation = capture.currentGeneration
        let version = processor.resolvedPlan.configVersion
        let panel = GameControlsPanel(percent: applied.effectivePredictionPercent,
                                      automatic: applied.adaptPrediction, blocked: gamePredictionBlock)
        panel.stillCurrent = { [weak self, weak panel] in
            guard let self, let panel, self.gameControlsPanel === panel,
                  self.canShowGameControls, self.capture.target == source,
                  self.capture.currentGeneration == generation, self.processor.resolvedPlan.configVersion == version else { return false }
            if case let .window(_, owner) = source, !self.viewerActive {
                return NSWorkspace.shared.frontmostApplication?.processIdentifier == owner
            }
            return true
        }
        panel.onClose = { [weak self, weak panel] in
            if let self, self.gameControlsPanel === panel { self.hideGameControls() }
        }
        panel.onFPS = { [weak self] in self?.toggleGameFPS() }
        panel.onEffects = { [weak self] in self?.toggleGameLook() }
        panel.onStop = { [weak self] in self?.stop() }
        panel.onApply = { [weak self] percent, automatic in
            guard let self else { return }
            self.hideGameControls()
            guard self.gamePredictionBlock == nil, self.canShowGameControls else { return }
            var plan = self.applied
            plan.liveContent = .predictiveGame
            plan.predictionPercent = percent
            plan.automaticPrediction = automatic ? true : nil
            // Enabling prediction here must not opt in to mouse monitoring.
            if !self.applied.usesMouseWarp { plan.mouseWarpEnabled = nil }
            self.profile.liveContent = plan.liveContent
            self.profile.predictionPercent = plan.predictionPercent
            self.profile.automaticPrediction = plan.automaticPrediction
            self.profile.mouseWarpEnabled = plan.mouseWarpEnabled
            self.predictionSlider.integerValue = percent
            self.predictionValue.stringValue = "\(percent)%"
            self.reloadQualityItems()
            self.applyModeVisibility()
            self.applyAfterCountdown(snapshot: plan)
        }
        gameControlsPanel = panel
        syncGameControls()
        gameControlsPanel?.orderFrontRegardless()
    }

    @objc func toggleGameFPS() {
        guard gameSessionActive else { return }
        fpsSwitch.state = fpsSwitch.state == .on ? .off : .on
        fpsVisibilityChanged()
    }

    @objc func toggleGameLook() {
        guard gameSessionActive else { return }
        var look = currentLiveLook
        look.enabled = !look.active
        if look.enabled && !look.active { look.sharpness = 25 }
        setLiveLook(look)
    }
}
