import AppKit
import Carbon.HIToolbox

@MainActor enum EnhancementText {
    static var chinese = false
    static func t(_ en: String, _ zh: String) -> String { chinese ? zh : en }
}

@main @MainActor struct SPEnhancementExitShortcutTests {
    typealias Binding = EnhancementExitShortcut.Binding

    @MainActor private final class Registry {
        var attempts = 0
        var occupied: Binding?
        var callbacks: [UInt16: () -> Void] = [:]

        func register(_ binding: Binding, pressed: @escaping () -> Void) -> (() -> Void)? {
            attempts += 1
            guard binding != occupied else { return nil }
            callbacks[binding.code] = pressed
            return { self.callbacks.removeValue(forKey: binding.code) }
        }
    }

    // Read macOS layout tables without selecting a different system keyboard.
    static func checkKeyboardLayouts() {
        func layout(_ name: String) -> TISInputSource {
            let filter = [kTISPropertyInputSourceID as String: "com.apple.keylayout.\(name)"] as CFDictionary
            let sources = TISCreateInputSourceList(filter, true).takeRetainedValue() as! [TISInputSource]
            return sources.first!
        }
        let french = layout("French"), us = layout("US")
        let flags = UInt32(controlKey | optionKey)
        for (code, azerty, qwerty) in [(0,"Q","A"), (12,"A","Q"), (41,"M",";")] {
            let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.control, .option],
                timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: false, keyCode: UInt16(code))!
            let saved = Binding.recorded(key, source: french)!
            precondition(saved == Binding(code: UInt16(code), modifiers: flags))
            precondition(saved.keyName(in: french) == azerty && saved.keyName(in: us) == qwerty)
            precondition(saved.keyName(in: nil) == qwerty)
            if code == 41 { precondition(Binding.recorded(key, source: us) == nil) }
        }
        precondition(Binding.standard.keyName(in: us) == "S")
        let dvorak = layout("Dvorak")
        precondition(Binding.standard.keyName(in: dvorak) == "O")
        let suite = "ODFLayoutTests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let registry = Registry()
        let binding = Binding(code: UInt16(kVK_ANSI_P), modifiers: UInt32(shiftKey | cmdKey))
        let saved = try! JSONEncoder().encode(binding)
        defaults.set(saved, forKey: "OpenDuckFrameWindowShortcut")
        let shortcut = EnhancementExitShortcut(action: .window, defaults: defaults, register: registry.register)
        shortcut.setActive(true)
        shortcut.syncRegistration(source: dvorak)
        precondition(shortcut.isRegistered && registry.callbacks[binding.code] != nil)
        shortcut.syncRegistration(source: us)
        precondition(!shortcut.isRegistered && registry.callbacks.isEmpty)
        shortcut.syncRegistration(source: dvorak)
        precondition(shortcut.isRegistered && defaults.data(forKey: "OpenDuckFrameWindowShortcut") == saved)
        shortcut.setActive(false)
    }

    static func checkGamePanel() {
        // No NSPanel is ever ordered onto the desktop.
        for chinese in [true, false] {
            EnhancementText.chinese = chinese
            let hint = EnhancementText.t("Finish the changes in the workbench before adjusting prediction.",
                                         "请先在工作台完成待应用的更改，再调整预测。")
            for blocked in [nil, Optional(hint)] {
                let panel = GameControlsPanel(percent: 45, automatic: true, blocked: blocked)
                var current = true
                panel.stillCurrent = { current }
                let root = panel.contentView!
                root.layoutSubtreeIfNeeded()
                precondition(!panel.isVisible && !panel.canBecomeKey && !panel.canBecomeMain && !panel.ignoresMouseEvents)
                precondition(panel.styleMask.contains(.nonactivatingPanel) && !panel.timedOut)
                precondition(abs(root.bounds.width - 292) < 1 && root.bounds.height > 100 && root.bounds.height < 300)
                let stack = root as! NSStackView
                let rows = stack.arrangedSubviews
                for row in rows {
                    precondition(root.bounds.insetBy(dx: -1, dy: -1).contains(row.frame))
                    guard let line = row as? NSStackView else { continue }
                    for button in line.arrangedSubviews.compactMap({ $0 as? NSButton }) {
                        precondition(button.bounds.width + 1 >= button.intrinsicContentSize.width)
                    }
                }
                var toggles = 0
                panel.onFPS = { toggles += 1 }
                panel.onEffects = { toggles += 1 }
                panel.fps.performClick(nil)
                panel.effects.performClick(nil)
                precondition(toggles == 2)
                guard blocked == nil else {
                    precondition(!rows.contains(where: { $0 is NSSlider }))
                    continue
                }
                let slider = rows.compactMap { $0 as? NSSlider }.first!
                let apply = (rows.last as! NSStackView).arrangedSubviews.last as! NSButton
                precondition(slider.integerValue == 45 && !apply.isEnabled)
                var applied: [Int] = []
                panel.onApply = { percent, automatic in applied.append(automatic ? percent : -percent) }
                slider.integerValue = 79
                precondition(slider.sendAction(slider.action, to: slider.target))
                precondition(apply.isEnabled && applied.isEmpty)
                apply.performClick(nil)
                precondition(applied == [79])
                slider.integerValue = 0
                precondition(slider.sendAction(slider.action, to: slider.target))
                slider.integerValue = 21
                precondition(slider.sendAction(slider.action, to: slider.target))
                apply.performClick(nil)
                precondition(applied == [79, -21])
                current = false
                apply.performClick(nil)
                panel.effects.performClick(nil)
                precondition(applied == [79, -21] && toggles == 2)
            }
        }
    }

    static func checkGameShortcut() {
        let suite = "ODFGameShortcutTests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let registry = Registry()
        let game = EnhancementExitShortcut(action: .game, defaults: defaults, register: registry.register)
        let exit = EnhancementExitShortcut(defaults: defaults, register: registry.register)
        let window = EnhancementExitShortcut(action: .window, defaults: defaults, register: registry.register)
        precondition(Binding.game == Binding(code: UInt16(kVK_ANSI_G), modifiers: UInt32(controlKey | optionKey | cmdKey)))
        precondition(game.enabled && !game.isRegistered && registry.callbacks.isEmpty)
        precondition(!game.save(.standard) && !game.save(.window) && !exit.save(.game) && !window.save(.game))
        var presses = 0
        game.onExit = { presses += 1 }
        game.setActive(true)
        exit.setActive(true)
        window.setActive(true)
        registry.callbacks[Binding.game.code]?()
        precondition(presses == 1 && registry.callbacks.count == 3)
        let row = game.makeSettingsControl() as! NSStackView
        let toggle = row.arrangedSubviews.first as! NSSwitch
        toggle.state = .off
        precondition(toggle.sendAction(toggle.action, to: toggle.target))
        precondition(!game.enabled && !game.isRegistered && exit.isRegistered && window.isRegistered)
        precondition(!EnhancementExitShortcut(action: .game, defaults: defaults, register: registry.register).enabled)
        game.setActive(false)
        toggle.state = .on
        precondition(toggle.sendAction(toggle.action, to: toggle.target))
        precondition(game.enabled && !game.isRegistered && registry.callbacks.count == 2)
        game.setActive(true)
        precondition(game.isRegistered)
        game.setActive(false); exit.setActive(false); window.setActive(false)
        precondition(registry.callbacks.isEmpty)
        // Users who already assigned the game's default key must keep that action.
        defaults.set(try! JSONEncoder().encode(Binding.game), forKey: "OpenDuckFrameExitShortcut")
        let earlier = EnhancementExitShortcut(defaults: defaults, register: registry.register)
        game.setActive(true)
        earlier.setActive(true)
        precondition(!game.isRegistered && earlier.isRegistered)
        let custom = Binding(code: UInt16(kVK_ANSI_7), modifiers: UInt32(controlKey | optionKey))
        precondition(game.save(custom) && game.isRegistered && earlier.isRegistered)
        precondition(EnhancementExitShortcut(action: .game, defaults: defaults, register: registry.register).displayString == custom.title)
        game.setActive(false); earlier.setActive(false)
        precondition(registry.callbacks.isEmpty)
    }

    static func main() {
        _ = NSApplication.shared
        checkKeyboardLayouts()
        checkGameShortcut()
        checkGamePanel()
        let suite = "ODFShortcutTests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let registry = Registry()
        let shortcut = EnhancementExitShortcut(defaults: defaults, register: registry.register)
        var stops = 0
        shortcut.onExit = { stops += 1; shortcut.setActive(false) }
        let standard = "⌃⌥⌘" + Binding.standard.keyName()
        precondition(shortcut.displayString == standard && registry.attempts == 0)
        precondition(!shortcut.save(.init(code: 53, modifiers: UInt32(controlKey | optionKey))))
        precondition(!shortcut.save(.init(code: 1, modifiers: UInt32(cmdKey))))
        for mask in [shiftKey | cmdKey, optionKey | shiftKey, optionKey | cmdKey, shiftKey | optionKey | cmdKey] {
            precondition(Binding(code: 1, modifiers: UInt32(mask)).isValid)
        }
        let candidate = Binding(code: 2, modifiers: UInt32(controlKey | optionKey))
        precondition(shortcut.save(candidate) && !shortcut.isRegistered && registry.callbacks.isEmpty)
        let persisted = EnhancementExitShortcut(defaults: defaults, register: registry.register)
        precondition(persisted.displayString == "⌃⌥" + candidate.keyName())

        registry.occupied = candidate
        for _ in 0..<100 { shortcut.setActive(true) }
        precondition(!shortcut.isRegistered && registry.attempts == 2)
        precondition(shortcut.save(.standard) && shortcut.isRegistered)
        precondition(!shortcut.save(candidate) && shortcut.displayString == standard)
        precondition(registry.callbacks.count == 1)
        registry.occupied = nil
        precondition(shortcut.save(candidate) && registry.callbacks.count == 1)
        registry.callbacks[candidate.code]?()
        precondition(stops == 1 && registry.callbacks.isEmpty && !shortcut.isRegistered)
        shortcut.setActive(true)
        shortcut.setActive(false)
        precondition(registry.callbacks.isEmpty)
        shortcut.onExit = nil
        var session: EnhancementExitShortcut? = EnhancementExitShortcut(defaults: defaults, register: registry.register)
        session?.setActive(true)
        precondition(registry.callbacks.count == 1)
        session = nil
        precondition(registry.callbacks.isEmpty)

        for chinese in [true, false] {
            EnhancementText.chinese = chinese
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 216, height: 46),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            let stack = shortcut.makeSettingsControl() as! NSStackView
            window.contentView = stack
            let row = stack.arrangedSubviews.first as! NSStackView
            let recorder = row.arrangedSubviews.first as! NSButton
            let reset = row.arrangedSubviews.last as! NSButton
            let hint = stack.arrangedSubviews.last as! NSTextField
            func sendLocally(_ code: UInt16, _ flags: NSEvent.ModifierFlags = []) {
                let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                    timestamp: 0, windowNumber: window.windowNumber, context: nil,
                    characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!
                precondition(recorder.performKeyEquivalent(with: key))
            }
            func checkLayout() {
                stack.layoutSubtreeIfNeeded()
                precondition(hint.intrinsicContentSize.width <= 216 && row.fittingSize.width <= 216)
                precondition(hint.frame.maxY <= stack.bounds.maxY && hint.frame.minY >= 0)
                let text = hint.alignmentRect(forFrame: hint.frame)
                precondition(text.width >= hint.intrinsicContentSize.width && text.minX >= 0 && text.maxX <= 216)
                if hint.stringValue == (chinese ? "点按更改快捷键" : "Click to change") {
                    let keyFrame = recorder.convert(recorder.bounds, to: stack)
                    precondition(abs(keyFrame.midX - text.midX) < 1 && hint.alignment == .center)
                }
            }
            checkLayout()
            precondition(reset.isEnabled == (shortcut.displayString != standard))
            recorder.performClick(nil)
            checkLayout()
            let guide = EnhancementExitShortcut.shortcutGuide().stringValue
            for modifier in ["Control", "Shift", "Option", "Command"] { precondition(guide.contains(modifier)) }
            precondition(guide.contains(chinese ? "至少两个" : "at least two"))
            sendLocally(2, [.control, .shift, .function])
            precondition(hint.stringValue.contains("Fn"))
            checkLayout()
            sendLocally(2, [.shift])
            precondition(hint.stringValue.contains(chinese ? "至少" : "at least") && hint.textColor == NSColor.systemRed)
            checkLayout()
            sendLocally(2, [.control])
            precondition(hint.stringValue.contains(chinese ? "两个" : "two"))
            checkLayout()
            sendLocally(UInt16(kVK_Return), [.control, .shift])
            precondition(hint.stringValue.contains(chinese ? "字母" : "letter"))
            checkLayout()
            sendLocally(UInt16(kVK_Escape))
            precondition(recorder.title == candidate.title || recorder.title == standard)
            recorder.title = ""
            NotificationCenter.default.post(name: NSTextInputContext.keyboardSelectionDidChangeNotification, object: nil)
            precondition(recorder.title == shortcut.displayString)
            recorder.performClick(nil)
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
            precondition(recorder.title == shortcut.displayString)
            recorder.performClick(nil)
            sendLocally(1, [.shift, .option])
            let custom = "⌥⇧" + Binding.standard.keyName()
            precondition(recorder.title == custom && reset.isEnabled && registry.callbacks.isEmpty)
            precondition(EnhancementExitShortcut(defaults: defaults, register: registry.register).displayString == custom)
            registry.occupied = .standard
            reset.performClick(nil)
            precondition(recorder.title == custom && reset.isEnabled && hint.textColor == NSColor.systemRed)
            checkLayout()
            registry.occupied = nil
            reset.performClick(nil)
            precondition(recorder.title == standard && !reset.isEnabled && registry.callbacks.isEmpty)
            checkLayout()
            // Dispatch only to this process's NSApplication. No system events or registered global keys.
            let direct = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.control, .option, .command],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: false, keyCode: UInt16(kVK_ANSI_S))!
            precondition(Binding.standard.matches(direct) && !candidate.matches(direct))
            let before = stops
            shortcut.onExit = { stops += 1; shortcut.setActive(false) }
            shortcut.setActive(true)
            NSApp.sendEvent(direct)
            precondition(stops == before + 1 && !shortcut.isRegistered && registry.callbacks.isEmpty)
            shortcut.onExit = nil
        }
        // The new toggle stays registered between sessions. The existing
        // exit binding must still be available when enhancement starts.
        precondition(Binding.window == Binding(code: UInt16(kVK_ANSI_A), modifiers: UInt32(controlKey | shiftKey)))
        let previous = Binding(code: UInt16(kVK_ANSI_F), modifiers: UInt32(controlKey | shiftKey))
        defaults.set(try! JSONEncoder().encode(previous), forKey: "OpenDuckFrameWindowShortcut")
        let upgraded = EnhancementExitShortcut(action: .window, defaults: defaults, register: registry.register)
        precondition(upgraded.displayString == previous.title)
        defaults.removeObject(forKey: "OpenDuckFrameWindowShortcut")
        let toggle = EnhancementExitShortcut(action: .window, defaults: defaults, register: registry.register)
        var toggles = 0
        toggle.onExit = { toggles += 1 }
        toggle.setActive(toggle.enabled)
        precondition(toggle.displayString == "⌃⇧" + Binding.window.keyName())
        precondition(toggle.isRegistered && !toggle.save(.standard))
        for key in [kVK_ANSI_P, kVK_ANSI_E] {
            let menuKey = Binding(code: UInt16(key), modifiers: UInt32(shiftKey | cmdKey))
            if menuKey.keyName() == "P" || menuKey.keyName() == "E" {
                precondition(!toggle.save(menuKey) && !shortcut.save(menuKey))
            }
        }
        precondition(!shortcut.save(.window))
        registry.callbacks[Binding.window.code]?()
        registry.callbacks[Binding.window.code]?()
        precondition(toggles == 2)
        shortcut.setActive(true)
        precondition(shortcut.isRegistered && registry.callbacks.count == 2)
        shortcut.setActive(false)
        precondition(toggle.isRegistered)
        for chinese in [true, false] {
            EnhancementText.chinese = chinese
            let controls = toggle.makeSettingsControl() as! NSStackView
            let enable = controls.arrangedSubviews.first as! NSSwitch
            precondition(enable.state == .on && controls.fittingSize.width < 285)
            enable.state = .off
            precondition(enable.sendAction(enable.action, to: enable.target))
            precondition(!toggle.enabled && !toggle.isRegistered && registry.callbacks.isEmpty)
            let off = EnhancementExitShortcut(action: .window, defaults: defaults, register: registry.register)
            precondition(!off.enabled)
            enable.state = .on
            precondition(enable.sendAction(enable.action, to: enable.target))
            precondition(toggle.isRegistered && toggle.enabled)
            let custom = Binding(code: UInt16(kVK_ANSI_8), modifiers: UInt32(optionKey | cmdKey))
            precondition(toggle.save(custom) && toggle.isRegistered)
            precondition(!shortcut.save(custom))
            let saved = EnhancementExitShortcut(action: .window, defaults: defaults, register: registry.register)
            precondition(saved.displayString == custom.title && shortcut.displayString == standard)
            let stack = controls.arrangedSubviews.last as! NSStackView
            let row = stack.arrangedSubviews.first as! NSStackView
            let reset = row.arrangedSubviews.last as! NSButton
            reset.performClick(nil)
            precondition(toggle.displayString == Binding.window.title && !reset.isEnabled)
            precondition(registry.callbacks[UInt16(kVK_ANSI_A)] != nil)
        }
        toggle.setActive(false)
        defaults.set(try! JSONEncoder().encode(Binding.window), forKey: "OpenDuckFrameExitShortcut")
        let migrated = EnhancementExitShortcut(action: .window, defaults: defaults, register: registry.register)
        migrated.setActive(true)
        precondition(!migrated.isRegistered)
        precondition(migrated.save(candidate) && migrated.isRegistered)
        migrated.setActive(false)
        print("PASS window shortcut independent of exit, collisions, disable, restore, migration and rebinding")
        print("PASS exit shortcut registration, conflict, release, recording, AZERTY/US/Dvorak and localized layout")
    }
}
