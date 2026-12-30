// Appended to SPChrome.swift by test_player_fps_readout.sh so assertions see
// the real private playback controls. Only unrelated timeline services are stubbed.
struct SPDamageSpanRecord { var cls: Int32; var fromUs: Int64; var untilUs: Int64 }
struct SPDamageSnapshot { var generation: UInt64; var main: Data; var pending: Data }
struct SPThumbDustSnapshot {}
enum SPFeatures { static let enhancements = true }
enum SPTurboSpeed { static let holdThreshold = 0.5 }
enum SPTimelineStyleSettings {
    enum Style { case tide }
    static let style = Style.tide
    static let changed = Notification.Name("test.style")
}
@MainActor final class SPDustHost {
    static let enabled = false
    let layer = CALayer()
    func attach(to: NSView) {}
    func detach() {}
    func setSnapshot(_ snapshot: SPThumbDustSnapshot?, duration: Double) {}
    func setDamage(bands: [SPDamageBand], duration: Double) {}
    func setGeometry(bounds: CGRect, scale: CGFloat) {}
    func setSplit(_ position: CGFloat) {}
    func setVisible(_ visible: Bool) {}
    func pointerEntered(x: CGFloat) {}
    func pointerMoved(x: CGFloat) {}
    func pointerExited() {}
    func pressed(x: CGFloat) {}
    func released(hovering: Bool) {}
}

nonisolated(unsafe) private var motionTitle = "Motion+"

func L(_ key: String, _ args: CVarArg...) -> String {
    switch key {
    case "chrome.memc.title": return motionTitle
    case "chrome.memc.a11y.preparing": return "Preparing"
    case "chrome.a11y.unavailable": return "Unavailable"
    default: return key
    }
}

extension SPChromeView {
    func checkMotionLayout(_ presentation: MotionPresentation) {
        setMotionSmoothing(presentation)
        for width in [480, 512, 513, 540, 560, 640, 720, 780, 800, 960, 1440, 480] {
            layoutChrome(in: CGRect(x: 0, y: 0, width: width, height: 270))
            let chip = motionChip
            precondition(bounds.contains(playlistBtn.frame))
            for other in [chip, rateChip, fwdBtn, track, volSlider, curLabel, xdrChip] as [NSView] where !other.isHidden {
                precondition(!playlistBtn.frame.intersects(other.frame))
            }
            precondition(!chip.isHidden && chip.isEnabled == presentation.hasMedia)
            precondition((chip.state == .on) == (presentation.visualState == .on))
            precondition(chip.frame.minX >= fwdBtn.frame.maxX + SPM.gapIn)
            precondition(chip.frame.maxX + SPM.gapIn <= rateChip.frame.minX)
            if !xdrChip.isHidden { precondition(xdrChip.frame.maxX + SPM.gapIn <= chip.frame.minX) }
            precondition(chip.measuredTextWidth <= floor(chip.cell!.titleRect(forBounds: chip.bounds).width))
            let title = chip.attributedTitle.string
            if width == 480 { precondition(title.contains(motionTitle == "Motion+" ? "M+" : motionTitle) && !title.contains("fps")) }
            if width >= 540 { precondition(title.contains(motionTitle)) }
            if width >= 960 {
                switch presentation.visualState {
                case .preparing: precondition(title.contains("Preparing") && !title.contains("fps"))
                case .bypassed: precondition(title.contains("Unavailable") && !title.contains("fps"))
                case .on, .off: precondition(title.contains("fps") == (presentation.fpsReadout != nil))
                }
            }
        }
    }
}

@main struct PlayerMotionControlsTests {
    @MainActor static func main() {
        _ = NSApplication.shared
        let chrome = SPChromeView()
        chrome.isHidden = false
        func sample(requested: Bool = true, available: Bool = true, active: Bool = true,
                    bypassed: Bool = false, fps: Double = 47.8, coverage: Double = 0.95) -> MotionPresentation {
            MotionPresentation(hasMedia: true, requested: requested, available: available, active: active,
                               contentBypassed: bypassed, outputFPS: fps, sourceFPS: 24, coverage: coverage, status: "")
        }
        let measured = sample()
        precondition(measured.fpsReadout == "48" && measured.light == .green)
        precondition(measured.matchesControl(sample(fps: 48.1, coverage: 0.99)))
        precondition(!measured.matchesControl(sample(fps: 46.1)))
        precondition(!measured.matchesControl(sample(coverage: 0.89)))
        for invalid in [-1.0, 0, .nan, .infinity] { precondition(sample(fps: invalid).fpsReadout == nil) }
        let preparing = sample(active: false)
        let bypassed = sample(bypassed: true)
        precondition(preparing.visualState == .preparing && preparing.light == .orange)
        precondition(bypassed.visualState == .bypassed && bypassed.light == .red)
        precondition(bypassed.isMenuItemEnabled(tag: 0) && bypassed.isControlEnabled)
        let alternate = sample(requested: false, available: false, active: false)
        precondition(alternate.visualState == .off && alternate.isMenuItemEnabled(tag: 1))
        precondition(!MotionPresentation.idle.isMenuItemEnabled(tag: 1))
        for name in ["Motion+", "补帧"] {
            motionTitle = name
            for presentation in [MotionPresentation.idle, alternate, preparing, measured, sample(fps: -1), bypassed] {
                chrome.checkMotionLayout(presentation)
            }
        }
        var playback = PlayerCommandContext.empty
        playback.hasMedia = true
        playback.frameInterpolationAvailable = false
        precondition(PlayerCommandPolicy.resolve(.toggleFrameInterpolation, in: playback) == nil)
        playback.frameInterpolationRequested = true
        precondition(PlayerCommandPolicy.resolve(.toggleFrameInterpolation, in: playback) == .setFrameInterpolation(false))
        playback.frameInterpolationRequested = false
        playback.frameInterpolationAvailable = true
        precondition(PlayerCommandPolicy.resolve(.toggleFrameInterpolation, in: playback) == .setFrameInterpolation(true))
        print("Motion+ states, physical FPS readout and offscreen playback controls passed (480–1440 pt).")
    }
}
