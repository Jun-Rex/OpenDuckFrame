import AppKit
import ScreenCaptureKit

// The workbench supplies its own localization helper in the app target.
@MainActor enum EnhancementText {
    static var chinese = true
    static func t(_ english: String, _ chinese: String) -> String { self.chinese ? chinese : english }
}

@main
struct WindowPermissionPromptTests {
    @MainActor static func visible<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        guard !view.isHidden else { return [] }
        let result = (view as? T).map { [$0] } ?? []
        return result + view.subviews.flatMap { visible(type, in: $0) }
    }

    @MainActor static func textFields(in view: NSView) -> [String] {
        visible(NSTextField.self, in: view).map(\.stringValue)
    }

    @MainActor static func host(_ list: WindowSelectionList, width: CGFloat) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = window.contentView!
        list.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(list)
        NSLayoutConstraint.activate([
            list.topAnchor.constraint(equalTo: content.topAnchor),
            list.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            list.trailingAnchor.constraint(equalTo: content.trailingAnchor),
        ])
        content.layoutSubtreeIfNeeded()
        return window
    }

    @MainActor static func main() {
        _ = NSApplication.shared
        let query = WindowSearch("  safari   CAFÉ  第2集  ")
        precondition(query.matches(app: "Safari", title: "新剧 Café · 第2集"))
        precondition(!query.matches(app: "Safari", title: "新剧 Café · 第1集"))
        precondition(!query.matches(app: "Other", title: "新剧 Café · 第2集"))
        precondition(WindowSearch("  \t ").matches(app: "Other", title: "Any window"))

        let browser = WindowAppIdentity(name: " \n", bundleID: "browser", pid: 1, localizedName: " Safari ")
        precondition(query.matches(app: browser.name, title: "新剧 Café · 第2集"))
        precondition(browser.prefix("  ·  ") == "Safari  ·  " && browser.key == "browser")
        let known = WindowAppIdentity(name: " Safari ", bundleID: "browser", pid: 2, localizedName: "Other")
        precondition(known.name == browser.name && known.key == browser.key)
        let unnamed = WindowAppIdentity(name: "", bundleID: "", pid: 3, localizedName: nil)
        let blank = WindowAppIdentity(name: "\t", bundleID: "", pid: 4, localizedName: "  ")
        precondition(unnamed.key != blank.key, "Unidentified apps must not share a group")
        precondition(unnamed.prefix("  ·  ") + "Movie" == "Movie" && blank.prefix(" — ") == "")

        var systemRequests = 0
        var refresh: NSButton?
        let permission = ScreenCapturePermission(preflight: { false }, request: {
            systemRequests += 1
            // A system dialog may re-enter the main run loop.
            refresh?.performClick(nil)
            return false
        })
        let list = WindowSelectionList(permission: permission) { _ in
            preconditionFailure("Refreshing must not choose a window")
        }
        let window = host(list, width: 500)

        // Background refresh does not request permission or leave an empty list.
        list.reloadWindows()
        precondition(systemRequests == 0)
        precondition(list.frame.height <= 88 && !list.focusSearch())
        precondition(visible(NSScrollView.self, in: list).isEmpty)
        precondition(visible(NSButton.self, in: list).allSatisfy { $0.title != "打开系统设置" })
        precondition(textFields(in: list).contains("选择网页或应用窗口"))
        refresh = visible(NSButton.self, in: list).first { $0.title == "允许访问…" }
        guard let refresh else { preconditionFailure("Allow access button is missing") }
        refresh.performClick(nil)
        precondition(systemRequests == 1, "The user gesture must request recording access")
        precondition(window.attachedSheet == nil, "The system prompt must not be covered by an app sheet")
        guard let settings = visible(NSButton.self, in: list).first(where: { $0.title == "打开系统设置" }) else {
            preconditionFailure("Denied access needs an explicit Settings action")
        }
        precondition(refresh.title == "重新检查" && !list.focusSearch())
        precondition(textFields(in: list).contains("请在系统设置中允许 OpenDuckFrame 录制屏幕。"))
        precondition(!textFields(in: list).joined().contains(Bundle.main.bundleURL.path))
        guard let recovery = visible(NSButton.self, in: list).first(where: { $0.title == "已开启权限，仍无法访问？" }) else {
            preconditionFailure("Denied access must offer inline recovery details")
        }
        recovery.performClick(nil)
        let explanation = textFields(in: list).joined(separator: " ")
        precondition(explanation.contains("开关已打开") && explanation.contains("移除旧的 OpenDuckFrame") &&
                     explanation.contains("添加当前应用") && explanation.contains(Bundle.main.bundleURL.path),
                     "The explanation must recover a stale permission entry for the current app")
        for _ in 0..<20 { refresh.performClick(nil) }
        list.reloadWindows()
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        precondition(systemRequests == 1 && window.attachedSheet == nil, "Repeated refreshes and focus changes must not stack prompts")
        precondition(textFields(in: list).joined(separator: " ") == explanation, "Background reload must preserve recovery instructions")
        window.contentView?.layoutSubtreeIfNeeded()
        guard let footer = visible(NSTextField.self, in: list).first(where: { $0.stringValue.contains("开关已打开") }) else {
            preconditionFailure("The inline explanation is missing")
        }
        precondition(footer.maximumNumberOfLines == 0 && footer.frame.height > 25, "Recovery instructions must wrap instead of being truncated")
        precondition(settings.frame.maxX < refresh.frame.minX, "Recovery actions must not overlap")
        recovery.performClick(nil)
        precondition(!textFields(in: list).joined().contains(Bundle.main.bundleURL.path))

        // When the system grants the request, the same button proceeds to
        // refresh the list without an app-owned denial sheet.
        var granted = false
        var grantRequests = 0
        let grant = ScreenCapturePermission(preflight: { granted }, request: {
            grantRequests += 1
            granted = true
            return true
        })
        let grantedList = WindowSelectionList(permission: grant) { _ in
            preconditionFailure("Refreshing must not select a window")
        }
        let grantedWindow = host(grantedList, width: 500)
        guard let grantedRefresh = visible(NSButton.self, in: grantedList).first(where: { $0.title == "允许访问…" }) else {
            preconditionFailure("Refresh button is missing")
        }
        grantedRefresh.performClick(nil)
        let grantedFooter = textFields(in: grantedList)
        precondition(grantRequests == 1 && grantedWindow.attachedSheet == nil)
        precondition(grantedFooter.contains("正在获取窗口…"), "A granted request must refresh the list")
        precondition(visible(NSButton.self, in: grantedList).allSatisfy { $0.title != "打开系统设置" })

        // A workbench default button must never start the old source from a search field.
        let searchList = WindowSelectionList(permission: grant) { _ in
            preconditionFailure("An empty search must not choose any window")
        }
        let searchWindow = host(searchList, width: 300)
        searchList.setExpandedLayout(true)
        searchWindow.contentView!.layoutSubtreeIfNeeded()
        let search = visible(NSSearchField.self, in: searchList).first!
        let reload = visible(NSButton.self, in: searchList).first { $0.identifier?.rawValue == "workbench.window.refresh" }!
        precondition(search.frame.width > 200 && reload.imagePosition == .imageOnly && reload.accessibilityLabel() == "刷新列表")
        let enter = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                     windowNumber: searchWindow.windowNumber, context: nil, characters: "\r",
                                     charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!
        precondition(searchList.focusSearch() && searchList.handleReturn(enter))
        searchWindow.makeFirstResponder(nil)
        precondition(!searchList.handleReturn(enter))

        // Granting permission directly in System Settings must also refresh on
        // return, even when the app did not open System Settings itself.
        var externallyGranted = false
        var externalRequests = 0
        let externalPermission = ScreenCapturePermission(preflight: { externallyGranted }, request: {
            externalRequests += 1
            return false
        })
        let externalList = WindowSelectionList(permission: externalPermission) { _ in
            preconditionFailure("Refreshing must not select a window")
        }
        var accessUpdates = 0
        externalList.accessDidChange = { accessUpdates += 1 }
        externalList.reloadWindows()
        externalList.refreshFromUser()
        precondition(externalRequests == 1 && accessUpdates == 0)
        externallyGranted = true
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        precondition(accessUpdates == 1 && externalList.hasWindowAccess)
        let externalFooter = textFields(in: externalList)
        precondition(externalRequests == 1, "Returning to the app must not request permission again")
        precondition(externalFooter.contains("正在获取窗口…"), "A newly granted permission must refresh the list")
        precondition(visible(NSButton.self, in: externalList).allSatisfy { $0.title != "打开系统设置" },
                     "A newly granted permission must hide recovery controls")

        // A sidebar stacks the permission prompt. The single-column workbench uses a compact row.
        for width: CGFloat in [300, 335, 460, 500] {
            let sidebar = width < 400
            EnhancementText.chinese = false
            let englishList = WindowSelectionList(permission: permission) { _ in
                preconditionFailure("Refreshing must not select a window")
            }
            let englishWindow = host(englishList, width: width)
            let content = englishWindow.contentView!
            englishList.appearance = NSAppearance(named: .darkAqua)
            englishList.setExpandedLayout(sidebar)
            content.layoutSubtreeIfNeeded()
            let allow = visible(NSButton.self, in: englishList).first { $0.title == "Allow Access…" }!
            let title = visible(NSTextField.self, in: englishList).first { $0.stringValue == "Choose a browser or app window" }!
            let icon = visible(NSImageView.self, in: englishList).first { $0.image === NSApp.applicationIconImage }!
            let titleFrame = title.convert(title.bounds, to: englishList)
            let iconFrame = icon.convert(icon.bounds, to: englishList)
            let actionFrame = allow.convert(allow.bounds, to: englishList)
            precondition(englishList.frame.width == width && title.frame.width >= title.intrinsicContentSize.width)
            if sidebar {
                precondition((180...210).contains(englishList.frame.height) && iconFrame.width == 68)
                precondition(iconFrame.minY > titleFrame.maxY && titleFrame.minY > actionFrame.maxY)
                precondition([titleFrame, iconFrame, actionFrame].allSatisfy { abs($0.midX - width / 2) <= 1 })
            } else {
                precondition(englishList.frame.height <= 88 && iconFrame.width == 44)
                precondition(iconFrame.maxX < titleFrame.minX && titleFrame.maxX < actionFrame.minX)
                englishList.setExpandedLayout(true)
                content.layoutSubtreeIfNeeded()
                precondition(icon.frame.width == 68 && englishList.frame.height > 170)
                englishList.setExpandedLayout(false)
                content.layoutSubtreeIfNeeded()
                precondition(icon.frame.width == 44 && englishList.frame.height <= 88)
            }
            englishList.refreshFromUser()
            content.layoutSubtreeIfNeeded()
            let buttons = visible(NSButton.self, in: englishList)
            let settings = buttons.first { $0.title == "Open System Settings" }!
            let recheck = buttons.first { $0.title == "Check Again" }!
            precondition(systemRequests == 1 && englishWindow.attachedSheet == nil)
            precondition(settings.frame.maxX < recheck.frame.minX && recheck.convert(recheck.bounds, to: englishList).maxX <= width)
            precondition(textFields(in: englishList).joined().contains("Allow Screen Recording"))
            let details = buttons.first { $0.title == "Already allowed access?" }!
            details.performClick(nil)
            content.layoutSubtreeIfNeeded()
            let help = visible(NSTextField.self, in: englishList).first { $0.stringValue.contains("remove the old OpenDuckFrame") }!
            precondition(help.frame.height > 25 && help.convert(help.bounds, to: englishList).maxY <
                         recheck.convert(recheck.bounds, to: englishList).minY, "English recovery must wrap below controls")
            EnhancementText.chinese = true
            englishList.localizeSearch()
            precondition(recheck.title == "重新检查" && help.stringValue.contains("开关已打开"))
        }
        print("Window permission prompt, layout and search tests passed")
    }
}
