import AppKit

/// Three short hints for the existing workbench; no media or profile settings are changed.
enum WorkbenchGuideStep: Int, CaseIterable {
    case source, frameGeneration, start

    var next: WorkbenchGuideStep? { WorkbenchGuideStep(rawValue: rawValue + 1) }
}

enum WorkbenchGuidePreference {
    static let completionKey = "OpenDuckFrame.WorkbenchGuide.v1.completed"

    static func shouldShow(in defaults: UserDefaults) -> Bool {
        !defaults.bool(forKey: completionKey)
    }

    static func complete(in defaults: UserDefaults) {
        defaults.set(true, forKey: completionKey)
    }
}

@MainActor final class WorkbenchGuideContent: NSViewController {
    private final class Surface: NSView {
        override var wantsUpdateLayer: Bool { true }
        override func updateLayer() {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            }
        }
    }

    private let step: WorkbenchGuideStep
    private let sourceKind: String
    private let alreadyRunning: Bool
    private let shortcut: String?
    private let skip: () -> Void
    private let advance: () -> Void

    init(step: WorkbenchGuideStep, sourceKind: String, alreadyRunning: Bool, shortcut: String?,
         skip: @escaping () -> Void, advance: @escaping () -> Void) {
        self.step = step
        self.sourceKind = sourceKind
        self.alreadyRunning = alreadyRunning
        self.shortcut = shortcut
        self.skip = skip
        self.advance = advance
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let root = Surface(frame: NSRect(x: 0, y: 0, width: 328, height: 164))
        root.wantsLayer = true
        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.setAccessibilityElement(false)
        let progress = NSTextField(labelWithString: "\(step.rawValue + 1) / \(WorkbenchGuideStep.allCases.count)")
        progress.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        progress.textColor = .secondaryLabelColor
        progress.setAccessibilityLabel(EnhancementText.t("Step \(step.rawValue + 1) of 3", "第 \(step.rawValue + 1) 步，共 3 步"))
        let title = NSTextField(labelWithString: titleText)
        title.font = .systemFont(ofSize: 16, weight: .semibold)
        title.textColor = .labelColor
        let body = NSTextField(wrappingLabelWithString: bodyText)
        body.font = .systemFont(ofSize: 13)
        body.textColor = .labelColor
        body.maximumNumberOfLines = 3
        let skipButton = NSButton(title: EnhancementText.t("Skip", "跳过"), target: self, action: #selector(skipPressed))
        skipButton.bezelStyle = .rounded
        skipButton.identifier = NSUserInterfaceItemIdentifier("workbench.guide.skip")
        let actionTitle = step.next == nil ? EnhancementText.t("Done", "完成") : EnhancementText.t("Next", "下一步")
        let nextButton = NSButton(title: actionTitle, target: self, action: #selector(nextPressed))
        nextButton.bezelStyle = .rounded
        nextButton.bezelColor = .controlAccentColor
        nextButton.contentTintColor = .white
        nextButton.identifier = NSUserInterfaceItemIdentifier("workbench.guide.next")
        nextButton.keyEquivalent = "\r"

        for child in [icon, progress, title, body, skipButton, nextButton] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(child)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            icon.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            icon.widthAnchor.constraint(equalToConstant: 26), icon.heightAnchor.constraint(equalToConstant: 26),
            progress.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            progress.centerYAnchor.constraint(equalTo: icon.centerYAnchor),
            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            title.trailingAnchor.constraint(lessThanOrEqualTo: progress.leadingAnchor, constant: -8),
            title.centerYAnchor.constraint(equalTo: icon.centerYAnchor),
            body.leadingAnchor.constraint(equalTo: icon.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: progress.trailingAnchor),
            body.topAnchor.constraint(equalTo: icon.bottomAnchor, constant: 10),
            nextButton.trailingAnchor.constraint(equalTo: progress.trailingAnchor),
            nextButton.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14),
            nextButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 72),
            skipButton.leadingAnchor.constraint(equalTo: icon.leadingAnchor),
            skipButton.centerYAnchor.constraint(equalTo: nextButton.centerYAnchor),
            body.bottomAnchor.constraint(lessThanOrEqualTo: nextButton.topAnchor, constant: -8),
        ])
        view = root
    }

    private var titleText: String {
        switch step {
        case .source:
            switch sourceKind {
            case "file": return EnhancementText.t("Open a local video", "打开本地视频")
            case "display": return EnhancementText.t("Choose a display", "选择显示器")
            default: return EnhancementText.t("Choose a video window", "选择播放窗口")
            }
        case .frameGeneration:
            return EnhancementText.t("Try 2× frame generation", "试试 2× 补帧")
        case .start:
            return alreadyRunning ? EnhancementText.t("Enhancement is on", "增强已开启")
                                  : EnhancementText.t("Start enhancement", "开始增强")
        }
    }

    private var bodyText: String {
        switch step {
        case .source:
            switch sourceKind {
            case "file":
                return EnhancementText.t("Drop a video here or click Choose File. Local files need no Screen Recording access.",
                                         "把一个视频拖进工作台，或点「选择文件」。播放本地视频无需录屏权限。")
            case "display":
                return EnhancementText.t("Choose the display showing your video. To capture just the browser, switch to Window.",
                                         "选择正在播放视频的显示器。只想增强浏览器画面？切到「网页与窗口」。")
            default:
                return EnhancementText.t("Click Allow Access… if shown. Press ⌘F to find your browser window, or drop a local video here.",
                                         "点「允许访问…」授权后，按 ⌘F 搜索窗口。也可直接拖入一个本地视频。")
            }
        case .frameGeneration:
            switch sourceKind {
            case "file":
                return EnhancementText.t("For a 24 FPS movie, 2× targets 48 FPS. Turn on Show FPS to check the actual output.",
                                         "24 FPS 的电影选 2×，目标为 48 FPS。打开「显示帧率」查看实际输出。")
            case "display":
                return EnhancementText.t("Try 2× first. A 60 Hz display can show up to 60 frames per second, even with a higher target.",
                                         "先选 2×。如果屏幕刷新率是 60 Hz，即使目标更高，每秒也最多显示 60 帧。")
            default:
                return EnhancementText.t("Choose what the window shows under Content. Video buffers for even motion, Game keeps the delay low. Your browser still plays the audio.",
                                         "在「内容」里选窗口放的是什么：「视频」用缓冲换平稳，「游戏」把延迟压到最低。声音仍由浏览器播放。")
            }
        case .start:
            if alreadyRunning {
                return EnhancementText.t("After adjusting settings, click Apply Changes. Click Stop Enhancement to return to the original picture.",
                                         "调整参数后点「应用更改」。想看原画时，点「停止增强」。")
            }
            if sourceKind == "window", let shortcut {
                return EnhancementText.t("Switch to your video and press \(shortcut) to start. A note shows the result. Press it again to stop. Or click Enhance Selected Window here.",
                                         "切到视频窗口，按 \(shortcut) 就能开始，画面上会显示补到了多少帧，再按一次停止。也可以在这里点「增强所选窗口」。")
            }
            if sourceKind == "window" {
                return EnhancementText.t("Click Enhance Selected Window. Or click Delayed Enhancement, then switch to the video during the countdown.",
                                         "点「增强所选窗口」。也可点「延迟增强」，在倒计时结束前切到视频窗口。")
            }
            return EnhancementText.t("Click Start Enhancement or press ⌘Return to skip the countdown. Esc cancels the countdown.",
                                     "选好来源后点「开始增强」，倒计时内可按 Esc 取消。想直接开始，按 ⌘回车。")
        }
    }

    @objc private func skipPressed() { skip() }
    @objc private func nextPressed() { advance() }
}
