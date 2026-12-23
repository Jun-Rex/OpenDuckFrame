#if !SP_APP_STORE
import AppKit

/// Details remain selectable without expanding the workbench or closing the consent sheet.
@MainActor private final class SPReportDetails: NSButton {
    private let popover = NSPopover()

    func install(_ field: NSTextField) {
        let panel = NSViewController()
        panel.view = NSView()
        let height = ceil(field.cell!.cellSize(forBounds: NSRect(x: 0, y: 0, width: 332, height: 1200)).height) + 4
        field.frame = NSRect(x: 14, y: 14, width: 332, height: height)
        panel.view.addSubview(field)
        panel.view.frame.size = NSSize(width: 360, height: height + 28)
        popover.contentViewController = panel
        popover.behavior = .transient
        target = self
        action = #selector(showDetails)
        isBordered = false
        attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.linkColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue
        ])
    }

    @objc private func showDetails() {
        if popover.isShown { popover.close() }
        else { popover.show(relativeTo: bounds, of: self, preferredEdge: .maxY) }
    }
}

/// Workbench UI uses its own language choice, including when opened from a localized player.
@MainActor struct SPPerformanceSheet {
    let alert = NSAlert()
    let symptoms = NSPopUpButton()
    private let choices: [String]
    private let draft: SPPerformanceReport

    var selectedReport: SPPerformanceReport {
        var result = draft
        result.symptom = choices[symptoms.indexOfSelectedItem]
        return result
    }

    init(report r: SPPerformanceReport, busy: Bool, chinese: Bool) {
        draft = r
        func t(_ en: String, _ zh: String) -> String { chinese ? zh : en }
        func n(_ x: Int) -> String { x < 0 ? "—" : String(x) }
        let automatic = r.symptom == "auto"
        alert.messageText = automatic
            ? t("How did playback look?", "这次补帧效果怎么样？")
            : t("Report playback quality", "反馈补帧效果")
        let explanation: String = switch r.reason {
        case "cadence_unlocked": t("The video frame rate didn’t stabilize.", "这段时间未能稳定识别视频帧率。")
        case "uneven": t("Frames arrived unevenly.", "这段时间画面间隔不稳定。")
        case "display_limit": t("The display may limit the visible gain.", "屏幕刷新率可能限制了可见提升。")
        case "no_gain", "partial_gain", "late_or_dropped":
            t("Playback fell short of the target.", "这段时间的实际帧率低于目标。")
        default: t("What did you notice?", "你遇到了什么问题？")
        }
        alert.informativeText = explanation
        let privacy = NSTextField(wrappingLabelWithString: t(
            "Reports include device and playback details and are kept for 14 days. No video, titles or installation ID.",
            "反馈包含设备概况和补帧数据，保留 14 天。\n不含画面、标题或安装标识。"))
        privacy.font = .systemFont(ofSize: 12)
        privacy.textColor = .secondaryLabelColor
        var options = [("no_change", t("Little or no improvement", "看起来没变化")),
                       ("stutter", t("Stuttering", "画面卡顿")),
                       ("artifacts", t("Visual artifacts", "拖影或画面异常")),
                       ("other", t("Other", "其他问题"))]
        if automatic { options.insert(("auto", t("Send measurements only", "只反馈检测结果")), at: 0) }
        choices = options.map { $0.0 }
        symptoms.addItems(withTitles: options.map { $0.1 })
        symptoms.setAccessibilityLabel(t("Playback issue", "遇到的问题"))
        symptoms.controlSize = .regular

        func size(_ value: String) -> String { value == "unknown" ? "—" : value }
        let rate = t("Source \(n(r.sourceFPS))\tTarget \(n(r.targetFPS))\tShown \(n(r.presentedFPS)) fps",
                     "片源 \(n(r.sourceFPS))\t目标 \(n(r.targetFPS))\t实际呈现 \(n(r.presentedFPS)) 帧/秒")
        let engine = ["apple_low": t("Apple Low Latency","Apple 低延迟"), "apple_frc":"Apple FRC", "odf":"ODF-VFI"][r.engine] ?? t("Other","其他")
        let scale = ["apple_rt": t("Real-time SR","实时超分"), "apple_video": t("Video SR","视频超分"), "off":t("SR off","超分关")][r.scale] ?? t("Other SR","其他超分")
        let input = r.source == "window" ? t("Window","窗口") : t("Display","显示器")
        let factor = r.multiplier > 0 ? "\(r.multiplier)×" : t("Fixed","固定帧率")
        let platform = "\(r.chip.uppercased()) · macOS \(r.os) · \(r.version) (\(r.build)) · \(n(r.hz)) Hz"
        let config = "\(input) · \(engine) \(factor) · \(scale)"
        let size = t("Input / processing / output", "输入 / 处理 / 输出") + "　\(size(r.input)) / \(size(r.processing)) / \(size(r.output))"
        let summary = t("Planned / generated / shown", "计划 / 生成 / 合成上屏") + "　\(n(r.scheduled)) / \(n(r.generated)) / \(n(r.synthetic))"
        let shown = t("Original \(n(r.original)) · Late \(n(r.late)) · Expired \(n(r.deadline)) · Skipped \(n(r.skipped))",
                      "原帧上屏 \(n(r.original)) · 迟到 \(n(r.late)) · 超期 \(n(r.deadline)) · 跳过 \(n(r.skipped))")
        let drops = t("Queue drops \(n(r.queue)) · Evictions \(n(r.evicted)) · Buffer \(n(r.bufferMs)) ms",
                      "队列丢弃 \(n(r.queue)) · 淘汰 \(n(r.evicted)) · 缓冲 \(n(r.bufferMs)) ms")
        let p95 = t("P95 frame gap \(n(r.frameP95)) ms · Ready \(n(r.readyP95)) ms",
                    "P95 帧间隔 \(n(r.frameP95)) ms · 就绪 \(n(r.readyP95)) ms")
        let cadence = ["off":t("Off","已关"),"searching":t("Searching","检测中"),"locked":t("Locked","已锁定")][r.cadence] ?? "—"
        let limit = ["none":t("None","无"),"display":t("Display","屏幕"),"buffer":t("Buffer","缓冲"),"compute":t("Compute","算力")][r.limit] ?? "—"
        let mode = t("Detection \(cadence) · Limit \(limit) · \(r.seconds)s",
                     "帧率识别 \(cadence) · 限制 \(limit) · 采样 \(r.seconds) 秒")
        let caption = t("Report \(r.code) · — means unavailable", "反馈编号 \(r.code) · — 表示暂无数据")
        let columns = NSMutableParagraphStyle()
        columns.tabStops = [96, 192].map { NSTextTab(textAlignment: .left, location: $0) }
        let rateLabel = NSTextField(labelWithAttributedString: NSAttributedString(string: rate, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold),
            .paragraphStyle: columns
        ]))
        let details = NSTextField(wrappingLabelWithString:
            [config,platform,size,mode,summary,shown,drops,p95,caption].joined(separator: "\n"))
        details.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        details.textColor = .labelColor
        details.isSelectable = true
        for field in [rateLabel,privacy,details] {
            field.preferredMaxLayoutWidth = 332
            field.widthAnchor.constraint(equalToConstant: 332).isActive = true
            field.setContentCompressionResistancePriority(.required, for: .vertical)
        }
        let disclosure = SPReportDetails(title: t("Review report details", "查看发送内容"), target: nil, action: nil)
        disclosure.install(details)
        let stack = NSStackView(views: [rateLabel,symptoms,privacy,disclosure])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        symptoms.widthAnchor.constraint(equalToConstant: 332).isActive = true
        stack.setFrameSize(stack.fittingSize)
        alert.accessoryView = stack
        let send = busy ? t("Send on Stop","停止后发送") : t("Send Report","发送摘要")
        let submit = alert.addButton(withTitle: send)
        submit.keyEquivalent = ""
        submit.bezelColor = .controlAccentColor
        alert.addButton(withTitle: t("Cancel","取消")).keyEquivalent = "\u{1b}"
    }
}
#endif
