import AppKit
import AVFoundation

private actor PosterReader {
    static let shared = PosterReader()

    // Serialize fallback decoding, independent of playback and the main actor.
    private func fallback(_ url: URL) async -> SPPlaylistPoster? {
        guard !Task.isCancelled else { return nil }
        let token = SPProbeCancellationToken()
        return await withTaskCancellationHandler {
            SPPlaylistPoster(url: url, token: token)
        } onCancel: {
            token.cancel()
        }
    }

    func read(_ url: URL) async -> (CGImage?, Double)? {
        guard !Task.isCancelled,
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
        let asset = AVURLAsset(url: url)
        let seconds = (try? await asset.load(.duration).seconds) ?? 0
        guard !Task.isCancelled else { return nil }
        if seconds.isFinite, seconds > 0 {
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 192, height: 108)
            let position = CMTime(seconds: min(seconds * 0.12, 60), preferredTimescale: 600)
            if let frame = try? await generator.image(at: position) { return (frame.image, seconds) }
        }
        guard let frame = await fallback(url) else { return nil }
        return (frame.image, frame.duration > 0 ? frame.duration : seconds)
    }
}

/// Workbench sidebar and in-player overlay. Only table rows that AppKit requests
/// load posters. A recycled cell never inherits the previous file's response.
@MainActor private final class PlaylistCell: NSTableCellView {
    private let poster = NSImageView()
    private let name = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let time = NSTextField(labelWithString: "")
    private var load: Task<Void, Never>?

    final class Preview {
        let image: NSImage?
        let duration: String
        init(_ image: CGImage?, _ seconds: Double) {
            self.image = image.map { NSImage(cgImage: $0, size: .zero) }
            duration = seconds > 0 && seconds < Double(Int.max) ? SPTimeText.clock(seconds) : ""
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 9
        poster.wantsLayer = true
        poster.layer?.cornerRadius = 6
        poster.layer?.masksToBounds = true
        poster.imageScaling = .scaleProportionallyUpOrDown
        poster.contentTintColor = .secondaryLabelColor
        name.font = .systemFont(ofSize: 13, weight: .medium)
        name.lineBreakMode = .byTruncatingMiddle
        detail.font = .systemFont(ofSize: 11)
        detail.lineBreakMode = .byTruncatingTail
        time.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        time.alignment = .right
        for v in [poster, name, detail, time] { addSubview(v) }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let width: CGFloat = bounds.width < 300 || bounds.height < 56 ? 64 : 80
        poster.frame = NSRect(x: 9, y: bounds.midY - width * 9 / 32, width: width, height: width * 9 / 16)
        let x = poster.frame.maxX + 10
        let timeWidth = max(32, time.intrinsicContentSize.width)
        time.frame = NSRect(x: bounds.width - 9 - timeWidth, y: bounds.midY - 8, width: timeWidth, height: 16)
        let titleWidth = max(0, time.frame.minX - x - 3)
        name.frame = NSRect(x: x, y: bounds.midY + 1, width: titleWidth, height: 18)
        detail.frame = NSRect(x: x, y: bounds.midY - 19, width: max(0, bounds.width - x - 9), height: 16)
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        if superview == nil { load?.cancel() }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        load?.cancel()
    }

    func display(_ url: URL, current: Bool, failed: Bool, dark: Bool, cache: NSCache<NSURL, Preview>) {
        load?.cancel()
        let title = url.deletingPathExtension().lastPathComponent
        var subtitle = url.pathExtension.uppercased()
        name.stringValue = title
        if let prefix = title.range(of: #"^(第\s*\d+\s*[集话]|[Ss]\d+[Ee]\d+)[\s._-]+"#, options: .regularExpression),
           prefix.upperBound < title.endIndex {
            subtitle = String(title[prefix]).trimmingCharacters(in: CharacterSet(charactersIn: " ._-"))
            name.stringValue = String(title[prefix.upperBound...])
        }
        let status = failed ? EnhancementText.t("Failed", "播放失败") : EnhancementText.t("Current", "当前播放")
        detail.stringValue = current ? subtitle + "  ·  " + status : subtitle
        toolTip = url.lastPathComponent + " · " + EnhancementText.t("Double-click to play", "双击切换播放")
        let accent = failed ? NSColor.systemRed : NSColor.controlAccentColor
        layer?.backgroundColor = current ? accent.withAlphaComponent(dark ? 0.78 : 0.16).cgColor : nil
        name.textColor = current ? (dark ? .white : accent) : .labelColor
        time.textColor = current ? name.textColor : .secondaryLabelColor
        detail.textColor = time.textColor
        poster.image = NSImage(systemSymbolName: "film", accessibilityDescription: nil)
        time.stringValue = ""
        if let preview = cache.object(forKey: url as NSURL) {
            apply(preview)
            return
        }
        load = Task(priority: .utility) { [weak self] in
            guard let (image, seconds) = await PosterReader.shared.read(url),
                  !Task.isCancelled, let self else { return }
            let preview = Preview(image, seconds)
            cache.setObject(preview, forKey: url as NSURL)
            self.apply(preview)
        }
    }

    private func apply(_ preview: Preview) {
        if let image = preview.image { poster.image = image }
        time.stringValue = preview.duration
        needsLayout = true
    }
}

@MainActor private final class PlaylistTable: NSTableView {
    var close: (() -> Void)?
    var remove: (() -> Void)?
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53 where close != nil: close?()
        case 51, 117: remove?()
        case 36, 76: if let doubleAction { sendAction(doubleAction, to: target) }
        default: super.keyDown(with: event)
        }
    }
}

@MainActor final class SPPlaylistView: NSView, NSTableViewDelegate, NSTableViewDataSource {
    var onClose: (() -> Void)?
    var onReplace: (() -> Void)?
    private(set) weak var player: PlayerViewController?
    private let table = PlaylistTable()
    private let scroll = NSScrollView()
    private let cache = NSCache<NSURL, PlaylistCell.Preview>()
    private let heading = NSTextField(labelWithString: "")
    private let count = NSTextField(labelWithString: "")
    private let add = NSButton()
    private let more = NSButton()
    private let minus = NSButton()
    private let collapse = NSButton()
    private let line = NSBox()
    private let footer = NSBox()
    private let hint = NSTextField(labelWithString: "")
    private let overlay: Bool

    init(overlay: Bool) {
        self.overlay = overlay
        super.init(frame: .zero)
        cache.countLimit = 96
        table.remove = { [weak self] in self?.removeRow() }
        if overlay {
            appearance = NSAppearance(named: .darkAqua)
            let glass = NSVisualEffectView(frame: bounds)
            glass.material = .hudWindow
            glass.state = .active
            glass.blendingMode = .withinWindow
            glass.autoresizingMask = [.width, .height]
            addSubview(glass)
            let tint = NSView(frame: bounds)
            tint.autoresizingMask = [.width, .height]
            tint.wantsLayer = true
            tint.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.18).cgColor
            addSubview(tint)
            table.close = { [weak self] in self?.onClose?() }
        }
        heading.font = .systemFont(ofSize: 14, weight: .semibold)
        count.textColor = .secondaryLabelColor
        count.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        hint.textColor = .secondaryLabelColor
        hint.font = .systemFont(ofSize: 11)
        hint.alignment = .right
        line.boxType = .separator
        footer.boxType = .separator
        for v in [heading, count, line, scroll] { addSubview(v) }
        func button(_ b: NSButton, _ icon: String, _ label: String, _ action: Selector) {
            b.image = NSImage(systemSymbolName: icon, accessibilityDescription: label)
            b.imagePosition = .imageOnly
            b.toolTip = label
            b.setAccessibilityLabel(label)
            b.isBordered = false
            b.target = self
            b.action = action
            addSubview(b)
        }
        button(add, "plus", EnhancementText.t("Add videos", "添加视频"), #selector(addFiles))
        button(more, "ellipsis", EnhancementText.t("Playlist options", "播放列表选项"), #selector(options))
        if overlay {
            addSubview(footer)
            addSubview(hint)
            button(minus, "minus", EnhancementText.t("Remove from playlist", "从播放列表移除"), #selector(removeRow))
            button(collapse, "chevron.left", EnhancementText.t("Hide playlist", "收起播放列表"), #selector(hideList))
        }
        table.headerView = nil
        table.backgroundColor = .clear
        table.style = .plain
        table.rowHeight = 60
        minus.isEnabled = false
        table.intercellSpacing = .zero
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.addTableColumn(NSTableColumn(identifier: .init("video")))
        table.delegate = self
        table.dataSource = self
        table.target = self
        table.doubleAction = #selector(playSelection)
        table.registerForDraggedTypes([.fileURL])
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.documentView = table
        updateLabels()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let x: CGFloat = overlay ? 12 : 0
        let w = bounds.width
        let top = bounds.height - (overlay ? 52 : 38)
        let bottom: CGFloat = overlay ? 48 : 0
        heading.frame = NSRect(x: overlay ? 88 : 4, y: top + (overlay ? 16 : 9), width: heading.intrinsicContentSize.width, height: 20)
        count.frame = NSRect(x: heading.frame.maxX + 6, y: heading.frame.minY + 1, width: 56, height: 18)
        line.frame = NSRect(x: x, y: overlay ? top : bounds.height - 1, width: w - 2 * x, height: 1)
        collapse.frame = NSRect(x: w - 44, y: top + 10, width: 32, height: 32)
        add.frame = NSRect(x: overlay ? 12 : w - 66, y: overlay ? 8 : top + 3, width: 32, height: 32)
        minus.frame = NSRect(x: 44, y: 8, width: 32, height: 32)
        more.frame = NSRect(x: overlay ? 76 : w - 32, y: add.frame.minY, width: 32, height: 32)
        hint.frame = NSRect(x: 110, y: 15, width: max(0, w - 126), height: 18)
        footer.frame = NSRect(x: x, y: bottom, width: w - 2 * x, height: 1)
        let height = max(0, top - bottom)
        let sizeChanged = height != scroll.frame.height
        let rowHeight: CGFloat = height > 160 ? 60 : 48
        if table.rowHeight != rowHeight { table.rowHeight = rowHeight }
        scroll.frame = NSRect(x: x, y: bottom, width: max(0, w - 2 * x), height: height)
        table.tableColumns.first?.width = scroll.contentSize.width
        if sizeChanged, let row = player?.playlist.index, row >= 0 { table.scrollRowToVisible(row) }
    }

    private func updateLabels() {
        heading.stringValue = EnhancementText.t("Playlist", "播放列表")
        table.setAccessibilityLabel(heading.stringValue)
        hint.stringValue = EnhancementText.t("Double-click to play", "双击切换播放")
        table.toolTip = hint.stringValue
    }

    func bind(_ newPlayer: PlayerViewController?) {
        if player === newPlayer, heading.stringValue == EnhancementText.t("Playlist", "播放列表"),
           newPlayer != nil || table.numberOfRows == 0 { return }
        NotificationCenter.default.removeObserver(self, name: VideoPlaylist.changed, object: nil)
        player = newPlayer
        if let queue = player?.playlist {
            NotificationCenter.default.addObserver(self, selector: #selector(reload), name: VideoPlaylist.changed, object: queue)
        } else {
            cache.removeAllObjects()
        }
        updateLabels()
        reload()
    }

    @objc private func reload() {
        let queue = player?.playlist
        count.stringValue = String(queue?.items.count ?? 0)
        minus.isEnabled = false
        table.deselectAll(nil)
        table.reloadData()
        needsLayout = true
        guard let queue, queue.index >= 0 else { return }
        let row = queue.index
        DispatchQueue.main.async { [weak self] in
            guard let self, self.player?.playlist.index == row else { return }
            self.layoutSubtreeIfNeeded()
            self.table.scrollRowToVisible(row)
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { player?.playlist.items.count ?? 0 }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let queue = player?.playlist, queue.items.indices.contains(row) else { return nil }
        let id = NSUserInterfaceItemIdentifier("playlistCell")
        let cell = table.makeView(withIdentifier: id, owner: nil) as? PlaylistCell ?? PlaylistCell(frame: .zero)
        cell.identifier = id
        cell.display(queue.items[row], current: queue.index == row, failed: queue.failed && queue.index == row,
                     dark: overlay || effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua, cache: cache)
        return cell
    }

    func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int,
                   proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        guard info.draggingSourceOperationMask.contains(.copy),
              WorkbenchVideoDrop.videoURLs(from: info.draggingPasteboard) != nil else { return [] }
        tableView.setDropRow(table.numberOfRows, dropOperation: .above)
        return .copy
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int,
                   dropOperation: NSTableView.DropOperation) -> Bool {
        guard let player, let urls = WorkbenchVideoDrop.videoURLs(from: info.draggingPasteboard) else { return false }
        player.playlist.append(urls)
        return true
    }

    @objc private func playSelection() { player?.playPlaylistItem(table.selectedRow) }
    @objc private func hideList() { onClose?() }
    @objc private func replace() { onReplace?() }
    @objc private func removeRow() { player?.playlist.remove(table.selectedRow) }
    @objc private func keepCurrent() { player?.playlist.keepCurrent() }
    @objc private func toggleAutoplay() { player?.playlist.autoplay.toggle() }

    @objc private func addFiles() {
        guard let player, let window else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = WorkbenchVideoDrop.videoTypes
        panel.allowsMultipleSelection = true
        panel.beginSheetModal(for: window) { [weak player] response in
            guard response == .OK else { return }
            guard let player, player.hasOpenMedia else { panel.urls.forEach(spReleaseSecurityScopedGrant); return }
            player.playlist.append(panel.urls)
        }
    }

    private var removable: Bool { table.selectedRow >= 0 && table.selectedRow != player?.playlist.index }
    func tableViewSelectionDidChange(_ notification: Notification) { minus.isEnabled = removable }

    @objc private func options() {
        guard let queue = player?.playlist else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        @discardableResult func item(_ title: String, _ action: Selector) -> NSMenuItem {
            let result = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            result.target = self
            return result
        }
        item(EnhancementText.t("Play next automatically", "顺序连播"), #selector(toggleAutoplay)).state = queue.autoplay ? .on : .off
        if onReplace != nil { item(EnhancementText.t("Change file…", "更换文件…"), #selector(replace)) }
        menu.addItem(.separator())
        item(EnhancementText.t("Remove from playlist", "从播放列表移除"), #selector(removeRow)).isEnabled = removable
        item(EnhancementText.t("Keep only current video", "仅保留当前视频"), #selector(keepCurrent)).isEnabled = queue.items.count > 1
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: more.bounds.height), in: more)
    }
}
