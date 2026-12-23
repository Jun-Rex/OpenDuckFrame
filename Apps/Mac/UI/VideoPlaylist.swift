import Foundation

/// One queue per player. Directory snapshots can refresh untouched queues only.
/// Both surfaces observe the same cursor, but keep their own row selection.
@MainActor final class VideoPlaylist: NSObject {
    static let changed = Notification.Name("SPVideoPlaylistChanged")
    private(set) var items: [URL] = []
    private(set) var index = -1
    private var edited = false
    private(set) var failed = false
    private var awaitingDirectory = false
    var autoplay = true {
        didSet { if !autoplay { awaitingDirectory = false } }
    }
    var next: Int? { autoplay && !failed && index >= 0 && index + 1 < items.count ? index + 1 : nil }
    private func publish() { NotificationCenter.default.post(name: Self.changed, object: self) }

#if SP_APP_STORE
    // The active document is owned by the player. Park its grant here when
    // switching rows, transferring it back only after the next successful open.
    private final class Grant {
        var url: URL?
        init(_ url: URL) { self.url = url }
        deinit { url?.stopAccessingSecurityScopedResource() }
    }
    private var grants: [String: Grant] = [:]
    func exchangeGrant(active: URL?, opening url: URL) -> URL? {
        if let active { grants[active.standardizedFileURL.path] = Grant(active) }
        let grant = grants.removeValue(forKey: url.standardizedFileURL.path)
        defer { grant?.url = nil }
        return grant?.url
    }
#endif

    func reset(_ url: URL? = nil) {
#if SP_APP_STORE
        grants.removeAll()
#endif
        items = url.map { [$0] } ?? []
        index = url == nil ? -1 : 0
        edited = false
        failed = false
        awaitingDirectory = false
        publish()
    }

    func reachedEnd() -> Int? {
        awaitingDirectory = autoplay && !edited && !failed && next == nil
        return next
    }

    // A short clip may end before the first listing clears the I/O quiet period.
    // Consume that intent only once, without starting playback on an ordinary edit.
    @discardableResult func applyDirectory(_ files: [URL], current: Int?) -> Bool {
        guard !edited, !failed, index >= 0 else { return false }
        if let current, files.indices.contains(current) {
            items = files
            index = current
        } else {
            items = [items[index]]
            index = 0
        }
        let shouldAdvance = awaitingDirectory && next != nil
        awaitingDirectory = false
        publish()
        return shouldAdvance
    }

    func markFailed() {
        failed = true
        awaitingDirectory = false
        publish()
    }

    func didOpen(_ row: Int) {
        failed = false
        awaitingDirectory = false
        index = row
        publish()
    }

    func append(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        var known = Set(items.lazy.map { $0.standardizedFileURL.path })
        let count = items.count
        for url in urls {
            let path = url.standardizedFileURL.path
            guard index >= 0, known.insert(path).inserted else {
#if SP_APP_STORE
                url.stopAccessingSecurityScopedResource()
#endif
                continue
            }
#if SP_APP_STORE
            grants[path] = Grant(url)
#endif
            items.append(url)
        }
        if items.count != count {
            edited = true
            publish()
        }
    }

    func remove(_ row: Int) {
        guard items.indices.contains(row), row != index else { return }
#if SP_APP_STORE
        grants.removeValue(forKey: items[row].standardizedFileURL.path)
#endif
        items.remove(at: row)
        if row < index { index -= 1 }
        edited = true
        publish()
    }

    func keepCurrent() {
        guard items.indices.contains(index) else { return }
#if SP_APP_STORE
        grants.removeAll()
#endif
        items = [items[index]]
        index = 0
        edited = true
        publish()
    }
}
