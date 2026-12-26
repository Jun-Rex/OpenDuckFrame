#if !SP_APP_STORE
import AppKit

/// Settings and status only. The library worker owns the queue even after the window closes.
@MainActor final class LibraryWindow: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private static var current: LibraryWindow?

    static func show() {
        if current == nil { current = LibraryWindow() }
        current?.window.makeKeyAndOrderFront(nil)
    }

    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 530),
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
    private let empty = NSTextField(wrappingLabelWithString: "")
    private let scanStatus = NSTextField(labelWithString: "")
    private let scan = NSButton(title: L("library.scanNow"), target: nil, action: nil)
    private let retry = NSButton(title: L("library.retryNow"), target: nil, action: nil)
    private let reveal = NSButton(title: L("library.reveal"), target: nil, action: nil)
    private var snapshot: LibrarySnapshot?
    private var rows: [LibraryRow] { snapshot?.rows ?? [] }
    private var scanning = false
    private var opening = false
    private var timer: Timer?
    private var reading = false
    private var saved: LibraryConfiguration?

    private override init() {
        super.init()
        window.title = L("library.title")
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentMinSize = NSSize(width: 540, height: 410)
        window.center()
        build()
        do {
            saved = try LibraryService.configuration()
            if let saved {
                setPath(saved.inbox, on: inbox)
                setPath(saved.root, on: root)
                mode.selectItem(at: modes.firstIndex(of: saved.mode) ?? 0)
                enabled.state = saved.enabled ? .on : .off
            }
        } catch {
            DispatchQueue.main.async { self.report(error) }
        }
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
        let rowActions = NSStackView(views: [NSView(), retry, reveal])
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        table.headerView = nil
        table.rowHeight = 44
        table.style = .fullWidth
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("item")))
        table.delegate = self
        table.dataSource = self
        table.setAccessibilityLabel(title.stringValue)
        scroll.documentView = table
        empty.alignment = .center
        empty.textColor = .secondaryLabelColor
        empty.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [grid, hint, actions, header, scroll, rowActions])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.setCustomSpacing(20, after: actions)
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        content.addSubview(empty)
        for view in [grid, hint, actions, header, scroll, rowActions] {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 22),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            empty.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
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
                let latest = try await Task.detached { try LibraryService.snapshot() }.value
                if config == saved { display(latest) }
            } catch {
                display(nil)
                empty.stringValue = error.localizedDescription
            }
        }
    }

    private func display(_ latest: LibrarySnapshot?) {
        let selectedID = selected?.id
        let previous = rows
        snapshot = latest
        empty.stringValue = L("library.empty")
        empty.isHidden = !rows.isEmpty
        defer { updateActions() }
        guard previous != rows else { return }
        table.reloadData()
        if let selectedID, let index = rows.firstIndex(where: { $0.id == selectedID }) {
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        } else {
            table.deselectAll(nil)
        }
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
        scan.isEnabled = current && snapshot?.enabled == true
        retry.isEnabled = scan.isEnabled && selected?.id != nil && (selected?.phase == "retry" || selected?.phase == "review")
        reveal.isEnabled = current && selected?.phase == "done" && selected?.destination?.hasPrefix("/") == true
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
                    let attributes = try FileManager.default.attributesOfItem(atPath: config.inbox)
                    guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw LibraryIssue.path }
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
        guard reveal.isEnabled, let path = selected?.destination else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path, isDirectory: false)])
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
        scanning = true
        updateActions()
        Task {
            do {
                try await Task.detached { try LibraryService.scanNow(retrying: id) }.value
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
        let name = NSTextField(labelWithString: row.name)
        name.lineBreakMode = .byTruncatingMiddle
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        name.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let status = NSTextField(labelWithString: phase)
        if row.phase == "review" || row.phase == "retry" { status.font = .boldSystemFont(ofSize: NSFont.systemFontSize) }
        let top = NSStackView(views: [name, status])
        top.distribution = .fill
        let detail = NSTextField(labelWithString: row.detail)
        detail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        detail.lineBreakMode = .byTruncatingTail
        detail.textColor = .secondaryLabelColor
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let cell = NSStackView(views: [top, detail])
        cell.orientation = .vertical
        cell.alignment = .leading
        cell.spacing = 2
        cell.edgeInsets = NSEdgeInsets(top: 4, left: 10, bottom: 4, right: 10)
        top.widthAnchor.constraint(equalTo: cell.widthAnchor, constant: -20).isActive = true
        detail.widthAnchor.constraint(equalTo: top.widthAnchor).isActive = true
        cell.toolTip = [row.name, phase, row.detail].joined(separator: "\n")
        return cell
    }
}
#endif
