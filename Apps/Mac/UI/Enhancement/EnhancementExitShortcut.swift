import AppKit
import Carbon.HIToolbox

/// Only the selected combination is registered globally. Recording uses the focused settings button.
@MainActor final class EnhancementExitShortcut {
    enum Action: CaseIterable {
        case exit, window, game
        var preference: String {
            switch self {
            case .exit: "OpenDuckFrameExitShortcut"
            case .window: "OpenDuckFrameWindowShortcut"
            case .game: "OpenDuckFrameGameShortcut"
            }
        }
        var initial: Binding {
            switch self {
            case .exit: .standard
            case .window: .window
            case .game: .game
            }
        }
        var disabledKey: String { preference + "Disabled" }
    }

    struct Binding: Codable, Equatable {
        let code: UInt16
        let modifiers: UInt32
        static let standard = Binding(code: UInt16(kVK_ANSI_S), modifiers: UInt32(controlKey | optionKey | cmdKey))
        static let window = Binding(code: UInt16(kVK_ANSI_A), modifiers: UInt32(controlKey | shiftKey))
        static let game = Binding(code: UInt16(kVK_ANSI_G), modifiers: UInt32(controlKey | optionKey | cmdKey))
        private static let ansiKeys: [UInt16: String] = [
            0:"A", 1:"S", 2:"D", 3:"F", 4:"H", 5:"G", 6:"Z", 7:"X", 8:"C", 9:"V", 11:"B",
            12:"Q", 13:"W", 14:"E", 15:"R", 16:"Y", 17:"T", 18:"1", 19:"2", 20:"3", 21:"4",
            22:"6", 23:"5", 25:"9", 26:"7", 28:"8", 29:"0", 31:"O", 32:"U", 34:"I", 35:"P",
            37:"L", 38:"J", 40:"K", 45:"N", 46:"M",
            // On other layouts, letters can also occupy punctuation positions (e.g. M on AZERTY).
            10:"§", 24:"=", 27:"-", 30:"]", 33:"[", 39:"'", 41:";", 42:"\\", 43:",", 44:"/", 47:".", 50:"`"
        ]
        private static let flags: [(NSEvent.ModifierFlags, Int, String)] = [
            (.control, controlKey, "⌃"), (.option, optionKey, "⌥"), (.shift, shiftKey, "⇧"), (.command, cmdKey, "⌘")
        ]
        var isValid: Bool {
            // Any two modifiers are sufficient for global actions.
            Self.ansiKeys[code] != nil && modifiers.nonzeroBitCount >= 2 &&
                modifiers & ~UInt32(controlKey | optionKey | shiftKey | cmdKey) == 0
        }
        // Keep the registration physical. Resolve the unmodified key cap separately from the shortcut modifiers.
        @MainActor func keyName(in source: TISInputSource? = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue()) -> String {
            let fallback = Self.ansiKeys[code] ?? ""
            guard let source, let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return fallback }
            let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue()
            return withExtendedLifetime(source) {
                guard let bytes = CFDataGetBytePtr(data) else { return fallback }
                let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
                var dead = UInt32(0)
                var output = [UniChar](repeating: 0, count: 8)
                var length = 0
                guard UCKeyTranslate(layout, code, UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                                     OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, output.count, &length,
                                     &output) == noErr, length > 0 else { return fallback }
                return String(utf16CodeUnits: output, count: length).uppercased()
            }
        }
        @MainActor var title: String {
            Self.flags.filter { modifiers & UInt32($0.1) != 0 }.map(\.2).joined() + keyName()
        }
        // Menu commands do not participate in Carbon hot-key collision checks.
        @MainActor func reservedForMenu(in source: TISInputSource?) -> Bool {
            switch modifiers {
            case UInt32(shiftKey | cmdKey): return ["P", "E", "Z"].contains(keyName(in: source))
            case UInt32(optionKey | cmdKey): return keyName(in: source) == "H"
            case UInt32(controlKey | cmdKey):
                return code == kVK_ANSI_F || code == kVK_ANSI_Q || ["F", "Q"].contains(keyName(in: source))
            default: return false
            }
        }
        func matches(_ event: NSEvent) -> Bool {
            guard event.keyCode == code, !event.modifierFlags.contains(.function) else { return false }
            return Self.flags.allSatisfy { event.modifierFlags.contains($0.0) == (modifiers & UInt32($0.1) != 0) }
        }
        @MainActor static func recorded(_ event: NSEvent, source: TISInputSource? = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue()) -> Binding? {
            let mods = flags.filter { event.modifierFlags.contains($0.0) }.reduce(0) { $0 | $1.1 }
            let binding = Binding(code: event.keyCode, modifiers: UInt32(mods))
            guard binding.isValid, !event.modifierFlags.contains(.function) else { return nil }
            let label = binding.keyName(in: source)
            // AZERTY can place digits on the shifted row.
            guard label.first?.isLetter == true || label.first?.isNumber == true ||
                  ansiKeys[event.keyCode]?.first?.isNumber == true else { return nil }
            return binding
        }
    }

    typealias Register = @MainActor (Binding, @escaping () -> Void) -> (() -> Void)?
    fileprivate let action: Action
    var enabled: Bool { action == .exit || !defaults.bool(forKey: action.disabledKey) }
    private let defaults: UserDefaults
    private let register: Register
    private var binding: Binding
    private var active = false
    private var localMonitor: Any?
    private var release: (() -> Void)? {
        didSet {
            if release == nil {
                if let localMonitor { NSEvent.removeMonitor(localMonitor) }
                localMonitor = nil
            } else if localMonitor == nil {
                // Direct AppKit key events bypass Carbon. Match key codes only in this app while registered.
                localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    guard let self, self.isRegistered, self.recorder?.recording != true,
                          !event.isARepeat, self.binding.matches(event) else { return event }
                    self.pressed()
                    return nil
                }
            }
        }
    }
    private weak var recorder: ExitShortcutRecorder?
    private weak var resetButton: NSButton?
    private weak var hint: NSTextField?
    var onExit: (() -> Void)?
    var onChange: (() -> Void)?
    var isRegistered: Bool { release != nil }
    var displayString: String { binding.title }

    init(action: Action = .exit, defaults: UserDefaults = .standard, register: @escaping Register = ExitHotKey.register) {
        self.action = action
        self.defaults = defaults
        self.register = register
        binding = Self.saved(action, in: defaults)
        NotificationCenter.default.addObserver(self, selector: #selector(inputSourceChanged),
            name: NSTextInputContext.keyboardSelectionDidChangeNotification, object: nil)
    }

    private static func saved(_ action: Action, in defaults: UserDefaults) -> Binding {
        guard let data = defaults.data(forKey: action.preference),
              let value = try? JSONDecoder().decode(Binding.self, from: data), value.isValid else { return action.initial }
        return value
    }

    // Earlier shortcuts take priority on upgrade. When recording a new
    // shortcut, reserve every enabled binding even outside a live session.
    private func conflicts(_ value: Binding, registering: Bool = false) -> Bool {
        Action.allCases.contains { other in
            guard other != action else { return false }
            if registering && (action == .exit || (action == .window && other == .game)) { return false }
            if other != .exit && defaults.bool(forKey: other.disabledKey) { return false }
            return value == Self.saved(other, in: defaults)
        }
    }

    @objc private func toggleEnabled(_ sender: NSSwitch) {
        recorder?.finish()
        defaults.set(sender.state != .on, forKey: action.disabledKey)
        // The game shortcut is active only while the game is on screen.
        if action == .game { syncRegistration() } else { setActive(enabled) }
        onChange?()
    }

    isolated deinit {
        NotificationCenter.default.removeObserver(self)
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        release?()
    }

    func setActive(_ enabled: Bool) {
        guard enabled != active else { return }
        active = enabled
        syncRegistration()
    }

    @objc private func inputSourceChanged() {
        syncRegistration()
        onChange?()
    }

    // Registration uses a physical key. When its label becomes a menu command
    // in a different layout, relinquish it until the conflict goes away.
    func syncRegistration(source: TISInputSource? = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue()) {
        if active && enabled && !binding.reservedForMenu(in: source) && !conflicts(binding, registering: true) {
            if !isRegistered { release = register(binding, { [weak self] in self?.pressed() }) }
        } else {
            release?()
            release = nil
        }
        refresh()
    }

    func retryRegistration() {
        guard active, !isRegistered else { return }
        setActive(false)
        setActive(true)
    }

    private func pressed() {
        if let field = NSApp.keyWindow?.firstResponder as? ExitShortcutRecorder, field.recording {
            field.finish()
            field.owner?.refresh(conflict: field !== recorder)
        } else if let recorder, recorder.recording { recorder.finish() }
        else if isRegistered { onExit?() }
    }

    @discardableResult func save(_ candidate: Binding) -> Bool {
        guard candidate.isValid else { return false }
        let layout = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue()
        guard !candidate.reservedForMenu(in: layout), !conflicts(candidate) else { refresh(conflict: true); return false }
        if candidate != binding || !isRegistered {
            // Acquire before releasing the previous shortcut. Outside a session this is just a conflict check.
            guard let cancel = register(candidate, { [weak self] in self?.pressed() }) else {
                refresh(conflict: true)
                return false
            }
            release?()
            if active { release = cancel } else { cancel() }
            binding = candidate
            defaults.set(try? JSONEncoder().encode(candidate), forKey: action.preference)
        }
        refresh()
        onChange?()
        return true
    }

    static func shortcutGuide() -> NSTextField {
        let guide = NSTextField(wrappingLabelWithString: EnhancementText.t(
            "Hold at least two of Shift, Option, Command and Control, then press a letter or digit.",
            "按住 Shift、Option、Command、Control 中至少两个，再按字母或数字。"))
        guide.font = .systemFont(ofSize: 12)
        guide.textColor = .secondaryLabelColor
        guide.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        guide.setContentCompressionResistancePriority(.required, for: .vertical)
        return guide
    }

    func makeSettingsControl() -> NSView {
        let button = ExitShortcutRecorder(title: "", target: nil, action: nil)
        button.owner = self
        button.target = button
        button.action = #selector(ExitShortcutRecorder.toggle)
        button.bezelStyle = .rounded
        button.widthAnchor.constraint(equalToConstant: 128).isActive = true
        let reset = NSButton(title: EnhancementText.t("Reset", "恢复默认"), target: button,
                             action: #selector(ExitShortcutRecorder.reset))
        reset.bezelStyle = .rounded
        reset.widthAnchor.constraint(equalToConstant: 82).isActive = true
        let row = NSStackView(views: [button, reset])
        row.spacing = 6
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: 11)
        label.alignment = .center
        let stack = NSStackView(views: [row, label])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        stack.widthAnchor.constraint(equalToConstant: 216).isActive = true
        stack.heightAnchor.constraint(equalToConstant: 46).isActive = true
        label.widthAnchor.constraint(greaterThanOrEqualTo: button.widthAnchor).isActive = true
        recorder = button
        resetButton = reset
        hint = label
        refresh()
        if action != .exit {
            let toggle = NSSwitch()
            toggle.controlSize = .small
            toggle.state = enabled ? .on : .off
            toggle.target = self
            toggle.action = #selector(toggleEnabled(_:))
            toggle.setAccessibilityLabel(action == .game
                ? EnhancementText.t("Game controls shortcut", "游戏控制快捷键")
                : EnhancementText.t("Global window shortcut", "全局窗口补帧快捷键"))
            let control = NSStackView(views: [toggle, stack])
            control.spacing = 12
            return control
        }
        return stack
    }

    fileprivate func missingKey() {
        hint?.textColor = .systemRed
        hint?.stringValue = EnhancementText.t("No letter or digit received. Retry.", "未收到字母或数字，请换一组重试")
    }

    fileprivate func invalidKey(_ event: NSEvent) {
        let flags = event.modifierFlags
        hint?.textColor = .systemRed
        if flags.contains(.function) {
            hint?.stringValue = EnhancementText.t("Use a letter or digit without Fn", "请松开 Fn，使用字母或数字")
        } else if flags.intersection([.control, .shift, .option, .command]).rawValue.nonzeroBitCount < 2 {
            hint?.stringValue = EnhancementText.t("Hold at least two modifiers", "至少按住两个修饰键")
        } else {
            hint?.stringValue = EnhancementText.t("Use a letter or number", "最后请按字母或数字")
        }
    }

    fileprivate func refresh(conflict: Bool = false) {
        guard let recorder, let hint else { return }
        let recording = recorder.recording
        recorder.layoutChanged()
        recorder.isEnabled = enabled
        resetButton?.isEnabled = enabled && binding != action.initial
        let warning = conflict || (active && !isRegistered)
        hint.textColor = warning && !recording ? .systemRed : .secondaryLabelColor
        if !enabled {
            hint.stringValue = EnhancementText.t("Shortcut off", "快捷键已关闭")
        } else if recording {
            hint.stringValue = EnhancementText.t("Press together · Esc cancels", "同时按下组合键 · Esc 取消")
        } else if warning {
            hint.stringValue = EnhancementText.t("In use or unavailable. Try another.", "快捷键被占用或不可用，请换一组")
        } else if action == .window {
            hint.stringValue = EnhancementText.t("Click keys to change", "点按上方组合键可更改")
        } else if action == .game {
            hint.stringValue = EnhancementText.t("In game mode", "游戏增强时可用")
        } else {
            hint.stringValue = EnhancementText.t("Click to change", "点按更改快捷键")
        }
    }
}

private final class ExitShortcutRecorder: NSButton {
    weak var owner: EnhancementExitShortcut?
    private(set) var recording = false
    private var recordingMonitor: Any?
    private var awaitingKey = false
    isolated deinit {
        if let recordingMonitor { NSEvent.removeMonitor(recordingMonitor) }
    }
    override var acceptsFirstResponder: Bool { true }

    @objc func layoutChanged() {
        guard let owner else { return }
        title = recording ? EnhancementText.t("Press keys…", "请按组合键…") : owner.displayString
        let label = switch owner.action {
        case .exit: EnhancementText.t("Change stop shortcut", "更改退出快捷键")
        case .window: EnhancementText.t("Change window shortcut", "更改窗口补帧快捷键")
        case .game: EnhancementText.t("Change game controls shortcut", "更改游戏控制快捷键")
        }
        setAccessibilityLabel(label + " " + title)
    }

    @objc func toggle() {
        if recording { finish(); return }
        guard let window, window.makeFirstResponder(self) else { return }
        recording = true
        awaitingKey = false
        // Route key equivalents before the window and menu handle them.
        // Only the focused recorder in this app receives the event.
        recordingMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
            guard let self, self.recording, let window = self.window,
                  window.isKeyWindow, window.firstResponder === self,
                  event.window == nil || event.window === window else { return event }
            if event.type == .flagsChanged {
                let flags = event.modifierFlags.intersection([.control, .shift, .option, .command])
                if flags.rawValue.nonzeroBitCount >= 2 {
                    self.awaitingKey = true
                } else if flags.isEmpty && self.awaitingKey {
                    self.awaitingKey = false
                    self.owner?.missingKey()
                }
                return event
            }
            self.keyDown(with: event)
            return nil
        }
        NotificationCenter.default.addObserver(self, selector: #selector(finish),
            name: NSWindow.didResignKeyNotification, object: window)
        owner?.refresh()
    }

    @objc func finish() {
        guard recording else { return }
        recording = false
        if let recordingMonitor { NSEvent.removeMonitor(recordingMonitor) }
        recordingMonitor = nil
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        owner?.refresh()
    }

    @objc func reset() {
        finish()
        if let owner { owner.save(owner.action.initial) }
    }

    override func resignFirstResponder() -> Bool {
        finish()
        return super.resignFirstResponder()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard recording && event.type == .keyDown else { return super.performKeyEquivalent(with: event) }
        keyDown(with: event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard recording else { super.keyDown(with: event); return }
        guard !event.isARepeat else { return }
        awaitingKey = false
        if event.keyCode == kVK_Escape { finish(); return }
        guard let binding = EnhancementExitShortcut.Binding.recorded(event) else { owner?.invalidKey(event); return }
        finish()
        owner?.save(binding)
    }
}

/// Carbon delivers only registered combinations to the application's event target.
@MainActor private enum ExitHotKey {
    private static let signature: UInt32 = 0x4f444645 // ODFE
    private static var serial: UInt32 = 0
    private static var handler: EventHandlerRef?
    private static var actions: [UInt32: () -> Void] = [:]

    static func register(_ binding: EnhancementExitShortcut.Binding, pressed: @escaping () -> Void) -> (() -> Void)? {
        var symbolic: Unmanaged<CFArray>?
        if CopySymbolicHotKeys(&symbolic) == noErr,
           let shortcuts = symbolic?.takeRetainedValue() as? [[String: NSNumber]],
           shortcuts.contains(where: { $0["kHISymbolicHotKeyEnabled"]?.boolValue == true &&
                    $0["kHISymbolicHotKeyCode"]?.uint16Value == binding.code &&
                    $0["kHISymbolicHotKeyModifiers"]?.uint32Value == binding.modifiers }) { return nil }
        serial &+= 1
        let id = EventHotKeyID(signature: signature, id: serial)
        var ref: EventHotKeyRef?
        guard RegisterEventHotKey(UInt32(binding.code), binding.modifiers, id, GetApplicationEventTarget(),
                                 UInt32(kEventHotKeyExclusive), &ref) == noErr, let ref else { return nil }
        if handler == nil {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
                var key = EventHotKeyID()
                guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                    nil, MemoryLayout<EventHotKeyID>.size, nil, &key) == noErr else { return OSStatus(eventNotHandledErr) }
                return MainActor.assumeIsolated {
                    guard key.signature == ExitHotKey.signature, let action = ExitHotKey.actions[key.id] else { return OSStatus(eventNotHandledErr) }
                    action()
                    return noErr
                }
            }, 1, &spec, nil, &handler)
            guard status == noErr else { UnregisterEventHotKey(ref); return nil }
        }
        actions[id.id] = pressed
        return {
            actions.removeValue(forKey: id.id)
            UnregisterEventHotKey(ref)
            if actions.isEmpty, let installed = handler {
                RemoveEventHandler(installed)
                handler = nil
            }
        }
    }
}
