import Foundation

/// Why frame generation or upscaling did not start. Engines report their own
/// text; this turns it into a next step for the viewer and a report category.
struct EnhancementFailure: Equatable {
    enum Cause: String, CaseIterable, Sendable {
        case unsupported, size, format, resources, settings, engine
    }

    let cause: Cause
    private let reason: String
    private var mentionsScaling: Bool { ["超分", "缩放", "MetalFX", "Lanczos"].contains(where: reason.contains) }

    init(_ reason: String) {
        self.reason = reason
        // First match wins. Text from system frameworks is not listed: a
        // request that got that far failed while the engine was starting.
        cause = Self.rules.first { $0.words.contains(where: reason.contains) }?.cause ?? .engine
    }

    /// The viewer seeked or opened another video while the engine was getting ready. Nothing is wrong.
    var interrupted: Bool { reason.hasPrefix("准备已取消") || reason.hasPrefix("视频已改变") }

    private static let rules: [(cause: Cause, words: [String])] = [
        (.settings, ["请先关闭帧生成", "游戏预测或高倍率", "游戏预测比例", "鼠标辅助仅适用", "倍率只接受", "分子和分母", "固定帧率里", "低延迟只提供", "整数倍率", "宽高比", "2× 来源尺寸"]),
        (.unsupported, ["这台 Mac 不支持", "这台系统没有", "这台系统上不可用", "需要 macOS", "没有 Metal 设备", "不可用。", "运行库"]),
        (.resources, ["分配", "缓冲", "输出池", "纹理"]),
        (.format, ["SDR", "HDR", "NV12", "BGRA", "色彩信息", "色彩矩阵", "裁切", "画面格式"]),
        (.size, ["边长超过", "像素数超过", "偶数宽高", "偶数输出", "偶数输入", "输出尺寸", "输入尺寸", "所选尺寸", "来源尺寸", "视频尺寸",
                 "采集尺寸", "尺寸过大", "尺寸或倍率", "720p 来源", "本轮 3840×2160", "窗口尺寸"]),
    ]

    enum Source { case window, display, file }

    /// One or two short sentences: what happened, then what to do.
    @MainActor func advice(engineID: String, source: Source, interpolates: Bool, scales: Bool) -> (en: String, zh: String) {
        if reason.contains("采集尺寸或几何已改变") {
            return ("The window changed size. Start enhancement again.", "窗口大小刚刚变了，请重新开启增强。")
        }
        if reason.hasPrefix("游戏预测") { return (EnhancementText.english(reason), reason) }
        // The output size comes from the upscaling settings.
        let scaling = scales && (mentionsScaling || !interpolates || reason.contains("输出尺寸"))
        switch (cause, scaling) {
        case (.settings, true) where reason.contains("整数倍率") || reason.contains("宽高比"),
             (.size, true) where reason.contains("输出尺寸"):
            return ("The upscaler can't produce this output size. Set Output size to Automatic.",
                    "所选的超分做不出这个输出尺寸，请把「输出尺寸」改成自动。")
        case (.settings, _):
            return (EnhancementText.english(reason), reason)
        case (.unsupported, true):
            return ("This Mac can't use the selected upscaler. Choose another, or turn off upscaling.",
                    "这台 Mac 用不了所选的超分，请换一种，或关掉超分。")
        case (.unsupported, false):
            return engineID == "rife.metal"
                ? ("Frame generation isn't available on this Mac.", "这台 Mac 用不了补帧。")
                : ("This Mac can't use the selected engine. Choose ODF-VFI in Engine & quality.",
                   "这台 Mac 用不了所选的补帧引擎，请在「引擎与画质」里换成 ODF-VFI。")
        case (.resources, _):
            return ("Not enough memory to start. Close other demanding apps and try again.",
                    "内存不够，没能启动。请关掉占用大的应用再试。")
        case (.format, _):
            return ("This video's format can't be enhanced. It still plays normally.", "这个视频的格式不能增强，可以照常播放。")
        case (.size, true):
            return source == .file
                ? ("The selected upscaler doesn't support this video's size. Choose another, or turn off upscaling.",
                   "所选的超分不支持这个视频的尺寸，请换一种，或关掉超分。")
                : ("Upscaling doesn't support this picture size. Set Output size to Automatic, or turn off upscaling.",
                   "这个画面尺寸不能超分。请把「输出尺寸」改成自动，或关掉超分。")
        case (.size, false):
            switch source {
            case .file:
                return ("The selected engine can't enhance this video. Choose another in Engine & quality.",
                        "所选引擎不能增强这个视频，请在「引擎与画质」里换一个。")
            case .display:
                return ("This display has too many pixels for frame generation. Use Select Area to enhance only a part.",
                        "屏幕分辨率太高，没法补帧。请用「框选区域」只增强一部分。")
            case .window:
                return ("This picture is too large for frame generation. Make the window smaller, or use Select Area to enhance only a part.",
                        "画面太大，没法补帧。请把窗口缩小一些，或用「框选区域」只增强一部分。")
            }
        case (.engine, true):
            return ("Upscaling didn't start. Try again, or turn off upscaling.", "超分没能启动。请再试一次，或先关掉超分。")
        case (.engine, false):
            return ("Frame generation didn't start. Try again, or choose another engine in Engine & quality.",
                    "补帧没能启动。请再试一次，还不行就在「引擎与画质」里换一个引擎。")
        }
    }
}
