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
            try LibraryService.checkLocation(.inbox, for: config)
            fatalError("Accepted a different share mounted at the same path")
        } catch LibraryIssue.offline {}
        // An old worker must not write verified bindings over a newer save.
        do {
            try LibraryService.checkVolumes(settings)
            fatalError("Replaced settings from another save")
        } catch LibraryIssue.offline {}
        let preserved = try LibraryService.settings()
        precondition(preserved == other)
        try JSONEncoder().encode(settings).write(to: LibraryService.preferences)
        try LibraryService.checkLocation(.inbox, for: config)
        let away = home.appendingPathComponent("Disconnected")
        func expectUnavailable(_ side: LibraryService.Location) throws {
            do {
                try LibraryService.checkLocation(side, for: config)
                fatalError("Accepted a missing or replaced volume")
            } catch LibraryIssue.offline {}
        }
        // An old local-only configuration can still open its accessible
        // side on the first launch. Neither side is trusted for import yet.
        try fm.moveItem(at: inbox, to: away)
        try LibraryService.checkLocation(.root, for: config)
        try expectUnavailable(.inbox)
        try fm.moveItem(at: away, to: inbox)
        try LibraryService.checkVolumes(settings)
        let upgraded = try LibraryService.settings()!
        precondition(upgraded == settings && upgraded.rootVolume != nil && upgraded.inboxVolume != nil)
        for side: LibraryService.Location in [.inbox, .root] {
            let folder = side == .inbox ? inbox : root
            let otherSide: LibraryService.Location = side == .inbox ? .root : .inbox
            try fm.moveItem(at: folder, to: away)
            try LibraryService.checkLocation(otherSide, for: config)
            try expectUnavailable(side)
            let full: Void? = try? LibraryService.checkVolumes(upgraded)
            precondition(full == nil, "An import still needs both volumes")
            try fm.moveItem(at: away, to: folder)

            var different = upgraded
            if side == .inbox { different.inboxVolume = "other inbox" }
            else { different.rootVolume = "other library" }
            try JSONEncoder().encode(different).write(to: LibraryService.preferences)
            try expectUnavailable(side)
            try LibraryService.checkLocation(otherSide, for: config)
            try JSONEncoder().encode(upgraded).write(to: LibraryService.preferences)
        }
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
        for i in 1...199 { add("Other-\(i).mov", "done") }
        add("剧集/Cafe\u{301}/Résumé.mov", "done")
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
        func key(_ text: String, _ code: UInt16, _ modifiers: NSEvent.ModifierFlags = [],
                 repeating: Bool = false, direct: Bool = false) {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                         windowNumber: window.windowNumber, context: nil, characters: text,
                                         charactersIgnoringModifiers: text, isARepeat: repeating, keyCode: code)!
            if direct { window.sendEvent(event) }
            else { precondition(window.performKeyEquivalent(with: event)) }
        }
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
            query("剧集/cafe")
            precondition(table.numberOfRows == 1)
            select(0)
            query("CAFÉ/RESUME.MOV")
            precondition(table.numberOfRows == 1 && table.selectedRow == 0)
            precondition(filter.item(at: 0)?.title == L("library.all") + " (1)" &&
                         filter.item(at: 3)?.title == L("library.done") + " (1)")
            query("01.MP4")
            precondition(table.numberOfRows == 2)
            key("f", 3, .command)
            key("\u{f701}", 125, [.numericPad, .function], direct: true)
            precondition(window.firstResponder === table && table.selectedRow == 0)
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
            try! fm.moveItem(at: inbox, to: away)
            play.performClick(nil)
            await waitUntil { !played.isEmpty }
            precondition(played == [output])
            try! fm.moveItem(at: away, to: inbox)
            // Clearing a filter must reveal the selected video, even at the
            // end of a long queue. The first Return only focuses the result.
            query("")
            window.contentView!.layoutSubtreeIfNeeded()
            precondition(table.selectedRow == 204 && table.visibleRect.intersects(table.rect(ofRow: 204)))
            window.makeFirstResponder(table)
            key("f", 3, .command)
            precondition(search.currentEditor() != nil)
            key("\r", 36, direct: true)
            precondition(window.firstResponder === table && table.selectedRow == 204)
            key("\r", 36, repeating: true)
            precondition(play.isEnabled && played == [output])
            key("\r", 36)
            await waitUntil { played.count > 1 }
            precondition(played == [output, output])
            query("Other-9.mov")
            precondition(table.numberOfRows == 1)
            select(0)
            precondition(!play.isEnabled && !button("library.reveal").isEnabled)
            query("No matches here")
            precondition(table.numberOfRows == 0 && !play.isEnabled)
            key("f", 3, .command)
            key("\r", 36)
            precondition(search.currentEditor() != nil && table.selectedRow == -1)
            window.makeFirstResponder(table)
            query("")
            precondition(table.numberOfRows == 205)
            // Follow the same visible movie during a background refresh
            // without jumping back to the selected row below the viewport.
            select(204)
            table.scroll(NSPoint(x: 0, y: table.rect(ofRow: 40).minY + 7))
            let offset = table.visibleRect.minY - table.rect(ofRow: 40).minY
            for n in 0..<10 { add("New-\(n).mov", "waiting") }
            try! JSONEncoder().encode(state).write(to: LibraryService.queue(config), options: .atomic)
            await waitUntil { table.numberOfRows == 215 }
            precondition(table.selectedRow == 214 && abs(table.visibleRect.minY - table.rect(ofRow: 50).minY - offset) < 1)
            key("\r", 36)
            precondition(table.visibleRect.intersects(table.rect(ofRow: 214)) && play.isEnabled && played.count == 2)
            // A completed job acquires a searchable destination even when
            // the user leaves a query active during the background export.
            query("Completed-episode.mp4")
            precondition(table.numberOfRows == 0)
            let queued = state.records.first { $0.value.name == "Queued.mkv" }!.key
            state.records[queued]?.phase = "done"
            state.records[queued]?.receipt = LibraryReceipt(sourceStamp: "", sourceHash: "",
                folders: ["Movies", "Finished"], movie: "Completed-episode.mp4", movieHash: "", generated: [])
            try! JSONEncoder().encode(state).write(to: LibraryService.queue(config), options: .atomic)
            await waitUntil { table.numberOfRows == 1 }
            select(0)
            query("Queued.mkv")
            precondition(table.selectedRow == 0 && play.isEnabled)
            // Editing a setting enables the default Save button. Pressing
            // Return in the queue must never invoke it or open a stale file.
            let save = button("library.save")
            let enabled = button("library.enabled")
            save.target = table
            save.action = #selector(NSTableView.deselectAll(_:))
            enabled.performClick(nil)
            precondition(save.isEnabled && !play.isEnabled)
            key("f", 3, .command)
            key("\r", 36)
            precondition(window.firstResponder === table && table.selectedRow == 0)
            key("\r", 36)
            precondition(window.isDocumentEdited && table.selectedRow == 0 && played.count == 2)
            window.close()
            print("Library window checks passed (volume identity, offline folders, history, filters, viewport, shortcuts and playback).")
            exit(0)
        }
        app.run()
    }
}
