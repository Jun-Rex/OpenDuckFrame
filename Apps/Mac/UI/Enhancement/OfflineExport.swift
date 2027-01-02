import AVFoundation
import AppKit
import UniformTypeIdentifiers

/// Text shared by the export window and the status menu.
@MainActor enum OfflineExportText {
    /// Names used by the `odf` command, so a job's record and a trial in this window read the same.
    static func error(_ name: String?) -> String {
        switch name {
        case "unsupported_system": return EnhancementText.t("This Mac can't do that yet. Update macOS and try again.", "这台 Mac 暂时做不了，请升级系统后再试。")
        case "unreadable": return EnhancementText.t("This file can't be exported. Try another video.", "这个文件没法导出，请换一个视频。")
        case "not_found": return EnhancementText.t("The original was moved or deleted.", "原片被移走或删除了。")
        case "source_changed": return EnhancementText.t("The original changed. Check it before retrying.", "原片已更改，请确认文件后再试。")
        case "incomplete_source": return EnhancementText.t("The original is incomplete. Wait for the file to finish copying or downloading.", "原片不完整，请等复制或下载完成后再试。")
        case "protected": return EnhancementText.t("Protected videos can't be exported.", "受版权保护的视频不能导出。")
        case "hdr", "linear_hdr", "hdr_bit_depth", "hdr_metadata":
            return EnhancementText.t("This kind of HDR can't be exported without losing it.", "这种 HDR 视频导出后保不住 HDR 效果，所以没有导出。")
        case "dolby_vision": return EnhancementText.t("This kind of Dolby Vision can't be exported yet.", "这种杜比视界视频暂时不能导出。")
        case "cleanup": return EnhancementText.t("Clean up didn't work on this video. Turn it off and try again.", "这个视频的画面清理没有成功，请关掉「画面清理」再试。")
        case "interlaced": return EnhancementText.t("Interlaced videos can't be exported yet.", "暂时不能导出隔行扫描的视频。")
        case "unsupported_size": return EnhancementText.t("This picture size can't be upscaled. Keep the original size and try again.", "这个画面尺寸不能放大，请选「原尺寸」再试。")
        case "unsupported_rate": return EnhancementText.t("This video doesn't suit that frame rate. Choose another.", "这个视频不适合所选的帧率，请换一个。")
        case "disk_space": return EnhancementText.t("Not enough space. It needs over twice the new file's size, plus 4 GB.", "空间不够，要有新文件两倍多的空间，再加 4 GB。请腾出空间或换个磁盘。")
        case "writing": return EnhancementText.t("Couldn't save the video here. Choose another folder.", "没法存到这里，请换个文件夹。")
        case "unsupported_output": return EnhancementText.t("macOS can't write this video's picture, sound or subtitles to a new file.", "系统没法把这个视频的画面、声音或字幕写进新文件，所以没有导出。")
        case "destination_unavailable": return EnhancementText.t("The folder to save in isn't connected.", "要存的文件夹没有连上。")
        case "download": return EnhancementText.t("The download didn't finish. Try again.", "下载没有完成，请再试一次。")
        case "name_taken": return EnhancementText.t("Name in use. Check paused exports or choose another name.", "文件名已占用，请检查暂停的任务或换个名字。")
        case "result_changed": return EnhancementText.t("The saved video or subtitles changed or are missing. Export under a new name.", "成片或字幕已变更或缺失，请换个文件名重新导出。")
        case "not_a_movie": return EnhancementText.t("This link doesn't lead to a video file.", "这个链接不是视频文件。")
        case "stopped": return EnhancementText.t("Stopped", "已停止")
        case "mac_restarted": return EnhancementText.t("Stopped after two Mac restarts. Update macOS or choose a smaller size.", "导出时电脑重启了两次，已停下。请升级系统，或把画面选小一点。")
        default: return EnhancementText.t("Export stopped before finishing. Try again.", "导出没有完成，请再试一次。")
        }
    }

    static func error(_ error: Error) -> String {
        let error = error as NSError
        let names = [1: "unsupported_system", 2: "unreadable", 3: "protected", 4: "hdr", 5: "interlaced", 6: "unsupported_size",
                     8: "unsupported_rate", 9: "disk_space", 11: "writing", 13: "source_changed", 14: "incomplete_source",
                     15: "dolby_vision", 16: "linear_hdr", 17: "hdr_bit_depth", 18: "cleanup", 19: "hdr_metadata", 20: "unsupported_output"]
        return self.error(error.domain == SPOfflineErrorDomain ? names[error.code] : nil)
    }

    static func time(_ seconds: Double) -> String {
        let minutes = Int((seconds / 60).rounded(.up))
        if minutes <= 1 { return EnhancementText.t("a minute", "1 分钟") }
        if minutes < 60 { return EnhancementText.t("\(minutes) min", "\(minutes) 分钟") }
        return EnhancementText.t("\(minutes / 60) h \(minutes % 60) min", "\(minutes / 60) 小时 \(minutes % 60) 分钟")
    }

    static func clock(_ seconds: Double) -> String {
        Duration.seconds(seconds).formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }

    static func paused(_ reason: String?) -> String {
        switch reason {
        case "memory": EnhancementText.t("Paused until other apps free some memory", "已暂停，等其他应用让出内存")
        case "disk": EnhancementText.t("Paused until the startup disk has more free space", "已暂停，等启动磁盘腾出空间")
        default: EnhancementText.t("Paused until the Mac cools down or is plugged in", "已暂停，等电脑降温或接上电源")
        }
    }

    static func status(_ job: Job) -> String {
        switch job.state {
        case .queued:
            let label = job.isPaused ? EnhancementText.t("Paused", "已暂停") : EnhancementText.t("Waiting", "排队中")
            return job.fraction > 0 ? "\(label) · \(Int(job.fraction * 100))%" : label
        case .completed:
            if job.output == nil { return EnhancementText.t("Nothing to change, so no file was made", "没有要改的，没有生成文件") }
            return job.dropsDynamicMetadata == true
                ? EnhancementText.t("Saved, without the Dolby Vision or HDR10+ scene adjustments", "已保存，不带杜比视界或 HDR10+ 的逐场景调节")
                : EnhancementText.t("Saved", "已保存")
        case .failed: return error(job.error)
        case .running: break
        }
        if job.cancelRequested { return EnhancementText.t("Stopping…", "正在停止…") }
        if job.pauseRequested == true { return EnhancementText.t("Pausing…", "正在暂停…") }
        switch job.phase {
        case "waiting": return EnhancementText.t("Waiting for the folder to reconnect", "等文件夹重新连上")
        case "paused": return paused(job.reason)
        case "downloading": return EnhancementText.t("Downloading \(Int(job.fraction * 100))%", "正在下载 \(Int(job.fraction * 100))%")
        case "progress":
            let percent = "\(Int(job.fraction * 100))%"
            let slower = job.eased == true ? EnhancementText.t(" · slower after a restart", " · 电脑重启过，已放慢") : ""
            guard let left = job.remaining else { return percent + slower }
            return EnhancementText.t("\(percent) · about \(time(Double(left))) left", "\(percent) · 剩余约 \(time(Double(left)))") + slower
        default: return EnhancementText.t("Preparing…", "正在准备…")
        }
    }
}

/// Chooses how to export local movies, tries ten seconds first, and lists the exports on this Mac.
@MainActor final class OfflineExportController: NSWindowController, NSWindowDelegate {
    static let shared = OfflineExportController()
    /// Nil until the first export, so launching and quitting never build the window.
    private(set) static var existing: OfflineExportController?
    static var appearance = EnhancementProfileStore.load().windowAppearance { didSet { existing?.window?.appearance = appearance } }
    static let contentTypes = ["mp4", "mov", "m4v", "mkv", "webm"].compactMap { UTType(filenameExtension: $0) }

    private struct Movie {
        let url: URL
        let info: SPOfflineMediaInfo
        let omitted: [SPOfflineCodec: [String]]

        init(url: URL, info: SPOfflineMediaInfo) {
            self.url = url
            self.info = info
            // MOV compatibility can require probing a writer. Do that once
            // during inspection, not on every movement of the trial slider.
            let tracks = info.tracks.filter { $0.type != "video" }
            omitted = [.HEVC10: tracks.filter { !$0.isKept(in: .HEVC10) }.map(\.type),
                       .proRes422HQ: tracks.filter { !$0.isKept(in: .proRes422HQ) }.map(\.type)]
        }
    }

    private struct Trial {
        var job: SPOfflineRender?
        /// AVFoundation can't play every container, so the original side may need its own clip.
        var original: SPOfflineRender?
        let folder: URL
        var clip: URL?
        var comparable = false
        var paused: String?
        var began = ProcessInfo.processInfo.systemUptime
    }

    private var movies: [Movie] = []
    private var inspection = 0
    private var inspecting = false
    private var trial: Trial?
    /// Built on demand, so they follow the workbench language.
    private var problem: (() -> String)?
    private var verdict: (() -> String)?
    /// Exports that ended while the window was closed.
    private var unseen: Job?
    private var rows: [String: ExportJobRow] = [:]
    private var changingPause: Set<String> = []
    private var pauseFailure: (id: String, wasPaused: Bool)?
    private let queue = ExportQueue.shared

    private let stack = NSStackView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let sizePopup = NSPopUpButton()
    private let ratePopup = NSPopUpButton()
    private let speedPopup = NSPopUpButton()
    private let contentPopup = NSPopUpButton()
    private let codecPopup = NSPopUpButton()
    private let cleanPopup = NSPopUpButton()
    private let sharpPopup = NSPopUpButton()
    private let loadPopup = NSPopUpButton()
    private var popups: [NSPopUpButton] { [sizePopup, ratePopup, speedPopup, contentPopup, cleanPopup, sharpPopup, codecPopup, loadPopup] }
    private let options = NSGridView()
    private let trialButton = NSButton(title: "", target: nil, action: nil)
    private lazy var trialRange = ExportTrialRange(button: trialButton)
    private let bar = NSProgressIndicator()
    private let preview = ExportPreview()
    private let saveTrialButton = NSButton(title: "", target: nil, action: nil)
    private let expandButton = NSButton(title: "", target: nil, action: nil)
    private var savingFolder: URL?
    private var compactFrame: NSRect?
    private var contentWidth: NSLayoutConstraint?
    private var previewHeight: NSLayoutConstraint?
    private let message = NSTextField(wrappingLabelWithString: "")
    private let choose = NSButton(title: "", target: nil, action: nil)
    private let primary = NSButton(title: "", target: nil, action: nil)
    private let separator = NSBox()
    private let queueTitle = NSTextField(labelWithString: "")
    private let clearButton = NSButton(title: "", target: nil, action: nil)
    private let queueHeader = NSStackView()
    private let list = NSStackView()
    private let scroll = NSScrollView()
    private var listHeight: NSLayoutConstraint?

    private static let width: CGFloat = 520
    private static let inset: CGFloat = 24

    /// Shown in the status menu while the window may be closed.
    var statusTitle: String? {
        let runnable = queue.runnable
        if let job = runnable.first(where: { $0.state == .running }) {
            if job.cancelRequested || job.phase == "waiting" || job.phase == "downloading" { return OfflineExportText.status(job) }
            if job.pauseRequested == true { return EnhancementText.t("Pausing export…", "正在暂停导出…") }
            if job.phase == "paused" { return EnhancementText.t("Export paused", "导出已暂停") }
            let percent = Int(job.fraction * 100)
            return runnable.count == 1 ? EnhancementText.t("Exporting · \(percent)%", "正在导出 · \(percent)%")
                : EnhancementText.t("Exporting · \(percent)% · \(runnable.count - 1) waiting", "正在导出 · \(percent)% · 还有 \(runnable.count - 1) 个")
        }
        if !runnable.isEmpty {
            return EnhancementText.t("Waiting to export · \(runnable.count)", "排队导出 · \(runnable.count) 个")
        }
        if !queue.active.isEmpty {
            return EnhancementText.t("Exports paused · \(queue.active.count)", "导出已暂停 · \(queue.active.count) 个")
        }
        guard let unseen, queue.jobs.contains(where: { $0.id == unseen.id && $0.state == unseen.state }) else { return nil }
        return unseen.state == .completed ? EnhancementText.t("Export finished", "导出完成") : EnhancementText.t("Export didn't finish", "导出没有完成")
    }

    /// The command is always in the File menu, whether or not the workbench has been opened.
    static func installMenuCommand() {
        guard !SPRifeExperiments.airBeta, ExportQueue.tool != nil,
              let file = NSApp.mainMenu?.items.compactMap(\.submenu).first(where: { $0.identifier?.rawValue == "sp.fileMenu" }) else { return }
        let id = NSUserInterfaceItemIdentifier("workbench.export")
        let item = file.items.first { $0.identifier == id } ?? NSMenuItem()
        if item.menu == nil { file.insertItem(item, at: min(2, file.numberOfItems)) }
        item.title = EnhancementText.t("Export Enhanced Video…", "导出增强视频…")
        item.identifier = id
        item.action = #selector(AppDelegate.exportEnhancedVideoAction(_:))
    }

    /// After a restart of the Mac, unfinished exports go on once the app opens.
    static func resumeUnfinished() {
        ExportQueue.shared.refresh()
        guard !ExportQueue.shared.active.isEmpty else { return }
        _ = shared
        ExportQueue.shared.resume()
    }

    private init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 250),
                              styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = Self.appearance
        super.init(window: window)
        Self.existing = self
        window.delegate = self
        build()
        window.center()
        queue.changed = { [weak self] in self?.refreshQueue() }
        queue.ended = { [weak self] job in self?.exportEnded(job) }
        queue.refresh()
    }

    required init?(coder: NSCoder) { nil }

    func chooseVideo() {
        guard window?.attachedSheet == nil else { showCurrent(); return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = Self.contentTypes
        panel.allowsMultipleSelection = true
        panel.begin { [weak self] response in
            guard response == .OK, let self else { return }
            inspect(panel.urls)
            showCurrent()
        }
    }

    func showCurrent() {
        queue.watching = true
        refresh()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowDidBecomeKey(_ notification: Notification) { unseen = nil }
    func windowDidChangeScreen(_ notification: Notification) { fitWindow() }
    func windowWillClose(_ notification: Notification) {
        endTrial()
        queue.watching = false
    }

    /// Update the menu command and the window after the workbench language changes.
    static func relocalize() {
        installMenuCommand()
        guard let existing else { return }
        existing.preview.localize()
        existing.trialRange.localize()
        existing.fillChoices(keeping: true)
        existing.refresh()
        existing.refreshQueue()
    }

    /// Exports run in their own process, so quitting only needs to say so.
    func confirmQuit() -> NSApplication.TerminateReply {
        if savingFolder != nil {
            let alert = NSAlert()
            alert.messageText = EnhancementText.t("Wait for the clip to finish saving before quitting.", "试片正在保存，请保存完成后再退出。")
            alert.runModal()
            return .terminateCancel
        }
        queue.refresh()
        guard !queue.runnable.isEmpty else { endTrial(quitting: true); return .terminateNow }
        let alert = NSAlert()
        alert.messageText = EnhancementText.t("Active exports will continue in the background", "未暂停的导出会在后台继续")
        alert.informativeText = EnhancementText.t("Open OpenDuckFrame again to follow or stop them.", "重新打开小黄鸭就能看进度，或让它停下。")
        alert.addButton(withTitle: EnhancementText.t("Quit", "退出"))
        alert.addButton(withTitle: EnhancementText.t("Cancel", "取消"))
        guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        endTrial(quitting: true)
        return .terminateNow
    }

    private func build() {
        nameLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.allowsExpansionToolTips = true
        detailLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingMiddle
        for label in [nameLabel, detailLabel] { label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        message.font = .systemFont(ofSize: 12)
        message.textColor = .secondaryLabelColor
        message.isSelectable = false
        bar.isIndeterminate = false
        bar.maxValue = 1
        for popup in popups {
            popup.target = self
            popup.action = #selector(choiceChanged)
            options.addRow(with: [NSTextField(labelWithString: ""), popup])
            popup.widthAnchor.constraint(equalToConstant: 240).isActive = true
        }
        options.column(at: 0).xPlacement = .trailing
        options.rowAlignment = .firstBaseline
        options.columnSpacing = 12
        options.setContentHuggingPriority(.required, for: .horizontal)

        trialButton.target = self
        trialButton.action = #selector(tryClip)
        trialRange.changed = { [weak self] in
            guard let self else { return }
            if trial != nil { endTrial() }
            refresh()
        }
        preview.onFailure = { [weak self] in
            guard let self, trial?.comparable == true else { return }
            restoreComparison()
            trial?.comparable = false
            refreshQueue()
            let estimate = verdict
            verdict = {
                (estimate?() ?? "") + "\n" + EnhancementText.t("Can't play the comparison. Choose another clip and try again.",
                                                            "对比画面无法播放，请换个片段重试。")
            }
            refresh()
        }
        saveTrialButton.target = self
        saveTrialButton.action = #selector(saveTrialPressed)
        expandButton.target = self
        expandButton.action = #selector(toggleComparison)
        choose.target = self
        choose.action = #selector(choosePressed)
        primary.target = self
        primary.action = #selector(exportPressed)
        clearButton.target = self
        clearButton.action = #selector(clearFinished)
        clearButton.controlSize = .small
        for button in [trialButton, choose, primary, clearButton, expandButton, saveTrialButton] { button.bezelStyle = .rounded }
        let spacer = NSView(), queueSpacer = NSView()
        for view in [spacer, queueSpacer] { view.setContentHuggingPriority(.init(1), for: .horizontal) }
        let buttons = NSStackView(views: [choose, expandButton, spacer, saveTrialButton, primary])
        buttons.spacing = 8
        buttons.detachesHiddenViews = true

        separator.boxType = .separator
        queueTitle.font = .systemFont(ofSize: 13, weight: .semibold)
        for view in [queueTitle, queueSpacer, clearButton] as [NSView] { queueHeader.addArrangedSubview(view) }
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 0
        list.translatesAutoresizingMaskIntoConstraints = false
        let clip = ExportFlippedView()
        clip.translatesAutoresizingMaskIntoConstraints = false
        clip.addSubview(list)
        scroll.documentView = clip
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        listHeight = scroll.heightAnchor.constraint(equalToConstant: 0)
        // When the trial and queue share a small screen, scroll the list first.
        // Both preferred sizes yield to the window's fixed frame (priority 500).
        listHeight?.priority = .init(480)
        let previewHeight = preview.heightAnchor.constraint(equalTo: preview.widthAnchor, multiplier: 9 / 16)
        previewHeight.priority = .init(490)
        self.previewHeight = previewHeight

        for view in [nameLabel, detailLabel, options, trialRange, bar, preview, message, buttons, separator, queueHeader, scroll] as [NSView] {
            stack.addArrangedSubview(view)
        }
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.setCustomSpacing(4, after: nameLabel)
        stack.setCustomSpacing(18, after: buttons)
        stack.setCustomSpacing(6, after: queueHeader)
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = ExportDropView()
        content.accept = { [weak self] urls in self?.inspect(urls); self?.refresh() }
        window?.contentView = content
        content.addSubview(stack)
        let width = content.widthAnchor.constraint(equalToConstant: Self.width)
        contentWidth = width
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Self.inset),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -Self.inset),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            width,
            previewHeight,
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: ExportJobRow.height),
            clip.widthAnchor.constraint(equalTo: scroll.widthAnchor),
            list.topAnchor.constraint(equalTo: clip.topAnchor),
            list.bottomAnchor.constraint(equalTo: clip.bottomAnchor),
            list.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            list.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
            listHeight!,
        ])
        for view in [nameLabel, detailLabel, trialRange, bar, preview, message, buttons, separator, queueHeader, scroll] as [NSView] {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
    }

    // MARK: Choosing

    private func inspect(_ urls: [URL]) {
        endTrial()
        movies = []
        problem = nil
        inspecting = true
        inspection += 1
        let ticket = inspection
        Task { @MainActor in
            var found: [Movie] = [], failures: [(URL, Error)] = []
            for url in urls {
                let (info, error) = await withCheckedContinuation { done in
                    SPOfflineMediaInfo.inspectURL(url) { info, error in done.resume(returning: (info, error)) }
                }
                guard inspection == ticket else { return }
                if let info { found.append(Movie(url: url, info: info)) }
                else { failures.append((url, error ?? CocoaError(.fileReadUnknown))) }
            }
            movies = found
            inspecting = false
            if let (url, error) = failures.first {
                let count = failures.count
                problem = {
                    let text = "\(url.lastPathComponent)\n" + OfflineExportText.error(error)
                    return count == 1 ? text : EnhancementText.t("\(count) videos can't be exported, including \(text)", "有 \(count) 个视频不能导出，包括 \(text)")
                }
            }
            fillChoices(keeping: false)
            refresh()
        }
    }

    private func fillChoices(keeping: Bool) {
        guard let info = movies.first?.info else { return }
        let single = movies.count == 1
        let chosen = popups.map { $0.selectedItem?.tag }
        func fill(_ popup: NSPopUpButton, _ items: [(String, Int)], fallback: Int?) {
            let index = popups.firstIndex(of: popup) ?? 0
            popup.removeAllItems()
            for (title, tag) in items {
                popup.addItem(withTitle: title)
                popup.lastItem?.tag = tag
            }
            let wanted = keeping ? chosen[index] : fallback
            popup.selectItem(at: max(0, items.firstIndex { $0.1 == wanted } ?? 0))
        }
        func sized(_ title: String, _ size: CGSize) -> String { single ? "\(title)  \(Int(size.width))×\(Int(size.height))" : title }
        var sizes = [(sized(EnhancementText.t("Original", "原尺寸"), info.displaySize), 0)]
        for (title, choice) in [("1440p", 1440), ("4K", 2160)] {
            guard let upscale = SPOfflineUpscale(rawValue: choice),
                  // One already that large keeps its size.
                  movies.allSatisfy({ $0.info.reaches(upscale) || $0.info.outputSize(for: upscale).width > 0 }),
                  let size = movies.map({ $0.info.outputSize(for: upscale) }).first(where: { $0.width > 0 }) else { continue }
            sizes.append((sized(title, size), choice))
        }
        fill(sizePopup, sizes, fallback: sizes.last?.1)
        fill(speedPopup, [(EnhancementText.t("Normal", "正常"), 1), (EnhancementText.t("2× slow motion", "2 倍慢放"), 2),
                          (EnhancementText.t("4× slow motion", "4 倍慢放"), 4)].filter { $0.1 == 1 || SPOfflineRender.supportsFrameDoubling }, fallback: 1)
        fill(contentPopup, [(EnhancementText.t("Video", "视频"), 0), (EnhancementText.t("Animation", "动画"), 1)], fallback: 0)
        contentPopup.toolTip = EnhancementText.t("Animation often holds each drawing for two or three frames. Choose it to smooth those holds too.",
                                                 "动画常常一张画停两三格，选它会把停住的地方也补顺。")
        fill(cleanPopup, [(EnhancementText.t("Off", "不处理"), 0), (EnhancementText.t("Remove some noise, keep grain", "轻度去噪，保留颗粒"), 3),
                          (EnhancementText.t("Remove noise", "去噪点"), 1),
                          (EnhancementText.t("Remove compression blocks", "去压缩痕迹"), 2)]
            .filter { choice in SPOfflineRender.supportsCleanup(SPOfflineCleanup(rawValue: choice.1) ?? .none) }, fallback: 0)
        fill(sharpPopup, [(EnhancementText.t("Off", "不处理"), 0)] + [25, 50, 75, 100].map { ("\($0)%", $0) }, fallback: 0)
        fill(codecPopup, [(EnhancementText.t("HEVC, best quality", "HEVC，画质最好"), 0),
                          (EnhancementText.t("HEVC, about half the size", "HEVC，文件约小一半"), 1),
                          (EnhancementText.t("HEVC, smallest, for most TVs", "HEVC，文件最小，适合电视"), 2),
                          (EnhancementText.t("ProRes, for editing, very large", "ProRes，适合剪辑，文件很大"), Self.proRes)], fallback: 0)
        fill(loadPopup, [(EnhancementText.t("Low · 30%", "低 · 30%"), 30),
                         (EnhancementText.t("Medium · 60%", "中 · 60%"), 60),
                         (EnhancementText.t("High · 100%", "高 · 100%"), 100)],
             fallback: loadPopup.selectedItem?.tag ?? 100)
        loadPopup.toolTip = EnhancementText.t("Lower levels give other apps more time. The 10-second trial runs at full load.",
                                              "降低负载可以给其他应用留出更多时间。试导出仍使用最高负载。")
        fillRates(chosen: keeping ? chosen[1] : (info.nominalFrameRate <= 30.5 ? 2 : 0))
    }

    /// Which rates fit depends on the source and on the chosen speed.
    private func fillRates(chosen: Int?) {
        guard let info = movies.first?.info else { return }
        let slowdown = speedPopup.selectedItem?.tag ?? 1
        ratePopup.removeAllItems()
        var seen: [Double] = []
        for rate in [SPOfflineRate.rateOriginal, .rateTwice, .rate60, .rate120] {
            guard rate == .rateOriginal || SPOfflineRender.supportsFrameDoubling,
                  movies.allSatisfy({ $0.info.supportsRate(rate, slowdown: slowdown) }) else { continue }
            let value = info.outputFrameRate(for: rate, slowdown: slowdown)
            let title: String
            if movies.count == 1 || rate.rawValue >= 60 {
                // Doubling 30 gives 60, so one entry is enough for one movie.
                guard movies.count > 1 || !seen.contains(where: { abs($0 - value) < 0.1 }) else { continue }
                title = "\(OfflineExportName.rate(value)) FPS" + (rate == .rateOriginal ? EnhancementText.t(" · unchanged", " · 不变") : "")
            } else {
                title = rate == .rateOriginal ? EnhancementText.t("Unchanged", "不变") : EnhancementText.t("Doubled", "翻倍")
            }
            seen.append(value)
            ratePopup.addItem(withTitle: title)
            ratePopup.lastItem?.tag = rate.rawValue
        }
        ratePopup.selectItem(withTag: chosen ?? 0)
        if ratePopup.selectedItem == nil { ratePopup.selectItem(at: ratePopup.numberOfItems - 1) }
    }

    private var upscale: SPOfflineUpscale { SPOfflineUpscale(rawValue: sizePopup.selectedItem?.tag ?? 0) ?? .upscaleNone }
    private var rate: SPOfflineRate { SPOfflineRate(rawValue: ratePopup.selectedItem?.tag ?? 0) ?? .rateOriginal }
    private var slowdown: Int { max(1, speedPopup.selectedItem?.tag ?? 1) }
    private var cleanup: SPOfflineCleanup { SPOfflineCleanup(rawValue: cleanPopup.selectedItem?.tag ?? 0) ?? .none }
    private var interpolates: Bool { rate != .rateOriginal || slowdown > 1 }
    private var animation: Bool { contentPopup.selectedItem?.tag == 1 && interpolates }
    /// The other formats are HEVC at the bitrate of their tag.
    private static let proRes = 10
    private var codec: SPOfflineCodec { codecPopup.selectedItem?.tag == Self.proRes ? .proRes422HQ : .HEVC10 }
    private var bitrate: SPOfflineBitrate { SPOfflineBitrate(rawValue: codecPopup.selectedItem?.tag ?? 0) ?? .high }
    private var sharpness: Int { sharpPopup.selectedItem?.tag ?? 0 }
    private var load: String { [30: "low", 60: "medium"][loadPopup.selectedItem?.tag ?? 100] ?? "high" }
    /// The export command skips a movie that already meets the size target
    /// when no other change is requested. Preview the first movie it will process.
    private func needsExport(_ movie: Movie) -> Bool {
        interpolates || cleanup != .none || sharpness > 0 || (upscale != .upscaleNone && !movie.info.reaches(upscale))
    }

    private var trialMovie: Movie? { movies.first { needsExport($0) } }

    // MARK: Window

    private func refresh() {
        window?.title = EnhancementText.t("Export Enhanced Video", "导出增强视频")
        let candidate = trialMovie
        let info = (candidate ?? movies.first)?.info
        nameLabel.stringValue = movies.count > 1 ? EnhancementText.t("\(movies.count) videos", "\(movies.count) 个视频")
            : movies.first?.url.lastPathComponent ?? (inspecting ? EnhancementText.t("Checking the video…", "正在检查视频…")
                : EnhancementText.t("Drop videos here", "把视频拖到这里"))
        detailLabel.toolTip = nil
        if movies.count > 1 {
            let names = movies.map(\.url.lastPathComponent)
            detailLabel.stringValue = if trial != nil, let candidate { candidate.url.lastPathComponent }
                else { names.joined(separator: EnhancementText.t(", ", "、")) }
            detailLabel.toolTip = names.joined(separator: "\n")
        } else if let info {
            detailLabel.stringValue = "\(Int(info.displaySize.width))×\(Int(info.displaySize.height))  ·  \(OfflineExportName.rate(info.nominalFrameRate)) FPS  ·  \(OfflineExportText.clock(info.duration))"
            var ranges = info.dolbyVision.isEmpty ? [] : [EnhancementText.t("Dolby Vision", "杜比视界") + " \(info.dolbyVision)"]
            if info.hdr10Plus { ranges.append("HDR10+") }
            if ranges.isEmpty, let range = Self.ranges[info.dynamicRange] { ranges = [range] }
            for range in ranges { detailLabel.stringValue += "  ·  \(range)" }
        }
        let enlarged = compactFrame != nil && trial?.comparable == true
        nameLabel.isHidden = enlarged
        detailLabel.isHidden = movies.isEmpty || enlarged
        let titles = [EnhancementText.t("Size", "画面大小"), EnhancementText.t("Frame rate", "帧率"),
                      EnhancementText.t("Speed", "速度"), EnhancementText.t("Content", "内容"),
                      EnhancementText.t("Clean up", "画面清理"), EnhancementText.t("Sharpness", "锐度"),
                      EnhancementText.t("Format", "格式"),
                      EnhancementText.t("Export load", "导出负载")]
        for (index, control) in popups.enumerated() {
            (options.cell(atColumnIndex: 0, rowIndex: index).contentView as? NSTextField)?.stringValue = titles[index]
            control.setAccessibilityLabel(titles[index])
        }
        options.isHidden = movies.isEmpty || enlarged
        options.row(at: 3).isHidden = !SPOfflineRender.supportsFrameDoubling
        contentPopup.isEnabled = interpolates
        options.row(at: 4).isHidden = cleanPopup.numberOfItems < 2
        trialRange.isHidden = movies.isEmpty || enlarged
        trialRange.configure(source: (candidate ?? movies.first)?.url, duration: info?.duration ?? 0, enabled: candidate != nil)
        let trying = trial?.job != nil || trial?.original != nil
        trialButton.title = if trying { EnhancementText.t("Stop", "停止") }
            else if trialRange.duration < ExportTrialRange.length { EnhancementText.t("Try Clip", "试看片段") }
            else { EnhancementText.t("Try 10 Seconds", "先试 10 秒") }
        trialButton.toolTip = movies.count > 1 ? candidate?.url.lastPathComponent : nil
        trialButton.isEnabled = trying || candidate != nil
        bar.isHidden = !trying
        preview.isHidden = trial?.comparable != true || trying
        let status = if let problem { problem() }
            else if !movies.isEmpty, candidate == nil { EnhancementText.t("Choose something to change.", "请至少选一项要改的。") }
            else if let reason = trial?.paused, trying { OfflineExportText.paused(reason) }
            else if trying { bar.doubleValue > 0.1 ? EnhancementText.t("Preparing the clip…", "正在试导出…") : EnhancementText.t("Preparing…", "正在准备…") }
            else if let verdict { verdict() }
            else { "" }
        // Progress and the time estimate must leave warnings about lost tracks and HDR visible.
        let validation = candidate == nil ? "" : trialRange.validationMessage ?? ""
        message.stringValue = ([status, validation] + (candidate == nil ? [] : notes)).filter { !$0.isEmpty }.joined(separator: "\n")
        message.isHidden = enlarged || message.stringValue.isEmpty
        choose.title = movies.isEmpty ? EnhancementText.t("Choose Videos…", "选择视频…") : EnhancementText.t("Change Videos…", "更换视频…")
        let canSave = trial?.clip != nil && !trying
        choose.isHidden = enlarged
        if canSave { choose.title = EnhancementText.t("Change…", "更换视频…") }
        expandButton.isHidden = preview.isHidden
        expandButton.title = enlarged ? EnhancementText.t("Back to Settings", "返回设置") : EnhancementText.t("Enlarge", "放大对比")
        expandButton.keyEquivalent = enlarged ? "\u{1b}" : ""
        saveTrialButton.title = savingFolder == nil ? EnhancementText.t("Save Clip…", "保存试片…") : EnhancementText.t("Saving…", "保存中…")
        saveTrialButton.isHidden = !canSave
        saveTrialButton.isEnabled = savingFolder == nil
        saveTrialButton.keyEquivalent = canSave ? "\r" : ""
        primary.keyEquivalent = canSave || trying ? "" : "\r"
        primary.title = movies.count > 1 ? EnhancementText.t("Export All…", "全部导出…") : EnhancementText.t("Export Full Video…", "导出整片…")
        primary.isHidden = movies.isEmpty || enlarged
        primary.isEnabled = candidate != nil
        fitWindow()
    }

    private static let ranges = ["hdr10": "HDR10", "hlg": "HLG"]

    /// What the copy will not have, said before the export.
    private var notes: [String] {
        var notes: [String] = []
        if let info = movies.first(where: { $0.info.dropsDynamicMetadata(in: codec) && needsExport($0) })?.info, let range = Self.ranges[info.dynamicRange] {
            notes.append(movies.count == 1
                ? EnhancementText.t("The copy stays HDR (\(range)), without the Dolby Vision or HDR10+ scene adjustments.",
                                    "导出后仍是 HDR（\(range)），但不带杜比视界或 HDR10+ 的逐场景调节。")
                : EnhancementText.t("The copies stay HDR, without the Dolby Vision or HDR10+ scene adjustments.",
                                    "导出后仍是 HDR，但不带杜比视界或 HDR10+ 的逐场景调节。"))
        }
        if slowdown > 1 {
            notes.append(EnhancementText.t("Slow motion is saved without sound or subtitles.", "慢放的视频不带声音和字幕。"))
        } else {
            let format = codec
            var audio = 0, subtitles = 0
            for movie in movies {
                guard let omitted = movie.omitted[format], !omitted.isEmpty, needsExport(movie) else { continue }
                for type in omitted {
                    if type == "audio" { audio += 1 }
                    if type == "subtitle" { subtitles += 1 }
                }
            }
            var lost: [String] = []
            if audio > 0 { lost.append(EnhancementText.t(audio == 1 ? "1 audio track" : "\(audio) audio tracks", "\(audio) 条音轨")) }
            if subtitles > 0 { lost.append(EnhancementText.t(subtitles == 1 ? "1 subtitle track" : "\(subtitles) subtitle tracks", "\(subtitles) 条字幕")) }
            if !lost.isEmpty {
                let tracks = lost.joined(separator: EnhancementText.t(" and ", "和"))
                notes.append(EnhancementText.t("This format omits \(tracks).", "所选格式不会保留 \(tracks)。"))
            }
        }
        return notes
    }

    private func refreshQueue() {
        let jobs = queue.jobs.reversed()
        for (id, row) in rows where !jobs.contains(where: { $0.id == id }) {
            row.removeFromSuperview()
            rows[id] = nil
        }
        for (index, job) in jobs.enumerated() {
            let row = rows[job.id] ?? {
                let row = ExportJobRow()
                rows[job.id] = row
                return row
            }()
            if index >= list.arrangedSubviews.count || list.arrangedSubviews[index] !== row {
                list.insertArrangedSubview(row, at: min(index, list.arrangedSubviews.count))
                row.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
            }
            let failed = pauseFailure?.id == job.id && pauseFailure?.wasPaused == job.isPaused
            row.show(job, changing: changingPause.contains(job.id), failed: failed,
                     togglePause: { [weak self] in self?.togglePause(job) },
                     action: { [weak self] in self?.act(on: job) })
        }
        let empty = jobs.isEmpty || compactFrame != nil
        separator.isHidden = empty
        queueHeader.isHidden = empty
        scroll.isHidden = empty
        queueTitle.stringValue = EnhancementText.t("Exports", "导出任务")
        clearButton.title = EnhancementText.t("Clear Finished", "清除已结束的")
        clearButton.isEnabled = !Job.clearable(in: queue.jobs).isEmpty
        let height = min(4, CGFloat(jobs.count)) * ExportJobRow.height
        if listHeight?.constant != height { listHeight?.constant = height; fitWindow() }
    }

    private func togglePause(_ job: Job) {
        guard changingPause.insert(job.id).inserted else { return }
        pauseFailure = nil
        refreshQueue()
        queue.togglePause(job) { [weak self] ok in
            guard let self else { return }
            changingPause.remove(job.id)
            if !ok { pauseFailure = (job.id, job.isPaused) }
            refreshQueue()
        }
    }

    private func act(on job: Job) {
        switch job.state {
        case .queued, .running: queue.cancel(job)
        case .completed:
            guard let output = job.output else { return }
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: output)])
        case .failed: queue.retry(job)
        }
    }

    private func exportEnded(_ job: Job) {
        guard window?.isKeyWindow != true else { return }
        unseen = job
        NSApp.requestUserAttention(.informationalRequest)
    }

    /// Each state shows different rows; keep the title bar where it is and let the bottom move.
    private func fitWindow() {
        guard let window, let content = window.contentView else { return }
        let visible = (window.screen ?? NSScreen.main)?.visibleFrame
        if compactFrame != nil, let visible, trial?.comparable == true {
            // Resize the same view so both players and the divider keep their state.
            let frame = visible.insetBy(dx: 16, dy: 16)
            contentWidth?.constant = window.contentRect(forFrameRect: frame).width
            previewHeight?.isActive = false
            if frame != window.frame { window.setFrame(frame, display: true) }
            return
        }
        let compact = !preview.isHidden && (visible?.height ?? .infinity) < 800
        options.rowSpacing = compact ? 5 : 10
        stack.spacing = compact ? 8 : 14
        stack.setCustomSpacing(compact ? 12 : 18, after: detailLabel)
        stack.setCustomSpacing(compact ? 12 : 18, after: options)
        message.preferredMaxLayoutWidth = Self.width - 2 * Self.inset
        var size = window.frameRect(forContentRect: NSRect(origin: .zero, size: content.fittingSize)).size
        var top = window.frame.maxY
        if let visible {
            size.height = min(size.height, visible.height)
            top = max(visible.minY + size.height, min(top, visible.maxY))
        }
        let frame = NSRect(x: window.frame.minX, y: top - size.height, width: size.width, height: size.height)
        if frame != window.frame { window.setFrame(frame, display: true) }
    }

    @objc private func choiceChanged(_ sender: NSPopUpButton) {
        // A change to export scheduling has no effect on the trial or its result.
        if sender === loadPopup { return }
        if sender === speedPopup { fillRates(chosen: ratePopup.selectedItem?.tag) }
        problem = nil
        endTrial()
        refresh()
    }
    @objc private func choosePressed() { chooseVideo() }
    @objc private func clearFinished() { queue.clear() }

    // MARK: Trial

    @objc private func toggleComparison() {
        guard trial?.comparable == true, let window else { return }
        if compactFrame == nil { compactFrame = window.frame }
        else { restoreComparison() }
        refreshQueue()
        refresh()
    }

    private func restoreComparison() {
        guard let frame = compactFrame else { return }
        compactFrame = nil
        contentWidth?.constant = Self.width
        previewHeight?.isActive = true
        if let window { window.setFrame(window.constrainFrameRect(frame, to: window.screen), display: true) }
    }

    @objc private func saveTrialPressed() {
        guard let window, window.attachedSheet == nil, savingFolder == nil, trialRange.commit(),
              let clip = trial?.clip, let movie = trialMovie else { return }
        let panel = NSSavePanel()
        panel.title = EnhancementText.t("Save Enhanced Clip", "保存增强试片")
        panel.allowedContentTypes = [clip.pathExtension.lowercased() == "mov" ? .quickTimeMovie : .mpeg4Movie]
        panel.directoryURL = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
        let name = movie.url.deletingPathExtension().lastPathComponent
        let time = OfflineExportText.clock(trialRange.start).replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = name + EnhancementText.t(" Clip ", " 试片 ") + time
        panel.beginSheetModal(for: window) { [weak self] result in
            guard result == .OK, let self, let url = panel.url, trial?.clip == clip else { return }
            saveTrial(to: url)
        }
    }

    private func saveTrial(to url: URL) {
        guard savingFolder == nil, let folder = trial?.folder, let clip = trial?.clip else { return }
        let sources = movies.map(\.url)
        let mark = OfflineExportName.mark(url)
        savingFolder = folder
        refresh()
        Task { @MainActor in
            // Keep the trial directory alive even if the user closes the window or chooses another range.
            let result = await Task.detached(priority: .userInitiated) {
                try ExportTrialFile.save(clip, to: url, sources: sources, replacing: mark)
            }.result
            savingFolder = nil
            if trial?.folder != folder { try? FileManager.default.removeItem(at: folder) }
            refresh()
            switch result {
            case .success:
                NSWorkspace.shared.activateFileViewerSelecting([url])
            case .failure(let error):
                let alert = NSAlert()
                alert.messageText = EnhancementText.t("Couldn't save the clip", "试片保存失败")
                switch error {
                case ExportTrialFile.Failure.original:
                    alert.informativeText = EnhancementText.t("Choose a different name so the original isn't replaced.", "请换个名字，别盖掉原片。")
                case ExportTrialFile.Failure.changed:
                    alert.informativeText = EnhancementText.t("The file has changed. Choose another name.", "目标文件有变化，请换个文件名。")
                case ExportTrialFile.Failure.temporaryFolder:
                    alert.informativeText = EnhancementText.t("Choose a folder outside the temporary preview.", "请把试片保存到临时预览目录以外的位置。")
                default:
                    alert.informativeText = error.localizedDescription
                }
                alert.runModal()
            }
        }
    }

    /// Stops a running trial and removes its files.
    private func endTrial(quitting: Bool = false) {
        let enlarged = compactFrame != nil
        restoreComparison()
        preview.stop()
        verdict = nil
        guard let ended = trial else { return }
        trial = nil
        if enlarged { refreshQueue() }
        ended.job?.cancel()
        ended.original?.cancel()
        // The renderer removes its own working files first, unless the app is about to go.
        if ended.folder == savingFolder { return }
        if quitting { try? FileManager.default.removeItem(at: ended.folder) }
        else { SPOfflineRender.afterCleanup { try? FileManager.default.removeItem(at: ended.folder) } }
    }

    @objc private func tryClip() {
        if trial?.job != nil || trial?.original != nil { endTrial(); refresh(); return }
        guard trialRange.commit(), let movie = trialMovie else { return }
        endTrial()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("OpenDuckFrame-Trial-\(UUID().uuidString)", isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) != nil else { return }
        let begin = trialRange.start, slowdown = slowdown
        let request = SPOfflineRequest()
        request.sourceURL = movie.url
        // Keep the selected container and codec so the trial can also be saved as generated.
        request.destinationURL = folder.appendingPathComponent("trial.\(codec == .HEVC10 ? "mp4" : "mov")")
        request.upscale = movie.info.reaches(upscale) ? .upscaleNone : upscale
        request.rate = rate
        request.slowdown = slowdown
        request.cleanup = cleanup
        request.animation = animation
        request.startTime = begin
        request.duration = ExportTrialRange.length
        request.codec = codec
        request.bitrate = bitrate
        request.sharpness = Double(sharpness) / 100
        request.keepsProgress = carriesDynamicMetadata(movie)
        request.pauseChanged = pauseChanged(folder)
        let job = SPOfflineRender(request: request)
        trial = Trial(job: job, folder: folder)
        problem = nil
        bar.doubleValue = 0
        let current: () -> Bool = { [weak self] in self?.trial?.folder == folder }
        job.start(progress: { [weak self] progress in
            guard let self, current() else { return }
            let working = bar.doubleValue > 0.1
            bar.doubleValue = progress.fraction
            if working != (progress.fraction > 0.1) { refresh() }
        }, completion: { [weak self] error in
            guard let self, current() else { return }
            trial?.job = nil
            guard error == nil, let clip = job.outputURL else {
                endTrial()
                problem = { OfflineExportText.error(error ?? CocoaError(.fileReadUnknown)) }
                refresh()
                return
            }
            trial?.clip = clip
            verdict = describeWhole(movie.info, job)
            // The AVPlayer on the original side cannot decode every HEVC
            // sample entry. Use the same short comparison copy as for MKV.
            if !movie.info.hasHEV1Video && ["mp4", "mov", "m4v"].contains(movie.url.pathExtension.lowercased()) {
                trial?.comparable = true
                preview.play(movie.url, from: begin, against: clip, slowdown: slowdown)
            } else { copyOriginal(movie, from: begin, against: clip, slowdown: slowdown) }
            refresh()
        })
        refresh()
    }

    private func pauseChanged(_ folder: URL) -> @MainActor @Sendable (String?) -> Void {
        { [weak self] reason in
            guard let self, trial?.folder == folder else { return }
            trial?.paused = reason
            refresh()
        }
    }

    /// Only an export in parts can carry it. The clip may be saved, and both sides should look alike.
    private func carriesDynamicMetadata(_ movie: Movie) -> Bool {
        !movie.info.dolbyVision.isEmpty || movie.info.hdr10Plus
    }

    private func copyOriginal(_ movie: Movie, from begin: Double, against clip: URL, slowdown: Int) {
        guard let folder = trial?.folder else { return }
        let request = SPOfflineRequest()
        request.sourceURL = movie.url
        request.destinationURL = folder.appendingPathComponent("original.mp4")
        request.startTime = begin
        request.duration = ExportTrialRange.length
        request.keepsProgress = carriesDynamicMetadata(movie)
        request.pauseChanged = pauseChanged(folder)
        let job = SPOfflineRender(request: request)
        trial?.original = job
        job.start(progress: { _ in }, completion: { [weak self] _ in
            guard let self, trial?.folder == folder else { return }
            trial?.original = nil
            if let url = job.outputURL {
                trial?.comparable = true
                preview.play(url, from: 0, against: clip, slowdown: slowdown)
            } else {
                let whole = verdict
                verdict = { (whole?() ?? "") + "\n" + EnhancementText.t("The original can't be played here for comparison.", "这部原片放不出来，没法在这里对比。") }
            }
            refresh()
        })
    }

    /// What the trial says about exporting the whole movie.
    private func describeWhole(_ info: SPOfflineMediaInfo, _ job: SPOfflineRender) -> () -> String {
        let elapsed = ProcessInfo.processInfo.systemUptime - (trial?.began ?? 0)
        let speed = job.processingRate > 0 ? job.processingRate : min(ExportTrialRange.length, info.duration) / max(elapsed, 0.1)
        let size = ByteCountFormatter.string(fromByteCount: job.estimatedBytesForWholeMovie(), countStyle: .file), seconds = info.duration / speed
        return {
            let time = OfflineExportText.time(seconds)
            return EnhancementText.t("At full load, the whole video takes about \(time) and \(size).",
                                     "按最高负载估算，整片大约要 \(time)，文件约 \(size)。")
        }
    }

    // MARK: Export

    @objc private func exportPressed() {
        guard let window, trialMovie != nil, let first = movies.first else { return }
        let chosen = movies.map(\.url)
        let selectedLoad = load
        var arguments = ["--size", upscale == .upscaleNone ? "original" : "\(upscale.rawValue)p",
                         "--fps", [0: "original", 2: "2x"][rate.rawValue] ?? "\(rate.rawValue)",
                         "--format", codec == .HEVC10 ? "hevc" : "prores"]
        if slowdown > 1 { arguments += ["--slow", "\(slowdown)"] }
        if let clean = [SPOfflineCleanup.noise: "noise", .lightNoise: "light-noise", .compression: "compression"][cleanup] { arguments += ["--clean", clean] }
        if animation { arguments += ["--content", "animation"] }
        if sharpness > 0 { arguments += ["--sharpen", "\(sharpness)"] }
        if let rate = [SPOfflineBitrate.medium: "medium", .low: "low"][bitrate] { arguments += ["--bitrate", rate] }
        func add(_ extra: [String]) {
            queue.add(chosen, arguments + extra, load: selectedLoad) { [weak self] added in
                guard let self else { return }
                if added {
                    endTrial()
                    movies = []
                } else { problem = { OfflineExportText.error(nil) } }
                refresh()
            }
        }
        if chosen.count > 1 {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.directoryURL = first.url.deletingLastPathComponent()
            panel.prompt = EnhancementText.t("Export Here", "导出到这里")
            panel.beginSheetModal(for: window) { response in
                guard response == .OK, let folder = panel.url else { return }
                add(["--out-dir", folder.path])
            }
            return
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [codec == .HEVC10 ? .mpeg4Movie : .quickTimeMovie]
        panel.directoryURL = first.url.deletingLastPathComponent()
        let changed = interpolates
        panel.nameFieldStringValue = OfflineExportName.copy(of: first.url, upscale: upscale,
            rate: changed ? first.info.outputFrameRate(for: rate, slowdown: slowdown) : nil, slowdown: slowdown, cleanup: cleanup, animation: animation,
            sharpened: sharpness > 0, bitrate: bitrate)
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let self, let url = panel.url else { return }
            guard url.standardizedFileURL != first.url.standardizedFileURL else {
                problem = { EnhancementText.t("Choose a different name so the original isn't replaced.", "请换个名字，别盖掉原片。") }
                refresh()
                return
            }
            // The panel asked about replacing a file it saw. One that appears later was never agreed to.
            add(["--out", url.path] + (OfflineExportName.mark(url).map { ["--overwrite", "--replacing", $0] } ?? []))
        }
    }
}

/// Pausing keeps the export in the queue. Stop remains available while paused.
@MainActor private final class ExportJobRow: NSView {
    static let height: CGFloat = 50
    private let name = NSTextField(labelWithString: ""), status = NSTextField(labelWithString: "")
    private let bar = NSProgressIndicator()
    private let pauseButton = NSButton(title: "", target: nil, action: nil)
    private let button = NSButton(title: "", target: nil, action: nil)
    private var beforeBar: NSLayoutConstraint?
    private var togglePause: (() -> Void)?
    private var action: (() -> Void)?

    init() {
        super.init(frame: .zero)
        name.lineBreakMode = .byTruncatingMiddle
        name.allowsExpansionToolTips = true
        status.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        bar.isIndeterminate = false
        bar.maxValue = 1
        bar.controlSize = .small
        for control in [pauseButton, button] {
            control.bezelStyle = .rounded
            control.controlSize = .small
            control.target = self
            control.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        pauseButton.action = #selector(pausePressed)
        pauseButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 64).isActive = true
        button.action = #selector(pressed)
        let actions = NSStackView(views: [pauseButton, button])
        actions.spacing = 6
        for label in [name, status] { label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        for view in [name, status, bar, actions] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        beforeBar = status.trailingAnchor.constraint(lessThanOrEqualTo: bar.leadingAnchor, constant: -12)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height),
            name.leadingAnchor.constraint(equalTo: leadingAnchor),
            name.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            name.trailingAnchor.constraint(lessThanOrEqualTo: actions.leadingAnchor, constant: -12),
            status.leadingAnchor.constraint(equalTo: leadingAnchor),
            status.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 3),
            status.trailingAnchor.constraint(lessThanOrEqualTo: actions.leadingAnchor, constant: -12),
            bar.trailingAnchor.constraint(equalTo: actions.leadingAnchor, constant: -12),
            bar.centerYAnchor.constraint(equalTo: status.centerYAnchor),
            bar.widthAnchor.constraint(equalToConstant: 120),
            actions.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            actions.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(_ job: Job, changing: Bool, failed: Bool, togglePause: @escaping () -> Void, action: @escaping () -> Void) {
        self.action = action
        self.togglePause = togglePause
        // Keep distinct exports of the same original identifiable before a
        // worker starts, while paused, and if the worker drops its output on failure.
        let chosen = job.arguments.firstIndex(of: "--out").flatMap { job.arguments.dropFirst($0 + 1).first }
        let path = job.output ?? job.checkpointTarget ?? chosen ?? job.input
        let title = URL(fileURLWithPath: path).lastPathComponent
        if name.stringValue != title { name.stringValue = title }
        let tip = if job.input.hasPrefix("/") && job.input != path {
            "\(job.input)\n→ \(path)"
        } else { path.hasPrefix("/") ? path : nil }
        if name.toolTip != tip { name.toolTip = tip }
        let pauseFailed = failed && (job.canPause || job.isPaused)
        let text = if pauseFailed {
            job.isPaused ? EnhancementText.t("Couldn't resume. Try again.", "未能继续，请重试。")
                         : EnhancementText.t("Couldn't pause. Try again.", "未能暂停，请重试。")
        } else { OfflineExportText.status(job) }
        if status.stringValue != text { status.stringValue = text; status.toolTip = text }
        status.textColor = pauseFailed || (job.state == .failed && job.error != "stopped") ? .systemRed : .secondaryLabelColor
        bar.isHidden = job.state != .running && !(job.state == .queued && job.fraction > 0)
        beforeBar?.isActive = !bar.isHidden
        bar.doubleValue = job.fraction
        pauseButton.isHidden = !(job.canPause || job.isPaused || job.pauseRequested == true)
        pauseButton.isEnabled = !changing && (job.canPause || job.isPaused)
        pauseButton.title = job.isPaused ? EnhancementText.t("Resume", "继续") : EnhancementText.t("Pause", "暂停")
        button.title = switch job.state {
        case .queued, .running: EnhancementText.t("Stop", "停止")
        case .completed: EnhancementText.t("Show in Finder", "在访达中显示")
        case .failed: EnhancementText.t("Try Again", "再试一次")
        }
        button.isEnabled = !(job.state == .running && job.cancelRequested)
        button.isHidden = job.state == .completed && job.output == nil
        for control in [pauseButton, button] where !control.isHidden {
            let label = "\(control.title) · \(title)"
            if control.accessibilityLabel() != label { control.setAccessibilityLabel(label) }
        }
    }

    @objc private func pausePressed() { togglePause?() }
    @objc private func pressed() { action?() }
}

private final class ExportFlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// Takes movies dropped anywhere on the window.
@MainActor private final class ExportDropView: NSView {
    var accept: (([URL]) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private func movies(_ info: NSDraggingInfo) -> [URL] {
        info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true,
            .urlReadingContentsConformToTypes: OfflineExportController.contentTypes.map(\.identifier)]) as? [URL] ?? []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { movies(sender).isEmpty ? [] : .copy }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = movies(sender)
        guard !urls.isEmpty else { return false }
        accept?(urls)
        return true
    }
}

extension EnhancementProfile {
    /// Workbench windows follow the saved choice, or the system setting.
    var windowAppearance: NSAppearance? {
        let dark = appearance == "dark" || (appearance != "light" && UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark")
        return NSAppearance(named: dark ? .darkAqua : .aqua)
    }
}
