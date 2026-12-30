import AppKit

/// The range is in source seconds. Slow motion changes the output length, never this selection.
@MainActor final class ExportTrialRange: NSStackView, NSTextFieldDelegate {
    static let length = 10.0
    private let shortcuts = NSPopUpButton(frame: .zero, pullsDown: true)
    private let slider = NSSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let field = NSTextField()
    private let stepper = NSStepper()
    private let end = NSTextField(labelWithString: "")
    private let limit = NSTextField(labelWithString: "")
    private let beginning = NSTextField(labelWithString: "0:00")
    private let timeline = NSStackView()
    private var invalid = false
    private var source: URL?
    private(set) var duration = 0.0
    private(set) var start = 0.0
    private var last: Double { max(0, floor(duration - Self.length)) }
    var changed: (() -> Void)?
    var validationMessage: String? {
        guard invalid else { return nil }
        return EnhancementText.t("Enter a time from 0:00 to \(clock(last)).", "请输入 0:00 到 \(clock(last)) 之间的时间。")
    }

    init(button: NSButton) {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 6
        field.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        field.alignment = .center
        field.lineBreakMode = .byClipping
        field.delegate = self
        field.widthAnchor.constraint(equalToConstant: 86).isActive = true
        field.isAutomaticTextCompletionEnabled = false
        stepper.valueWraps = false
        stepper.increment = 1
        stepper.target = self
        stepper.action = #selector(adjust(_:))
        slider.target = self
        slider.action = #selector(adjust(_:))
        slider.isContinuous = true
        slider.altIncrementValue = 1
        shortcuts.target = self
        shortcuts.action = #selector(jump(_:))
        end.font = field.font
        for label in [beginning, limit] {
            label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            label.textColor = .secondaryLabelColor
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let controls = NSStackView(views: [shortcuts, field, stepper, end, spacer, button])
        controls.spacing = 8
        controls.setCustomSpacing(2, after: field)
        controls.alignment = .centerY
        for view in [beginning, slider, limit] as [NSView] { timeline.addArrangedSubview(view) }
        timeline.spacing = 8
        timeline.alignment = .centerY
        for row in [controls, timeline] {
            addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        }
        localize()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func localize() {
        shortcuts.removeAllItems()
        shortcuts.addItems(withTitles: [EnhancementText.t("Choose Clip", "选片段"),
                                        EnhancementText.t("Beginning", "片头"),
                                        EnhancementText.t("Middle", "中间"),
                                        EnhancementText.t("End", "片尾")])
        let title = EnhancementText.t("Trial start", "试片起点")
        field.toolTip = EnhancementText.t("Enter minutes:seconds or hours:minutes:seconds", "输入 分:秒 或 时:分:秒")
        slider.toolTip = EnhancementText.t("Drag to choose a start time", "拖动选择试片起点")
        for view in [slider, field, stepper] as [NSControl] { view.setAccessibilityLabel(title) }
        end.setAccessibilityLabel(EnhancementText.t("Trial end", "试片终点"))
    }

    func configure(source url: URL?, duration seconds: Double, enabled: Bool) {
        if source != url || duration != seconds {
            field.abortEditing()
            source = url
            duration = seconds
            slider.maxValue = max(1, last)
            stepper.maxValue = last
            limit.stringValue = clock(last)
            timeline.isHidden = last == 0
            select(floor(last / 2), notify: false)
        }
        for view in [slider, field, stepper, shortcuts] as [NSControl] {
            view.isEnabled = enabled && last > 0
        }
    }

    private func clock(_ value: Double) -> String {
        let t = Int(value)
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60)
                         : String(format: "%d:%02d", t / 60, t % 60)
    }

    static func seconds(_ text: String) -> Double? {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "：", with: ":")
            .split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var value = 0.0
        for (index, part) in parts.enumerated() {
            guard part.allSatisfy(\.isNumber), let number = Int(part), index == 0 || number < 60 else { return nil }
            value = value * 60 + Double(number)
        }
        return value
    }

    private func select(_ value: Double, notify: Bool = true) {
        let update = start != value || invalid
        invalid = false
        start = value
        field.textColor = .labelColor
        field.stringValue = clock(start)
        slider.doubleValue = start
        slider.setAccessibilityValueDescription(field.stringValue)
        stepper.doubleValue = start
        end.stringValue = "–  " + clock(min(duration, start + Self.length))
        if notify && update { changed?() }
    }

    @objc private func jump(_ sender: NSPopUpButton) {
        let index = sender.indexOfSelectedItem
        guard index > 0 else { return }
        field.abortEditing()
        select(index == 1 ? 0 : index == 2 ? floor(last / 2) : last)
    }

    @objc private func adjust(_ sender: NSControl) {
        field.abortEditing()
        select(sender.doubleValue.rounded())
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        if command == #selector(NSResponder.cancelOperation(_:)) {
            textView.string = clock(start)
        } else if command != #selector(NSResponder.insertNewline(_:)) {
            return false
        }
        window?.makeFirstResponder(nil)
        return true
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let value = Self.seconds(field.stringValue), value <= last else {
            invalid = true
            field.textColor = .systemRed
            changed?()
            return
        }
        select(value)
    }

    func commit() -> Bool {
        if field.currentEditor() != nil { window?.makeFirstResponder(nil) }
        return !invalid
    }
}
