import AppKit

/// Offscreen, using the real queue reader. No login agent, Finder or player is started.
@main @MainActor
enum LibraryWindowTests {
    static func main() throws {
        let fm = FileManager.default
        let home = LibraryService.home
        guard let base = ProcessInfo.processInfo.environment["ODF_LIBRARY_TEST_HOME"],
              home.path == URL(fileURLWithPath: base).standardizedFileURL.path,
              home.lastPathComponent == "home", !fm.fileExists(atPath: LibraryService.directory.path)
        else { fatalError("Expected a fresh test home") }

        let inbox = home.appendingPathComponent("Inbox")
        let root = home.appendingPathComponent("LibraryRoot")
        let output = root.appendingPathComponent("Movies/Archive/Archive.mp4")
        for folder in [inbox, output.deletingLastPathComponent(), LibraryService.directory] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data("fixture".utf8).write(to: output)
        let config = LibraryConfiguration(inbox: inbox.path, root: root.path, mode: "auto", enabled: true)
        let settings = LibraryService.Settings(config: config, volumes: try config.check())
        let other = LibraryService.Settings(config: config, volumes: "a different share")
        try JSONEncoder().encode(other).write(to: LibraryService.preferences)
        do {
            try LibraryService.checkLocation(for: config)
            fatalError("Accepted a different share mounted at the same path")
        } catch LibraryIssue.offline {}
        try JSONEncoder().encode(settings).write(to: LibraryService.preferences)
        try LibraryService.checkLocation(for: config)
        let stale = LibraryConfiguration(inbox: home.path, root: root.path, mode: "auto", enabled: true)
        do {
            try LibraryService.requestScan(retrying: nil, expected: stale) { fatalError("Started an unrelated queue") }
            fatalError("Accepted a stale watch folder")
        } catch LibraryIssue.offline {}

        var state = LibraryState()
        func add(_ path: String, _ phase: String, receipt: LibraryReceipt? = nil) {
            let source = inbox.appendingPathComponent(path)
            let key = LibraryService.key([config.scope, source.path])
            var record = LibraryRecord(name: source.lastPathComponent, stamp: key,
                                       updated: Date(timeIntervalSince1970: Double(state.records.count)))
            record.phase = phase
            record.relativeSource = path
            record.receipt = receipt
            state.records[key] = record
        }

        // Two unrelated videos with the same name. The older one falls outside the CLI's recent rows.
        add("Season One/01.mp4", "done",
            receipt: LibraryReceipt(sourceStamp: "", sourceHash: "", folders: ["Movies", "Archive"],
                                    movie: output.lastPathComponent, movieHash: "", generated: []))
        for i in 1...200 { add("Other-\(i).mov", "done") }
        add("Season Two/01.mp4", "review")
        add("Processing.mkv", "running")
        add("Queued.mkv", "waiting")
        add("Retry.mkv", "retry")
        try JSONEncoder().encode(state).write(to: LibraryService.queue(config))
        let cli = try LibraryService.rows()
        precondition(cli.count == 200 && cli.allSatisfy { $0.relativeSource == nil && $0.destination == nil })

        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        var played: [URL] = []
        LibraryWindow.show { played.append($0) }
        let window = app.windows.first { $0.title == L("library.title") }!
        window.orderOut(nil)
        func descend(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descend) }
        let controls = descend(window.contentView!)
        let table = controls.compactMap { $0 as? NSTableView }.first!
        let search = controls.compactMap { $0 as? NSSearchField }.first!
        let filter = controls.first { $0.identifier?.rawValue == "library.filter" } as! NSPopUpButton
        func button(_ key: String) -> NSButton {
            controls.compactMap { $0 as? NSButton }.first { $0.title == L(key) }!
        }
        func query(_ text: String) {
            search.stringValue = text
            NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: search)
        }
        func select(_ index: Int) { table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false) }
        func show(_ index: Int) {
            filter.selectItem(at: index)
            precondition(filter.sendAction(filter.action, to: filter.target))
        }
        func waitUntil(_ ready: () -> Bool) async {
            for _ in 0..<200 {
                if ready() { return }
                try? await Task.sleep(for: .milliseconds(20))
            }
            preconditionFailure("Timed out waiting for the library window")
        }
        Task {
            await waitUntil { table.numberOfRows > 0 }
            precondition(table.numberOfRows == 205)
            let play = button("library.play")
            show(1)
            precondition(table.numberOfRows == 2)
            select(0)
            precondition(!play.isEnabled && !button("library.retryNow").isEnabled)
            show(2)
            precondition(table.numberOfRows == 2)
            show(0)
            query("01.MP4")
            precondition(table.numberOfRows == 2)
            select(1)
            precondition(play.isEnabled)
            show(3)
            precondition(table.numberOfRows == 1 && table.selectedRow == 0 && play.isEnabled)
            show(2)
            precondition(table.numberOfRows == 1 && table.selectedRow == -1 && !play.isEnabled)
            select(0)
            precondition(button("library.showSource").isEnabled && button("library.retryNow").isEnabled)
            show(0)
            query("Season One")
            precondition(table.numberOfRows == 1 && table.selectedRow == -1)
            select(0)
            query(" Archive.mp4 ")
            precondition(table.numberOfRows == 1 && table.selectedRow == 0 && play.isEnabled)
            play.performClick(nil)
            await waitUntil { !played.isEmpty }
            precondition(played == [output])
            query("Other-9.mov")
            precondition(table.numberOfRows == 1)
            select(0)
            precondition(!play.isEnabled && !button("library.reveal").isEnabled)
            query("No matches here")
            precondition(table.numberOfRows == 0 && !play.isEnabled)
            query("")
            precondition(table.numberOfRows == 205)
            window.close()
            print("Library window checks passed (history, filters, selection, original and playback).")
            exit(0)
        }
        app.run()
    }
}
