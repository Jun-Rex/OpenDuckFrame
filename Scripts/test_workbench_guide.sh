#!/bin/bash
# Isolated guide behavior and AppKit controls; no user preferences are changed.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT
cat > "$TEST_DIR/main.swift" <<'SWIFT'
import AppKit
@MainActor enum EnhancementText {
    static var chinese = true
    static func t(_ en: String, _ zh: String) -> String { chinese ? zh : en }
}
@main struct GuideTest {
    @MainActor static func main() {
        _ = NSApplication.shared
        let name = "app.openduckframe.guide-test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        precondition(WorkbenchGuidePreference.shouldShow(in: defaults))
        WorkbenchGuidePreference.complete(in: defaults)
        precondition(!WorkbenchGuidePreference.shouldShow(in: defaults))
        precondition(WorkbenchGuideStep.source.next == .frameGeneration)
        precondition(WorkbenchGuideStep.frameGeneration.next == .start)
        precondition(WorkbenchGuideStep.start.next == nil)
        var skipped = false
        var advanced = false
        func check(_ step: WorkbenchGuideStep, kind: String, running: Bool = false, shortcut: String? = nil, text: [String]) {
            let content = WorkbenchGuideContent(step: step, sourceKind: kind, alreadyRunning: running, shortcut: shortcut,
                skip: { skipped = true }, advance: { advanced = true })
            let view = content.view
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 328, height: 164),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            let fields = view.subviews.compactMap { $0 as? NSTextField }
            let strings = fields.map(\.stringValue)
            for phrase in text {
                precondition(strings.contains(where: { $0.contains(phrase) }), "Missing \(phrase) in \(strings)")
            }
            let buttons = view.subviews.compactMap { $0 as? NSButton }
            let skip = buttons.first { $0.identifier?.rawValue == "workbench.guide.skip" }!
            let next = buttons.first { $0.identifier?.rawValue == "workbench.guide.next" }!
            precondition(skip.title == EnhancementText.t("Skip", "跳过"))
            precondition(next.title == (step.next == nil ? EnhancementText.t("Done", "完成") : EnhancementText.t("Next", "下一步")))
            precondition(next.keyEquivalent == "\r" && !skip.frame.intersects(next.frame))
            let body = fields.last!
            let fullText = NSTextField(wrappingLabelWithString: body.stringValue)
            fullText.font = body.font
            fullText.preferredMaxLayoutWidth = body.frame.width
            precondition(body.frame.height >= fullText.intrinsicContentSize.height, "Clipped text: \(body.stringValue)")
            precondition(body.frame.minY > max(skip.frame.maxY, next.frame.maxY))
            precondition(fields[1].frame.width >= fields[1].intrinsicContentSize.width, "Clipped title: \(fields[1].stringValue)")
        }
        for zh in [false, true] {
            EnhancementText.chinese = zh
            check(.source, kind: "window", text: ["⌘F", zh ? "允许访问…" : "Allow Access…"])
            check(.source, kind: "file", text: zh ? ["拖进工作台", "无需录屏权限"] : ["Drop a video", "no Screen Recording access"])
            check(.source, kind: "display", text: [zh ? "显示器" : "display"])
            check(.frameGeneration, kind: "window", text: zh ? ["2× 补帧", "识别视频帧率", "缓冲"] : ["2× frame generation", "Detect video frame rate", "buffering"])
            check(.frameGeneration, kind: "file", text: ["24 FPS", "48 FPS", zh ? "显示帧率" : "Show FPS"])
            check(.frameGeneration, kind: "display", text: ["60 Hz"])
            check(.start, kind: "window", text: zh ? ["延迟增强", "增强所选窗口"] : ["Delayed Enhancement", "Enhance Selected Window"])
            check(.start, kind: "window", shortcut: "⌃⇧A", text: ["⌃⇧A", zh ? "再按一次停止" : "again to stop", zh ? "增强所选窗口" : "Enhance Selected Window"])
            for kind in ["display", "file"] {
                check(.start, kind: kind, text: ["Esc", zh ? "开始增强" : "Start Enhancement", zh ? "⌘回车" : "⌘Return"])
            }
            for kind in ["window", "display", "file"] {
                check(.start, kind: kind, running: true, text: zh ? ["应用更改", "停止增强"] : ["Apply Changes", "Stop Enhancement"])
            }
        }
        let content = WorkbenchGuideContent(step: .source, sourceKind: "window", alreadyRunning: false, shortcut: nil,
            skip: { skipped = true }, advance: { advanced = true })
        let buttons = content.view.subviews.compactMap { $0 as? NSButton }
        buttons.first(where: { $0.identifier?.rawValue == "workbench.guide.skip" })!.performClick(nil)
        buttons.first(where: { $0.identifier?.rawValue == "workbench.guide.next" })!.performClick(nil)
        precondition(skipped && advanced)
        print("Guide preferences, navigation and 26 bilingual source/state layouts passed")
    }
}
SWIFT
xcrun swiftc -parse-as-library "$ROOT/Apps/Mac/UI/Enhancement/WorkbenchOnboarding.swift" "$TEST_DIR/main.swift" -o "$TEST_DIR/test"
"$TEST_DIR/test"
