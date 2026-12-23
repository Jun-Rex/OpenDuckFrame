import AppKit

@MainActor enum EnhancementText {
    static var chinese = false
    static func t(_ en: String, _ zh: String) -> String { chinese ? zh : en }
}

// The wrapper supplies the actual timeline and seek methods. No playback or file I/O.
@MainActor final class PlayerViewController {
    enum Command { case seekAbsolute(Double) }
    final class Core {
        enum State { case opening, ready, playing, paused, ended }
        var state = State.playing
        var position = 0.0
        var duration = 108.0
    }
    var core: Core? = Core()
    var hasVideoSession = true
    var playlistScanGeneration: UInt64 = 0
    var isScrubbing = false
    var seeks: [Double] = []
    private func perform(_ command: Command) {
        switch command { case .seekAbsolute(let time): seeks.append(time) }
    }

    // ACTUAL_PLAYER_METHODS
}

@main private struct ScrubberTests {
    @MainActor static func main() {
        _ = NSApplication.shared
        let player = PlayerViewController()
        let core = player.core!
        let view = WorkbenchScrubber(frame: NSRect(x: 0, y: 0, width: 275, height: 38))
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        let slider = view.subviews.compactMap { $0 as? NSSlider }.first!
        let labels = view.subviews.compactMap { $0 as? NSTextField }
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: slider.frame.midY),
                               modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                               clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)!
        }

        view.update(player: player)
        view.layoutSubtreeIfNeeded()
        precondition(!view.isHidden && labels.map(\.stringValue) == ["0:00", "−1:48"])
        precondition(labels.allSatisfy { !slider.frame.intersects($0.frame) })
        slider.mouseDown(with: mouse(.leftMouseDown, 90))
        slider.mouseDragged(with: mouse(.leftMouseDragged, 120))
        let preview = slider.doubleValue
        view.update(player: player)
        precondition(slider.doubleValue == preview && preview > 0, "Refresh overwrote the drag preview")
        slider.mouseDragged(with: mouse(.leftMouseDragged, 200))
        let target = slider.doubleValue
        precondition(player.seeks.isEmpty && target != preview, "Dragging must only preview")
        slider.mouseUp(with: mouse(.leftMouseUp, 200))
        precondition(player.seeks == [target], "Release must issue one precise seek")

        core.position = 3600
        core.duration = 7200
        core.state = .paused
        EnhancementText.chinese = true
        view.update(player: player)
        view.layoutSubtreeIfNeeded()
        precondition(slider.accessibilityLabel() == "播放进度")
        let knobX = (slider.cell as! NSSliderCell).knobRect(flipped: slider.isFlipped).midX
        slider.mouseDown(with: mouse(.leftMouseDown, knobX))
        slider.mouseUp(with: mouse(.leftMouseUp, knobX))
        precondition(player.seeks == [target], "Clicking the thumb must not jump")
        let right = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                     windowNumber: window.windowNumber, context: nil, characters: "\u{F703}",
                                     charactersIgnoringModifiers: "\u{F703}", isARepeat: false, keyCode: 124)!
        slider.keyDown(with: right)
        precondition(slider.accessibilityPerformDecrement() && slider.accessibilityPerformIncrement())
        precondition(player.seeks == [target, 3605, 3600, 3605], "Arrows and accessibility must step five seconds")

        player.seeks.removeAll()
        let other = PlayerViewController()
        slider.mouseDown(with: mouse(.leftMouseDown, 30))
        view.update(player: other) // Equal generation, different player.
        slider.mouseUp(with: mouse(.leftMouseUp, 220))
        precondition(player.seeks.isEmpty && other.seeks.isEmpty, "Seek crossed players")
        view.update(player: player)
        slider.mouseDown(with: mouse(.leftMouseDown, 30))
        player.playlistScanGeneration += 1 // Replaced before the next refresh.
        slider.mouseUp(with: mouse(.leftMouseUp, 220))
        precondition(player.seeks.isEmpty, "Seek crossed sessions")
        view.update(player: player)
        slider.mouseDown(with: mouse(.leftMouseDown, 30))
        view.update(player: nil)
        slider.mouseUp(with: mouse(.leftMouseUp, 220))
        precondition(view.isHidden && player.seeks.isEmpty, "Seek after close")
        for duration: Double in [0, -1, .nan, .infinity] {
            core.duration = duration
            view.update(player: player)
            precondition(view.isHidden, "Invalid duration must hide the control")
        }
        precondition(!window.isVisible)
        print("Workbench scrubber passed (drag, keyboard, accessibility, session changes and invalid durations).")
    }
}
