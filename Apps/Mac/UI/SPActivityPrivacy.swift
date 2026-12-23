#if !SP_APP_STORE
import AppKit

@MainActor final class SPActivityPrivacy: NSObject {
    // Only the designated distribution lane declares these data types.
    // Probes and isolated test profiles never read or write a real identifier.
    static let shared: SPActivityPrivacy? = {
        guard Bundle.main.object(forInfoDictionaryKey: "ODFAppActivityEnabled") as? Bool == true,
              let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              !CommandLine.arguments.contains(where: { $0.hasPrefix("--odf-") }) else { return nil }
        return SPActivityPrivacy(version: version, preferences: ActivityPreferences(.standard))
    }()

    struct Context {
        let sample: UsageSample?
        let busy: Bool
    }
    private let version: String
    private let preferences: ActivityPreferences
    private var sender: ActivitySender?
    private var context: (() -> Context)?
    private var timer: Timer?
    private var presented = false
    private var failedReport: IssueReport?

    // One in-memory, consent-bound report. Source changes never mutate a queued payload.
    private enum Submission {
        case queued(SPPerformanceReport), sending(SPPerformanceReport), retry(SPPerformanceReport), received(String)
    }
    private var submission: Submission? { didSet { updateFeedbackButton(); updateSchedule() } }
    private var monitor = SPPerformanceMonitor()
    private var manualDraft: SPPerformanceDraft?
    private var suggestion: SPPerformanceDraft?
    private var handled = false
    private var sourceGeneration: UInt64?
    private var configVersion: UInt64?
    private weak var feedbackButton: NSButton?

    func attachFeedbackButton(_ button: NSButton) {
        feedbackButton = button
        button.target = self
        button.action = #selector(reportQuality)
        updateFeedbackButton()
    }

    private func updateFeedbackButton() {
        guard let button = feedbackButton else { return }
        let t = EnhancementText.t
        button.isEnabled = true
        switch submission {
        case .queued: button.title = t("Cancel Report", "取消待发送")
        case .sending: button.title = t("Sending…", "发送中…"); button.isEnabled = false
        case .retry: button.title = t("Retry Report…", "重试反馈…")
        case .received: button.title = t("View Receipt", "查看反馈编号")
        case nil: button.title = t("Report Quality…", "反馈效果…")
        }
        button.isHidden = manualDraft == nil && submission == nil
        button.setAccessibilityLabel(button.title)
    }

    // A stopped task is still reportable. A new source or committed plan
    // starts a fresh draft without cancelling a report the user already approved.
    func resetPerformanceDraft() {
        sourceGeneration = nil
        configVersion = nil
        monitor.reset()
        handled = false
        manualDraft = nil
        suggestion = nil
        updateFeedbackButton()
        updateSchedule()
    }

    func observePerformance(_ stats: [String:Any], now: TimeInterval, visible: Bool, active: Bool,
                            source: ActivitySource, scaleActive: Bool) {
        guard source != .file, active, let generation = stats["sourceGeneration"] as? UInt64,
              let config = stats["configVersion"] as? UInt64 else { return }
        let previouslyAvailable = manualDraft != nil
        if sourceGeneration != generation || configVersion != config {
            sourceGeneration = generation
            configVersion = config
            monitor.reset()
            handled = false
            manualDraft = nil
            suggestion = nil
        }
        monitor.observe(stats: stats, now: now, visible: visible, active: active)
        func freeze(_ sample: SPPerformanceSample) -> SPPerformanceDraft {
            SPPerformanceDraft(sample: sample, source: source, engineID: stats["engineID"] as? String ?? "",
                               scaleID: scaleActive ? (stats["scaleEngineID"] as? String ?? "") : nil)
        }
        manualDraft = monitor.latest.map(freeze)
        if previouslyAvailable != (manualDraft != nil) { updateFeedbackButton() }
        if !handled, let candidate = monitor.candidate, preferences.disclosed, preferences.notices {
            suggestion = freeze(candidate)
            handled = true
            updateSchedule()
        }
    }

    @objc private func reportQuality() {
        guard !presented, let window = feedbackButton?.window, window.attachedSheet == nil else { return }
        switch submission {
        case .queued:
            submission = nil
        case .retry(let report):
            showPerformanceRetry(report, in: window)
        case .received(let code):
            showReceipt(code, in: window)
        case .sending:
            return
        case nil:
            guard let draft = manualDraft ?? suggestion else { return }
            showPerformance(draft, automatic: false, in: window)
        }
    }

    private func showPerformance(_ draft: SPPerformanceDraft, automatic: Bool, in window: NSWindow) {
        suggestion = nil
        handled = true
        let state = context?()
        let sheet = SPPerformanceSheet(report: SPPerformanceReport(draft, version: version, automatic: automatic),
                                      busy: state?.busy == true || state?.sample != nil, chinese: EnhancementText.chinese)
        present(sheet.alert, in: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            self.submission = .queued(sheet.selectedReport)
            self.startQueuedReportIfIdle()
        }
    }

    private func startQueuedReportIfIdle() {
        guard case .queued(let report) = submission, let state = context?(),
              !state.busy, state.sample == nil else { return }
        submission = .sending(report)
        Task { [weak self] in
            let data = await Task.detached(priority: .utility) { try? JSONEncoder().encode(report) }.value
            guard let self, case .sending(let current) = self.submission, current.id == report.id else { return }
            guard let data, data.count <= 2048 else { self.submission = .retry(report); return }
            guard let state = self.context?(), !state.busy, state.sample == nil else {
                self.submission = .queued(report)
                return
            }
            self.network().sendPerformance(data) { [weak self] ok in
                guard let self, case .sending(let current) = self.submission, current.id == report.id else { return }
                self.submission = ok ? .received(report.code) : .retry(report)
            }
        }
    }

    private func showPerformanceRetry(_ report: SPPerformanceReport, in window: NSWindow) {
        let alert = NSAlert()
        alert.messageText = EnhancementText.t("Couldn’t send your summary", "摘要未能发送")
        alert.informativeText = EnhancementText.t("Retry with the same report number when playback stops.",
                                                  "可以在停止播放后用同一编号重试，不会重复计数。")
        alert.addButton(withTitle: L("clearHistory.confirm.cancel"))
        alert.addButton(withTitle: L("privacy.error.retry"))
        present(alert, in: window) { [weak self] response in
            guard let self else { return }
            self.submission = response == .alertSecondButtonReturn ? .queued(report) : nil
            self.startQueuedReportIfIdle()
        }
    }

    private func showReceipt(_ code: String, in window: NSWindow) {
        let alert = NSAlert()
        alert.messageText = EnhancementText.t("Thanks for the feedback", "已收到反馈，谢谢！")
        alert.informativeText = EnhancementText.t("Report number: ", "反馈编号　") + code + "\n" +
            EnhancementText.t("Share it with support within 14 days if you need help.",
                              "如需进一步排查，可在 14 天内把编号发给我们。")
        alert.addButton(withTitle: L("privacy.summary.ok"))
        alert.addButton(withTitle: EnhancementText.t("Copy Number", "复制编号"))
        present(alert, in: window) { [weak self] response in
            if response == .alertSecondButtonReturn {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(code, forType: .string)
            }
            self?.submission = nil
        }
    }


    init(version: String, preferences: ActivityPreferences, sender: ActivitySender? = nil) {
        self.version = version
        self.preferences = preferences
        self.sender = sender
    }

    func start(context: @escaping () -> Context) {
        self.context = context
        updateSchedule()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        context = nil
        submission = nil
        suggestion = nil
        manualDraft = nil
        monitor.reset()
        sender?.stopSharing()
    }

    func note(_ issue: ProductIssue) {
        preferences.note(issue)
        updateSchedule()
    }

    private func updateSchedule() {
        let needed = !preferences.disclosed || preferences.enabled || preferences.hasPendingIssue || failedReport != nil
            || suggestion != nil || submission != nil
        guard context != nil, needed else {
            timer?.invalidate()
            timer = nil
            return
        }
        guard timer == nil else { return }
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        t.tolerance = 0.15
        t.fireDate = Date(timeIntervalSinceNow: 0.75)
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func network() -> ActivitySender {
        if let sender { return sender }
        let service = ActivitySender()
        sender = service
        return service
    }

    private func tick() {
        guard let state = context?() else { return }
        if let pulse = preferences.pulse(state.sample, now: ProcessInfo.processInfo.systemUptime, version: version) {
            network().send(pulse)
        }
        if !state.busy && state.sample == nil { startQueuedReportIfIdle() }
        guard !presented, !state.busy, state.sample == nil, NSApp.isActive,
              NSApp.modalWindow == nil, let window = NSApp.keyWindow, !(window is NSPanel),
              window.isVisible, window.sheetParent == nil, window.attachedSheet == nil else { return }
        if !preferences.disclosed {
            showPrivacy(in: window)
        } else if case .received(let code) = submission {
            showReceipt(code, in: window)
        } else if case .retry(let report) = submission {
            showPerformanceRetry(report, in: window)
        } else if let report = failedReport {
            failedReport = nil
            showRetry(report, in: window)
        } else if let issue = preferences.takeIssueIfIdle(true, at: Date()) {
            suggestion = nil
            askToSend(issue, in: window)
        } else if let draft = suggestion, submission == nil {
            suggestion = nil
            if preferences.reservePrompt(at: Date()) { showPerformance(draft, automatic: true, in: window) }
        }
        updateSchedule()
    }

    func showPrivacy(in window: NSWindow?) {
        guard !presented, window?.attachedSheet == nil, window?.sheetParent == nil else { return }
        let alert = NSAlert()
        alert.messageText = L("privacy.activity.title")
        alert.informativeText = L("privacy.activity.message")
        let usage = NSButton(checkboxWithTitle: L("privacy.activity.toggle"), target: self,
                             action: #selector(sharingChanged(_:)))
        usage.state = preferences.enabled ? .on : .off
        let notices = NSButton(checkboxWithTitle: L("privacy.error.toggle"), target: self,
                               action: #selector(noticesChanged(_:)))
        notices.state = preferences.notices ? .on : .off
        let detail = NSTextField(wrappingLabelWithString: L("privacy.error.detail"))
        detail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        detail.textColor = .secondaryLabelColor
        detail.preferredMaxLayoutWidth = 336
        let options = NSStackView(views: [usage, notices, detail])
        options.orientation = .vertical
        options.alignment = .leading
        options.spacing = 5
        options.setCustomSpacing(10, after: usage)
        detail.widthAnchor.constraint(equalToConstant: 336).isActive = true
        options.setFrameSize(options.fittingSize)
        alert.accessoryView = options
        alert.addButton(withTitle: L("privacy.summary.ok"))
        present(alert, in: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            self.preferences.disclosed = true
            self.updateSchedule()
        }
    }

    @objc private func sharingChanged(_ sender: NSButton) {
        preferences.enabled = sender.state == .on
        if !preferences.enabled { self.sender?.stopSharing() }
        updateSchedule()
    }

    @objc private func noticesChanged(_ sender: NSButton) {
        preferences.notices = sender.state == .on
        if !preferences.notices { failedReport = nil; suggestion = nil; monitor.reset() }
        updateSchedule()
    }

    private func askToSend(_ issue: ProductIssue, in window: NSWindow) {
        let report = IssueReport(version: version, source: issue.source, code: issue.category)
        let kind = switch issue.code {
        case .filePlayback: L("privacy.error.filePlay")
        case .fileEnhancement: L("privacy.error.fileEnhance")
        case .capture: L("privacy.error.capture")
        case .liveEnhancement: L("privacy.error.liveEnhance")
        }
        let cause: String? = switch issue.category == issue.code.rawValue ? nil : issue.cause {
        case .unsupported: L("privacy.error.cause.unsupported")
        case .size: L("privacy.error.cause.size")
        case .format: L("privacy.error.cause.format")
        case .resources: L("privacy.error.cause.resources")
        case .settings: L("privacy.error.cause.settings")
        case .engine: L("privacy.error.cause.engine")
        case nil: nil
        }
        let source = switch issue.source {
        case .file: L("privacy.error.file")
        case .window: L("menu.window")
        case .display: L("privacy.error.display")
        }
        let alert = NSAlert()
        alert.messageText = L("privacy.error.title")
        alert.informativeText = L("privacy.error.body") + "\n\n" + kind + (cause.map { "\n" + $0 } ?? "") + "\n" + source + "  ·  OpenDuckFrame " + version
        alert.addButton(withTitle: L("privacy.error.skip"))
        alert.addButton(withTitle: L("privacy.error.send"))
        present(alert, in: window) { [weak self] response in
            if response == .alertSecondButtonReturn { self?.send(report) }
        }
    }

    private func send(_ report: IssueReport) {
        network().sendApproved(report) { [weak self] sent in
            guard !sent, let self, self.preferences.notices else { return }
            self.failedReport = report
            self.updateSchedule()
        }
    }

    private func showRetry(_ report: IssueReport, in window: NSWindow) {
        let alert = NSAlert()
        alert.messageText = L("privacy.error.failed")
        alert.addButton(withTitle: L("clearHistory.confirm.cancel"))
        alert.addButton(withTitle: L("privacy.error.retry"))
        present(alert, in: window) { [weak self] response in
            if response == .alertSecondButtonReturn { self?.send(report) }
        }
    }

    private func present(_ alert: NSAlert, in window: NSWindow?, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        presented = true
        if let window {
            alert.beginSheetModal(for: window) { [weak self] response in
                self?.presented = false
                completion(response)
            }
        } else {
            let response = alert.runModal()
            presented = false
            completion(response)
        }
    }
}
#endif
