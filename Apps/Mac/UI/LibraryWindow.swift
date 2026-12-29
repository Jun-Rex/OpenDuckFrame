#if !SP_APP_STORE
import AppKit

/// Settings and status only. The library worker owns the queue even after the window closes.
@MainActor final class LibraryWindow: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private static var current: LibraryWindow?

    private final class QueueWindow: NSWindow {
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if (delegate as? LibraryWindow)?.handleShortcut(event) == true { return true }
            return super.performKeyEquivalent(with: event)
        }
    }

    static func show(play: ((URL) -> Void)? = nil) {
        if current == nil { current = LibraryWindow(play: play) }
        current?.window.makeKeyAndOrderFront(nil)
    }

    private let window = QueueWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 600),
                                     styleMask: [.titled, .resizable, .closable, .miniaturizable],
                                     backing: .buffered, defer: false)
    private let inbox = NSTextField(labelWithString: "")
    private let root = NSTextField(labelWithString: "")
    private let openInbox = NSButton(title: "", target: nil, action: nil)
    private let selectInbox = NSButton(title: L("library.choose"), target: nil, action: nil)
    private let selectRoot = NSButton(title: L("library.choose"), target: nil, action: nil)
    private let mode = NSPopUpButton()
    private let modes = ["auto", "frames", "original"]
    private let enabled = NSButton(checkboxWithTitle: L("library.enabled"), target: nil, action: nil)
    private let save = NSButton(title: L("library.save"), target: nil, action: nil)
    private let busy = NSProgressIndicator()
    private let table = NSTableView()
    private let search = NSSearchField()
    private let filter = NSPopUpButton()
    private let empty = NSTextField(wrappingLabelWithString: "")
    private let emptyAction = NSButton(title: L("library.openInbox"), target: nil, action: nil)
    private let scanStatus = NSTextField(labelWithString: "")
    private let scan = NSButton(title: L("library.scanNow"), target: nil, action: nil)
    private let retry = NSButton(title: L("library.retryNow"), target: nil, action: nil)
    private let reveal = NSButton(title: L("library.reveal"), target: nil, action: nil)
    private let playButton = NSButton(title: L("library.play"), target: nil, action: nil)
    private let play: ((URL) -> Void)?
    private var snapshot: LibrarySnapshot?
    private var searchKeys: [Data] = []
    private var rows: [LibraryRow] = []
    private var scanning = false
    private var opening = false
    private var timer: Timer?
    private var reading = false
    private var saved: LibraryConfiguration?

    private init(play: ((URL) -> Void)?) {
        self.play = play
        super.init()
        window.title = L("library.title")
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentMinSize = NSSize(width: 540, height: 460)
        window.center()
        build()
        changed()
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        Self.current = nil
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { enabled.isEnabled }

    private func build() {
        guard let content = window.contentView else { return }
        for (field, button, key) in [(inbox, selectInbox, "library.inbox"), (root, selectRoot, "library.root")] {
            field.lineBreakMode = .byTruncatingMiddle
            field.placeholderString = "—"
            field.isSelectable = true
            field.textColor = .secondaryLabelColor
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            field.setContentHuggingPriority(.defaultLow, for: .horizontal)
            field.setAccessibilityLabel(L(key))
            button.target = self
            button.action = #selector(choose(_:))
            button.setAccessibilityLabel(L(key) + " " + button.title)
        }
        let openLabel = L("library.openInbox")
        openInbox.image = NSImage(systemSymbolName: "folder", accessibilityDescription: openLabel)
        openInbox.imagePosition = .imageOnly
        openInbox.setAccessibilityLabel(openLabel)
        openInbox.toolTip = openLabel
        openInbox.target = self
        openInbox.action = #selector(openSavedInbox)
        let inboxPath = NSStackView(views: [inbox, openInbox])
        inboxPath.distribution = .fill
        mode.addItems(withTitles: [L("library.auto"), L("library.frames"), L("library.original")])
        mode.setAccessibilityLabel(L("library.mode"))
        mode.setContentHuggingPriority(.defaultLow, for: .horizontal)
        for control in [mode, enabled] {
            control.target = self
            control.action = #selector(changed)
        }
        let labels = [L("library.inbox"), L("library.root"), L("library.mode")].map(NSTextField.init(labelWithString:))
        let grid = NSGridView(views: [[labels[0], inboxPath, selectInbox],
                                      [labels[1], root, selectRoot],
                                      [labels[2], mode, NSGridCell.emptyContentView]])
        grid.row(at: 2).mergeCells(in: NSRange(location: 1, length: 2))
        grid.column(at: 0).xPlacement = .leading
        grid.column(at: 0).width = labels.map { $0.fittingSize.width }.max() ?? 0
        grid.column(at: 1).xPlacement = .fill
        grid.column(at: 2).xPlacement = .trailing
        grid.column(at: 2).width = selectInbox.fittingSize.width
        grid.yPlacement = .center
        grid.rowSpacing = 10
        grid.columnSpacing = 12

        let hint = NSTextField(wrappingLabelWithString: L("library.hint"))
        hint.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        hint.textColor = .secondaryLabelColor
        save.target = self
        save.action = #selector(apply)
        save.keyEquivalent = "\r"
        busy.style = .spinning
        busy.controlSize = .small
        busy.isDisplayedWhenStopped = false
        let actions = NSStackView(views: [enabled, NSView(), busy, save])

        let title = NSTextField(labelWithString: L("library.queue"))
        title.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        scanStatus.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        scanStatus.textColor = .secondaryLabelColor
        scanStatus.lineBreakMode = .byTruncatingTail
        scanStatus.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for (button, key, shortcut, action) in [
            (scan, "r", "⌘R", #selector(scanNow)),
            (retry, "R", "⇧⌘R", #selector(retrySelected)),
            (reveal, "F", "⇧⌘F", #selector(revealSelected))
        ] {
            button.target = self
            button.action = action
            button.keyEquivalent = key
            button.keyEquivalentModifierMask = button === scan ? [.command] : [.command, .shift]
            button.toolTip = button.title + " (" + shortcut + ")"
        }
        let header = NSStackView(views: [title, NSView(), scanStatus, scan])
        search.placeholderString = L("library.search")
        search.setAccessibilityLabel(L("library.search"))
        search.toolTip = L("library.search") + " (⌘F)"
        search.delegate = self
        search.setContentHuggingPriority(.defaultLow, for: .horizontal)
        search.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        filter.identifier = NSUserInterfaceItemIdentifier("library.filter")
        filter.setAccessibilityLabel(L("library.filter"))
        filter.addItems(withTitles: filters)
        filter.target = self
        filter.action = #selector(filterChanged)
        let tools = NSStackView(views: [search, filter])
        playButton.target = self
        playButton.action = #selector(playSelected)
        playButton.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil)
        playButton.imagePosition = .imageLeading
        playButton.isHidden = play == nil
        let rowActions = NSStackView(views: [retry, NSView(), reveal, playButton])
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        table.headerView = nil
        table.rowHeight = 48
        table.style = .fullWidth
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("item")))
        table.delegate = self
        table.dataSource = self
        table.target = self
        table.doubleAction = #selector(openClickedRow)
        table.setAccessibilityLabel(title.stringValue)
        scroll.documentView = table
        empty.alignment = .center
        empty.textColor = .secondaryLabelColor
        emptyAction.target = self
        emptyAction.action = #selector(openSavedInbox)
        emptyAction.isHidden = true
        let placeholder = NSStackView(views: [empty, emptyAction])
        placeholder.orientation = .vertical
        placeholder.alignment = .centerX
        placeholder.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [grid, hint, actions, header, tools, scroll, rowActions])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.setCustomSpacing(20, after: actions)
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        content.addSubview(placeholder)
        for view in stack.arrangedSubviews {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 22),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            placeholder.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            placeholder.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            empty.widthAnchor.constraint(equalTo: scroll.widthAnchor, constant: -32)
        ])
    }

    private func setPath(_ path: String, on field: NSTextField) {
        field.stringValue = path
        field.toolTip = path
    }

    @objc private func choose(_ sender: NSButton) {
        let field = sender === selectInbox ? inbox : root
        let panel = NSOpenPanel()
        panel.title = L(sender === selectInbox ? "library.inbox" : "library.root")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.beginSheetModal(for: window) { [weak self] result in
            guard let self, result == .OK, let folder = panel.url else { return }
            self.setPath(folder.path, on: field)
            self.changed()
        }
    }

    private var selection: LibraryConfiguration {
        LibraryConfiguration(inbox: inbox.stringValue, root: root.stringValue,
                             mode: modes[mode.indexOfSelectedItem], enabled: enabled.state == .on)
    }

    @objc private func changed() {
        mode.toolTip = selection.mode == "original" ? nil : "≤ 30.5 fps → 2×"
        window.isDocumentEdited = saved != selection && !inbox.stringValue.isEmpty && !root.stringValue.isEmpty
        updateActions()
    }

    @objc private func apply() {
        let config = selection
        let controls: [NSControl] = [save, enabled, mode, selectInbox, selectRoot]
        for control in controls { control.isEnabled = false }
        updateActions()
        busy.startAnimation(nil)
        Task {
            do {
                try await Task.detached { try LibraryService.save(config) }.value
                saved = config
                display(nil)
            } catch {
                report(error)
            }
            busy.stopAnimation(nil)
            for control in controls { control.isEnabled = true }
            changed()
            refresh()
        }
    }

    private func report(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = window.title
        alert.informativeText = error.localizedDescription
        alert.beginSheetModal(for: window)
    }

    // Fold each path once on the queue reader. Searching UTF-8 avoids a
    // locale-aware comparison for every filename and destination on every key.
    nonisolated private static func searchKey(_ text: String) -> Data {
        let normalized = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                                      locale: .current).precomposedStringWithCanonicalMapping
        return Data(normalized.utf8)
    }

    private func refresh() {
        guard !reading else { return }
        reading = true
        let config = saved
        Task {
            defer {
                reading = false
                if config != saved { refresh() }
            }
            do {
                let prior = snapshot?.rows ?? [], keys = searchKeys
                let (latest, index) = try await Task.detached {
                    let latest = try LibraryService.snapshot()
                    // Progress and heartbeat updates usually leave the searchable paths unchanged.
                    if prior.elementsEqual(latest.rows, by: {
                        ($0.relativeSource ?? $0.name) == ($1.relativeSource ?? $1.name) && $0.destination == $1.destination
                    }) {
                        return (latest, keys)
                    }
                    return (latest, latest.rows.map { row in
                        // The separator cannot occur in a path. Avoid matching across two paths.
                        Self.searchKey((row.relativeSource ?? row.name) + "\0" + (row.destination ?? ""))
                    })
                }.value
                guard config == saved else { return }
                if saved != latest.config {
                    let editing = window.isDocumentEdited
                    saved = latest.config
                    if !editing {
                        setPath(saved?.inbox ?? "", on: inbox)
                        setPath(saved?.root ?? "", on: root)
                        mode.selectItem(at: modes.firstIndex(of: saved?.mode ?? "") ?? 0)
                        enabled.state = saved?.enabled == true ? .on : .off
                    }
                    changed()
                }
                display(latest, keys: index)
            } catch {
                display(nil)
                empty.stringValue = error.localizedDescription
            }
        }
    }

    private func display(_ latest: LibrarySnapshot?, keys: [Data] = []) {
        let previous = snapshot?.rows
        snapshot = latest
        searchKeys = keys
        if previous != latest?.rows {
            updateRows(refreshing: true)
        } else {
            updateActions()
        }
    }

    private let filters = [L("library.all"), L("library.active"), L("library.review"), L("library.done")]

    func controlTextDidChange(_ notification: Notification) { filterChanged() }

    @objc private func filterChanged() { updateRows(refreshing: false) }

    private func updateRows(refreshing: Bool) {
        let selectedID = selected?.id
        let previous = rows
        let query = Self.searchKey(search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
        var counts = [Int](repeating: 0, count: filters.count)
        let group = filter.indexOfSelectedItem
        rows = zip(snapshot?.rows ?? [], searchKeys).compactMap { row, key in
            if !query.isEmpty && key.range(of: query) == nil { return nil }
            let kind: Int
            switch row.phase {
            case "waiting", "running": kind = 1
            case "done": kind = 3
            default: kind = 2
            }
            counts[0] += 1
            counts[kind] += 1
            return group == 0 || group == kind ? row : nil
        }
        for index in filters.indices {
            filter.item(at: index)?.title = "\(filters[index]) (\(counts[index]))"
        }
        empty.stringValue = query.isEmpty && group == 0 ? L("library.empty") : L("library.noMatches")
        empty.isHidden = !rows.isEmpty
        defer { updateActions() }
        guard previous != rows else { return }
        if previous.map(\.id) == rows.map(\.id) {
            let changed = IndexSet(rows.indices.filter { rows[$0] != previous[$0] })
            table.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(integer: 0))
            return
        }
        // A new download can push every row down while someone is browsing
        // history. Keep the same movie at the same offset after a refresh.
        let visible = table.visibleRect
        let range = table.rows(in: visible)
        let first = range.location
        let followSelection = !refreshing || NSLocationInRange(table.selectedRow, range)
        let offset = previous.indices.contains(first) ? visible.minY - table.rect(ofRow: first).minY : 0
        table.reloadData()
        if refreshing, first > 0, previous.indices.contains(first), let id = previous[first].id,
           let index = rows.firstIndex(where: { $0.id == id }) {
            table.scroll(NSPoint(x: visible.minX, y: table.rect(ofRow: index).minY + offset))
        }
        if let selectedID, let index = rows.firstIndex(where: { $0.id == selectedID }) {
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            if followSelection { table.scrollRowToVisible(index) }
        } else {
            table.deselectAll(nil)
            if !refreshing { table.scroll(.zero) }
        }
    }

    private func focusResults() {
        guard !rows.isEmpty, window.makeFirstResponder(table) else { return }
        let index = max(0, table.selectedRow)
        table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        table.scrollRowToVisible(index)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard control === search, !textView.hasMarkedText(),
              selector == #selector(NSResponder.moveDown(_:)) || selector == #selector(NSResponder.insertNewline(_:))
        else { return false }
        focusResults()
        return true
    }

    // Handle Return before the window's default Save button. Searching
    // selects a result for inspection. Only a second Return opens it.
    private func handleShortcut(_ event: NSEvent) -> Bool {
        guard window.attachedSheet == nil, event.type == .keyDown else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if modifiers == .command, event.charactersIgnoringModifiers == "f", window.makeFirstResponder(search) {
            search.selectText(nil)
            return true
        }
        guard modifiers.isEmpty, event.keyCode == 36 || event.keyCode == 76 else { return false }
        if let editor = search.currentEditor() as? NSTextView, window.firstResponder === editor {
            if editor.hasMarkedText() { editor.keyDown(with: event) }
            else if !event.isARepeat { focusResults() }
            return true
        }
        guard window.firstResponder === table else { return false }
        guard !event.isARepeat else { return true }
        if NSLocationInRange(table.selectedRow, table.rows(in: table.visibleRect)) { openRow() }
        else { focusResults() }
        return true
    }

    private var selected: LibraryRow? {
        rows.indices.contains(table.selectedRow) ? rows[table.selectedRow] : nil
    }

    private func time(_ date: Date) -> String {
        DateFormatter.localizedString(from: date, dateStyle: Calendar.current.isDateInToday(date) ? .none : .short,
                                      timeStyle: .medium)
    }

    func tableViewSelectionDidChange(_ notification: Notification) { updateActions() }

    private func updateActions() {
        if scanning { scanStatus.stringValue = L("library.scanning") }
        else if let snapshot {
            if !snapshot.enabled { scanStatus.stringValue = L("library.disabled") }
            else if snapshot.offline { scanStatus.stringValue = L("library.disconnected") }
            else if let checked = snapshot.checked { scanStatus.stringValue = L("library.checked", time(checked)) }
            else { scanStatus.stringValue = L("library.awaiting") }
        } else { scanStatus.stringValue = "" }
        let ready = enabled.isEnabled && !scanning
        save.isEnabled = ready && window.isDocumentEdited
        let current = ready && saved == selection
        openInbox.isEnabled = current && !opening && !inbox.stringValue.isEmpty
        emptyAction.isHidden = snapshot?.enabled != true || snapshot?.rows.isEmpty != true
        emptyAction.isEnabled = openInbox.isEnabled
        scan.isEnabled = current && snapshot?.enabled == true
        retry.isEnabled = scan.isEnabled && selected?.id != nil && (selected?.phase == "retry" || selected?.phase == "review")
        let completed = selected?.phase == "done"
        let destination = selected?.destination?.hasPrefix("/") == true
        reveal.title = selected == nil || completed ? L("library.reveal") : L("library.showSource")
        reveal.toolTip = reveal.title + " (⇧⌘F)"
        reveal.isEnabled = current && !opening && (completed ? destination : selected?.relativeSource != nil)
        playButton.isEnabled = current && !opening && play != nil && destination
    }

    @objc private func openSavedInbox() {
        guard openInbox.isEnabled, let config = saved else { return }
        opening = true
        updateActions()
        Task {
            defer {
                opening = false
                updateActions()
            }
            do {
                // Check the network path only on request, off the UI thread.
                let directory = try await Task.detached {
                    try LibraryService.checkLocation(.inbox, for: config)
                    return URL(fileURLWithPath: config.inbox, isDirectory: true)
                }.value
                guard Self.current === self, saved == config, selection == config else { return }
                _ = try await NSWorkspace.shared.open(directory, configuration: .init())
            } catch {
                if Self.current === self, selection == config { report(error) }
            }
        }
    }

    @objc private func revealSelected() {
        if reveal.isEnabled { openSelection(playMovie: false) }
    }

    @objc private func playSelected() {
        if playButton.isEnabled { openSelection(playMovie: true) }
    }

    @objc private func openClickedRow() {
        guard table.clickedRow >= 0, table.clickedRow == table.selectedRow else { return }
        openRow()
    }

    private func openRow() {
        if playButton.isEnabled { playSelected() } else { revealSelected() }
    }

    private func openSelection(playMovie: Bool) {
        guard let row = selected, let config = saved else { return }
        let useOutput = playMovie || row.phase == "done"
        let directory = useOutput ? config.root : config.inbox
        guard let path = useOutput ? row.destination : row.relativeSource.map({ config.inbox + "/" + $0 }) else { return }
        opening = true
        updateActions()
        Task {
            defer { opening = false; updateActions() }
            do {
                let file = try await Task.detached {
                    try LibraryService.checkLocation(useOutput ? .root : .inbox, for: config)
                    let url = URL(fileURLWithPath: path, isDirectory: false)
                    let base = URL(fileURLWithPath: directory, isDirectory: true)
                    guard url.resolvingSymlinksInPath().path.hasPrefix(base.resolvingSymlinksInPath().path + "/"),
                          (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                        throw LibraryIssue.missing
                    }
                    return url
                }.value
                guard Self.current === self, selection == config, selected?.id == row.id,
                      selected?.destination == row.destination, selected?.relativeSource == row.relativeSource else { return }
                if playMovie { play?(file) }
                else { NSWorkspace.shared.activateFileViewerSelecting([file]) }
            } catch {
                if Self.current === self, selection == config, selected?.id == row.id { report(error) }
            }
        }
    }

    @objc private func retrySelected() {
        guard retry.isEnabled, let id = selected?.id else { return }
        requestScan(retrying: id)
    }

    @objc private func scanNow() {
        guard scan.isEnabled else { return }
        requestScan(retrying: nil)
    }

    private func requestScan(retrying id: String?) {
        guard let config = saved else { return }
        scanning = true
        updateActions()
        Task {
            do {
                try await Task.detached { try LibraryService.scanNow(retrying: id, for: config) }.value
            } catch {
                if Self.current === self { report(error) }
            }
            scanning = false
            updateActions()
            refresh()
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    private func progress(_ row: LibraryRow) -> String {
        var text = L("library.running")
        guard let fraction = row.fraction, (0...1).contains(fraction) else { return text }
        text += " " + fraction.formatted(.percent.precision(.fractionLength(0)).rounded(rule: .down))
        if let seconds = row.remaining, seconds >= 0 {
            let duration = String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
            text += " · " + L("library.remaining", duration)
        }
        return text
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row index: Int) -> NSView? {
        let row = rows[index]
        let phase: String
        switch row.phase {
        case "waiting": phase = L("library.waiting")
        case "running": phase = progress(row)
        case "done": phase = L("library.done")
        case "retry": phase = row.retryAt.map { L("library.retryAt", time($0)) } ?? L("library.retry")
        default: phase = L("library.review")
        }
        let name = NSTextField(labelWithString: row.relativeSource ?? row.name)
        name.lineBreakMode = .byTruncatingMiddle
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        name.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let status = NSTextField(labelWithString: phase)
        status.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        if row.phase == "done" || row.phase == "waiting" { status.textColor = .secondaryLabelColor }
        let top = NSStackView(views: [name, status])
        top.distribution = .fill
        let detail = NSTextField(labelWithString: row.detail)
        detail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        detail.lineBreakMode = .byTruncatingTail
        detail.textColor = .secondaryLabelColor
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let text = NSStackView(views: [top, detail])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 3
        top.widthAnchor.constraint(equalTo: text.widthAnchor).isActive = true
        detail.widthAnchor.constraint(equalTo: text.widthAnchor).isActive = true
        let icon = indicator(row)
        icon.widthAnchor.constraint(equalToConstant: 18).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 18).isActive = true
        icon.setAccessibilityElement(false)
        let cell = NSStackView(views: [icon, text])
        cell.alignment = .centerY
        cell.distribution = .fill
        cell.spacing = 8
        cell.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 10)
        cell.toolTip = [name.stringValue, phase, row.detail].joined(separator: "\n")
        return cell
    }

    private func indicator(_ row: LibraryRow) -> NSView {
        let (symbol, color): (String, NSColor) = switch row.phase {
        case "waiting": ("clock", .secondaryLabelColor)
        case "running": ("timelapse", .controlAccentColor)
        case "retry": ("arrow.triangle.2.circlepath", .systemOrange)
        case "done": ("checkmark.circle", .systemGreen)
        default: ("exclamationmark.triangle.fill", .systemOrange)
        }
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        icon.contentTintColor = color
        return icon
    }
}
#endif
