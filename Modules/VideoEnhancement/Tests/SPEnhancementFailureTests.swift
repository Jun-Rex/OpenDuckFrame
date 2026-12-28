import Foundation

@MainActor enum EnhancementText { static func english(_ value: String) -> String { "en:" + value } }

@main struct EnhancementFailureTests {
    typealias Cause = EnhancementFailure.Cause
    /// Text copied from the engines. The wrapper checks that each one is still in the source.
    static let known: [(String, Cause)] = [
        ("这台 Mac 不支持 Apple 低延迟插帧", .unsupported),
        ("这台系统没有 Apple 低延迟插帧", .unsupported),
        ("Apple 低延迟插帧需要 macOS 26", .unsupported),
        ("这台 Mac 不支持 MetalFX 空间缩放", .unsupported),
        ("视频超分需要 macOS 26 或更高版本。", .unsupported),
        ("画面像素数超过低延迟上限", .size),
        ("低延迟插帧要求偶数宽高", .size),
        ("来源窗口采集尺寸或几何已改变，请重新应用。", .size),
        ("苹果视频超分不支持当前输入尺寸或倍率。", .size),
        ("所选尺寸超出这台 Mac 的低延迟超分限制。 ", .size),
        ("输出尺寸超过本轮 3840×2160 预算", .size),
        ("文件 RIFE 的视频尺寸最高 1920×1080，且须为偶数。", .size),
        ("DistilDRBA 文件插帧只支持 1280×720 的视频尺寸。", .size),
        ("文件 RIFE 需要完整 SDR 8 位 NV12 帧和已知色彩信息。", .format),
        ("DistilDRBA 文件插帧需要 SDR 8 位 NV12 和 BT.709 色彩。", .format),
        ("RIFE 输出画面分配失败。", .resources),
        ("无法分配超分输出缓冲。 ", .resources),
        ("文件低延迟插帧当前需要完整的 SDR 8 位 NV12 和 BT.709 色彩。", .format),
        ("文件 Apple 超分需要完整的 8 位 SDR 或 10 位 BT.709 SDR 视频帧及有效时间戳。", .format),
        ("文件 Apple 超分暂不支持这种色度采样位置，请保留原始画面格式。", .format),
        ("RIFE 帧对的格式或色彩信息不兼容。", .format),
        ("Apple 视频超分暂不支持同时插帧，请先关闭帧生成。", .settings),
        ("倍率只接受 X2、X3、X4", .settings),
        ("游戏预测或高倍率只支持关闭缩放或使用自动尺寸的空间缩放", .settings),
        ("鼠标辅助仅适用于所选游戏窗口", .settings),
        ("游戏预测比例必须在 0% 到 100% 之间", .settings),
        ("游戏预测未能启动，请切换到普通游戏模式", .engine),
        ("视频超分需要支持的整数倍率。", .settings),
        ("Apple 视频超分需要设备支持的整数倍率和来源宽高比。", .settings),
        ("Apple 超分需要保持来源宽高比。 ", .settings),
        ("低延迟配置创建失败", .engine),
        ("低延迟验证推理超时", .engine),
        ("RIFE 模型准备失败。", .engine),
        ("RIFE 色彩转换准备失败。", .engine),
        ("文件 Apple 超分输出格式转换失败。", .engine),
        ("视频超分会话创建失败。", .engine),
        ("准备已取消，原设置保持不变。", .engine),
        ("视频已改变，请重新应用。", .engine),
    ]

    @MainActor static func main() {
        if CommandLine.arguments.contains("--list") { known.forEach { print($0.0) }; return }
        // Advice that repeats the engine's own text has to be translated in the workbench.
        if CommandLine.arguments.contains("--untranslated") {
            for (reason, _) in known {
                let text = EnhancementFailure(reason).advice(engineID: "apple.frc", source: .file, interpolates: true, scales: true)
                if text.en.hasPrefix("en:") { print(reason) }
            }
            return
        }
        for (reason, cause) in known {
            precondition(EnhancementFailure(reason).cause == cause, "\(reason) → \(EnhancementFailure(reason).cause)")
            precondition(EnhancementFailure(reason).interrupted == (reason.hasPrefix("准备已取消") || reason.hasPrefix("视频已改变")))
        }
        // System frameworks describe their own errors, in the system language.
        precondition(EnhancementFailure("Processor failed to initialize").cause == .engine)
        precondition(EnhancementFailure("").cause == .engine)
        for reason in known.map(\.0) + ["Processor failed to initialize", ""] {
            for engine in ["apple.lowlatency", "apple.frc", "rife.metal"] {
                for source in [EnhancementFailure.Source.window, .display, .file] {
                    for (interpolates, scales) in [(true, false), (false, true), (true, true)] {
                        let text = EnhancementFailure(reason).advice(engineID: engine, source: source, interpolates: interpolates, scales: scales)
                        let context = "\(reason) \(engine) \(source) \(interpolates) \(scales): \(text.zh)"
                        precondition(!text.en.isEmpty && !text.zh.isEmpty, context)
                        // ODF-VFI is the fallback, so never recommend it to someone already using it.
                        precondition(engine != "rife.metal" || !text.zh.contains("ODF-VFI"), context)
                        // Only a window can be resized, and a file has no input size setting.
                        precondition(source == .window || !text.zh.contains("窗口缩小"), context)
                        precondition(source != .file || !text.zh.contains("输入尺寸"), context)
                        // Never point at a feature that is off.
                        precondition(scales || reason == text.zh || !text.zh.contains("超分"), context)
                        precondition(interpolates || reason == text.zh || !text.zh.contains("补帧"), context)
                    }
                }
            }
        }
        print("Enhancement failure causes and advice passed for \(known.count) engine messages")
    }
}
