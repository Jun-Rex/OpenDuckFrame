import AppKit
import CoreGraphics
@preconcurrency import ScreenCaptureKit

@MainActor
private final class WindowSelectionTable: NSTableView {
    var rowKeyAction: ((Int, UInt16) -> Bool)?

    override func keyDown(with event: NSEvent) {
        if [UInt16(123), 124, 49, 36, 76].contains(event.keyCode),
           rowKeyAction?(selectedRow, event.keyCode) == true { return }
        super.keyDown(with: event)
    }
}

/// A query can combine an application name and words from its window title.
struct WindowSearch {
    let terms: [Substring]

    init(_ query: String) {
        terms = query.split(whereSeparator: \.isWhitespace)
    }

    func matches(app: String, title: String) -> Bool {
        terms.allSatisfy { app.localizedStandardContains($0) || title.localizedStandardContains($0) }
    }
}

/// ScreenCaptureKit can leave the app name blank on the first refresh.
struct WindowAppIdentity {
    let name: String
    let key: String

    init(name: String, bundleID: String, pid: pid_t, localizedName: @autoclosure () -> String?) {
        let reported = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = reported.isEmpty ? (localizedName() ?? "").trimmingCharacters(in: .whitespacesAndNewlines) : reported
        key = bundleID.isEmpty || self.name.isEmpty ? "pid:\(pid)" : bundleID
    }

    func prefix(_ separator: String) -> String { name.isEmpty ? "" : name + separator }
}

/// Inline list: keep the ScreenCaptureKit identity associated with each row.
@MainActor
final class WindowSelectionList: NSView, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private struct Entry {
        let window: SCWindow
        let title: String
        let app: WindowAppIdentity
        let fillsDisplay: Bool

        @MainActor var metadata: String {
            let frame = window.frame
            let size = "\(Int(frame.width.rounded()))×\(Int(frame.height.rounded()))"
            if !window.isOnScreen { return size + EnhancementText.t(" · Off screen", " · 未显示") }
            return fillsDisplay ? size + EnhancementText.t(" · Screen size", " · 屏幕大小") : size
        }
    }
    private struct Group {
        let key: String
        let name: String
        let entries: [Entry]
    }
    private enum Row {
        case group(Group)
        case window(Entry)
    }
    private let select: (SCWindow) -> Void
    private let permission: ScreenCapturePermission
    private var permissionRequestInProgress = false
    private enum State {
        case needsAccess, denied, loading, ready, failed
        var hasAccess: Bool { self != .needsAccess && self != .denied }
    }
    private var state: State
    private var expandedLayout = false
    private var entries: [Entry] = []
    private var rows: [Row] = []
    private var expandedGroups: Set<String> = []
    private var selectedID: CGWindowID?
    private let table = WindowSelectionTable()
    private let search = NSSearchField()
    private let scroll = NSScrollView()
    private lazy var listHeight = scroll.heightAnchor.constraint(equalToConstant: 0)
    private var filtering = false
    private let icon = NSImageView()
    private lazy var iconSize = icon.widthAnchor.constraint(equalToConstant: 44)
    private let heading = NSTextField(labelWithString: "")
    private let hint = NSTextField(wrappingLabelWithString: "")
    private let prompt = NSStackView()
    private let actions = NSStackView()
    private lazy var promptWidth = prompt.widthAnchor.constraint(equalTo: actions.widthAnchor)
    private let refresh = NSButton()
    private let footer = NSTextField(wrappingLabelWithString: "")
    private let permissionSettings = NSButton()
    private let recovery = NSButton()
    private var showingRecovery = false

    init(permission: ScreenCapturePermission? = nil, select: @escaping (SCWindow) -> Void) {
        let permission = permission ?? .shared
        self.permission = permission
        self.state = permission.hasAccess ? .ready : .needsAccess
        self.select = select
        super.init(frame: .zero)
        icon.image = NSApp.applicationIconImage
        icon.unregisterDraggedTypes()
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.setAccessibilityElement(false)
        icon.wantsLayer = true
        icon.layer?.masksToBounds = true
        icon.layer?.cornerCurve = .continuous
        iconSize.isActive = true
        icon.heightAnchor.constraint(equalTo: icon.widthAnchor).isActive = true
        prompt.orientation = .vertical
        prompt.setContentHuggingPriority(.defaultLow, for: .horizontal)
        prompt.spacing = 4
        prompt.addArrangedSubview(heading)
        prompt.addArrangedSubview(hint)
        for field in [hint, footer] {
            field.textColor = .secondaryLabelColor
            field.font = .systemFont(ofSize: 12)
            field.lineBreakMode = .byWordWrapping
            field.maximumNumberOfLines = 0
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            field.setContentCompressionResistancePriority(.required, for: .vertical)
        }
        hint.widthAnchor.constraint(equalTo: prompt.widthAnchor).isActive = true
        refresh.target = self
        refresh.action = #selector(refreshRequested)
        refresh.identifier = NSUserInterfaceItemIdentifier("workbench.window.refresh")
        permissionSettings.target = self
        permissionSettings.action = #selector(openPermissionSettings)
        for button in [permissionSettings, refresh] {
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
            button.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        }
        permissionSettings.bezelStyle = .push
        permissionSettings.bezelColor = .controlAccentColor
        recovery.target = self
        recovery.action = #selector(toggleRecovery)
        recovery.identifier = NSUserInterfaceItemIdentifier("workbench.window.recovery")
        recovery.isBordered = false
        recovery.font = .systemFont(ofSize: 12)
        recovery.imagePosition = .imageLeading
        recovery.imageHugsTitle = true
        recovery.contentTintColor = .secondaryLabelColor
        search.delegate = self
        search.sendsSearchStringImmediately = true
        search.identifier = NSUserInterfaceItemIdentifier("workbench.window.search")
        search.setContentHuggingPriority(.defaultLow, for: .horizontal)
        search.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        listHeight.priority = .init(480)
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("window"))
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.intercellSpacing = NSSize(width: 0, height: 1)
        table.dataSource = self
        table.delegate = self
        table.rowKeyAction = { [weak self] row, key in self?.handleRowKey(row: row, key: key) ?? false }
        table.target = self
        table.action = #selector(clickedWindow)
        table.focusRingType = .default
        scroll.documentView = table
        let buttons = NSStackView(views: [permissionSettings, refresh])
        buttons.distribution = .fill
        buttons.alignment = .centerY
        buttons.spacing = 10
        actions.distribution = .fill
        for view in [icon, prompt, search, buttons] { actions.addArrangedSubview(view) }
        let content = NSStackView(views: [actions, scroll, recovery, footer])
        content.orientation = .vertical
        content.alignment = .centerX
        content.spacing = 8
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            listHeight,
            content.topAnchor.constraint(equalTo: topAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor),
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
            actions.widthAnchor.constraint(equalTo: content.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: content.widthAnchor),
            footer.widthAnchor.constraint(equalTo: content.widthAnchor),
        ])
        localizeSearch()
        NotificationCenter.default.addObserver(self, selector: #selector(applicationDidBecomeActive),
            name: NSApplication.didBecomeActiveNotification, object: nil)
    }
    required init?(coder: NSCoder) { nil }

    var hasWindowAccess: Bool { state.hasAccess }
    var accessDidChange: (() -> Void)?

    func localizeSearch() {
        let title = EnhancementText.t("Search apps or windows", "搜索应用或窗口")
        search.placeholderString = title
        search.setAccessibilityLabel(title)
        search.toolTip = title + " (⌘F)"
        table.setAccessibilityLabel(EnhancementText.t("Windows", "窗口列表"))
        heading.stringValue = EnhancementText.t("Choose a browser or app window", "选择网页或应用窗口")
        permissionSettings.title = EnhancementText.t("Open System Settings", "打开系统设置")
        recovery.title = EnhancementText.t("Already allowed access?", "已开启权限，仍无法访问？")
        show(state)
    }

    func focusSearch() -> Bool {
        guard !isHiddenOrHasHiddenAncestor, !search.isHidden, let window,
              window.makeFirstResponder(search) else { return false }
        search.selectText(nil)
        return true
    }

    func setExpandedLayout(_ expanded: Bool) {
        guard expanded != expandedLayout else { return }
        expandedLayout = expanded
        updateLayout()
        table.reloadData()
    }

    private func updateLayout() {
        let centered = state == .denied || (state == .needsAccess && expandedLayout)
        let compact = state == .needsAccess && !expandedLayout
        actions.orientation = centered ? .vertical : .horizontal
        actions.alignment = centered ? .centerX : .centerY
        actions.spacing = centered ? 12 : 10
        let inset: CGFloat = compact ? 18 : (expandedLayout && !state.hasAccess ? 16 : 0)
        actions.edgeInsets = NSEdgeInsets(top: inset, left: 0, bottom: state == .denied ? 0 : inset, right: 0)
        promptWidth.isActive = centered
        prompt.alignment = centered ? .centerX : .leading
        heading.isHidden = state == .denied && !expandedLayout
        heading.font = .systemFont(ofSize: centered ? 17 : 15, weight: .semibold)
        hint.alignment = centered ? .center : .natural
        hint.font = .systemFont(ofSize: centered ? 13 : 12)
        icon.isHidden = state.hasAccess || (state == .denied && !expandedLayout)
        iconSize.constant = expandedLayout ? 68 : 44
        icon.layer?.cornerRadius = expandedLayout ? 15 : 10
        table.rowHeight = expandedLayout ? 40 : 32
        updateListHeight()
    }

    private func updateListHeight() {
        scroll.isHidden = rows.isEmpty
        listHeight.constant = CGFloat(min(rows.count, expandedLayout ? 6 : 4)) * (table.rowHeight + table.intercellSpacing.height)
    }

    func controlTextDidChange(_ notification: Notification) {
        guard state == .ready else { return }
        rebuildRows()
        table.scroll(.zero)
    }

    // NSWindow dispatches default button shortcuts before search-field or table keyDown.
    func handleReturn(_ event: NSEvent) -> Bool {
        guard !isHiddenOrHasHiddenAncestor, let window,
              event.keyCode == 36 || event.keyCode == 76,
              event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else { return false }
        if let editor = search.currentEditor() as? NSTextView, window.firstResponder === editor {
            // Allow the input method to commit marked text before selecting a result.
            if editor.hasMarkedText() { editor.keyDown(with: event) }
            else { confirmSearch() }
            return true
        }
        guard window.firstResponder === table else { return false }
        _ = handleRowKey(row: table.selectedRow, key: event.keyCode)
        return true
    }

    private func confirmSearch() {
        if filtering, rows.count == 1 { activateRow(0) }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        if selector == #selector(NSResponder.insertNewline(_:)) {
            confirmSearch()
            return true
        }
        if selector == #selector(NSResponder.moveDown(_:)), !rows.isEmpty {
            window?.makeFirstResponder(table)
            table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            return true
        }
        return false
    }

    private func show(_ next: State) {
        let accessChanged = state.hasAccess != next.hasAccess
        state = next
        let requesting = state == .needsAccess
        let denied = state == .denied
        if !denied { showingRecovery = false }
        prompt.isHidden = state.hasAccess
        permissionSettings.isHidden = !denied
        recovery.isHidden = !denied
        search.isHidden = !state.hasAccess
        refresh.bezelStyle = requesting ? .push : .rounded
        refresh.bezelColor = requesting ? .controlAccentColor : nil
        refresh.controlSize = requesting ? .large : .regular
        refresh.isEnabled = state != .loading
        table.isEnabled = state == .ready
        footer.isHidden = !state.hasAccess && !showingRecovery
        footer.toolTip = nil
        if !state.hasAccess || state == .failed {
            entries = []
            rows = []
            selectedID = nil
            table.reloadData()
            search.stringValue = ""
        }
        switch state {
        case .needsAccess:
            hint.stringValue = EnhancementText.t("Allow Screen Recording to see your windows.", "允许屏幕录制后，即可查看窗口列表。")
            refresh.title = EnhancementText.t("Allow Access…", "允许访问…")
        case .denied:
            hint.stringValue = EnhancementText.t("Allow Screen Recording for OpenDuckFrame in System Settings.", "请在系统设置中允许 OpenDuckFrame 录制屏幕。")
            refresh.title = EnhancementText.t("Check Again", "重新检查")
            recovery.image = NSImage(systemSymbolName: showingRecovery ? "chevron.down" : "chevron.right", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
            recovery.setAccessibilityExpanded(showingRecovery)
            // Keep recovery inline while the system prompt is still visible.
            footer.stringValue = String(format: EnhancementText.t(
                "If the switch is on, remove the old OpenDuckFrame entry, use + to add the current app (%@), then reopen it if prompted.",
                "开关已打开但仍不可用时，请移除旧的 OpenDuckFrame，点击“＋”添加当前应用（%@），并按系统提示重新打开。"),
                Bundle.main.bundleURL.path)
            footer.toolTip = footer.stringValue
        case .loading, .ready, .failed:
            refresh.title = ""
            if state == .loading {
                footer.stringValue = EnhancementText.t("Loading windows…", "正在获取窗口…")
            } else if state == .failed {
                footer.stringValue = EnhancementText.t("Unable to list windows. Check Screen Recording permission.", "无法获取窗口，请检查屏幕录制权限。")
            } else { rebuildRows() }
        }
        refresh.image = state.hasAccess ? NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil) : nil
        refresh.imagePosition = state.hasAccess ? .imageOnly : .noImage
        refresh.toolTip = state.hasAccess ? EnhancementText.t("Refresh List", "刷新列表") : nil
        refresh.setAccessibilityLabel(refresh.toolTip ?? refresh.title)
        updateLayout()
        if accessChanged { accessDidChange?() }
    }

    @objc private func toggleRecovery() {
        showingRecovery.toggle()
        show(.denied)
    }

    @objc private func refreshRequested() {
        refreshFromUser()
    }

    func refreshFromUser() {
        guard state != .loading, !permissionRequestInProgress, window?.attachedSheet == nil else { return }
        if !permission.hasAccess {
            // CGRequestScreenCaptureAccess can run a nested event loop.
            permissionRequestInProgress = true
            let allowed = permission.ensureAccess()
            permissionRequestInProgress = false
            guard allowed else { show(.denied); return }
        }
        reloadWindows()
    }

    @objc private func applicationDidBecomeActive() {
        guard permission.hasAccess != state.hasAccess else { return }
        reloadWindows()
    }

    @objc private func openPermissionSettings() {
        ScreenCapturePermission.openSystemSettings()
    }

    @objc func reloadWindows() {
        guard state != .loading else { return }
        guard permission.hasAccess else {
            show(state == .denied ? .denied : .needsAccess)
            return
        }
        show(.loading)
        Task { @MainActor [weak self] in
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
                guard let self else { return }
                guard self.permission.hasAccess else { self.show(.needsAccess); return }
                let bounds = content.displays.map { CGDisplayBounds($0.displayID) }
                let ownPID = ProcessInfo.processInfo.processIdentifier
                self.entries = content.windows.compactMap { window in
                    guard let app = window.owningApplication, app.processID != ownPID,
                          app.bundleIdentifier != Bundle.main.bundleIdentifier,
                          window.windowLayer == 0, window.frame.width >= 100, window.frame.height >= 80,
                          let title = window.title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                    let frame = window.frame
                    // Screen-sized geometry is an estimate; ScreenCaptureKit does not expose Space type.
                    let full = bounds.contains { abs(frame.width - $0.width) <= 2 && abs(frame.height - $0.height) <= 2 && abs(frame.minX - $0.minX) <= 2 && abs(frame.minY - $0.minY) <= 2 }
                    let identity = WindowAppIdentity(name: app.applicationName, bundleID: app.bundleIdentifier,
                        pid: app.processID, localizedName: NSRunningApplication(processIdentifier: app.processID)?.localizedName)
                    return Entry(window: window, title: title, app: identity, fillsDisplay: full)
                }.sorted { left, right in
                    if left.fillsDisplay != right.fillsDisplay { return left.fillsDisplay }
                    return left.title.localizedStandardCompare(right.title) == .orderedAscending
                }
                self.show(.ready)
            } catch {
                guard let self else { return }
                self.show(self.permission.hasAccess ? .failed : .needsAccess)
                self.footer.toolTip = error.localizedDescription
            }
        }
    }

    private func rebuildRows(focusGroup: String? = nil) {
        let query = WindowSearch(search.stringValue)
        filtering = !query.terms.isEmpty
        let results = filtering ? entries.filter { query.matches(app: $0.app.name, title: $0.title) } : entries
        if entries.isEmpty {
            footer.stringValue = EnhancementText.t("No windows found. Open a window and refresh.", "没有可选窗口，打开目标窗口后刷新。")
        } else if results.isEmpty {
            footer.stringValue = EnhancementText.t("No matches. Try a different app or title.", "没有匹配的窗口，试试其他应用名或标题。")
        } else if filtering {
            footer.stringValue = results.count == 1
                ? EnhancementText.t("Press Return to select this window", "按回车选择此窗口")
                : String(format: EnhancementText.t("%d matching windows", "匹配到 %d 个窗口"), results.count)
        } else {
            footer.stringValue = results.count == 1 ? EnhancementText.t("1 window", "共 1 个窗口")
                : String(format: EnhancementText.t("%d windows", "共 %d 个窗口"), results.count)
        }
        footer.toolTip = nil
        // Search shows direct hits without mutating the user's expanded groups.
        if filtering {
            rows = results.map(Row.window)
        } else {
            let groups = Dictionary(grouping: results, by: \.app.key).map { key, entries in
                Group(key: key, name: entries[0].app.name, entries: entries)
            }.sorted { left, right in
                let leftFull = left.entries.contains { $0.fillsDisplay }
                let rightFull = right.entries.contains { $0.fillsDisplay }
                if leftFull != rightFull { return leftFull }
                let lhs = left.name.isEmpty ? left.entries[0].title : left.name
                let rhs = right.name.isEmpty ? right.entries[0].title : right.name
                return lhs.localizedStandardCompare(rhs) == .orderedAscending
            }
            rows = groups.flatMap { group -> [Row] in
                if group.name.isEmpty { return group.entries.map(Row.window) }
                return [.group(group)] + (expandedGroups.contains(group.key) ? group.entries.map { .window($0) } : [])
            }
        }
        updateListHeight()
        table.reloadData()
        if let key = focusGroup, let row = rows.firstIndex(where: {
            if case let .group(group) = $0 { return group.key == key }
            return false
        }) {
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            table.scrollRowToVisible(row)
        } else if let id = selectedID, let row = rows.firstIndex(where: {
            if case let .window(entry) = $0 { return entry.window.windowID == id }
            return false
        }) {
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        } else {
            table.deselectAll(nil)
        }
    }

    @objc private func toggleGroup(_ sender: NSButton) {
        activateRow(sender.tag)
    }

    private func setGroup(_ group: Group, expanded: Bool) {
        if expanded { expandedGroups.insert(group.key) }
        else { expandedGroups.remove(group.key) }
        rebuildRows(focusGroup: group.key)
    }

    private func handleRowKey(row: Int, key: UInt16) -> Bool {
        guard state == .ready, rows.indices.contains(row) else { return false }
        switch key {
        case 123, 124:
            guard case let .group(group) = rows[row] else { return false }
            setGroup(group, expanded: key == 124)
        case 36, 76, 49: activateRow(row)
        default: return false
        }
        return true
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch rows[row] {
        case let .group(group):
            let expanded = expandedGroups.contains(group.key)
            let button = NSButton(title: group.name, target: self, action: #selector(toggleGroup(_:)))
            button.isBordered = false
            button.alignment = .left
            button.lineBreakMode = .byTruncatingTail
            button.setContentHuggingPriority(.defaultLow, for: .horizontal)
            button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
            button.font = font
            if let pid = group.entries.first?.window.owningApplication?.processID,
               let icon = NSRunningApplication(processIdentifier: pid)?.icon {
                let attachment = NSTextAttachment()
                attachment.image = icon
                attachment.bounds = NSRect(x: 0, y: -5, width: 20, height: 20)
                let title = NSMutableAttributedString(attachment: attachment)
                title.append(NSAttributedString(string: "  " + group.name, attributes: [.font: font]))
                button.attributedTitle = title
            }
            button.image = NSImage(systemSymbolName: expanded ? "chevron.down" : "chevron.right", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
            button.imagePosition = .imageLeading
            button.tag = row
            button.toolTip = group.name
            button.setAccessibilityExpanded(expanded)
            button.setAccessibilityLabel("\(group.name) (\(group.entries.count))")
            let count = NSTextField(labelWithString: "\(group.entries.count)")
            count.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            count.textColor = .secondaryLabelColor
            count.setAccessibilityElement(false)
            let line = NSStackView(views: [button, count])
            line.alignment = .centerY
            line.distribution = .fill
            line.edgeInsets = NSEdgeInsets(top: 0, left: 3, bottom: 0, right: 8)
            return line
        case let .window(entry):
            let app = filtering ? entry.app.prefix("  ·  ") : ""
            let label = NSTextField(labelWithString: expandedLayout ? entry.title : app + entry.title)
            label.font = .systemFont(ofSize: 13)
            label.lineBreakMode = .byTruncatingTail
            label.setContentHuggingPriority(.defaultLow, for: .horizontal)
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let metadata = NSTextField(labelWithString: expandedLayout ? app + entry.metadata : entry.metadata)
            metadata.font = .monospacedDigitSystemFont(ofSize: expandedLayout ? 11 : 12, weight: .regular)
            metadata.textColor = .secondaryLabelColor
            metadata.lineBreakMode = expandedLayout ? .byTruncatingMiddle : .byTruncatingTail
            metadata.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
            let line = NSStackView(views: [label, metadata])
            line.orientation = expandedLayout ? .vertical : .horizontal
            line.alignment = expandedLayout ? .leading : .centerY
            line.spacing = expandedLayout ? 1 : 8
            if !expandedLayout {
                metadata.widthAnchor.constraint(lessThanOrEqualTo: line.widthAnchor, multiplier: 0.45).isActive = true
            }
            let padding: CGFloat = expandedLayout ? 5 : 0
            line.edgeInsets = NSEdgeInsets(top: padding, left: filtering || entry.app.name.isEmpty ? 4 : 22, bottom: padding, right: 4)
            line.toolTip = entry.app.prefix(" — ") + entry.title + "  " + entry.metadata
            return line
        }
    }

    @objc private func clickedWindow() {
        activateRow(table.clickedRow)
    }

    private func activateRow(_ row: Int) {
        guard state == .ready, rows.indices.contains(row) else { return }
        switch rows[row] {
        case .group(let group):
            setGroup(group, expanded: !expandedGroups.contains(group.key))
        case .window(let entry):
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            window?.makeFirstResponder(table)
            selectedID = entry.window.windowID
            select(entry.window)
        }
    }
}
