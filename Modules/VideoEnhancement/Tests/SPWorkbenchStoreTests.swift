enum AppLanguage { static var current: String? { nil }; static func effectiveLanguage(for code: String?) -> String? { "en" } }
// Simulate runtime API availability without depending on the test Mac's GPU.
enum VTLowLatencyFrameInterpolationConfiguration { static var isSupported = false }
// The shared rule has its own test (test_display_match.sh). This stands in for it here.
func SPDisplayMatchRate(_ fps: Double, _ hz: Double, _ ratio: Double, _ n: inout Int64, _ d: inout Int64) -> Bool {
 guard let divisor = (1...8).first(where: { hz / Double($0) / fps <= ratio * 1.01 }), hz / Double(divisor) / fps >= 1.98 else { return false }
 n = Int64(hz); d = Int64(divisor); return true
}

// Execute the production handler's size-selection section with control values,
// without opening windows or writing a live profile.
private struct SizePopup {
 var indexOfSelectedItem: Int
 mutating func selectItem(at index: Int) { indexOfSelectedItem = index }
}
private final class SourceSizeControls {
 var scalePopup = SizePopup(indexOfSelectedItem: 1)
 var sourceWindowPopup = SizePopup(indexOfSelectedItem: 2)
 var sourceKindControl = (selectedSegment: 0, unused: 0)
 var scaleSwitch = (state: NSControl.StateValue.on, unused: 0)
 var profile = EnhancementProfile()
 var outputSize: (Int, Int)?
 func selectOutputSize(_ width: Int, _ height: Int) { outputSize = (width,height) }
 func changeSourceSize() {
  // ACTUAL_SOURCE_WINDOW_CONTROL_CHANGE
 }
}

// Feed the counters of a real session as they are published, read by a timer of its own, and collect what the start reports.
private func outcomes(_ stats: [String: Any], original: Double, synthetic: Double, planned: Double = 0, late: Double = 0,
                      seconds: Double = 20, automatic: Bool = true) -> [LiveOutcome.Result] {
 var outcome = LiveOutcome(), results: [LiveOutcome.Result] = []
 for step in 0...Int(seconds * 5) {
  let now = 100 + Double(step) / 5
  // A snapshot waits up to one timer period before it is read, and is sometimes read twice.
  let receipt = 100 + Double(Int((now - 100) / 0.23)) * 0.23, t = receipt - 100
  var counted = stats
  counted["epochPhysicalSource"] = Int(original * t); counted["epochPhysicalSynthetic"] = Int(synthetic * t)
  counted["epochScheduled"] = Int(planned * t); counted["epochDeadline"] = Int(late * t)
  if let result = outcome.observe(counted, receipt: receipt, automatic: automatic) { results.append(result) }
 }
 return results
}

private func checkOutcomes() {
 func near(_ result: LiveOutcome.Result?, _ from: Int, _ to: Int) -> Bool {
  guard case let .raised(a, b) = result else { return false }
  return a == from && abs(b - to) <= 1
 }
 let movie: [String: Any] = ["automaticVideoCadence": true, "detectedVideoFPS": 24, "displayRefreshHz": 60.0]
 // A 24 FPS movie on a 60 Hz display rarely shows an original at its own moment.
 precondition(near(outcomes(movie, original: 12, synthetic: 48).first, 24, 60))
 // The measured rate is reported even when it misses the target.
 precondition(near(outcomes(movie, original: 20, synthetic: 21, planned: 36, late: 15).first, 24, 41))
 let fast: [String: Any] = ["automaticVideoCadence": true, "fastVideoFPS": 60, "fastVideoMultiplier": 2, "displayRefreshHz": 120.0]
 precondition(near(outcomes(fast, original: 60, synthetic: 60).first, 60, 120))
 // Nothing to add: the display is full, or the settings stop there.
 var full = fast
 full["fastVideoMultiplier"] = 1; full["nativeBudgetActive"] = true; full["displayRefreshHz"] = 60.0
 precondition(outcomes(full, original: 60, synthetic: 0).first == .enough(60, fillsDisplay: true))
 full["displayRefreshHz"] = 120.0
 precondition(outcomes(full, original: 60, synthetic: 0).first == .enough(60, fillsDisplay: false))
 let game: [String: Any] = ["overlayInputEstimateFPS": 60.2, "displayRefreshHz": 120.0]
 precondition(near(outcomes(game, original: 60, synthetic: 58, planned: 60, automatic: false).first, 60, 118))
 precondition(outcomes(game, original: 60, synthetic: 0, automatic: false).first == .enough(60, fillsDisplay: false))
 // Without a movie rate there is no "from". Wait for one first.
 let page: [String: Any] = ["automaticVideoCadence": true, "displayRefreshHz": 60.0]
 precondition(outcomes(page, original: 30, synthetic: 30, seconds: 6).isEmpty)
 if case let .added(count, to) = outcomes(page, original: 30, synthetic: 30).first { precondition(abs(count - 30) <= 1 && abs(to - 60) <= 1) }
 else { preconditionFailure("Frames added to a picture without a movie rate") }
 // A paused picture says so once, also while identical frames keep arriving. Cursor-sized changes blame nobody.
 precondition(outcomes(movie, original: 0, synthetic: 0) == [.still])
 precondition(outcomes(page, original: 3.8, synthetic: 0) == [.still])
 precondition(outcomes(page, original: 10, synthetic: 0).isEmpty)
 // Too much work, seen twice in a row. An output that stopped while work piles up isn't a still picture.
 var heavy = movie
 heavy["rateBudgetLimit"] = "compute"
 precondition(outcomes(heavy, original: 24, synthetic: 0, planned: 36, seconds: 4.5).isEmpty)
 precondition(outcomes(heavy, original: 24, synthetic: 0, planned: 36).first == .behind)
 precondition(outcomes(movie, original: 24, synthetic: 0, planned: 36, late: 30).first == .behind)
 precondition(outcomes(movie, original: 2, synthetic: 0, planned: 36, late: 36).first == .behind)
 // Some frames were added without a net gain. That isn't "nothing".
 if case let .added(count, to) = outcomes(game, original: 54, synthetic: 6, planned: 60, late: 54, automatic: false).first { precondition(abs(count - 6) <= 1 && abs(to - 60) <= 1) }
 else { preconditionFailure("A few added frames") }
 // Nor is a single frame in two seconds.
 precondition(outcomes(movie, original: 24, synthetic: 0.48, planned: 36, late: 30).isEmpty)
 // Blame needs two stretches in a row: a gap or another source rate starts over.
 func slow(gap: Double = 0, then fps: Double = 60) -> LiveOutcome.Result? {
  var outcome = LiveOutcome(), result: LiveOutcome.Result?
  for step in 0...21 {
   let late = step > 12, t = Double(step) * 0.25
   result = result ?? outcome.observe(["overlayInputEstimateFPS": late ? fps : 60.0, "displayRefreshHz": 120.0, "rateBudgetLimit": "compute",
                                       "epochPhysicalSource": step * 15, "epochPhysicalSynthetic": 0],
                                      receipt: 1 + t + (late ? gap : 0), automatic: false)
  }
  return result
 }
 precondition(slow() == .behind && slow(then: 61) == .behind && slow(gap: 1) == nil && slow(then: 30) == nil)
 // Unknown original rate: never pass off the display's as the picture's.
 var unknown: [String: Any] = ["nativeBudgetActive": true, "displayRefreshHz": 120.0]
 precondition(outcomes(unknown, original: 60, synthetic: 0, automatic: false).isEmpty)
 unknown["overlayInputEstimateFPS"] = 60.0
 precondition(outcomes(unknown, original: 60, synthetic: 0, automatic: false).first == .enough(60, fillsDisplay: false))
 // Nothing is claimed without presentation times.
 var untimed = movie
 untimed["outputPresentationUntimed"] = true
 precondition(outcomes(untimed, original: 0, synthetic: 0).isEmpty)
 // Time spent hidden, before a new plan, or before the movie rate was known never counts.
 var outcome = LiveOutcome()
 func at(_ t: Double, _ shown: Int, fps: Int = 24, config: UInt64 = 1) -> LiveOutcome.Result? {
  outcome.observe(["automaticVideoCadence": true, "detectedVideoFPS": fps, "displayRefreshHz": 120.0, "configVersion": config,
                   "epochPhysicalSource": 0, "epochPhysicalSynthetic": shown], receipt: t, automatic: true)
 }
 precondition(at(1, 0) == nil && at(2, 30) == nil)
 outcome.pause()
 precondition(at(10, 30) == nil && at(11, 60) == nil && at(12, 90) == nil && at(12.9, 117) == nil)
 precondition(at(13, 0, config: 2) == nil && at(14, 30, config: 2) == nil && at(14.9, 57, config: 2) == nil)
 precondition(at(15, 60, config: 2) == .raised(from: 24, to: 30))
 // Nor does a stretch without news.
 outcome = LiveOutcome()
 precondition(at(1, 0) == nil && at(2, 60) == nil && at(3, 120) == nil && at(4.5, 120) == nil && at(5.5, 180) == nil)
 precondition(at(6.5, 240) == .raised(from: 24, to: 60))
 outcome = LiveOutcome()
 precondition(at(1, 0, fps: 0) == nil && at(2, 80, fps: 0) == nil && at(3, 160, fps: 0) == nil && at(3.8, 224, fps: 0) == nil && at(3.9, 232) == nil)
 precondition(at(4.4, 272) == nil && at(5.4, 392) == nil && at(6.3, 500) == nil && at(6.4, 512) == .raised(from: 24, to: 120))
 for result in [LiveOutcome.Result.raised(from: 24, to: 60), .added(30, to: 60), .enough(60, fillsDisplay: true),
                .enough(60, fillsDisplay: false), .still, .behind] {
  for window in [true, false] {
   precondition(!result.text(window: window, chinese: true).contains("%") && !result.text(window: window, chinese: false).isEmpty)
  }
 }
 precondition(LiveOutcome.Result.raised(from: 24, to: 60).text(window: true, chinese: true) == "已从每秒 24 帧补到 60 帧")
}

// Exercise the production action-state logic without creating an app window.
@MainActor private final class WorkbenchActionControls {
 final class Button {
  var keyEquivalent = ""
  var bezelColor: NSColor?
  var contentTintColor: NSColor?
  var isHidden = false
  var isEnabled = true
  var title = ""
  var toolTip: String?
 }
 struct Capture {
  var running = false
  var paused = false
  var captureCapFPS = 0
  var target: Int?
  var currentGeneration: UInt64 = 1
 }
 struct Plan {
  var interpolationActive = false
  var scaleActive = false
  var sourceDetailPreserved = false
  var scaleNote = ""
  var committed = false
  var unavailableReason: String? = ""
  var engineID: String? = "rife.metal", modelID: String? = "rife-v4.25", scaleEngineID: String? = "apple.low-sr"
  var outputWidth = 0, outputHeight = 0
  var configVersion: UInt64 = 1
 }
 struct Processor {
  var resolvedPlan = Plan()
 }
 final class Player {
  var workbenchMotionPlusActive = false
  var workbenchSourceFPS: Double = 24
  var workbenchReducedFPS = 0.0
  var workbenchIsPlaying = true
  var workbenchPlaybackEnded = false
  var workbenchMotionPlusRequested = false
  var workbenchFileLanczosActive = false
  var workbenchFileScalerID = ""
  var workbenchSourceSize = (1920, 1080)
  var workbenchFileLanczosSize = (0, 0)
  var workbenchSourceDetailPreserved = false
  var workbenchScaleTooSlow = false
  var workbenchScalerRetrying = false
 }
 var fileScaleFailure = ""
 var fileScaleNote: String {
  // ACTUAL_FILE_SCALE_NOTE
 }
 var fileRateNote = ""
 var fileRate: RateRequest?
 final class Label {
  var stringValue = ""
  var textColor: NSColor?
  var toolTip: String?
  var isHidden = false
 }
 var profile = EnhancementProfile()
 var applied = EnhancementProfile()
 var capture = Capture()
 var processor = Processor()
 var activeSourceKind = ""
 var filePlayer: Player?
 var fileOutputPlayer: Player?
 var fileApplyError = ""
 let statusIcon = NSImageView()
 var windowSelectionList: (hasWindowAccess: Bool, unused: Bool)?
 var filePreparing = false
 var hasPendingFormChanges = false
 var pendingApply: EnhancementProfile?
 var fileApplied: EnhancementProfile?
 var liveApplyFailure = ""
 var failure: (en: String, zh: String, detail: String)?
 var lastStats: [String: Any] = [:]
 var lastStatsReceipt: TimeInterval = 0
 var countdown = EnhancementCountdown()
 var sourceWindowPreparing = false
 var delayedWindowSelection = false
 var startImmediatelyAfterPreparation = false
 var startButton: Button? = Button()
 var delayedStartButton: Button? = Button()
 var stopButton: Button? = Button()
 var qualityReportButton: Button? = Button()
 var quickWindowKey: String?
 var quickReturnName: String?
 var awaitingView = false
 var selectedAppName = "Chrome"
 var statusLabel = Label()
 let rateSummary = Label()
 let footerStack = NSStackView()
 var planLabel = Label(), sizeChainLabel = Label(), fileLimitLabel = Label()
 var selectedStarts = 0
 var delayedStarts = 0
 var cancellations = 0
 var stops = 0
 var sourceChoices = 0

 func selectedFilePlayer() -> Player? { filePlayer }
 var matchingGameSource = true
 func mouseSettingsMatch(_ profile: EnhancementProfile) -> Bool { matchingGameSource }
 var outputHz = 60
 func updateRateSummary() {
  // ACTUAL_RATE_SUMMARY
 }
 func fileStatus() -> String { "" }
 func updateAirBetaStatus(_ stats: [String: Any]) {}
 func updateWindowOptimizationStatus(_ stats: [String: Any]) {}
 static func engineDisplayName(_ engine: String, model: String) -> String {
  // ACTUAL_ENGINE_DISPLAY_NAME
 }
 func refreshPlanLabel() {
  // ACTUAL_REFRESH_PLAN_LABEL
 }
 var hasSelectedSource: Bool {
  // ACTUAL_SELECTED_SOURCE
 }
 var isEnhancing: Bool {
  // ACTUAL_IS_ENHANCING
 }
 func presentActions(selected: Bool, running: Bool) {
  // ACTUAL_WORKBENCH_PRESENTATION
 }
 func refreshActions() {
  // ACTUAL_WORKBENCH_ACTIONS
 }
 func cancelCountdown() { cancellations += 1; countdown.cancel(); delayedWindowSelection = false; startImmediatelyAfterPreparation = false }
 func stop() { stops += 1; pendingApply = nil }
 func startSelectedSource() { selectedStarts += 1 }
 func chooseCurrentKind() { sourceChoices += 1 }
 func beginDelayedWindowSelection() { delayedStarts += 1 }
 func triggerStart() {
  // ACTUAL_START_HANDLER
 }
 func triggerDelayedStart() {
  // ACTUAL_DELAY_HANDLER
 }
 func hasChanges(relativeTo baseline: EnhancementProfile) -> Bool {
  // ACTUAL_FORM_DIFFERENCE
  return formDiffers
 }
}


@main struct TestRunner {
 @MainActor static func liveLooks() throws {
  let ui = WorkbenchActionControls()
  ui.profile.interpolationEnabled = false
  ui.profile.scaleEnabled = false
  precondition(ui.profile.liveLook == nil && !ui.profile.hasEnhancement)
  let look = LiveLook(enabled: true, crt: true, scanlines: true, grid: true, sharpness: 37, hdr: true)
  ui.profile.liveLook = look
  let encoded = try JSONEncoder().encode(ui.profile)
  var restored = EnhancementProfileStore.decode(encoded, fallbackName: "Effects")!
  precondition(restored.hasLiveLook && restored.hasEnhancement && restored.liveLook == look)
  restored.sourceKind = "file"
  precondition(!restored.hasLiveLook && !restored.hasEnhancement)
  restored.sourceKind = "display"
  precondition(restored.hasLiveLook && restored.liveLook == look)
  restored.liveLook?.enabled = false
  precondition(!restored.hasEnhancement && restored.liveLook?.sharpness == 37)
  precondition(!LiveLook(enabled: true, sharpness: -1).active && LiveLook(sharpness: 120).strength == 100)
  applyDefaultPreset(&restored)
  precondition(restored.liveLook == nil)

  ui.capture.running = true
  ui.refreshPlanLabel()
  precondition(!ui.isEnhancing && ui.planLabel.stringValue.contains("Pending Picture effects"))
  ui.applied = ui.profile
  ui.processor.resolvedPlan.committed = true
  ui.refreshPlanLabel()
  precondition(ui.isEnhancing && !ui.hasPendingFormChanges && ui.planLabel.stringValue.contains("Active Picture effects"))
  ui.profile.liveLook?.sharpness = 10
  ui.refreshPlanLabel()
  precondition(ui.hasPendingFormChanges)
  ui.statusLabel.stringValue = "Picture effects on"
  ui.profile.liveLook?.enabled = false
  ui.applied = ui.profile
  ui.refreshPlanLabel()
  precondition(!ui.isEnhancing && ui.statusLabel.stringValue == "Previewing the original")
 }

 /// The frame rate follows the tier until it is chosen by hand, and both survive saving.
 @MainActor static func tiers() throws {
  func saved(_ profile: EnhancementProfile, without key: String? = nil) throws -> EnhancementProfile {
   var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(profile)) as! [String: Any]
   if let key { object.removeValue(forKey: key) }
   return EnhancementProfileStore.decode(try JSONSerialization.data(withJSONObject: object), fallbackName: "tier")!
  }
  func mac(_ cores: Int, _ family: Int, _ memory: Int) -> PerformanceTier { .init(MacCapability(gpuCores: cores, gpuFamily: family, memoryGB: memory)) }
  precondition([mac(8, 7, 8), mac(10, 8, 16), mac(10, 9, 16), mac(0, 0, 64)] == Array(repeating: .low, count: 4), "Base M1 to M4 and unknown graphics are low")
  precondition([mac(14, 7, 16), mac(10, 10, 16), mac(20, 9, 48), mac(32, 7, 64), mac(40, 10, 16)] == Array(repeating: .medium, count: 5))
  precondition([mac(30, 8, 32), mac(40, 9, 48), mac(40, 10, 128), mac(80, 11, 256)] == Array(repeating: .high, count: 4))
  for (tier, hz, rate) in [(PerformanceTier.low, 120.0, 2), (.medium, 120, 2), (.high, 60, 2), (.high, 120, 4)] {
   PerformanceTier.testTier = tier
   let fresh = EnhancementProfile(), shown = fresh.rate(onDisplayHz: hz)
   precondition(fresh.tierID == "auto" && shown == .multiplier(rate) && fresh.startsLight == (tier == .low))
   var same = fresh
   same.pickRate(shown, shown: shown); LiveEngineSelection.normalize(&same)
   precondition(same == fresh, "Reading the controls back is not a choice")
   var hand = fresh
   hand.pickRate(.multiplier(rate == 4 ? 2 : 4), shown: shown); LiveEngineSelection.normalize(&hand)
   let reopened = try saved(hand)
   precondition(hand.tierID == "custom" && reopened == hand, "A rate chosen by hand must survive on any Mac")
   precondition(hand.rate(onDisplayHz: 60) == .multiplier(rate == 4 ? 2 : 4), "A rate chosen by hand is not reinterpreted")
   var scaled = fresh
   scaled.scaleEnabled = true
   precondition(scaled.rate(onDisplayHz: hz) == .multiplier(2), "4× is for unscaled output, wherever scaling is turned on")
   precondition(fresh.followsDisplayRate == (tier == .high) && !scaled.followsDisplayRate && !hand.followsDisplayRate)
   precondition(fresh.rate(onDisplayHz: 60) == .multiplier(2), "A tier never asks for more than the display shows")
   var file = fresh
   file.sourceKind = "file"; LiveEngineSelection.normalize(&file)
   precondition(file.tierID == "auto" && file.rate(onDisplayHz: hz) == .multiplier(2) && !file.startsLight, "Local movies keep their own limit")
  }
  PerformanceTier.testTier = .high
  var old = EnhancementProfile()
  let updated = try saved(old, without: "tierID")
  precondition(updated.tierID == "auto" && updated.rate(onDisplayHz: 120) == .multiplier(4), "An untouched older profile starts to follow this Mac")
  PerformanceTier.testTier = .medium
  old.rate = .multiplier(4)
  let kept = try saved(old, without: "tierID")
  precondition(kept.tierID == "custom" && kept.rate(onDisplayHz: 60) == .multiplier(4), "An older 4× choice stays")
  for kind in ["window", "display", "file"] {
   var preset = EnhancementProfile()
   preset.sourceKind = kind
   for light in [false, true] {
    precondition(ScalerSelection.supportsDuo(efficient: light, realtime: true, metalFX: false))
    precondition(!ScalerSelection.supportsDuo(efficient: light, realtime: false, metalFX: false))
    precondition(ScalerSelection.supportsDuo(efficient: light, realtime: false, metalFX: true)
        == !light)
   }
   preset.applyDualPreset(efficient: false, metalFX: true)
   precondition(preset.matchesDisplay && !preset.canUseSpatialFallback)
   precondition(preset.selectedScaler == ScalerSelection.metalFX)
   precondition(preset.effectiveSRInput == 0)
   var spatialPreset = try saved(preset)
   precondition(spatialPreset == preset)
   spatialPreset.sourceKind = "file"
   precondition(spatialPreset.selectedScaler == ScalerSelection.metalFX)
   spatialPreset.selectedScaler = "apple.low-sr"
   let explicitFile = try saved(spatialPreset)
   precondition(explicitFile.selectedScaler == "apple.low-sr" && explicitFile.liveSpatialScaler == ScalerSelection.metalFX)
   precondition(!EnhancementProfileStore.isReplacedPreset(explicitFile,"preset:dual"))
   spatialPreset.sourceKind = "display"
   precondition(spatialPreset.selectedScaler == ScalerSelection.metalFX)
   spatialPreset.selectedScaler = "apple.low-sr"
   let manualApple = try saved(spatialPreset)
   precondition(manualApple.selectedScaler == "apple.low-sr")
   preset.applyDualPreset(efficient: false, metalFX: false)
   precondition(preset.matchesDisplay == (kind == "file"))
   precondition(preset.canUseSpatialFallback == (kind != "file"))
   precondition(preset.tierID == (kind == "file" ? "auto" : "custom") && preset.rate == .multiplier(2))
   let reopened = try saved(preset)
   precondition(reopened == preset)
   guard kind != "file" else { continue }
   for change: (inout EnhancementProfile) -> Void in [
    { $0.interpolationEnabled = false }, { $0.scaleEnabled = false }, { $0.tierID = "auto" },
    { $0.rate = .multiplier(4) }, { $0.interpolationEngineID = "rife.metal" }, { $0.interpolationEngineID = "apple.frc" },
    { $0.liveContent = .game }, { $0.liveContent = .other }, { $0.srInputPreset = 720 }, { $0.srInputPreset = 1080 },
    { $0.selectedScaler = "apple.video-sr" }, { $0.selectedScaler = ScalerSelection.metalFX },
    { $0.outputWidth = 2880; $0.outputHeight = 1620 }, { $0.efficientScaling = true }
   ] {
    var other = preset
    change(&other)
    precondition(!other.canUseSpatialFallback)
   }
   preset.tierID = "auto"
   let match = try saved(preset)
   precondition(match.matchesDisplay && !match.canUseSpatialFallback && match.effectiveSRInput == -1)
  }
  var light = EnhancementProfile(); light.applyDualPreset(efficient: true)
  precondition(light.lowLatencyProcessingPreset == 720 && light.effectiveSRInput == 480 && light.tierID == "auto")
 }

 @MainActor static func main() throws {
  var warm = EnhancementProfile()
  warm.sourceKind = "file"; warm.scaleEnabled = true
  warm.scaleEngineID = "apple.low-sr"; warm.interpolationEngineID = "apple.lowlatency"
  precondition(warm.canPrewarmFileAppleSR)
  warm.interpolationEnabled = false
  precondition(warm.canPrewarmFileAppleSR && !warm.canPrewarmFileInterpolation)
  warm.interpolationEnabled = true
  for kind in ["display", "window"] {
   var other = warm; other.sourceKind = kind
   precondition(!other.canPrewarmFileAppleSR && !other.canPrewarmFileInterpolation)
  }
  var manual = warm; manual.outputWidth = 1920; manual.outputHeight = 1080
  precondition(!manual.canPrewarmFileAppleSR)
  var efficient = warm; efficient.efficientScaling = true
  precondition(!efficient.canPrewarmFileAppleSR)
  var otherEngine = warm; otherEngine.interpolationEngineID = "rife.metal"
  precondition(!otherEngine.canPrewarmFileAppleSR && !otherEngine.canPrewarmFileInterpolation)
  var metalWarm = warm
  metalWarm.scaleEngineID = "metalfx.spatial"
  precondition(metalWarm.canPrewarmFileInterpolation && !metalWarm.canPrewarmFileAppleSR)
  metalWarm.scaleEnabled = false
  precondition(metalWarm.canPrewarmFileInterpolation && !metalWarm.canPrewarmFileAppleSR)
  metalWarm.interpolationEnabled = false
  precondition(!metalWarm.canPrewarmFileInterpolation && !metalWarm.canPrewarmFileAppleSR)
  warm.scaleEnabled = false; precondition(!warm.canPrewarmFileAppleSR)
  warm.scaleEnabled = true; warm.scaleEngineID = "apple.video-sr"
  precondition(!warm.canPrewarmFileAppleSR)

  PerformanceTier.testTier = .medium
  if #available(macOS 26.0, *) {
   VTLowLatencyFrameInterpolationConfiguration.isSupported = true
   try tiers()
   let appleDefault = EnhancementProfile()
   for kind in ["window", "display"] {
    for content in [LiveContent.video, .other] {
     var automatic = appleDefault
     automatic.sourceKind = kind; automatic.liveContent = content; automatic.scaleEnabled = true
     precondition(automatic.preservesLiveVideoDetail && automatic.preservesAppleSRInput)
     precondition(automatic.effectiveSRInput == -1 && automatic.manualSRInput == 0)
     var sized = automatic
     sized.outputWidth = 2560; sized.outputHeight = 1440
     precondition(sized.effectiveSRInput == 0 && sized.preservesAppleSRInput)
     let visibleInput = sized.effectiveSRInput
     sized.liveContent = .game
     sized.readScaler(engineIndex: 0, inputIndex: 0, displayedFor: kind, previousInput: visibleInput)
     precondition(sized.srInputPreset == -1 && sized.effectiveSRInput == 720)
     sized.liveContent = content
     sized.outputWidth = 0; sized.outputHeight = 0
     precondition(sized == automatic && sized.effectiveSRInput == -1)
     for cap in [0, 480, 720, 1080] {
      var manual = automatic; manual.srInputPreset = cap
      let restored = EnhancementProfileStore.decode(try JSONEncoder().encode(manual), fallbackName: "manual")!
      precondition(restored.srInputPreset == cap && restored.effectiveSRInput == cap && restored.manualSRInput == cap)
      precondition(restored.preservesAppleSRInput == (cap == 0))
     }
     for change: (inout EnhancementProfile) -> Void in [
      { $0.liveContent = .game }, { $0.liveContent = .predictiveGame }, { $0.interpolationEnabled = false },
      { $0.interpolationEngineID = "apple.frc" }, { $0.lowLatencyProcessingPreset = 720 }
     ] {
      var adaptive = automatic; change(&adaptive)
      precondition(!adaptive.preservesLiveVideoDetail && !adaptive.preservesAppleSRInput)
      precondition(adaptive.effectiveSRInput == -1 && adaptive.manualSRInput == 720)
     }
     var light = automatic; light.efficientScaling = true
     precondition(light.effectiveSRInput == 480 && !light.preservesAppleSRInput)
    }
   }
   var fileSR = appleDefault
   fileSR.sourceKind = "file"; fileSR.scaleEnabled = true; fileSR.srInputPreset = 720
   for enabled in [true, false] {
    fileSR.interpolationEnabled = enabled
    precondition(!fileSR.preservesLiveVideoDetail && fileSR.preservesAppleSRInput && fileSR.effectiveSRInput == 0)
    fileSR.efficientScaling = true
    precondition(!fileSR.preservesAppleSRInput && fileSR.effectiveSRInput == 480)
    fileSR.efficientScaling = nil
   }
   precondition(appleDefault.interpolationEngineID == "apple.lowlatency" && appleDefault.modelID == "vt.llfi.temporal.1"
     && appleDefault.interpolationQuality == "normal" && appleDefault.rate == .multiplier(2)
     && !appleDefault.scaleEnabled && appleDefault.usesAutomaticVideoCadence
     && appleDefault.effectiveCaptureLimit == 60 && appleDefault.lowLatencyProcessingPreset == 0)
   var reset = EnhancementProfile()
   reset.interpolationEngineID = "rife.metal"; reset.modelID = "rife-v4.25"; reset.interpolationQuality = "hq"
   reset.automaticVideoCadence = false; reset.lowLatencyProcessingPreset = 720
   reset.rate = .multiplier(4); reset.sourceKind = "display"; reset.captureLimit = "30"
   applyDefaultPreset(&reset)
   precondition(reset.interpolationEngineID == "apple.lowlatency" && reset.interpolationQuality == "normal"
     && reset.usesAutomaticVideoCadence && reset.rate == .multiplier(2) && reset.lowLatencyProcessingPreset == 0
     && reset.effectiveCaptureLimit == 60 && reset.captureLimit == "30")
   reset.sourceKind = "file"
   precondition(!reset.usesAutomaticVideoCadence && reset.effectiveCaptureLimit == 30)
   reset.sourceKind = "window"; reset.interpolationEnabled = false
   precondition(!reset.usesAutomaticVideoCadence && reset.effectiveCaptureLimit == 30)
   var savedODF = appleDefault
   savedODF.interpolationEngineID = "rife.metal"; savedODF.modelID = "rife-v4.25"; savedODF.interpolationQuality = "fast"
   let restoredODF = EnhancementProfileStore.decode(try JSONEncoder().encode(savedODF), fallbackName: "saved")!
   precondition(restoredODF.interpolationEngineID == "rife.metal" && restoredODF.modelID == "rife-v4.25",
     "Changing factory defaults must preserve an explicit saved ODF engine")
  }
  precondition(WorkbenchRate.segments(engine: "apple.lowlatency", source: "file", matching: false, game: true) == [2])
  precondition(WorkbenchRate.segments(engine: "apple.lowlatency", source: "file", matching: false) == [2] &&
               WorkbenchRate.segments(engine: "apple.lowlatency", source: "file", matching: true) == [WorkbenchRate.displayTag, 2])
  for source in ["display", "window"] {
   precondition(WorkbenchRate.segments(engine: "apple.lowlatency", source: source, matching: false, game: true) == [2,3,4])
   precondition(WorkbenchRate.segments(engine: "apple.lowlatency", source: source, matching: false) == [2,4] &&
                WorkbenchRate.segments(engine: "apple.lowlatency", source: source, matching: true) == [WorkbenchRate.displayTag, 2, 4])
  }
  for engine in ["rife.metal", "apple.frc"] {
   precondition(WorkbenchRate.segments(engine: engine, source: "file", matching: false) == [2,3,4,WorkbenchRate.fixedTag])
  }
  let film: [String: Any] = ["automaticVideoCadence": true, "detectedVideoFPS": NSNumber(value: 24), "overlayInputEstimateFPS": 3.89]
  precondition(WorkbenchRate.target(.multiplier(2), input: WorkbenchRate.liveInput(film, automatic: true)) == 48)
  precondition(WorkbenchRate.liveInput(film, automatic: false) == 3.89)
  precondition(WorkbenchRate.liveInput(["automaticVideoCadence": true,"detectedVideoFPS": 0, "overlayInputEstimateFPS": 59.73], automatic: true) == nil)
  // A snapshot without cadence metadata is a desktop estimate, even close to a film frame rate.
  precondition(WorkbenchRate.liveInput(["overlayInputEstimateFPS": 23.976], automatic: true) == nil)
  precondition(WorkbenchRate.liveInput(["overlayInputEstimateFPS": 23.976], automatic: false) == 23.976)
  precondition(WorkbenchRate.liveInput(["automaticVideoCadence": false, "detectedVideoFPS": 24,
      "overlayInputEstimateFPS": 60.0], automatic: true) == nil)
  precondition(WorkbenchRate.target(.multiplier(2), input: 23.976) == 47.952)
  precondition(WorkbenchRate.target(.multiplier(4), input: .nan) == nil)
  precondition(WorkbenchRate.target(.multiplier(2), input: nil) == nil)
  precondition(WorkbenchRate.target(.fixedFPS(numerator: 60000, denominator: 1001), input: nil) == 60000.0/1001.0)
  precondition(WorkbenchRate.fileAllows(.fixedFPS(numerator: 120, denominator: 1), input: 24))
  precondition(!WorkbenchRate.fileAllows(.fixedFPS(numerator: 144, denominator: 1), input: 24))
  precondition(WorkbenchRate.fileAllows(.fixedFPS(numerator: 120, denominator: 1), input: 24000.0 / 1001))
  checkOutcomes()
  // Work the engine turns away counts as missed. Pictures passed through on purpose do not.
  var picture = LiveHealth()
  picture.observe(["epochScheduled": 0], now: 1)
  picture.observe(["epochScheduled": 100, "epochTurnedAway": 15, "epochDeadline": 10, "pendingExpiredDrops": 10, "epochQueueDrops": 40], now: 4)
  precondition(picture.cause == .compute && picture.missed == 0.25)
  picture.reset()
  picture.observe(["epochScheduled": 0], now: 1)
  picture.observe(["epochScheduled": 100, "nativeBudgetSkippedPhases": 50], now: 4)
  precondition(picture.cause == .smooth && LiveHealth(missed: 0.1, latencyMs: 80).cause != .smooth)
  precondition(LiveHealth(missed: -1, latencyMs: 80).text(chinese: false) == "Latency 80 ms")
  var gameHealth = LiveHealth()
  var gameTimes: [String: Any] = ["captureToDisplayMedianMs": 55.0, "favorsLatency": true]
  gameHealth.observe(gameTimes, now: 1)
  precondition(gameHealth.latencyMs == nil)
  gameTimes["gameSourceToDisplayMs"] = 91.0
  gameHealth.observe(gameTimes, now: 2)
  precondition(gameHealth.text(chinese: true) == "原画上屏 91 毫秒")
  precondition(gameHealth.text(chinese: false) == "Original to screen 91 ms")
  for key in ["snapshotStale", "outputPresentationUntimed"] {
   gameTimes[key] = true
   gameHealth.observe(gameTimes, now: 3)
   precondition(gameHealth.latencyMs == nil)
   gameTimes[key] = nil
  }
  var missingOriginal = LiveHealth()
  gameTimes["epochScheduled"] = 20
  missingOriginal.observe(gameTimes, now: 0)
  gameTimes["epochScheduled"] = 100
  gameTimes["gameOriginalShortfall"] = true
  missingOriginal.observe(gameTimes, now: 3)
  precondition(missingOriginal.text(chinese: true) == "原画上屏 91 毫秒 · 部分原帧未上屏")
  precondition(missingOriginal.text(chinese: false) == "Original to screen 91 ms · Missed originals")
  for key in ["snapshotStale", "outputPresentationUntimed", "nativeBudgetActive"] {
   gameTimes[key] = true
   missingOriginal.observe(gameTimes, now: 3.1)
   precondition(!missingOriginal.text(chinese: false).contains("Missed originals"))
   gameTimes[key] = nil
  }
  gameTimes["epochScheduled"] = nil
  gameTimes["favorsLatency"] = false
  gameHealth.observe(gameTimes, now: 4)
  precondition(gameHealth.text(chinese: false) == "Latency 55 ms")
  picture.observe(["epochScheduled": 140, "intervalP95Ms": 16.7, "intervalMaxMs": 300.0], now: 4.5)
  precondition(picture.text(chinese: false) == "Longest gap 300 ms")
  picture.observe(["epochScheduled": 160, "intervalP95Ms": 66.7, "intervalMaxMs": 100.0], now: 5)
  precondition(picture.text(chinese: false) == "Smooth")
  picture.observe(["epochScheduled": 180, "intervalP95Ms": 16.7, "intervalMaxMs": 300.0, "outputPresentationUntimed": true], now: 5.1)
  precondition(!picture.text(chinese: false).contains("300"))
  picture.observe(["epochScheduled": 200, "epochDeadline": 20], now: 5.2)
  precondition(picture.cause == .compute && !picture.text(chinese: true).contains("算不过来"))
  precondition(WorkbenchRate.fileAllows(.multiplier(4), input: 24))
  VTLowLatencyFrameInterpolationConfiguration.isSupported = false
  let unsupported = EnhancementProfile()
  precondition(unsupported.interpolationEngineID == "rife.metal" && unsupported.interpolationQuality == "fast"
    && unsupported.rate == .multiplier(2) && !unsupported.automaticVideoCadence && unsupported.effectiveCaptureLimit == 0,
    "Unsupported OS/device must retain the available ODF-VFI factory default")
  for color in [NSColor.systemRed, NSColor.systemOrange] {
   let failedPreview = WorkbenchActionControls()
   failedPreview.capture.running = true
   failedPreview.statusLabel.stringValue = "Source preparation failed: permission required"
   failedPreview.statusLabel.textColor = color
   failedPreview.refreshPlanLabel()
   precondition(failedPreview.statusLabel.stringValue == "Source preparation failed: permission required"
     && failedPreview.statusLabel.textColor == color,
     "Periodic plan refresh must preserve source/preparation errors and warnings")
   failedPreview.failure = ("Source preparation failed", "来源没有准备好", "engine message")
   failedPreview.refreshPlanLabel()
   precondition(failedPreview.statusLabel.toolTip == "engine message", "Keep the engine message while its failure is showing")
   failedPreview.statusLabel.textColor = .labelColor
   failedPreview.statusLabel.stringValue = "Original preview"
   failedPreview.refreshPlanLabel()
   precondition(failedPreview.statusLabel.stringValue == "Previewing the original · Pending ODF-VFI X2",
     "A recovered raw preview must show enabled settings even when the form matches the baseline")
  }
  try liveLooks()
  let scalePreview = WorkbenchActionControls()
  scalePreview.capture.running = true
  scalePreview.profile.interpolationEnabled = false
  scalePreview.profile.scaleEnabled = true
  for scaler in ScalerSelection.ids {
   scalePreview.profile.scaleEngineID = scaler
   scalePreview.applied = scalePreview.profile
   scalePreview.refreshPlanLabel()
   let expected = "Previewing the original · Pending " + ScalerSelection.title(scaler)
   precondition(scalePreview.statusLabel.stringValue == expected && !scalePreview.hasPendingFormChanges,
     "Scale-only preview must name the enabled scaler and omit the disabled interpolation engine and rate")
  }
  scalePreview.profile.interpolationEnabled = true
  scalePreview.refreshPlanLabel()
  precondition(scalePreview.statusLabel.stringValue.contains("ODF-VFI X2 + " + ScalerSelection.title(scalePreview.profile.scaleEngineID)))
  scalePreview.profile.outputWidth = 3842
  scalePreview.profile.outputHeight = 2160
  scalePreview.refreshPlanLabel()
  precondition(scalePreview.statusLabel.stringValue == WorkbenchDimensionPolicy.advice,
               "A pending plan must not hide the reason its Apply button is disabled")
  scalePreview.profile.outputWidth = 0
  scalePreview.profile.outputHeight = 0
  scalePreview.refreshPlanLabel()
  precondition(scalePreview.statusLabel.stringValue.contains("Pending"))
  scalePreview.profile.interpolationEnabled = false
  scalePreview.profile.scaleEnabled = false
  scalePreview.applied = scalePreview.profile
  scalePreview.statusLabel.stringValue = "Original preview"
  scalePreview.refreshPlanLabel()
  precondition(!scalePreview.planLabel.stringValue.contains("Pending") && scalePreview.statusLabel.stringValue == "Original preview")
  for preparing in [true, false] {
   let waiting = WorkbenchActionControls()
   waiting.capture.running = true
   waiting.statusLabel.stringValue = "Starting or preparing"
   if preparing { waiting.pendingApply = waiting.profile }
   else { _ = waiting.countdown.begin() }
   waiting.refreshPlanLabel()
   precondition(waiting.statusLabel.stringValue == "Starting or preparing",
     "Pending-preview copy must not replace countdown or engine preparation")
  }
  let unselectedWindow = WorkbenchActionControls()
  unselectedWindow.refreshActions()
  precondition(unselectedWindow.startButton?.isEnabled == false && unselectedWindow.startButton?.isHidden == false)
  precondition(unselectedWindow.startButton?.title == "Enhance Selected Window")
  precondition(unselectedWindow.delayedStartButton?.isEnabled == true && unselectedWindow.delayedStartButton?.isHidden == false,
    "Delayed enhancement must remain available before a source is chosen")
  precondition(unselectedWindow.delayedStartButton?.title == "Delayed Enhancement · \(EnhancementDelayPreference.seconds(in: .standard))s")
  precondition(unselectedWindow.startButton?.bezelColor == nil && unselectedWindow.startButton?.keyEquivalent == "")
  precondition(unselectedWindow.delayedStartButton?.bezelColor == nil)
  unselectedWindow.windowSelectionList = (true, false)
  unselectedWindow.refreshActions()
  precondition(unselectedWindow.delayedStartButton?.bezelColor == .controlAccentColor)
  unselectedWindow.quickWindowKey = "⌃⇧A"
  unselectedWindow.refreshActions()
  precondition(unselectedWindow.statusLabel.stringValue.contains("⌃⇧A"))
  unselectedWindow.quickReturnName = "Chrome"
  unselectedWindow.refreshActions()
  precondition(unselectedWindow.statusLabel.stringValue == "Continues when you return to Chrome")
  precondition(unselectedWindow.stopButton?.isHidden == false && unselectedWindow.stopButton?.title == "Stop Enhancement")
  unselectedWindow.quickReturnName = nil
  unselectedWindow.quickWindowKey = nil
  unselectedWindow.refreshActions()
  precondition(!unselectedWindow.statusLabel.stringValue.contains("⌃⇧A"))
  let idleFile = WorkbenchActionControls()
  idleFile.profile.sourceKind = "file"
  idleFile.filePlayer = WorkbenchActionControls.Player()
  idleFile.profile.rate = .fixedFPS(numerator: 144, denominator: 1)
  idleFile.refreshActions()
  precondition(idleFile.startButton?.isEnabled == false && idleFile.statusLabel.stringValue.contains("5×"))
  idleFile.profile.rate = .fixedFPS(numerator: 60, denominator: 1)
  idleFile.refreshActions()
  precondition(idleFile.startButton?.isEnabled == true && idleFile.startButton?.keyEquivalent == "\r")
  precondition(idleFile.statusLabel.stringValue == "Playing · Original")
  idleFile.filePlayer?.workbenchIsPlaying = false
  idleFile.refreshActions()
  precondition(idleFile.statusLabel.stringValue == "Paused · Original")
  idleFile.filePlayer?.workbenchPlaybackEnded = true
  idleFile.refreshActions()
  precondition(idleFile.statusLabel.stringValue == "Playback finished")
  idleFile.profile.interpolationEnabled = false
  idleFile.refreshActions()
  precondition(idleFile.startButton?.isEnabled == false && idleFile.startButton?.keyEquivalent == "")
  unselectedWindow.triggerStart()
  precondition(unselectedWindow.sourceChoices == 1 && unselectedWindow.delayedStarts == 0,
    "The specified-window action must not silently switch to delayed selection")
  unselectedWindow.triggerDelayedStart()
  precondition(unselectedWindow.delayedStarts == 1)

  let selectedWindow = WorkbenchActionControls()
  selectedWindow.activeSourceKind = "window"
  selectedWindow.capture.target = 1
  selectedWindow.refreshActions()
  precondition(selectedWindow.startButton?.isEnabled == true && selectedWindow.delayedStartButton?.isEnabled == true,
    "Selecting a window must not remove the delayed action")
  precondition(selectedWindow.startButton?.isHidden == false && selectedWindow.delayedStartButton?.isHidden == false)
  selectedWindow.triggerStart()
  selectedWindow.triggerDelayedStart()
  precondition(selectedWindow.selectedStarts == 1 && selectedWindow.delayedStarts == 1,
    "Each action must invoke its own source-selection path")

  let selectedCountdown = WorkbenchActionControls()
  selectedCountdown.activeSourceKind = "window"
  selectedCountdown.capture.target = 1
  _ = selectedCountdown.countdown.begin(seconds: 3)
  selectedCountdown.refreshActions()
  precondition(selectedCountdown.startButton?.isEnabled == true && selectedCountdown.startButton?.title == "Cancel (3)",
    "The selected-window countdown must offer an explicit cancel action")
  precondition(selectedCountdown.delayedStartButton?.isEnabled == false)
  selectedCountdown.triggerStart()
  precondition(selectedCountdown.cancellations == 1 && !selectedCountdown.countdown.active)
  selectedCountdown.refreshActions()
  precondition(selectedCountdown.startButton?.isEnabled == true && selectedCountdown.startButton?.title == "Enhance Selected Window")

  let preparingWindow = WorkbenchActionControls()
  _ = preparingWindow.countdown.begin(seconds: 3)
  preparingWindow.sourceWindowPreparing = true
  preparingWindow.refreshActions()
  precondition(preparingWindow.startButton?.isEnabled == true && preparingWindow.startButton?.title == "Cancel")
  preparingWindow.triggerStart()
  precondition(preparingWindow.cancellations == 1)

  let pendingWindow = WorkbenchActionControls()
  pendingWindow.pendingApply = EnhancementProfile()
  pendingWindow.refreshActions()
  precondition(pendingWindow.startButton?.isEnabled == true && pendingWindow.startButton?.title == "Cancel",
    "A submitted start must stay cancellable while the engine prepares")
  precondition(pendingWindow.delayedStartButton?.isEnabled == false)
  pendingWindow.triggerStart()
  precondition(pendingWindow.stops == 1 && pendingWindow.pendingApply == nil)

  let countdownWindow = WorkbenchActionControls()
  let countdownTicket = countdownWindow.countdown.begin(seconds: 1)!
  countdownWindow.delayedWindowSelection = true
  countdownWindow.refreshActions()
  precondition(countdownWindow.delayedStartButton?.isEnabled == true && countdownWindow.delayedStartButton?.title == "Cancel")
  precondition(countdownWindow.startButton?.isEnabled == false)
  _ = countdownWindow.countdown.tick(countdownTicket)
  countdownWindow.refreshActions()
  precondition(countdownWindow.delayedStartButton?.isEnabled == true,
    "Cancel must remain available while source discovery is pending after zero")
  countdownWindow.delayedWindowSelection = false
  countdownWindow.startImmediatelyAfterPreparation = true
  countdownWindow.refreshActions()
  precondition(countdownWindow.delayedStartButton?.isEnabled == true && countdownWindow.delayedStartButton?.title == "Cancel")
  countdownWindow.triggerDelayedStart()
  precondition(countdownWindow.cancellations == 1 && countdownWindow.delayedStarts == 0,
    "The delayed action must cancel while preparing the selected window")

  let stoppedDisplay = WorkbenchActionControls()
  stoppedDisplay.profile.sourceKind = "display"
  stoppedDisplay.activeSourceKind = "display"
  stoppedDisplay.capture.target = 1
  stoppedDisplay.refreshActions()
  precondition(stoppedDisplay.hasSelectedSource && stoppedDisplay.startButton?.isEnabled == true,
    "A stopped display with a retained source must remain restartable")
  precondition(stoppedDisplay.delayedStartButton?.isHidden == true && stoppedDisplay.startButton?.title == "Start Enhancement")
  stoppedDisplay.capture.target = nil
  stoppedDisplay.refreshActions()
  precondition(stoppedDisplay.startButton?.isEnabled == false)

  for kind in ["window", "display"] {
   let preview = WorkbenchActionControls()
   preview.profile.sourceKind = kind
   preview.activeSourceKind = kind
   preview.capture.target = 1
   preview.capture.running = true
   preview.refreshActions()
   precondition(!preview.isEnhancing && preview.stopButton?.isHidden == false,
     "A source-only capture must remain stoppable before an engine commits or after preparation fails")
   precondition(preview.stopButton?.title == "Stop Capture",
     "Source-only capture must not be labeled as active enhancement")
   precondition(preview.startButton?.isHidden == false && preview.startButton?.isEnabled == true,
     "Showing Stop for source preview must preserve the enhancement start action")
   preview.pendingApply = preview.profile
   preview.refreshActions()
   precondition(preview.startButton?.title == "Cancel" && preview.stopButton?.isHidden == false)
   precondition(preview.stopButton?.title == "Stop Capture",
     "Pending engine preparation must not relabel source-only capture as enhancement")
   preview.capture.running = false
   preview.pendingApply = nil
   preview.refreshActions()
   precondition(preview.stopButton?.isHidden == true && preview.startButton?.isEnabled == true,
     "Stopping a preview must retain the source for restart")
  }

  let summary = WorkbenchActionControls()
  summary.profile.sourceKind = "window"
  summary.profile.interpolationEnabled = true
  summary.profile.interpolationEngineID = "apple.lowlatency"
  summary.profile.automaticVideoCadence = true
  summary.profile.rate = .multiplier(2)
  summary.updateRateSummary()
  precondition(!summary.rateSummary.isHidden && summary.rateSummary.stringValue == "Target Match display")
  summary.activeSourceKind = "window"
  summary.capture.running = true
  summary.processor.resolvedPlan.committed = true
  summary.processor.resolvedPlan.interpolationActive = true
  summary.lastStats = ["sourceGeneration": UInt64(1), "configVersion": UInt64(1), "automaticVideoCadence": true,
                       "detectedVideoFPS": 0, "overlayInputEstimateFPS": 60.0]
  summary.lastStatsReceipt = ProcessInfo.processInfo.systemUptime
  summary.updateRateSummary()
  precondition(summary.rateSummary.stringValue == "Target Match display · Detecting…")
  summary.lastStats["videoUsingCaptureTiming"] = true
  summary.updateRateSummary()
  precondition(summary.rateSummary.stringValue == "Target Match display")
  summary.lastStats["videoUsingCaptureTiming"] = false
  summary.lastStats["detectedVideoFPS"] = 24
  summary.updateRateSummary()
  precondition(summary.rateSummary.stringValue.contains("≈24 → 60 FPS"), "A movie follows the display's own rhythm")
  summary.lastStats["matchedTargetFPS"] = 48.0
  summary.updateRateSummary()
  precondition(summary.rateSummary.stringValue.contains("≈24 → 48 FPS"), "Live fallback matches the overlay")
  summary.hasPendingFormChanges = true
  summary.updateRateSummary()
  precondition(summary.rateSummary.stringValue.contains("≈24 → 60 FPS"), "Unapplied changes show the requested rate")
  summary.hasPendingFormChanges = false
  summary.lastStats.removeValue(forKey: "matchedTargetFPS")
  summary.profile.tierID = "custom"
  summary.profile.rate = .multiplier(4)
  summary.updateRateSummary()
  precondition(summary.rateSummary.stringValue.contains("≈24 → 96 FPS"))
  summary.capture.currentGeneration = 2
  summary.updateRateSummary()
  precondition(summary.rateSummary.stringValue == "Target 4×")
  summary.profile.interpolationEngineID = "apple.frc"
  summary.profile.rate = .fixedFPS(numerator: 60, denominator: 1)
  summary.updateRateSummary()
  precondition(summary.rateSummary.stringValue.contains("60 FPS"))
  summary.profile.interpolationEnabled = false
  summary.updateRateSummary()
  precondition(summary.rateSummary.isHidden)

  let live = WorkbenchActionControls()
  live.profile.sourceKind = "window"
  live.profile.interpolationEngineID = "apple.lowlatency"
  live.profile.automaticVideoCadence = true
  live.profile.scaleEnabled = true
  live.applied = live.profile
  live.activeSourceKind = "window"
  live.capture.target = 1
  live.capture.running = true
  live.capture.captureCapFPS = live.profile.effectiveCaptureLimit
  live.processor.resolvedPlan.committed = true
  live.processor.resolvedPlan.engineID = "apple.lowlatency"
  live.processor.resolvedPlan.interpolationActive = true
  live.processor.resolvedPlan.scaleActive = true
  live.lastStats = ["sourceGeneration": UInt64(1), "configVersion": UInt64(1), "pumpedInputSequence": UInt64(1),
                    "automaticVideoCadence": true, "detectedVideoFPS": 24]
  live.lastStatsReceipt = ProcessInfo.processInfo.systemUptime
  live.statusLabel.stringValue = "Capturing"
  live.refreshPlanLabel()
  precondition(live.statusLabel.stringValue == "Generating frames and upscaling",
               "A late capture callback must not describe an active plan as preview")
  let ordinary = live.applied
  live.applied.liveContent = .predictiveGame
  live.applied.selectedScaler = ScalerSelection.metalFX
  live.lastStats["predictionEnabled"] = true
  live.lastStats["predictedFrames"] = 999
  live.refreshActions()
  precondition(live.statusLabel.stringValue == "Waiting for predictable motion", "Lifetime generation is not current presentation")
  live.lastStats["recentPredictedPresented"] = 8
  live.lastStats["recentInterpolatedPresented"] = 4
  live.refreshActions()
  let recentGameFrames = "Last 2s · 8 predicted · 4 interpolated"
  precondition(live.statusLabel.stringValue == recentGameFrames)
  // A mixed 4× timeline stays at 4× while shedding interpolation work.
  // Cumulative skipped phases must not leave the warning on after recovery.
  let normalStats = live.lastStats
  live.applied.tierID = "custom"
  live.applied.rate = .multiplier(4)
  live.applied.predictionPercent = 50
  live.lastStats["favorsLatency"] = true
  live.lastStats["rateRequestedMultiplier"] = 4
  live.lastStats["rateEffectiveMultiplier"] = 4
  live.lastStats["gameMixedSkippedPhases"] = 30
  live.refreshActions()
  precondition(live.statusLabel.stringValue == recentGameFrames)
  live.lastStats["gameMixedRelief"] = true
  live.refreshActions()
  let relief = live.statusLabel.stringValue
  precondition(relief == "High load · Adding fewer frames")
  precondition(EnhancementText.translated(relief, chinese: true) == "负载较高，暂时减少插帧")
  live.lastStats["predictionEnabled"] = false
  live.refreshActions()
  precondition(live.statusLabel.stringValue == "Prediction stopped. Standard game interpolation resumed.")
  live.lastStats["predictionEnabled"] = true
  live.lastStats["rateEffectiveMultiplier"] = 2
  live.refreshActions()
  precondition(live.statusLabel.stringValue.contains("retry 4×"))
  live.lastStats["rateEffectiveMultiplier"] = 4
  live.lastStats["nativeBudgetActive"] = true
  live.processor.resolvedPlan.scaleActive = false
  live.refreshActions()
  precondition(live.statusLabel.stringValue == "Native frame rate")
  live.lastStats["nativeBudgetActive"] = false
  live.processor.resolvedPlan.scaleActive = true
  live.statusLabel.stringValue = "Preparation failed"
  live.statusLabel.textColor = .systemRed
  live.refreshActions()
  precondition(live.statusLabel.stringValue == "Preparation failed")
  live.statusLabel.textColor = .labelColor
  live.refreshActions()
  precondition(live.statusLabel.stringValue == relief)
  live.lastStats["gameMixedRelief"] = false
  live.refreshActions()
  precondition(live.statusLabel.stringValue == recentGameFrames)
  live.lastStats = normalStats
  live.applied = ordinary
  let timingSample: [String: Any] = ["gameProcessingMs": 3.2, "mouseToPresentMs": 18.5, "mouseMonitorActive": true]
  var recent = timingSample
  recent["gameSourceToDisplayMs"] = 87.1
  recent["gameSourceToDisplayP95Ms"] = 105.3
  recent["gameSourceSamples"] = 19
  precondition(GameFrameMetrics.text(recent, measure: false).contains("87.1 ms"))
  precondition(!GameFrameMetrics.text(recent, measure: false).contains("P95"))
  recent["gameSourceSamples"] = 20
  let timed = GameFrameMetrics.text(recent, measure: false)
  precondition(timed.contains("P95 105.3 ms") && timed.contains("3.2 ms") && !timed.contains("18.5 ms"))
  recent["snapshotStale"] = true
  precondition(GameFrameMetrics.text(recent, measure: true).isEmpty)
  recent["snapshotStale"] = false
  recent["outputPresentationUntimed"] = true
  precondition(GameFrameMetrics.text(recent, measure: true).isEmpty)
  precondition(GameFrameMetrics.text(timingSample, measure: true).contains("18.5 ms"))
  precondition(!GameFrameMetrics.text(timingSample, measure: false).contains("18.5 ms"))
  precondition(GameFrameMetrics.text(["mouseToPresentMs": -1.0, "mouseMonitorActive": true], measure: true).contains("No recent click"))
  precondition(GameFrameMetrics.text(["mouseToPresentMs": 18.5], measure: true).contains("Inactive"))
  let gameTranslationCount = EnhancementText.pairs.count
  for i in 0..<120 {
   _ = GameFrameMetrics.text(["gameProcessingMs": Double(i), "mouseToPresentMs": Double(i + 20), "mouseMonitorActive": true], measure: true)
  }
  precondition(EnhancementText.pairs.count == gameTranslationCount, "Live timing must not retain per-sample translations")
  live.applied.tierID = "custom"
  live.applied.srInputPreset = -1
  live.processor.resolvedPlan.scaleEngineID = ScalerSelection.metalFX
  live.refreshActions()
  precondition(live.statusLabel.stringValue == "Frame generation · MetalFX spatial upscaling")
  live.lastStats["nativeBudgetActive"] = true
  live.refreshActions()
  precondition(live.statusLabel.stringValue == "MetalFX spatial upscaling")
  live.lastStats.removeValue(forKey: "nativeBudgetActive")
  live.processor.resolvedPlan.scaleActive = false
  live.refreshActions()
  precondition(live.statusLabel.stringValue == "Frame generation on")
  live.awaitingView = true
  live.refreshActions()
  precondition(live.statusLabel.stringValue.hasPrefix("On. Switch to "))
  live.awaitingView = false
  live.refreshActions()
  live.processor.resolvedPlan.scaleActive = true
  live.applied.srInputPreset = 1080
  live.refreshActions()
  precondition(!live.statusLabel.stringValue.contains("MetalFX"))
  live.applied.srInputPreset = -1
  live.processor.resolvedPlan.scaleEngineID = "apple.low-sr"
  live.refreshActions()
  precondition(live.statusLabel.stringValue == "Generating frames and upscaling")
  live.applied = ordinary
  live.lastStats["detectedVideoFPS"] = 0
  live.refreshActions()
  precondition(live.statusLabel.stringValue == "Detecting frame rate…")
  live.lastStats["detectedVideoFPS"] = 24
  live.processor.resolvedPlan.scaleActive = false
  live.refreshActions()
  precondition(live.statusLabel.stringValue == "Frame generation on")
  live.lastStats["favorsLatency"] = true
  live.lastStats["rateRequestedMultiplier"] = 4
  live.lastStats["rateEffectiveMultiplier"] = 2
  live.refreshActions()
  precondition(live.statusLabel.stringValue.contains("retry 4×"))
  live.lastStats["rateRequestedMultiplier"] = 3
  live.refreshActions()
  precondition(live.statusLabel.stringValue.contains("retry 3×"))
  live.lastStats["rateRequestedMultiplier"] = 4
  live.lastStats["rateEffectiveMultiplier"] = 4
  live.refreshActions()
  precondition(live.statusLabel.stringValue == "Frame generation on")
  live.lastStats["nativeBudgetActive"] = true
  live.refreshActions()
  precondition(live.statusLabel.stringValue == "Native frame rate")
  live.processor.resolvedPlan.interpolationActive = false
  live.processor.resolvedPlan.scaleActive = true
  live.refreshActions()
  precondition(live.statusLabel.stringValue == "Upscaling")
  live.statusLabel.stringValue = "Waiting for a new frame"
  live.capture.currentGeneration = 2
  live.refreshActions()
  precondition(live.statusLabel.stringValue == "Waiting for a new frame")
  live.capture.currentGeneration = 1
  live.capture.paused = true
  live.statusLabel.stringValue = "Paused"
  live.refreshActions()
  precondition(live.statusLabel.stringValue == "Paused")
  live.capture.paused = false
  live.statusLabel.stringValue = "Preparation failed"
  live.statusLabel.textColor = .systemRed
  live.refreshActions()
  precondition(live.statusLabel.stringValue == "Preparation failed")
  live.statusLabel.textColor = .labelColor
  live.hasPendingFormChanges = true
  live.refreshActions()
  precondition(live.statusLabel.stringValue == "Changes not applied yet")

  let activeWindow = WorkbenchActionControls()
  activeWindow.activeSourceKind = "window"
  activeWindow.capture.target = 1
  activeWindow.capture.running = true
  activeWindow.processor.resolvedPlan.interpolationActive = true
  activeWindow.refreshActions()
  precondition(activeWindow.startButton?.isHidden == true && activeWindow.stopButton?.isHidden == false)
  precondition(activeWindow.stopButton?.title == "Stop Enhancement")
  precondition(activeWindow.delayedStartButton?.isHidden == false && activeWindow.delayedStartButton?.isEnabled == true,
    "Delayed selection must remain available while enhancing a window")
  activeWindow.hasPendingFormChanges = true
  activeWindow.refreshActions()
  precondition(activeWindow.startButton?.isHidden == false && activeWindow.stopButton?.isHidden == false)
  precondition(activeWindow.startButton?.title == "Apply Changes" && activeWindow.stopButton?.title == "Stop Enhancement")
  precondition(activeWindow.footerStack.orientation == .vertical && activeWindow.delayedStartButton?.isHidden == false)

  let activeDisplay = WorkbenchActionControls()
  activeDisplay.profile.sourceKind = "display"
  activeDisplay.capture.running = true
  activeDisplay.processor.resolvedPlan.scaleActive = true
  activeDisplay.refreshActions()
  precondition(activeDisplay.startButton?.isHidden == true && activeDisplay.stopButton?.title == "Stop Enhancement")
  precondition(activeDisplay.delayedStartButton?.isHidden == true)

  let protectedDisplay = WorkbenchActionControls()
  protectedDisplay.capture.running = true
  protectedDisplay.profile.sourceKind = "display"
  protectedDisplay.profile.scaleEnabled = true
  protectedDisplay.profile.interpolationEnabled = false
  protectedDisplay.applied = protectedDisplay.profile
  protectedDisplay.processor.resolvedPlan.sourceDetailPreserved = true
  protectedDisplay.refreshPlanLabel()
  precondition(!protectedDisplay.isEnhancing && protectedDisplay.planLabel.stringValue.contains("Pending"))
  protectedDisplay.processor.resolvedPlan.committed = true
  protectedDisplay.refreshPlanLabel()
  precondition(protectedDisplay.isEnhancing && !protectedDisplay.planLabel.stringValue.contains("Pending"))
  precondition(protectedDisplay.statusLabel.stringValue == "Original size · Upscaling skipped")
  precondition(protectedDisplay.startButton?.isHidden == true && protectedDisplay.stopButton?.title == "Stop Capture")
  protectedDisplay.processor.resolvedPlan.interpolationActive = true
  protectedDisplay.refreshPlanLabel()
  precondition(protectedDisplay.statusLabel.stringValue == "Frame generation · Original size")
  precondition(protectedDisplay.stopButton?.title == "Stop Enhancement")
  // Frame generation goes on when upscaling can't, and the status says why in either language.
  protectedDisplay.processor.resolvedPlan.scaleNote = "这台 Mac 跟不上这个尺寸的超分"
  protectedDisplay.refreshPlanLabel()
  precondition(protectedDisplay.statusLabel.stringValue == "Frame generation · This Mac can't upscale this size fast enough")
  precondition(protectedDisplay.planLabel.stringValue.contains("fast enough") && protectedDisplay.statusLabel.textColor != .systemRed)
  for note in ["这台 Mac 跟不上这个尺寸的超分", "这个画面尺寸不能超分", "超分做不出所选的输出尺寸，可改成自动",
               "这台 Mac 用不了所选的超分", "这种画面格式不能超分", "超分没能启动，可再试一次", "超分中途停了，可再试一次"] {
   precondition(EnhancementText.english(note) != note, "Missing English for \(note)")
   // A movie refreshes its status every second. The reason must stay.
   for original in [false, true] {
    precondition(EnhancementText.movieStatus(scaling: "", interpolating: true, originalSize: original, note: note).hasSuffix(EnhancementText.runtime(note)))
   }
  }
  precondition(EnhancementText.movieStatus(scaling: "", interpolating: true, originalSize: false, note: "") == "Frame generation on")
  precondition(EnhancementText.movieStatus(scaling: "", interpolating: false, originalSize: true, note: "") == "Original size · Upscaling skipped")
  precondition(EnhancementText.movieStatus(scaling: "Upscaling", interpolating: false, originalSize: false, note: "") == "Upscaling")

  // A near-24 FPS file may fit the display matcher's tolerance but exceed the player's 5× limit.
  let matchedMovie = WorkbenchActionControls()
  matchedMovie.profile.sourceKind = "file"
  matchedMovie.profile.interpolationEngineID = "apple.lowlatency"
  matchedMovie.profile.tierID = "high"
  matchedMovie.filePlayer = WorkbenchActionControls.Player()
  for (source, hz, expected) in [(23.9, 120, 60), (23.9, 240, 80), (24000.0 / 1001, 120, 120), (24.0, 120, 120),
                                 (60.0, 240, 240), (60.0, 300, 150)] {
   matchedMovie.outputHz = hz
   matchedMovie.filePlayer?.workbenchSourceFPS = source
   matchedMovie.updateRateSummary()
   precondition(matchedMovie.rateSummary.stringValue.hasSuffix("→ \(expected) FPS"), matchedMovie.rateSummary.stringValue)
  }
  matchedMovie.outputHz = 60
  matchedMovie.filePlayer?.workbenchSourceFPS = 25
  matchedMovie.profile.interpolationEnabled = true
  matchedMovie.profile.scaleEnabled = true
  matchedMovie.fileRate = .fixedFPS(numerator: 60, denominator: 1)
  matchedMovie.fileApplied = matchedMovie.profile
  matchedMovie.updateRateSummary()
  precondition(matchedMovie.rateSummary.stringValue.hasSuffix("25 → 60 FPS"))
  precondition(matchedMovie.fileScaleNote.isEmpty)
  matchedMovie.fileScaleFailure = "这个画面尺寸不能超分"
  precondition(matchedMovie.fileScaleNote == matchedMovie.fileScaleFailure)
  matchedMovie.fileScaleFailure = ""
  matchedMovie.filePlayer?.workbenchScaleTooSlow = true
  precondition(matchedMovie.fileScaleNote.contains("High load") && matchedMovie.fileScaleNote.contains("Favor detail"))
  matchedMovie.fileApplied?.tierID = "custom"
  precondition(!matchedMovie.fileScaleNote.contains("Favor detail") && matchedMovie.fileScaleNote.contains("Will retry"))
  matchedMovie.fileApplied = matchedMovie.profile
  matchedMovie.profile.filePriorityID = "quality"
  matchedMovie.updateRateSummary()
  precondition(matchedMovie.rateSummary.stringValue.hasSuffix("25 → 50 FPS"))
  precondition(matchedMovie.fileScaleNote.contains("Favor detail"), "A pending preference must not change the active status")
  matchedMovie.fileApplied = matchedMovie.profile
  matchedMovie.fileRate = .multiplier(2)
  precondition(!matchedMovie.fileScaleNote.contains("Favor detail") && matchedMovie.fileScaleNote.contains("Will retry"))
  matchedMovie.filePlayer?.workbenchScalerRetrying = true
  precondition(matchedMovie.fileScaleNote == "Retrying upscaling")
  matchedMovie.filePlayer?.workbenchScaleTooSlow = false
  matchedMovie.filePlayer?.workbenchScalerRetrying = false
  precondition(matchedMovie.fileScaleNote.isEmpty)
  matchedMovie.profile.tierID = "custom"
  matchedMovie.filePlayer?.workbenchSourceFPS = 23.9
  matchedMovie.updateRateSummary()
  precondition(matchedMovie.rateSummary.stringValue.hasSuffix("→ 47.8 FPS"))

  // A Mac that can't carry 24 to 60 says what it does instead, in the target and in the status.
  let slowMovie = WorkbenchActionControls()
  slowMovie.profile.sourceKind = "file"
  slowMovie.profile.interpolationEnabled = true
  slowMovie.profile.interpolationEngineID = "apple.lowlatency"
  slowMovie.profile.rate = .fixedFPS(numerator: 60, denominator: 1)
  slowMovie.filePlayer = WorkbenchActionControls.Player()
  slowMovie.fileRate = slowMovie.profile.rate
  slowMovie.updateRateSummary()
  precondition(slowMovie.rateSummary.stringValue.contains("24 → 60 FPS"))
  slowMovie.filePlayer?.workbenchReducedFPS = 48
  slowMovie.fileRateNote = "why"
  slowMovie.updateRateSummary()
  precondition(slowMovie.rateSummary.stringValue.contains("24 → 48 FPS") && slowMovie.rateSummary.toolTip == "why")
  slowMovie.fileRate = .multiplier(2)
  slowMovie.updateRateSummary()
  precondition(slowMovie.rateSummary.stringValue.contains("24 → 60 FPS"), "A plan not applied yet keeps its own target")
  let doubled = EnhancementText.reducedRate(from: 60, to: 47.952, source: 23.976)
  let originals = EnhancementText.reducedRate(from: 60, to: 24, source: 24)
  precondition(doubled.contains("60 FPS") && doubled.contains("47.95") && originals.contains("original rate"))
  precondition(EnhancementText.movieStatus(scaling: "", interpolating: true, originalSize: false, note: "", rate: doubled) == "Frame generation on · " + doubled)
  precondition(EnhancementText.movieStatus(scaling: "", interpolating: false, originalSize: false, note: "", rate: originals) == originals)
  precondition(EnhancementText.movieStatus(scaling: "Upscaling", interpolating: false, originalSize: false, note: "", rate: originals) == "Upscaling · " + originals)

  let activeFile = WorkbenchActionControls()
  activeFile.profile.sourceKind = "file"
  activeFile.filePlayer = WorkbenchActionControls.Player()
  activeFile.filePlayer?.workbenchSourceDetailPreserved = true
  activeFile.refreshActions()
  precondition(activeFile.startButton?.isHidden == true && activeFile.stopButton?.title == "Stop Enhancement")
  activeFile.filePlayer?.workbenchSourceDetailPreserved = false
  activeFile.refreshActions()
  precondition(activeFile.stopButton?.isHidden == true && activeFile.startButton?.isHidden == false)
  activeFile.filePlayer?.workbenchMotionPlusRequested = true
  activeFile.refreshActions()
  precondition(activeFile.startButton?.isHidden == true && activeFile.stopButton?.title == "Stop Enhancement")
  activeFile.hasPendingFormChanges = true
  activeFile.refreshActions()
  precondition(activeFile.startButton?.title == "Apply Changes" && activeFile.stopButton?.title == "Stop Enhancement")

  let preparingFile = WorkbenchActionControls()
  preparingFile.profile.sourceKind = "file"
  preparingFile.filePlayer = WorkbenchActionControls.Player()
  preparingFile.filePreparing = true
  preparingFile.refreshActions()
  precondition(preparingFile.startButton?.isEnabled == false && preparingFile.stopButton?.isHidden == false)
  precondition(preparingFile.stopButton?.title == "Cancel")
  precondition(preparingFile.delayedStartButton?.isHidden == true)

  for sourceKind in ["display", "file"] {
   let outputChanges = WorkbenchActionControls()
   var baseline = EnhancementProfile()
   baseline.sourceKind = sourceKind
   outputChanges.profile = baseline
   outputChanges.profile.outputDisplayID = 9
   precondition(outputChanges.hasChanges(relativeTo: baseline) == (sourceKind == "file"),
     "A whole display is enhanced in place, so only video files have an output display")
   outputChanges.profile = baseline
   outputChanges.profile.outputFullscreen = true
   precondition(outputChanges.hasChanges(relativeTo: baseline) == (sourceKind == "file"),
     "Fullscreen changes only apply to video files")
  }
  let capChange = WorkbenchActionControls()
  capChange.capture.running = true
  capChange.capture.captureCapFPS = 30
  capChange.profile.captureLimit = "60"
  precondition(capChange.hasChanges(relativeTo: capChange.profile))
  capChange.capture.captureCapFPS = 60
  precondition(!capChange.hasChanges(relativeTo: capChange.profile))
  let followingWindow = WorkbenchActionControls()
  followingWindow.profile.outputDisplayID = 9
  followingWindow.profile.outputFullscreen = true
  precondition(!followingWindow.hasChanges(relativeTo: EnhancementProfile()),
    "Follow-window mode does not apply separate output-screen or fullscreen settings")
  // A screen selected for the live viewer cannot move the file player or
  // silently enable input mapping on the next launch.
  followingWindow.profile.windowDisplayID = 41
  precondition(!followingWindow.hasChanges(relativeTo: EnhancementProfile()))
  let followed = followingWindow.profile
  followingWindow.profile.windowOutputMode = "viewer"
  precondition(followingWindow.hasChanges(relativeTo: followed) &&
    followingWindow.profile.windowFullscreen && followingWindow.profile.presentationDisplayID == 41)
  let fullscreenWindow = followingWindow.profile
  followingWindow.profile.windowDisplayID = 42
  precondition(followingWindow.hasChanges(relativeTo: fullscreenWindow))
  followingWindow.profile.windowOutputMode = "absolute"
  let mappedWindow = followingWindow.profile
  let savedWindow = try! JSONEncoder().encode(mappedWindow)
  let restoredWindow = EnhancementProfileStore.decode(savedWindow, fallbackName: "mapped")!
  precondition(restoredWindow.windowOutputMode == "follow" && !restoredWindow.windowFullscreen &&
    restoredWindow.windowDisplayID == 42)
  followingWindow.profile.sourceKind = "file"
  precondition(!followingWindow.profile.windowFullscreen && followingWindow.profile.presentationDisplayID == 9 &&
    followingWindow.profile.outputFullscreen)


  for modelIndex in 0...1 {
   for index in [1, 2, 3] {
    let controls = SourceSizeControls()
    controls.scalePopup.indexOfSelectedItem = modelIndex
    controls.sourceWindowPopup.indexOfSelectedItem = index
    controls.changeSourceSize()
    precondition(controls.profile.windowOutputMode == "follow")
    precondition(controls.outputSize?.0 == 0 && controls.outputSize?.1 == 0)
   }
  }
  let lightWindow = SourceSizeControls()
  lightWindow.profile.applyDualPreset(efficient: true)
  lightWindow.scalePopup.indexOfSelectedItem = 0
  lightWindow.sourceWindowPopup.indexOfSelectedItem = 2
  lightWindow.changeSourceSize()
  precondition(lightWindow.outputSize == nil && lightWindow.profile.usesEfficientScaling,
               "Changing window size must keep the efficient automatic scale factor")
  for source in 0...2 {
   let controls = SourceSizeControls()
   controls.sourceKindControl.selectedSegment = source
   controls.scaleSwitch.state = .off
   controls.changeSourceSize()
   precondition(controls.profile.windowOutputMode == "follow" && controls.outputSize == nil)
  }
  let p0Args = ["--odf-p0-controls", "--odf-r7-opaque"]
  precondition(P0DiagnosticPolicy.controlsEnabled(args:p0Args,isolated:true))
  precondition(!P0DiagnosticPolicy.controlsEnabled(args:p0Args,isolated:false))
  precondition(P0DiagnosticPolicy.flag("--odf-r7-opaque",args:p0Args,isolated:true,overrideValue:nil))
  precondition(!P0DiagnosticPolicy.flag("--odf-r7-opaque",args:p0Args,isolated:true,overrideValue:false))
  precondition(P0DiagnosticPolicy.flag("--odf-r7-activate",args:p0Args,isolated:true,overrideValue:true))
  precondition(!P0DiagnosticPolicy.flag("--odf-r7-activate",args:p0Args,isolated:false,overrideValue:true))
  precondition(!P0DiagnosticPolicy.flag("--odf-r7-activate",args:[],isolated:true,overrideValue:true))
  precondition(WorkbenchTitle.text("Quality Workbench",version:" 0.1.0 ") == "Quality Workbench · v0.1.0")
  precondition(WorkbenchTitle.text("画质工作台",version:"0.1.0") == "画质工作台 · v0.1.0")
  precondition(WorkbenchTitle.text("画质工作台",version:"1.2.3") == "画质工作台 · v1.2.3")
  precondition(WorkbenchTitle.text("画质工作台",version:"") == "画质工作台")
  precondition(WorkbenchTitle.text("Quality Workbench",version:" \n ") == "Quality Workbench")
  precondition(WorkbenchTitle.text("画质工作台",version:nil) == "画质工作台")
  var oldProfile = try JSONSerialization.jsonObject(with: JSONEncoder().encode(EnhancementProfile())) as! [String: Any]
  oldProfile.removeValue(forKey:"automaticVideoCadence")
  oldProfile.removeValue(forKey:"lowLatencyProcessingPreset")
  let legacyTiming = EnhancementProfileStore.decode(try JSONSerialization.data(withJSONObject:oldProfile),fallbackName:"legacy")!
  precondition(!legacyTiming.automaticVideoCadence, "Existing profiles must retain general window timing")
  precondition(legacyTiming.lowLatencyProcessingPreset == 0, "Existing profiles must retain automatic processing size")
  for source in ["window", "display", "file"] {
   for engine in ["apple.lowlatency", "apple.frc", "rife.metal"] {
    var timing = EnhancementProfile()
    timing.sourceKind=source; timing.interpolationEngineID=engine; timing.automaticVideoCadence=true; timing.captureLimit="30"
    let restored=EnhancementProfileStore.decode(try JSONEncoder().encode(timing),fallbackName:"timing")!
    let active=source != "file" && engine == "apple.lowlatency"
    precondition(restored.automaticVideoCadence && restored.usesAutomaticVideoCadence == active)
    precondition(restored.effectiveCaptureLimit == (active ? 60 : 30))
    let changes=WorkbenchActionControls(); changes.profile=timing
    var baseline=timing; baseline.automaticVideoCadence=false
    precondition(changes.hasChanges(relativeTo:baseline) == active)
    var game=timing; game.liveContent = .game
    let savedGame=EnhancementProfileStore.decode(try JSONEncoder().encode(game),fallbackName:"game")!
    precondition(savedGame.liveContent == .game && savedGame.usesLowestLatency == active)
    precondition(!savedGame.usesGamePrediction && !legacyTiming.usesGamePrediction)
    var prediction = savedGame
    prediction.liveContent = .predictiveGame
    let predictive = EnhancementProfileStore.decode(try JSONEncoder().encode(prediction), fallbackName: "predict")!
    precondition(predictive.liveContent == .predictiveGame && predictive.usesLowestLatency == active)
    precondition(predictive.usesGamePrediction == active && !predictive.usesAutomaticVideoCadence)
    precondition(!active || predictive.rate(onDisplayHz: 120) == .multiplier(2) && !predictive.followsDisplayRate)
    precondition(predictive.predictionTarget == 100 && !predictive.usesMouseWarp && !predictive.measuresMouseLatency)
    let window = active && source == "window"
    for level in [-1, 0, 30, 100, 101] {
     var tune = predictive
     tune.predictionPercent = level
     tune.mouseWarpEnabled = true
     tune.measureMouseLatency = true
     let roundTrip = EnhancementProfileStore.decode(try JSONEncoder().encode(tune), fallbackName:"mix")!
     precondition(roundTrip.predictionTarget == min(max(level, 0), 100))
     precondition(roundTrip.effectivePredictionPercent == (active ? roundTrip.predictionTarget : 0))
     let valid = roundTrip.mouseOptions(owner: 170)
     precondition(valid.pid == (window ? 170 : 0) && valid.warp == (window && level > 0) && valid.measure == window)
     let none = roundTrip.mouseOptions(owner: 0)
     precondition(none.pid == 0 && !none.warp && !none.measure)
     var off = roundTrip
     off.mouseSettingsBundle = "test.game"
     off.clearMouseOptions()
     precondition(off.mouseOptions(owner: 170).pid == 0 && off.mouseSettingsBundle == nil)
     precondition(off.mouseWarpEnabled == nil && off.measureMouseLatency == nil)
     precondition(off.predictionPercent == roundTrip.predictionPercent && off.liveContent == roundTrip.liveContent)
     var zero = roundTrip
     zero.liveContent = .game
     precondition(!zero.usesGamePrediction && !zero.usesMouseWarp && zero.measuresMouseLatency == window)
     zero.liveContent = .video
     precondition(!zero.usesGamePrediction && !zero.usesMouseWarp && !zero.measuresMouseLatency)
     applyDefaultPreset(&tune)
     precondition(tune.predictionPercent == nil && tune.mouseWarpEnabled == nil && tune.measureMouseLatency == nil)
    }
    var flexible = predictive
    precondition(flexible.adaptiveGameTarget == nil && !flexible.adaptPrediction && !flexible.useNeuralMotion)
    flexible.gameAdaptiveRate = true
    flexible.gameTargetFPS = 120
    flexible.automaticPrediction = true
    flexible.neuralMotion = true
    if active {
     precondition(flexible.adaptiveGameTarget == 120 && flexible.adaptPrediction && flexible.useNeuralMotion)
     precondition(flexible.gameGoalLabel(displayHz: 60)?.contains("60 FPS") == true)
     precondition(flexible.gameGoalLabel(displayHz: 144)?.contains("120 FPS") == true)
     precondition(EnhancementProfile.gameLimitValue("　４８ ") == 48)
     precondition(EnhancementProfile.gameLimitValue(" 72\n") == 72)
     for text in ["", "29", "241", "1e2", "+45", "45.5", "48 FPS", "4 5", "99999999999999999999999"] {
      precondition(EnhancementProfile.gameLimitValue(text) == nil)
     }
     for cap in [30, 45, 48, 72, 119, 239, 240] {
      flexible.chooseGameOutput(cap)
      precondition(flexible.adaptiveGameTarget == cap)
      precondition(flexible.gameGoalLabel(displayHz: 144)?.contains("\(min(144, cap)) FPS") == true)
      let saved = try JSONEncoder().encode(flexible)
      let reopened = try JSONDecoder().decode(EnhancementProfile.self, from: saved)
      precondition(reopened.adaptiveGameTarget == cap && reopened.automaticPrediction == true)
     }
     for invalid in [1, 29, 241, Int.max] {
      flexible.gameTargetFPS = invalid
      precondition(flexible.adaptiveGameTarget == 0)
     }
     flexible.gameTargetFPS = -1
     precondition(flexible.adaptiveGameTarget == 0)
     flexible.tierID = "custom"
     flexible.rate = .multiplier(4)
     precondition(flexible.adaptiveGameTarget == nil && flexible.adaptPrediction && flexible.useNeuralMotion)
     var manual = flexible
     manual.pickRate(.multiplier(2), shown: .multiplier(4))
     precondition(manual.adaptiveGameTarget == nil && manual.gameAdaptiveRate == nil && manual.gameTargetFPS == nil)
     flexible.chooseGameOutput(120)
     precondition(flexible.adaptiveGameTarget == 120 && flexible.rate(onDisplayHz: 120) == .multiplier(2))
     flexible.chooseGameOutput(nil)
     precondition(flexible.adaptiveGameTarget == nil && flexible.gameTargetFPS == nil && flexible.gameAdaptiveRate == nil)
    }
    applyDefaultPreset(&flexible)
    precondition(flexible.automaticPrediction == nil && flexible.neuralMotion == nil &&
       flexible.gameAdaptiveRate == nil && flexible.gameTargetFPS == nil)
    var joint = predictive
    joint.scaleEnabled = true
    for id in ScalerSelection.ids {
     joint.selectedScaler = id
     precondition(joint.usesGamePrediction == (active && ScalerSelection.spatial.contains(id)))
    }
    let options = WorkbenchActionControls()
    options.capture.captureCapFPS = predictive.effectiveCaptureLimit
    options.profile = predictive
    options.profile.predictionPercent = 50
    precondition(options.hasChanges(relativeTo: predictive) == active)
    options.profile = predictive
    options.profile.measureMouseLatency = true
    precondition(options.hasChanges(relativeTo: predictive) == window)
    options.profile = predictive
    options.profile.mouseWarpEnabled = true
    precondition(options.hasChanges(relativeTo: predictive) == window)
    options.matchingGameSource = false
    precondition(!options.hasChanges(relativeTo: predictive), "A different game does not inherit mouse authorization")
    prediction.scaleEnabled = true
    precondition(!prediction.usesGamePrediction && prediction.usesLowestLatency == active)
    prediction.scaleEnabled = false
    prediction.tierID = "custom"
    for factor in [3, 4] {
     prediction.rate = .multiplier(factor)
     precondition(prediction.usesGamePrediction == active)
     if active {
      var fixed = prediction
      fixed.predictionPercent = 80
      let reopened = EnhancementProfileStore.decode(try JSONEncoder().encode(fixed), fallbackName: "fixed")!
      precondition(reopened.effectivePredictionPercent == 80 && reopened.adaptiveGameTarget == nil)
      precondition(reopened.rate(onDisplayHz: 60) == .multiplier(factor) && !reopened.followsDisplayRate)
      precondition(reopened.modelID == "vt.llfi.temporal.2")
      fixed.scaleEnabled = true
      fixed.selectedScaler = ScalerSelection.metalFX
      precondition(fixed.usesGamePrediction)
      fixed.selectedScaler = "apple.low-sr"
      precondition(!fixed.usesGamePrediction)
      fixed = reopened
      fixed.liveContent = .game
      LiveEngineSelection.normalize(&fixed)
      precondition(!fixed.usesGamePrediction && fixed.rate == .multiplier(factor))
      fixed.liveContent = .video
      LiveEngineSelection.normalize(&fixed)
      precondition(fixed.rate == .multiplier(factor == 3 ? 2 : 4))
      fixed = reopened
      fixed.sourceKind = "file"
      LiveEngineSelection.normalize(&fixed)
      precondition(!fixed.usesGamePrediction && fixed.rate == .multiplier(2))
      fixed = reopened
      fixed.predictionPercent = 0
      precondition(!fixed.usesGamePrediction && !fixed.usesMouseWarp && !fixed.adaptPrediction)
     }
    }
    prediction.rate = .multiplier(2)
    precondition(prediction.usesGamePrediction == active)
    prediction.interpolationEnabled = false
    precondition(!prediction.usesGamePrediction)
    prediction.liveContent = .game
    precondition(prediction.predictsGameFrames == nil)
    precondition(!savedGame.usesAutomaticVideoCadence && !savedGame.matchesDisplay || source == "file")
    precondition(savedGame.effectiveCaptureLimit == 30 && changes.hasChanges(relativeTo:game) == active)
    precondition(baseline.liveContent == .other && !baseline.usesLowestLatency)
    var smaller=timing; smaller.lowLatencyProcessingPreset=720
    let detail=EnhancementProfileStore.decode(try JSONEncoder().encode(smaller),fallbackName:"detail")!
    precondition(detail.lowLatencyProcessingPreset == 720, "Processing budget must survive saving")
    changes.profile=smaller
    precondition(changes.hasChanges(relativeTo:timing) == active, "Only live Apple interpolation applies this budget")
    var resetDetail=smaller; applyDefaultPreset(&resetDetail)
    precondition(resetDetail.lowLatencyProcessingPreset == 0)
   }
  }
  oldProfile.removeValue(forKey:"windowOutputMode")
  let oldData = try JSONSerialization.data(withJSONObject:oldProfile)
  precondition(EnhancementProfileStore.decode(oldData,fallbackName:"legacy")?.windowOutputMode == "follow")
  oldProfile["sourceKind"] = "display"; oldProfile["outputFullscreen"] = true
  let displayOld = EnhancementProfileStore.decode(try JSONSerialization.data(withJSONObject:oldProfile),fallbackName:"legacy")!
  precondition(displayOld.windowOutputMode == "follow" && displayOld.outputFullscreen &&
    !TargetOverlayPolicy.usesFullscreen(windowTarget:false,explicitViewer:false,interactiveAvailable:false,diagnosticFullscreen:false,viewerFollowOverride:false),
    "A saved fullscreen setting must not enable the removed display preview")
  oldProfile["sourceKind"] = "window"
  let windowOld = EnhancementProfileStore.decode(try JSONSerialization.data(withJSONObject:oldProfile),fallbackName:"legacy")!
  precondition(windowOld.windowOutputMode == "follow" && !TargetOverlayPolicy.usesFullscreen(windowTarget:true,explicitViewer:false,interactiveAvailable:false,diagnosticFullscreen:false,viewerFollowOverride:false))
  oldProfile["sourceKind"] = "file"
  let fileOld = EnhancementProfileStore.decode(try JSONSerialization.data(withJSONObject:oldProfile),fallbackName:"legacy")!
  precondition(fileOld.sourceKind == "file" && fileOld.outputFullscreen)
  oldProfile["windowOutputMode"] = "unknown"
  let unknownData = try JSONSerialization.data(withJSONObject:oldProfile)
  precondition(EnhancementProfileStore.decode(unknownData,fallbackName:"legacy")?.windowOutputMode == "follow")
  for source in ["window", "display", "file"] {
   for engine in ["apple.frc", "apple.lowlatency", "rife.metal", "distildrba.coreml"] {
    for quality in ["fast", "balanced", "hq", "normal", "quality", "unknown"] {
     var saved = EnhancementProfile()
     saved.sourceKind = source; saved.interpolationEngineID = engine
     saved.modelID = "rife-v4.26"; saved.interpolationQuality = quality
     saved.interpolationEnabled = false; saved.rifeStreamEnabled = false
     saved.scaleEnabled = true; saved.scaleEngineID = "realcugan"; saved.scaleQualityID = "strong"
     saved.srInputPreset = 720; saved.sourceWindowPreset = 480
     saved.outputWidth = 2560; saved.outputHeight = 1440; saved.rate = .multiplier(3)
     var expected = saved
     if engine == "apple.frc" {
      expected.interpolationQuality = quality == "quality" && source != "file" ? "quality" : "normal"
      expected.modelID = expected.interpolationQuality == "quality" ? "vt.frc.quality" : "vt.frc.normal"
     } else if engine == "apple.lowlatency" {
      expected.interpolationQuality = "normal"; expected.modelID = "vt.llfi.temporal.1"
      expected.rate = .multiplier(2)
     } else {
      expected.interpolationEngineID = "rife.metal"; expected.modelID = "rife-v4.25"
      expected.interpolationQuality = ["fast", "balanced", "hq"].contains(quality) ? quality : "fast"
     }
     expected.rifeStreamEnabled = true
     expected.scaleEngineID = "apple.low-sr"; expected.scaleQualityID = "none"
     expected.outputWidth = 0; expected.outputHeight = 0
     let restored = EnhancementProfileStore.decode(try JSONEncoder().encode(saved), fallbackName:"legacy")
     precondition(restored == expected, "Migration must select Apple real-time SR while preserving source, frame generation, rate and input preset")
    }
   }
  }
  for preset in [480, 720] {
   for interpolation in [false, true] {
    for scale in [false, true] {
     var combination = EnhancementProfile()
     combination.sourceWindowPreset = preset
     combination.interpolationEnabled = interpolation
     combination.scaleEnabled = scale
     precondition(combination.sourceWindowResizeActive == scale)
     let saved = try JSONEncoder().encode(combination)
     let restored = EnhancementProfileStore.decode(saved, fallbackName:"test")!
     precondition(restored.sourceWindowPreset == preset && restored.interpolationEnabled == interpolation && restored.sourceWindowResizeActive == scale)
     var resumed = restored; resumed.scaleEnabled = true
     precondition(resumed.sourceWindowResizeActive && resumed.sourceWindowPreset == preset)
     resumed.sourceKind = "display"; precondition(!resumed.sourceWindowResizeActive)
     resumed.sourceKind = "file"; precondition(!resumed.sourceWindowResizeActive)
     resumed.sourceKind = "window"; resumed.sourceWindowPreset = 0; precondition(!resumed.sourceWindowResizeActive)
    }
   }
  }
  oldProfile["windowOutputMode"] = "absolute"
  let absoluteData = try JSONSerialization.data(withJSONObject:oldProfile)
  precondition(EnhancementProfileStore.decode(absoluteData,fallbackName:"legacy")?.windowOutputMode == "follow")
  precondition(WorkbenchDimensionPolicy.editable(sizeIndex: 4, scaleEnabled: true))
  for index in [0, 1, 2, 3, 5] { precondition(!WorkbenchDimensionPolicy.editable(sizeIndex: index, scaleEnabled: true)) }
  precondition(!WorkbenchDimensionPolicy.editable(sizeIndex: 4, scaleEnabled: false))
  precondition(WorkbenchDimensionPolicy.value("1920") == 1920 && WorkbenchDimensionPolicy.value(" 1081 ") == 1080)
  for invalid in ["", "—", "abc", "-2", "1", "99999999999999999999999999", "3.5"] { precondition(WorkbenchDimensionPolicy.value(invalid) == nil) }
  precondition(WorkbenchDimensionPolicy.text(0) == "—" && WorkbenchDimensionPolicy.text(1920) == "1920")
  precondition(WorkbenchDimensionPolicy.value("3841") == 3841)
  precondition(WorkbenchDimensionPolicy.value("2161", maximum: WorkbenchDimensionPolicy.maxHeight) == 2161)
  for source in ["window", "display", "file"] {
   let controls = WorkbenchActionControls()
   controls.activeSourceKind = source
   controls.capture.target = 1
   if source == "file" { controls.filePlayer = WorkbenchActionControls.Player() }
   controls.profile.sourceKind = source
   controls.profile.scaleEnabled = true
   controls.profile.interpolationEnabled = false
   for (width,height) in [(3842,2160), (3840,2162), (0,1080), (1920,0), (1920,1079), (2147483648,1080), (1920, Int.max)] {
    controls.profile.outputWidth = width
    controls.profile.outputHeight = height
    let data = try JSONEncoder().encode(controls.profile)
    controls.profile = EnhancementProfileStore.decode(data, fallbackName: "size")!
    precondition(controls.profile.outputWidth == width && controls.profile.outputHeight == height)
    controls.refreshActions()
    precondition(controls.startButton?.isEnabled == false && controls.startButton?.keyEquivalent == "",
                 "Invalid saved sizes must not reach the scaler")
    precondition(controls.startButton?.toolTip?.contains("3840") == true)
    controls.triggerStart()
    controls.triggerDelayedStart()
    precondition(controls.selectedStarts == 0 && controls.delayedStarts == 0)
    precondition(WorkbenchDimensionPolicy.output(controls.profile) == nil)
    if source == "window" { precondition(controls.delayedStartButton?.isEnabled == false) }
   }
   controls.profile.scaleEnabled = false
   controls.profile.interpolationEnabled = true
   controls.refreshActions()
   precondition(WorkbenchDimensionPolicy.output(controls.profile)?.width == 0)
   precondition(controls.startButton?.isEnabled == true, "A disabled scaler must ignore its old dimensions")
   controls.profile.scaleEnabled = true
   for (width,height) in [(3840,2160), (0,0)] {
    controls.profile.outputWidth = width
    controls.profile.outputHeight = height
    controls.refreshActions()
    let output = WorkbenchDimensionPolicy.output(controls.profile)!
    precondition(output.width == width && output.height == height)
    precondition(controls.startButton?.isEnabled == true && !controls.statusLabel.stringValue.contains("3840"))
   }
  }
  let temp=FileManager.default.temporaryDirectory.appendingPathComponent("odf-config-contract-"+UUID().uuidString)
  try FileManager.default.createDirectory(at:temp,withIntermediateDirectories:true)
  defer { try? FileManager.default.removeItem(at:temp) }
  if #available(macOS 26.0, *) {
   VTLowLatencyFrameInterpolationConfiguration.isSupported = true
   EnhancementProfileStore.testDirectory = temp.appendingPathComponent("first-launch")
   let factory = EnhancementProfileStore.load()
   precondition(factory.sourceKind == "window" && factory.usesAutomaticVideoCadence
     && factory.rate == .multiplier(2) && factory.lowLatencyProcessingPreset == 0 && !factory.scaleEnabled)
   precondition(factory.selectedScaler == (ScalerSelection.supportsMetalFX ? ScalerSelection.metalFX : "apple.low-sr"))
   var manual = factory
   manual.automaticVideoCadence = false; manual.captureLimit = "30"; manual.lowLatencyProcessingPreset = 720
   manual.configID = "preset:default"
   try EnhancementProfileStore.saveCurrent(manual)
   precondition(EnhancementProfileStore.load() == manual && EnhancementProfileStore.loadPreset("preset:default") == manual,
     "Relaunching or selecting a saved default must preserve an explicit opt-out")
   var legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(manual)) as! [String: Any]
   legacy.removeValue(forKey: "automaticVideoCadence")
   let decoded = EnhancementProfileStore.decode(try JSONSerialization.data(withJSONObject: legacy), fallbackName: "legacy")
   precondition(decoded == manual, "Apple low latency profiles without the field must keep general timing")
   manual.configName = "Manual"; manual.configID = "custom:Manual"
   manual.tierID = "custom"; manual.rate = .multiplier(4); manual.modelID = "vt.llfi.temporal.2"
   try EnhancementProfileStore.saveCurrent(manual)
   precondition(EnhancementProfileStore.load() == manual && EnhancementProfileStore.loadNamed("Manual") == manual,
     "A named Apple profile keeps its own timing, processing size and rate")
   VTLowLatencyFrameInterpolationConfiguration.isSupported = false
  }
  EnhancementProfileStore.testDirectory=temp
  for source in ["window", "display", "file"] {
   var dual = EnhancementProfile()
   dual.sourceKind = source
   dual.sourceWindowPreset = 720
   dual.outputWidth = 3840
   dual.outputHeight = 2160
   dual.scaleEngineID = "apple.video-sr"
   dual.applyDualPreset(efficient: false)
   precondition(dual.scaleEnabled && dual.interpolationEnabled && dual.rate == .multiplier(2))
   precondition(dual.scaleEngineID == "apple.low-sr" && dual.sourceWindowPreset == 0)
   let liveFX = ScalerSelection.supportsMetalFX
   precondition(dual.fileScaleVariant == "none" && dual.effectiveSRInput == (source == "file" || liveFX ? 0 : -1))
   precondition(dual.selectedScaler == (liveFX ? ScalerSelection.metalFX : "apple.low-sr"))
   let automatic = EnhancementProfileStore.decode(try JSONEncoder().encode(dual), fallbackName: "dual")
   precondition(automatic == dual)
   var cleanup = dual
   cleanup.applyDualPreset(efficient: false, metalFX: true)
   let index = ScalerSelection.popupIndex(ScalerSelection.metalFX)
   let other = source == "file" ? "window" : "file"
   cleanup.readScaler(engineIndex: index, inputIndex: 0, displayedFor: other, denoisingIndex: 3)
   precondition(cleanup.metalFXDenoising == "none")
   let baseline = cleanup
   cleanup.readScaler(engineIndex: index, inputIndex: 0, displayedFor: source, denoisingIndex: 1)
   precondition(cleanup.metalFXDenoising == "light" && cleanup.fileScaleVariant == "light")
   let edited = WorkbenchActionControls()
   edited.profile = cleanup
   precondition(edited.hasChanges(relativeTo: baseline))
   let decodedNoise = EnhancementProfileStore.decode(try JSONEncoder().encode(cleanup), fallbackName: "dual")
   precondition(decodedNoise == cleanup)
   cleanup.sourceKind = other
   precondition(cleanup.metalFXDenoising == "none")
   cleanup.readScaler(engineIndex: index, inputIndex: 0, displayedFor: other, denoisingIndex: 2)
   cleanup.sourceKind = source
   precondition(cleanup.metalFXDenoising == "light")
   cleanup.readScaler(engineIndex: ScalerSelection.popupIndex(ScalerSelection.lanczos),
                      inputIndex: 0, displayedFor: source, denoisingIndex: 3)
   precondition(cleanup.fileScaleVariant == "none")
   cleanup.readScaler(engineIndex: index, inputIndex: 0, displayedFor: source, denoisingIndex: 0)
   precondition(cleanup.metalFXDenoising == "light")
   cleanup.readScaler(engineIndex: index, inputIndex: 0, displayedFor: source, denoisingIndex: 0)
   precondition(cleanup.metalFXDenoising == "none")
   cleanup.sourceKind = other
   precondition(cleanup.metalFXDenoising == "medium")
   cleanup.applyDualPreset(efficient: false, metalFX: true)
   precondition(cleanup.fileMetalFXDenoising == nil && cleanup.liveMetalFXDenoising == nil)
   cleanup.scaleQualityID = "strong"
   cleanup.liveMetalFXDenoising = "bad"
   cleanup.fileMetalFXDenoising = "bad"
   ScalerSelection.normalize(&cleanup)
   precondition(cleanup.metalFXDenoising == "none" && cleanup.fileScaleVariant == "none")
   var oldDual = dual
   oldDual.fileSpatialScaler = nil
   oldDual.presetRevision = 2
   if ScalerSelection.supportsMetalFX {
    precondition(EnhancementProfileStore.isReplacedPreset(oldDual, "preset:dual"))
    precondition(!EnhancementProfileStore.isReplacedPreset(oldDual, "custom:dual"))
    var manual = oldDual
    manual.fileSpatialScaler = ScalerSelection.lanczos
    precondition(!EnhancementProfileStore.isReplacedPreset(manual, "preset:dual"))
    manual = oldDual
    manual.filePriorityID = "quality"
    precondition(!EnhancementProfileStore.isReplacedPreset(manual, "preset:dual"))
   }
   oldDual.presetRevision = 1
   oldDual.liveSpatialScaler = nil
   oldDual.srInputPreset = 720
   oldDual.tierID = "custom"
   precondition(!EnhancementProfileStore.isReplacedPreset(oldDual, "preset:dual"), "Keep a previously chosen fixed multiplier")
   oldDual.tierID = "auto"
   precondition(EnhancementProfileStore.isReplacedPreset(oldDual, "preset:dual"))
   precondition(!EnhancementProfileStore.isReplacedPreset(oldDual, "custom:dual"))
   oldDual.presetRevision = EnhancementProfile.currentPresetRevision
   precondition(!EnhancementProfileStore.isReplacedPreset(oldDual, "preset:dual"), "Preserve a deliberate 720p selection")
   oldDual.presetRevision = 1
   oldDual.srInputPreset = 1080
   precondition(!EnhancementProfileStore.isReplacedPreset(oldDual, "preset:dual"))
   var withSize = dual
   withSize.selectedScaler = "apple.low-sr"
   withSize.outputWidth = 1920
   withSize.outputHeight = 1080
   precondition(withSize.effectiveSRInput == (source == "file" || dual.interpolationEngineID == "apple.lowlatency" ? 0 : 720))
   withSize.outputWidth = 0
   withSize.outputHeight = 0
   withSize.selectedScaler = "apple.video-sr"
   precondition(withSize.effectiveSRInput == 720)
   let normal = dual
   dual.applyDualPreset(efficient: true)
   precondition(dual.sourceKind == source && dual.usesEfficientScaling && dual.effectiveSRInput == 480)
   precondition(dual.outputWidth == 0 && dual.outputHeight == 0 && dual.fileScaleVariant == "efficient")
   let actions = WorkbenchActionControls()
   actions.profile = dual
   precondition(actions.hasChanges(relativeTo: normal))
   let restored = EnhancementProfileStore.decode(try JSONEncoder().encode(dual), fallbackName: "Light")
   precondition(restored == dual, "The opt-in scaling budget must survive a profile round trip")
   dual.outputWidth = 1920
   dual.outputHeight = 1080
   precondition(!dual.usesEfficientScaling && dual.fileScaleVariant == "none")
   dual.outputWidth = 0
   dual.outputHeight = 0
   dual.scaleEngineID = "apple.video-sr"
   precondition(!dual.usesEfficientScaling && dual.effectiveSRInput == 720)
   applyDefaultPreset(&dual)
   precondition(dual.efficientScaling == nil && !dual.scaleEnabled)
  }
  for source in ["window", "display", "file"] {
   for oldMode in ["original", "compare"] {
    var saved = EnhancementProfile()
    saved.sourceKind = source; saved.viewMode = oldMode
    saved.configName = "view-mode-test"; saved.configID = "custom:view-mode-test"
    saved.interpolationEngineID = "apple.frc"; saved.scaleEnabled = true; saved.scaleEngineID = "apple.video-sr"
    LiveEngineSelection.normalize(&saved)
    var expected = saved; expected.viewMode = "enhanced"
    let restored = EnhancementProfileStore.decode(try JSONEncoder().encode(saved), fallbackName:"legacy")
    precondition(restored == expected, "Old view modes must restore enhanced output without changing other choices")
    try EnhancementProfileStore.save(saved)
    try EnhancementProfileStore.saveNamed(saved)
    try EnhancementProfileStore.savePreset(saved, id:"preset:anime")
    let persisted = try JSONDecoder().decode(EnhancementProfile.self, from: Data(contentsOf: EnhancementProfileStore.fileURL()))
    precondition(persisted == expected && EnhancementProfileStore.loadNamed("view-mode-test") == expected &&
                 EnhancementProfileStore.loadPreset("preset:anime") == expected)
   }
  }
  var noViewMode = try JSONSerialization.jsonObject(with: JSONEncoder().encode(EnhancementProfile())) as! [String: Any]
  noViewMode.removeValue(forKey: "viewMode")
  let noViewModeData = try JSONSerialization.data(withJSONObject:noViewMode)
  precondition(EnhancementProfileStore.decode(noViewModeData, fallbackName:"legacy")?.viewMode == "enhanced")
  precondition(EnhancementProfile().scaleEngineID == "apple.low-sr" && EnhancementProfile().srInputPreset == -1 && !EnhancementProfile().scaleEnabled)
  precondition(ScalerSelection.ids == ["apple.low-sr", "apple.video-sr", "artcnn.c4f16", "metalfx.spatial", "lanczos", "integer", "bilinear", "edge-adaptive", "catmull-rom", "fsr1"] && ScalerSelection.fromPopup(0) == "apple.low-sr" && ScalerSelection.fromPopup(1) == "apple.video-sr")
  let takenOver = ScalerSelection.status("Upscaling", running: "apple.low-sr", chosen: "apple.video-sr")
  precondition(takenOver != "Upscaling" && takenOver.hasPrefix("Upscaling")
      && ScalerSelection.status("Upscaling", running: "apple.low-sr", chosen: "apple.low-sr") == "Upscaling"
      && ScalerSelection.status("Upscaling", running: "", chosen: "apple.video-sr") == "Upscaling")
  for (index, id) in ScalerSelection.ids.enumerated() {
   precondition(ScalerSelection.popupIndex(id) == index && ScalerSelection.fromPopup(index) == id)
  }
  for legacy in ["lanczos", "metalfx.spatial", "integer", "bilinear", "edge-adaptive", "catmull-rom", "fsr1", "artcnn.c4f32", "anime4k", "realcugan", "unknown"] {
   var profile = EnhancementProfile()
   profile.scaleEngineID = legacy; profile.scaleEnabled = true
   profile.srInputPreset = 0; profile.sourceWindowPreset = 1080
   profile.outputWidth = 1920; profile.outputHeight = 1080
   let migrated = EnhancementProfileStore.decode(try JSONEncoder().encode(profile), fallbackName:"legacy")!
   precondition(migrated.scaleEngineID == "apple.low-sr" && migrated.srInputPreset == 720 && migrated.outputWidth == 0 && migrated.outputHeight == 0)
   precondition(migrated.scaleEnabled && migrated.sourceWindowPreset == 1080 && migrated.sourceWindowResizeActive)
   try EnhancementProfileStore.save(profile)
   let persisted = try JSONDecoder().decode(EnhancementProfile.self, from: Data(contentsOf: EnhancementProfileStore.fileURL()))
   precondition(persisted == migrated, "Save must normalize the file itself, not only its next read")
  }
  for id in ["apple.low-sr", "apple.video-sr"] {
   for preset in [0, 480, 720, 1080] {
    var profile = EnhancementProfile()
    profile.scaleEngineID = id; profile.srInputPreset = preset
    profile.configName = "ArtCNN"; profile.configID = "custom:ArtCNN"
    try EnhancementProfileStore.saveNamed(profile)
    precondition(EnhancementProfileStore.loadNamed("ArtCNN") == profile, "Apple SR and an explicit input-size choice must survive named-profile save/load")
    try EnhancementProfileStore.savePreset(profile, id:"preset:anime")
    precondition(EnhancementProfileStore.loadPreset("preset:anime") == profile)
   }
  }
  for source in ["window", "file"] {
   for engine in ["rife.metal", "apple.lowlatency", "apple.frc"] {
    for scaler in ScalerSelection.ids {
     var combined = EnhancementProfile()
     combined.sourceKind = source; combined.interpolationEngineID = engine
     combined.tierID = "custom"; combined.rate = .multiplier(4); combined.scaleEnabled = true; combined.selectedScaler = scaler
     LiveEngineSelection.normalize(&combined)
     let restored = EnhancementProfileStore.decode(try JSONEncoder().encode(combined), fallbackName:"combined")
     precondition(restored == combined, "Interpolation and scaling choices must survive together")
     if ScalerSelection.spatial.contains(scaler) {
      if source == "file" {
       let compatible = ScalerSelection.fileSpatial.contains(scaler)
       precondition(combined.selectedScaler == (compatible ? scaler : "apple.low-sr") && combined.liveSpatialScaler == nil)
       precondition(combined.hasFileSpatialScaler == compatible && !combined.usesSpatialScaler)
      } else {
       precondition(combined.selectedScaler == scaler && combined.effectiveSRInput == 0)
       combined.sourceKind = "file"
       precondition(combined.selectedScaler == "apple.low-sr" && !combined.usesSpatialScaler)
       combined.sourceKind = "display"
       precondition(combined.selectedScaler == scaler && combined.usesSpatialScaler)
       combined.selectedScaler = "apple.low-sr"
       precondition(combined.liveSpatialScaler == nil && combined.effectiveSRInput == -1)
      }
     }
    }
   }
  }
  // Do not describe unsupported chroma siting as a playback error or a machine load issue.
  for (reason, detail) in [
   ("文件 Apple 超分需要完整的 8 位 SDR 或 10 位 BT.709 SDR 视频帧及有效时间戳。", "8-bit SDR or 10-bit BT.709 SDR frame with a valid timestamp"),
   ("文件 Apple 超分暂不支持这种色度采样位置，请保留原始画面格式。", "chroma layout. Keep the original picture format"),
   ("文件 Apple 视频超分（逐帧实验）需要完整的 SDR 8 位 NV12、支持的 601/709 色彩和有效时间戳。", "8-bit NV12 SDR frames, BT.601 or BT.709"),
   ("文件低延迟插帧当前需要完整的 SDR 8 位 NV12 和 BT.709 色彩。", "8-bit NV12 SDR frames with BT.709"),
   ("文件 Lanczos 需要 SDR 的 8 位 NV12 或 10 位 BT.709 视频。", "10-bit BT.709"),
   ("文件 Lanczos 暂不支持这种色度采样位置，请保留原始画面格式。", "chroma layout. Keep the original picture format"),
   ("MetalFX 需要完整的 SDR 视频帧、有效时间戳和受支持的色彩标记。", "color metadata"),
   ("10 位文件插帧需要色彩信息完整的 BT.709 SDR 视频。", "BT.709 SDR"),
   ("文件缩放需要已呈现的 8 位 SDR 或 10 位 BT.709 SDR 视频帧。", "10-bit BT.709 SDR")
  ] {
   let message = EnhancementText.english(reason)
   precondition(message.contains(detail) && !message.contains("load"))
   precondition(EnhancementText.movieStatus(scaling: "", interpolating: true, originalSize: false, note: reason).hasSuffix(message))
  }
  // Manual MetalFX accepts same-size, 1–2× proportional outputs with even dimensions.
  let hdFile = (1920, 1080)
  for output in [(1920, 1080), (2560, 1440), (3840, 2160), (2562, 1442)] {
   precondition(ScalerSelection.allowsFileMetalFX(source: hdFile, width: output.0, height: output.1))
  }
  for output in [(1280, 720), (3840, 2162), (2561, 1440), (2560, 1442), (1920, 1440)] {
   precondition(!ScalerSelection.allowsFileMetalFX(source: hdFile, width: output.0, height: output.1))
  }
  precondition(!ScalerSelection.allowsFileMetalFX(source: (640, 360), width: 1920, height: 1080))
  precondition(!ScalerSelection.allowsFileMetalFX(source: (1921, 1080), width: 2560, height: 1440))
  precondition(!ScalerSelection.allowsFileMetalFX(source: (14, 14), width: 28, height: 28))
  for id in ScalerSelection.fileSpatial {
   let sameSize = ScalerSelection.fileScaleStatus(interpolating: true, running: id, chosen: id, source: hdFile, output: hdFile)
   precondition(sameSize == EnhancementText.t("Frame generation", "正在补帧") + " · " + EnhancementText.t("Original size", "保留原尺寸"))
   let larger = ScalerSelection.fileScaleStatus(interpolating: false, running: id, chosen: id, source: hdFile, output: (2560, 1440))
   precondition(larger == EnhancementText.t("Upscaling", "正在超分"))
  }
  let retryNote = EnhancementText.t("Original size · Will retry when load drops", "保留原尺寸 · 负载降低后自动重试")
  precondition(EnhancementText.movieStatus(scaling: "", interpolating: false, originalSize: true, note: retryNote) == retryNote)
  // New file scaler choices never activate old experimental spatial IDs.
  for id in ["apple.low-sr", "metalfx.spatial", "lanczos"] {
   var movie = EnhancementProfile()
   movie.sourceKind = "file"
   movie.liveSpatialScaler = ScalerSelection.integer
   movie.interpolationEngineID = "apple.lowlatency"
   movie.interpolationEnabled = true
   movie.scaleEnabled = true
   movie.selectedScaler = id
   LiveEngineSelection.normalize(&movie)
   let match = RateRequest.fixedFPS(numerator: 60, denominator: 1)
   precondition(movie.canChooseFilePriority && movie.filePriority == "balanced")
   precondition(movie.fileRate(matching: match, input: 25) == match)
   for priority in ["quality", "smooth"] {
    movie.filePriorityID = priority
    let restored = EnhancementProfileStore.decode(try JSONEncoder().encode(movie), fallbackName: "movie")!
    precondition(restored == movie && restored.selectedScaler == id)
    precondition(restored.canPrewarmFileAppleSR == (id == "apple.low-sr"))
    precondition(restored.filePriority == priority)
    precondition(restored.fileRate(matching: match, input: 25) == (priority == "quality" ? .multiplier(2) : match))
    precondition(restored.fileRate(matching: match, input: 40) == match)
    var other = restored
    other.sourceKind = "display"
    precondition(other.selectedScaler == ScalerSelection.integer && !other.canChooseFilePriority)
    other.sourceKind = "file"
    precondition(other.selectedScaler == id && other.canChooseFilePriority)
    other.outputWidth = 2560; other.outputHeight = 1440
    precondition(other.canChooseFilePriority && other.fileRate(matching: match, input: 25) == (priority == "quality" ? .multiplier(2) : match))
    precondition(WorkbenchDimensionPolicy.output(other)?.width == 2560)
    other = restored; other.tierID = "custom"; other.rate = .multiplier(2)
    precondition(other.canChooseFilePriority && other.fileRate(matching: match, input: 25) == other.rate)
    other = restored; other.interpolationEnabled = false
    precondition(!other.canChooseFilePriority)
    other = restored; other.scaleEnabled = false
    precondition(other.canChooseFilePriority && other.fileRate(matching: match, input: 25) == (priority == "quality" ? .multiplier(2) : match))
    other = restored; other.interpolationEngineID = "apple.frc"
    precondition(!other.canChooseFilePriority)
    other = restored; other.selectedScaler = "apple.video-sr"
    precondition(other.canChooseFilePriority && !other.hasFileSpatialScaler)
   }
   movie.fileSpatialScaler = "unsupported"
   movie.filePriorityID = "bad"
   let legacy = EnhancementProfileStore.decode(try JSONEncoder().encode(movie), fallbackName: "old")!
   precondition(legacy.fileSpatialScaler == nil && legacy.filePriority == "balanced")
  }
  // A reloaded spatial profile shows an inactive source-size popup. Switching
  // back to Apple must not copy that value over an earlier input limit.
  for source in ["window", "display"] {
   for scaler in ScalerSelection.spatial {
    for input in ScalerSelection.inputSizes {
     var live = EnhancementProfile()
     live.sourceKind = source
     live.srInputPreset = input
     live.scaleEnabled = true
     live.selectedScaler = scaler
     var restored = EnhancementProfileStore.decode(try JSONEncoder().encode(live), fallbackName: "Spatial")!
     let hidden = ScalerSelection.inputSizes.firstIndex(of: restored.effectiveSRInput)!
     precondition(hidden == 0 && restored.selectedScaler == scaler)
     restored.sourceKind = "file"
     restored.readScaler(engineIndex: ScalerSelection.popupIndex(scaler), inputIndex: hidden, displayedFor: source)
     precondition(restored.selectedScaler == "apple.low-sr" && restored.srInputPreset == input)
     restored.sourceKind = source
     precondition(restored.selectedScaler == scaler)
     let apple = ScalerSelection.popupIndex("apple.low-sr")
     restored.readScaler(engineIndex: apple, inputIndex: hidden, displayedFor: source)
     precondition(restored.selectedScaler == "apple.low-sr" && restored.effectiveSRInput == input)
     restored.outputWidth = 1920
     restored.outputHeight = 1080
     let shown = ScalerSelection.inputSizes.firstIndex(of: restored.effectiveSRInput)!
     restored.readScaler(engineIndex: apple, inputIndex: shown, displayedFor: source)
     restored.outputWidth = 0
     restored.outputHeight = 0
     precondition(restored.effectiveSRInput == input)
     restored.readScaler(engineIndex: apple, inputIndex: ScalerSelection.inputSizes.firstIndex(of: 480)!, displayedFor: source)
     precondition(restored.effectiveSRInput == 480)
    }
   }
  }
  for scaler in ScalerSelection.spatial {
   for efficient in [true, false] {
    var toggle = EnhancementProfile()
    toggle.applyDualPreset(efficient: false, metalFX: true)
    toggle.selectedScaler = scaler
    toggle.sourceKind = "file"
    toggle.selectedScaler = "apple.low-sr"
    toggle.outputWidth = efficient ? 0 : 1920
    toggle.outputHeight = efficient ? 0 : 1080
    toggle.efficientScaling = efficient ? true : nil
    let movie = toggle
    for source in ["window", "display"] {
     toggle.sourceKind = source
     try EnhancementProfileStore.save(toggle)
     toggle = EnhancementProfileStore.load()
     let output = WorkbenchDimensionPolicy.output(toggle)
     precondition(toggle.selectedScaler == scaler && !toggle.usesEfficientScaling)
     precondition(output?.width == 0 && output?.height == 0, "A file size must never constrain spatial output")
     toggle.sourceKind = "file"
     precondition(toggle == movie, "Switching live sources must preserve file output size and Efficient")
    }
   }
  }
  var legacyCombined = EnhancementProfile()
  legacyCombined.interpolationEngineID = "apple.frc"; legacyCombined.interpolationQuality = "quality"
  legacyCombined.scaleEnabled = true; legacyCombined.scaleEngineID = "artcnn.c4f32"; legacyCombined.srInputPreset = 1080
  LiveEngineSelection.normalize(&legacyCombined)
  let migratedCombined = EnhancementProfileStore.decode(try JSONEncoder().encode(legacyCombined), fallbackName:"combined")!
  precondition(migratedCombined.interpolationEngineID == "apple.frc" && migratedCombined.modelID == "vt.frc.quality" &&
               migratedCombined.scaleEngineID == "apple.low-sr" && migratedCombined.srInputPreset == 720 && migratedCombined.scaleEnabled)
  try FileManager.default.removeItem(at: EnhancementProfileStore.fileURL())
  try FileManager.default.removeItem(at: EnhancementProfileStore.namedDirectory())
  try FileManager.default.removeItem(at: EnhancementProfileStore.presetDirectory())
  func hasDefaultEnhancement(_ p: EnhancementProfile) -> Bool {
   p.interpolationEnabled && p.interpolationEngineID == "rife.metal" && p.modelID == "rife-v4.25" &&
    p.interpolationQuality == "fast" && p.rifeStreamEnabled && p.rate == .multiplier(2) &&
    !p.scaleEnabled && p.windowOutputMode == "follow"
  }
  precondition(hasDefaultEnhancement(EnhancementProfileStore.load()))
  try Data("invalid".utf8).write(to: EnhancementProfileStore.fileURL())
  precondition(hasDefaultEnhancement(EnhancementProfileStore.load()))
  var defaultPreset = EnhancementProfile(); defaultPreset.interpolationEnabled = false
  defaultPreset.interpolationEngineID = "apple.frc"; defaultPreset.interpolationQuality = "quality"
  defaultPreset.modelID = "vt.frc.quality"; defaultPreset.rifeStreamEnabled = false
  defaultPreset.rate = .multiplier(3); defaultPreset.scaleEnabled = true; defaultPreset.windowOutputMode = "viewer"
  applyDefaultPreset(&defaultPreset)
  precondition(hasDefaultEnhancement(defaultPreset))
  for mode in ["viewer", "absolute", "relative"] {
   var savedDefault = EnhancementProfile()
   savedDefault.configID = "preset:default"; savedDefault.windowOutputMode = mode
   savedDefault.sourceWindowPreset = 720; savedDefault.scaleEnabled = true
   try EnhancementProfileStore.saveCurrent(savedDefault)
   var expected = savedDefault; expected.windowOutputMode = "follow"
   precondition(EnhancementProfileStore.load() == expected)
   precondition(EnhancementProfileStore.loadPreset("preset:default") == expected)
   var customViewer = savedDefault
   customViewer.configName = "explicit-viewer"; customViewer.configID = "custom:explicit-viewer"
   try EnhancementProfileStore.saveCurrent(customViewer)
   var expectedCustom = customViewer; expectedCustom.windowOutputMode = "follow"
   precondition(EnhancementProfileStore.load() == expectedCustom)
   precondition(EnhancementProfileStore.loadNamed("explicit-viewer") == expectedCustom)
  }
  var userOverride = EnhancementProfile(); userOverride.interpolationEnabled = false; userOverride.rifeStreamEnabled = false
  try EnhancementProfileStore.save(userOverride)
  var expectedOverride = userOverride; expectedOverride.rifeStreamEnabled = true
  precondition(EnhancementProfileStore.load() == expectedOverride)
  var copiedConfig = EnhancementProfileStore.load(); copiedConfig.configName = "复制设置"; copiedConfig.configID = "custom:复制设置"
  try EnhancementProfileStore.saveNamed(copiedConfig)
  precondition(EnhancementProfileStore.loadNamed("复制设置") == copiedConfig && copiedConfig.rifeStreamEnabled)
  var legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(userOverride)) as! [String: Any]
  legacy.removeValue(forKey: "rifeStreamEnabled")
  let decodedLegacy = EnhancementProfileStore.decode(try JSONSerialization.data(withJSONObject: legacy), fallbackName: "legacy")!
  precondition(decodedLegacy.rifeStreamEnabled && !decodedLegacy.interpolationEnabled)
  LiveEngineSelection.normalize(&userOverride)
  precondition(userOverride.rifeStreamEnabled && !userOverride.interpolationEnabled)
  var native=EnhancementProfile(); native.interpolationEngineID="apple.lowlatency"; native.scaleEnabled=true; native.outputWidth=1920; native.outputHeight=1080
  applyNativeQualityPreset(&native)
  precondition(native.interpolationEnabled && native.interpolationEngineID == "rife.metal" && native.modelID == "rife-v4.25" && native.interpolationQuality == "fast" && native.rate == .multiplier(2) && !native.scaleEnabled && native.outputWidth == 0 && native.outputHeight == 0)
  precondition(EnhancementProfileStore.presets.contains { $0.id == "preset:native" })
  let sizeStats: [String: Any] = ["sizeChain": ["sourceGeneration": UInt64(4), "configVersion": UInt64(7), "endpoint": "output", "sourceWidth": 2560, "sourceHeight": 1440, "processingWidth": 1920, "processingHeight": 1080, "bufferWidth": 1920, "bufferHeight": 1080, "drawableWidth": 2560, "drawableHeight": 1440, "downsampled": true]]
  let sizeText=LiveSizeChain.text(sizeStats,generation:4,config:7)
  precondition(sizeText.contains("2560×1440") && sizeText.contains("1920×1080") && sizeText.contains("Drawable") && sizeText.contains("Downsampled"))
  precondition(LiveSizeChain.text(sizeStats,generation:4,config:8).isEmpty && LiveSizeChain.text(sizeStats,generation:5,config:7).isEmpty)
  var custom=EnhancementProfile();custom.configName="游戏";custom.interpolationEngineID="rife.metal";custom.modelID="rife-v4.26";custom.rate = .multiplier(3)
  try EnhancementProfileStore.saveNamed(custom)
  custom.modelID="rife-v4.25"
  precondition(EnhancementProfileStore.resolvedID(custom)=="custom:游戏")
  var preset=EnhancementProfile();preset.configName="游戏";preset.configID="preset:game";preset.interpolationEngineID="apple.lowlatency"
  try EnhancementProfileStore.savePreset(preset,id:"preset:game")
  preset.interpolationQuality="normal";preset.modelID="vt.llfi.temporal.1"
  precondition(EnhancementProfileStore.loadNamed("游戏")==custom)
  precondition(EnhancementProfileStore.loadPreset("preset:game")==preset)
  custom.configID="custom:游戏";custom.outputWidth=1280;try EnhancementProfileStore.saveNamed(custom);try EnhancementProfileStore.save(custom)
  precondition(EnhancementProfileStore.load()==custom && EnhancementProfileStore.loadNamed("游戏")==custom)
  precondition(EnhancementProfileStore.checkNewName("") == .invalid)
  precondition(EnhancementProfileStore.checkNewName("Game") == .duplicate)
  precondition(EnhancementProfileStore.checkNewName("游戏") == .duplicate)
  precondition(EnhancementProfileStore.checkNewName("My Profile") == .valid)
  var metadata=EnhancementProfileStore.ConfigMetadata();metadata.titles["preset:game"]="我喜欢的游戏";metadata.hiddenPresets=["preset:anime"]
  try EnhancementProfileStore.saveMetadata(metadata)
  precondition(EnhancementProfileStore.metadata().titles["preset:game"]=="我喜欢的游戏")
  precondition(EnhancementProfileStore.metadata().hiddenPresets==["preset:anime"])
  metadata.hiddenPresets=[];try EnhancementProfileStore.saveMetadata(metadata)
  precondition(EnhancementProfileStore.metadata().hiddenPresets.isEmpty)
  precondition(EnhancementProfileStore.checkRename("Default",excluding:"preset:game") == .duplicate)
  try EnhancementProfileStore.renameNamed("游戏",to:"自定义新名")
  let renamed=EnhancementProfileStore.loadNamed("自定义新名")
  precondition(renamed?.configID=="custom:自定义新名" && renamed?.modelID=="rife-v4.25" && EnhancementProfileStore.loadNamed("游戏")==nil)
  precondition(EnhancementProfileStore.loadPreset("preset:game")==preset)
  var selected=renamed!;try EnhancementProfileStore.saveCurrent(selected)
  selected.outputWidth=1440;try EnhancementProfileStore.saveCurrent(selected)
  precondition(EnhancementProfileStore.load().configID=="custom:自定义新名" && EnhancementProfileStore.loadNamed("自定义新名")?.outputWidth==1440)
  // Same order as deletion: save a valid replacement first, then remove the
  // isolated fixture. Switching and editing must never recreate its old file.
  var replacement=preset;try EnhancementProfileStore.saveCurrent(replacement)
  try FileManager.default.removeItem(at:EnhancementProfileStore.namedDirectory().appendingPathComponent("自定义新名.json"))
  replacement.outputWidth=1600;try EnhancementProfileStore.saveCurrent(replacement)
  var next=EnhancementProfile();next.configID="preset:film";next.configName="电影"
  try EnhancementProfileStore.saveCurrent(next)
  next.outputHeight=900;try EnhancementProfileStore.saveCurrent(next)
  precondition(EnhancementProfileStore.load().configID=="preset:film" && EnhancementProfileStore.load().outputHeight==900)
  precondition(EnhancementProfileStore.loadNamed("自定义新名")==nil && EnhancementProfileStore.loadPreset("preset:game")?.outputWidth==1600)
  // Choosing a preset once saved it. An untouched copy from before 0.22.0 must not hide the new one, a changed one stays.
  func reload(_ id: String, old: Bool, _ change: (inout EnhancementProfile) -> Void) throws -> EnhancementProfile? {
   var saved = EnhancementProfile(); saved.configID = id
   saved.interpolationEngineID = "rife.metal"; saved.modelID = "rife-v4.25"; saved.interpolationQuality = "fast"
   saved.rate = .multiplier(2); saved.scaleEnabled = true
   saved.srInputPreset = 720 // Factory input before 0.22.0.
   change(&saved)
   try EnhancementProfileStore.savePreset(saved, id: id)
   if old {
    let url = EnhancementProfileStore.presetDirectory().appendingPathComponent(String(id.dropFirst(7)) + ".json")
    var object = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
    object.removeValue(forKey: "presetRevision")
    try JSONSerialization.data(withJSONObject: object).write(to: url)
   }
   return EnhancementProfileStore.loadPreset(id)
  }
  for id in ["preset:game", "preset:anime"] {
   let untouched = try reload(id, old: true) { _ in }, chosenNow = try reload(id, old: false) { _ in }
   precondition(untouched == nil && chosenNow != nil)
   for change: (inout EnhancementProfile) -> Void in [{ $0.scaleEnabled = false }, { $0.outputWidth = 1920; $0.outputHeight = 1080 },
                                                     { $0.interpolationEngineID = "apple.frc" }, { $0.srInputPreset = 1080 },
                                                     { $0.interpolationQuality = "hq" }, { $0.sourceWindowPreset = 720 }, { $0.captureLimit = "60" },
                                                     { $0.efficientScaling = true }] {
    let changed = try reload(id, old: true, change)
    precondition(changed != nil, "A preset someone changed must survive the update")
   }
  }
  let other = try reload("preset:film", old: true) { _ in }
  precondition(other != nil)
  var animated = EnhancementProfile(); animated.scaleEngineID = ScalerSelection.animation; animated.srInputPreset = 1080
  let animation = animated
  applyDefaultPreset(&animated)
  precondition(animated.scaleEngineID == "apple.low-sr" && animated.srInputPreset == -1)
  animated = animation
  applyNativeQualityPreset(&animated)
  precondition(animated.scaleEngineID == "apple.low-sr" && animated.srInputPreset == 720)
  var gate=EnhancementCountdown();let first=gate.begin()!;precondition(gate.remaining==3 && gate.begin()==nil)
  precondition(gate.tick(first)==2);gate.cancel();precondition(gate.tick(first)==nil && !gate.active)
  let second=gate.begin()!;precondition(second != first && gate.tick(second)==2 && gate.tick(second)==1 && gate.tick(second)==0 && !gate.active)
  let delayed=gate.begin(seconds:5)!;precondition(gate.remaining==5 && gate.tick(first)==nil)
  for remaining in (0...4).reversed() { precondition(gate.tick(delayed)==remaining) }
  precondition(!gate.active && gate.tick(delayed)==nil)
  let suite="odf-config-contract-"+UUID().uuidString
  let defaults=UserDefaults(suiteName:suite)!
  defer { defaults.removePersistentDomain(forName:suite) }
  precondition(EnhancementDelayPreference.seconds(in:defaults)==3)
  EnhancementDelayPreference.set(7,in:defaults)
  precondition(EnhancementDelayPreference.seconds(in:UserDefaults(suiteName:suite)!)==7)
  EnhancementDelayPreference.set(5,in:defaults)
  precondition(EnhancementDelayPreference.seconds(in:UserDefaults(suiteName:suite)!)==5)
  EnhancementDelayPreference.set(20,in:defaults)
  precondition(EnhancementDelayPreference.seconds(in:UserDefaults(suiteName:suite)!)==20)
  EnhancementDelayPreference.set(99,in:defaults);precondition(EnhancementDelayPreference.seconds(in:defaults)==20)
  EnhancementDelayPreference.set(0,in:defaults);precondition(EnhancementDelayPreference.seconds(in:defaults)==1)
  EnhancementText.setLanguage("zh",in:defaults);precondition(EnhancementText.language(in:defaults))
  EnhancementText.setLanguage("en",in:defaults);precondition(!EnhancementText.language(in:UserDefaults(suiteName:suite)!))
  FPSPreference.set(true,in:defaults);precondition(FPSPreference.enabled(in:UserDefaults(suiteName:suite)!))
  FPSPreference.set(false,in:defaults);precondition(!FPSPreference.enabled(in:defaults))
  precondition(FPSPresentation.rate(59.8,observing:true,now:10,receipt:9)==59.8)
  precondition(FPSPresentation.rate(59.8,observing:false,now:10,receipt:9)==nil)
  precondition(FPSPresentation.rate(59.8,observing:true,now:11,receipt:9)==nil)
  precondition(FPSPresentation.rate(.nan,observing:true,now:10,receipt:9)==nil)
  precondition(FPSPresentation.rate(59.8,observing:true,now:10,receipt:0)==nil)
  precondition(!TargetOverlayPolicy.shouldCancel(exists:true,onscreen:false,wasOnscreen:false))
  precondition(TargetOverlayPolicy.shouldCancel(exists:true,onscreen:false,wasOnscreen:true))
  precondition(TargetOverlayPolicy.shouldCancel(exists:false,onscreen:false,wasOnscreen:false))
  func cgWindow(_ id:Int,_ owner:Int,_ layer:Int,_ w:Double,_ h:Double,_ onscreen:Bool = true,_ alpha:Double = 1) -> [String:Any] {
   [kCGWindowNumber as String:id,kCGWindowOwnerPID as String:owner,kCGWindowLayer as String:layer,
    kCGWindowIsOnscreen as String:onscreen,kCGWindowAlpha as String:alpha,
    kCGWindowBounds as String:["X":10,"Y":20,"Width":w,"Height":h]]
  }
  let targetWindow=cgWindow(101,77,0,1200,800)
  let floatingAux=cgWindow(202,77,7,500,300), transparentAux=cgWindow(203,77,0,300,200,true,0)
  let otherBrowserWindow=cgWindow(102,77,0,1000,700,true,0.65)
  let anotherAppWindow=cgWindow(301,88,0,1000,700)
  // A targeted hit must not enumerate the session. An offscreen target
  // may be absent from that query even while it still exists.
  func lookup(_ focused:[[String:Any]]?, _ fallback:[[String:Any]]?, calls:Int) -> [[String:Any]]? {
   var count = 0
   let records = TargetOverlayPolicy.targetRecords(id:101) { option, id in
    count += 1
    if count == 1 {
     precondition(option == .optionIncludingWindow && id == 101)
     return focused
    }
    precondition(option == .optionAll && id == kCGNullWindowID)
    return fallback
   }
   precondition(count == calls)
   return records
  }
  let single = lookup([targetWindow],nil,calls:1)!
  precondition(lookup(nil,[targetWindow],calls:1) == nil)
  precondition(lookup([],nil,calls:2) == nil)
  precondition(lookup([anotherAppWindow],[],calls:2)?.isEmpty == true)
  let hidden = lookup([],[cgWindow(101,77,0,1200,800,false)],calls:2)!
  precondition(TargetOverlayPolicy.evaluateWindow(hidden,orderedOnscreen:[],id:101,owner:77,frontPID:77).reason=="target_offscreen")
  let reusedID = lookup([cgWindow(101,88,0,1200,800)],[targetWindow],calls:1)!
  precondition(TargetOverlayPolicy.evaluateWindow(reusedID,orderedOnscreen:[targetWindow],id:101,owner:77,frontPID:77).reason=="target_owner_changed")
  // Choose the active app's foremost normal window, even if a previous source
  // or a nonactivating countdown panel is ahead of it in the global list.
  let countdownPanel=cgWindow(900,99,1000,2560,1440)
  let transient=cgWindow(901,77,0,66,20)
  let minimum = CGSize(width:100, height:80)
  for size in [CGSize(width:320,height:65), CGSize(width:96,height:90)] {
   let smallWindow=cgWindow(901,77,0,size.width,size.height)
   let focus=CGRect(origin:CGPoint(x:10,y:20),size:size)
   precondition(TargetOverlayPolicy.focusedWindow([smallWindow,targetWindow],frontPID:77,ownPID:99,focusedBounds:focus,minimumSize:minimum)==nil)
   precondition(TargetOverlayPolicy.focusedWindow([smallWindow,targetWindow],frontPID:77,ownPID:99,focusedBounds:focus)?.id==901)
  }
  precondition(TargetOverlayPolicy.focusedWindow([transient,targetWindow],frontPID:77,ownPID:99,minimumSize:minimum)?.id==101)
  precondition(TargetOverlayPolicy.focusedWindow([transient],frontPID:77,ownPID:99,minimumSize:minimum)==nil)
  precondition(TargetOverlayPolicy.focusedWindow([transient],frontPID:77,ownPID:99)?.id==901)
  precondition(TargetOverlayPolicy.focusedWindow([transient,otherBrowserWindow,targetWindow],frontPID:77,ownPID:99,focusedBounds:CGRect(x:10,y:20,width:1200,height:800))?.id==101)
  precondition(TargetOverlayPolicy.focusedWindow([countdownPanel,floatingAux,transparentAux,otherBrowserWindow,targetWindow],frontPID:77,ownPID:99)?.id==102)
  precondition(TargetOverlayPolicy.focusedWindow([targetWindow,anotherAppWindow],frontPID:88,ownPID:99)?.id==301)
  precondition(TargetOverlayPolicy.focusedWindow([targetWindow],frontPID:99,ownPID:99)==nil)
  precondition(TargetOverlayPolicy.focusedWindow([targetWindow],frontPID:nil,ownPID:99)==nil)
  precondition(TargetOverlayPolicy.focusedWindow([targetWindow],frontPID:88,ownPID:99)==nil)
  precondition(TargetOverlayPolicy.focusedWindow([cgWindow(101,77,0,1200,800,false)],frontPID:77,ownPID:99)==nil)
  func decision(_ windows:[[String:Any]],_ front:pid_t?=77)->TargetOverlayPolicy.WindowDecision {
   TargetOverlayPolicy.evaluateWindow(windows,orderedOnscreen:windows,id:101,owner:77,frontPID:front)
  }
  precondition(decision([floatingAux,transparentAux,targetWindow]).matches)
  let competing=decision([floatingAux,otherBrowserWindow,targetWindow])
  precondition(competing.reason=="other_window_frontmost" && competing.competing?.id==102 && competing.competing?.layer==0)
  precondition(decision([anotherAppWindow,targetWindow],88).reason=="other_app_frontmost")
  precondition(decision([cgWindow(101,77,0,1200,800,false)]).reason=="target_offscreen")
  precondition(decision([floatingAux]).reason=="target_missing")
  precondition(decision([floatingAux,cgWindow(101,77,4,1200,800),otherBrowserWindow]).matches)
  precondition(decision([targetWindow],nil).reason=="front_process_unknown")
  precondition(decision([cgWindow(101,88,0,1200,800)]).reason=="target_owner_changed")
  var missingMetadata=targetWindow; missingMetadata.removeValue(forKey:kCGWindowLayer as String)
  precondition(decision([missingMetadata]).reason=="target_metadata_incomplete")
  let allUnordered=[targetWindow,otherBrowserWindow,floatingAux]
  let orderedBehind=TargetOverlayPolicy.evaluateWindow(allUnordered,orderedOnscreen:[floatingAux,otherBrowserWindow,targetWindow],id:101,owner:77,frontPID:77)
  let orderedFront=TargetOverlayPolicy.evaluateWindow([otherBrowserWindow,targetWindow],orderedOnscreen:[targetWindow,otherBrowserWindow],id:101,owner:77,frontPID:77)
  precondition(orderedBehind.reason=="other_window_frontmost" && orderedBehind.competing?.id==102 && orderedFront.matches)
  precondition(TargetOverlayPolicy.evaluateWindow([targetWindow],orderedOnscreen:nil,id:101,owner:77,frontPID:77).reason=="onscreen_window_list_unavailable")
  precondition(TargetOverlayPolicy.evaluateWindow([targetWindow],orderedOnscreen:[otherBrowserWindow],id:101,owner:77,frontPID:77).reason=="target_not_in_ordered_list")
  precondition(TargetOverlayPolicy.evaluateWindow([targetWindow],orderedOnscreen:[cgWindow(101,88,0,1200,800)],id:101,owner:77,frontPID:77).reason=="target_identity_changed_in_ordered_list")
  precondition(decision([cgWindow(101,77,0,1200,800,true,0)]).reason=="target_transparent")
  // Fullscreen source bars and real competitors in actual front-to-back order.
  func positioned(_ id:Int, _ x:Double, _ y:Double, _ w:Double, _ h:Double) -> [String:Any] {
   var window=cgWindow(id,77,0,w,h); window[kCGWindowBounds as String] = ["X":x,"Y":y,"Width":w,"Height":h]
   window[kCGWindowName as String] = "window-\(id)"; return window
  }
  let full=positioned(101,0,0,2560,1440)
  let upper=positioned(41844,0,-81,2560,81), toolbar=positioned(47424,0,0,2560,115)
  var strip=toolbar
  strip[kCGWindowName as String]=""
  let monitor=CGRect(x:0,y:0,width:2560,height:1440)
  func pick(_ list:[[String:Any]], focus:CGRect?=nil, displays:[CGRect]?=nil) -> UInt32? {
   TargetOverlayPolicy.focusedWindow(list,frontPID:77,ownPID:99,focusedBounds:focus,minimumSize:minimum,displays:displays ?? [monitor])?.id
  }
  let captured=TargetOverlayPolicy.focusedWindow([strip,full],frontPID:77,ownPID:99,minimumSize:minimum,displays:[monitor])
  precondition(captured?.id == 101, "fullscreen shortcut picked toolbar instead of movie")
  precondition(pick([full])==101 && pick([strip,otherBrowserWindow,full])==47424)
  precondition(pick([toolbar,full])==47424 && pick([strip,targetWindow])==47424)
  precondition(pick([strip,full],focus:CGRect(x:0,y:0,width:2560,height:115))==47424)
  precondition(pick([strip,full],displays:[])==47424)
  precondition(pick([strip,cgWindow(111,88,0,2560,1440)])==47424)
  var upperStrip=upper
  upperStrip[kCGWindowName as String]=""
  precondition(pick([upperStrip,strip,full])==101)
  precondition(TargetOverlayPolicy.focusedWindow([strip,full],frontPID:77,ownPID:99,displays:[monitor])?.id==101)
  let resized=TargetOverlayPolicy.evaluateWindow(single,orderedOnscreen:[upper,toolbar,full],id:101,owner:77,frontPID:77)
  precondition(resized.matches && resized.target?.bounds.width==2560 && resized.ignored.count==2)
  let occluded=TargetOverlayPolicy.evaluateWindow(single,orderedOnscreen:[upper,otherBrowserWindow,full],id:101,owner:77,frontPID:77)
  precondition(occluded.reason=="other_window_frontmost" && occluded.competing?.id==102)
  precondition(decision([upper,full]).matches)
  precondition(decision([toolbar,full]).matches)
  precondition(decision([toolbar,positioned(101,0,0,2550,1440)]).matches)
  var wider=positioned(932,0,0,2570,115)
  wider[kCGWindowName as String]=""
  precondition(pick([wider,full])==932)
  let bothBars=decision([upper,toolbar,full])
  precondition(bothBars.matches && bothBars.ignored.map(\.id)==[41844,47424] && bothBars.ignored.map(\.name)==["window-41844","window-47424"])
  precondition(decision([upper,toolbar]).ignored.isEmpty)
  precondition(decision([positioned(41844,1884,-81,2560,81),positioned(101,1884,0,2560,1440)]).matches)
  let beneath=decision([upper,positioned(500,20,100,600,400),full])
  precondition(beneath.reason=="other_window_frontmost" && beneath.competing?.id==500)
  for item in [positioned(501,0,0,600,400),positioned(502,0,0,2560,375),positioned(503,0,0,1200,100),
               positioned(504,0,1340,2560,100),positioned(505,20,0,2560,100)] {
   precondition(decision([item,full]).reason=="other_window_frontmost")
  }
  // Preparation, failure/revoke, and geometry-loss never click through.
  precondition(!TargetOverlayPolicy.interactionCanPassThrough(available:true,routerActive:false))
  precondition(TargetOverlayPolicy.interactionCanPassThrough(available:true,routerActive:true))
  precondition(!TargetOverlayPolicy.interactionCanPassThrough(available:false,routerActive:false))
  let owned=TargetOverlayPolicy.interactionOwnedPassThrough(output:202,controls:203,huds:[204])
  precondition(owned == Set([202,203,204]) && !owned.contains(301)) // ordinary workbench/other windows remain competitors
  precondition(P1AXInvestigation.rectMatches(CGRect(x:10,y:20,width:640,height:512),CGRect(x:11,y:20,width:640,height:512)))
  precondition(!P1AXInvestigation.rectMatches(CGRect(x:10,y:20,width:640,height:512),CGRect(x:14,y:20,width:640,height:512)))
  precondition(P1AXInvestigation.uniqueGeometry(total:2,readable:2,matches:1,listSucceeded:true))
  precondition(!P1AXInvestigation.uniqueGeometry(total:2,readable:1,matches:1,listSucceeded:true))
  precondition(!P1AXInvestigation.uniqueGeometry(total:2,readable:2,matches:2,listSucceeded:true))
  precondition(!P1AXInvestigation.uniqueGeometry(total:9,readable:9,matches:1,listSucceeded:true))
  precondition(!P1AXInvestigation.uniqueGeometry(total:1,readable:1,matches:1,listSucceeded:false))
  precondition(P1FocusPolicy.decide(targetReady:false,acquired:false,ownFront:true,now:2,deadline:5) == .wait)
  precondition(P1FocusPolicy.decide(targetReady:false,acquired:false,ownFront:true,now:5,deadline:5) == .cancel)
  precondition(P1FocusPolicy.decide(targetReady:false,acquired:false,ownFront:false,now:2,deadline:5) == .cancel)
  precondition(P1FocusPolicy.decide(targetReady:true,acquired:false,ownFront:false,now:2,deadline:5) == .ready)
  precondition(P1FocusPolicy.decide(targetReady:false,acquired:true,ownFront:true,now:2,deadline:5) == .cancel)
  var wait=P1ObstructionWait()
  precondition(wait.observe(blocked:true,now:100,generation:1,config:2))
  precondition(wait.observe(blocked:true,now:104.9,generation:1,config:2))
  precondition(wait.observe(blocked:false,now:104.95,generation:1,config:2))
  precondition(wait.observe(blocked:true,now:105,generation:1,config:2))
  precondition(!wait.observe(blocked:true,now:110,generation:1,config:2))
  wait.reset(); precondition(wait.observe(blocked:true,now:111,generation:1,config:2))
  precondition(!wait.observe(blocked:false,now:116,generation:1,config:2)) // clear after deadline cannot revive
  wait.reset(); precondition(wait.observe(blocked:true,now:120,generation:1,config:2))
  precondition(!wait.observe(blocked:true,now:121,generation:2,config:2))
  precondition(wait.observe(blocked:true,now:130,generation:1,config:2))
  precondition(!wait.observe(blocked:true,now:131,generation:1,config:3))
  wait.reset(); precondition(!wait.observe(blocked:true,now:0,generation:0,config:2))
  let sourceRect=CGRect(x:10,y:20,width:640,height:480)
  func clear(_ windows:[[String:Any]]?,_ passthrough:Set<CGWindowID> = []) -> Bool {
   TargetOverlayPolicy.interactionUnobstructed(windows,id:101,owner:77,source:sourceRect,passthrough:passthrough)
  }
  let smallPopup=cgWindow(207,77,8,20,20)
  precondition(clear([targetWindow]))
  precondition(!clear([smallPopup,targetWindow]))
  precondition(!clear([anotherAppWindow,targetWindow]))
  precondition(clear([floatingAux,targetWindow],[202]))
  precondition(!clear([transparentAux,targetWindow])) // alpha alone does not establish hit-test pass-through
  precondition(!clear([cgWindow(209,88,9,20,20,true,0.005),targetWindow]))
  precondition(!clear(nil) && !clear([smallPopup]) && !clear([missingMetadata,targetWindow]))
  var noAlpha=smallPopup; noAlpha.removeValue(forKey:kCGWindowAlpha as String)
  precondition(!clear([noAlpha,targetWindow]))
  // A real prior-policy counterexample: valid disjoint bounds with missing
  // metadata failed normalizeWindow, but cannot intercept any source point.
  let farPartial: [String:Any] = [kCGWindowNumber as String: 901,
      kCGWindowBounds as String: ["X": 4000, "Y": 4000, "Width": 0.5, "Height": 0.5]]
  precondition(TargetOverlayPolicy.normalizeWindow(farPartial) == nil && clear([farPartial,targetWindow]))
  var farMissingID=farPartial; farMissingID.removeValue(forKey:kCGWindowNumber as String)
  precondition(clear([farMissingID,targetWindow]))
  let tinyOverlap=cgWindow(208,77,9,0.5,0.5)
  let tinyResult=TargetOverlayPolicy.interactionGuard([tinyOverlap,targetWindow],id:101,owner:77,source:sourceRect,passthrough:[])
  precondition(!tinyResult.clear && tinyResult.reason == "overlapping_window" && (tinyResult.blocker["windowID"] as? CGWindowID) == 208)
  var unknownBounds=smallPopup; unknownBounds.removeValue(forKey:kCGWindowBounds as String)
  let unknownResult=TargetOverlayPolicy.interactionGuard([unknownBounds,targetWindow],id:101,owner:77,source:sourceRect,passthrough:[])
  precondition(!unknownResult.clear && unknownResult.missing.contains("bounds") && unknownResult.targetFound == "yes")
  let missingAlphaResult=TargetOverlayPolicy.interactionGuard([noAlpha,targetWindow],id:101,owner:77,source:sourceRect,passthrough:[])
  precondition(!missingAlphaResult.clear && missingAlphaResult.missing.contains("alpha"))
  var noTargetAlpha=targetWindow; noTargetAlpha.removeValue(forKey:kCGWindowAlpha as String)
  precondition(!clear([noTargetAlpha]) && !clear([cgWindow(101,88,0,1200,800)]))
  var workbench=anotherAppWindow; workbench[kCGWindowName as String]="private title"
  let workbenchResult=TargetOverlayPolicy.interactionGuard([workbench,targetWindow],id:101,owner:77,source:sourceRect,passthrough:owned)
  precondition(!workbenchResult.clear && workbenchResult.reason == "overlapping_window" && workbenchResult.blocker["title"] == nil && workbenchResult.blocker[kCGWindowName as String] == nil)
  precondition(clear([floatingAux,targetWindow],[202]))
  func reveals(_ t:UInt64,_ g:UInt64,_ c:UInt64,_ visible:Bool)->Bool {
   TargetOverlayPolicy.canReveal(token:t,currentToken:3,generation:g,currentGeneration:4,config:c,currentConfig:5,targetReady:visible)
  }
  precondition(reveals(3,4,5,true) && !reveals(2,4,5,true) && !reveals(3,3,5,true) && !reveals(3,4,4,true) && !reveals(3,4,5,false))
  let screen=NSRect(x:-1440,y:180,width:1440,height:900)
  let display=CGRect(x:-2880,y:-360,width:2880,height:1800)
  let target=CGRect(x:-2680,y:-160,width:800,height:400)
  precondition(TargetOverlayPolicy.nativeFrame(target,cgDisplay:display,screen:screen)==NSRect(x:-1340,y:780,width:400,height:200))
  let primary=NSRect(x:0,y:0,width:1920,height:1080), targetFrame=NSRect(x:50,y:60,width:800,height:600)
  // A virtual display with completed frames must never trigger a false
  // restart. Stop those completions and the existing recovery still runs.
  var untimedHealth = R7PresentationHealth()
  for n: UInt64 in 1...12 {
   let progress = untimedHealth.observe(generation: 1, config: 4, running: true, visible: true, accepted: 24*n,
       presented: 0, changingContent: true, untimedSequence: 40*n)
   precondition(!progress.rearm && untimedHealth.stallSeconds == 0)
  }
  for n: UInt64 in 13...17 {
   let frozen = untimedHealth.observe(generation: 1, config: 4, running: true, visible: true, accepted: 24*n,
       presented: 0, changingContent: true, untimedSequence: 480)
   precondition(frozen.rearm == (n == 15))
  }

  // A stalled old generation/config must never spend a new one's single retry.
  var health = R7PresentationHealth()
  func sample(_ gen: UInt64, _ config: UInt64, _ accepted: UInt64, _ presented: UInt64, _ changing: Bool = true, _ running: Bool = true) -> (Bool, Bool) {
   let result = health.observe(generation: gen, config: config, running: running, visible: true, accepted: accepted, presented: presented, changingContent: changing)
   return (result.firstStall, result.rearm)
  }
  precondition(!sample(1,1,10,2).1)
  precondition(!sample(1,1,11,2).1 && !sample(1,1,12,2).1)
  let firstStall = sample(1,1,13,2); precondition(firstStall.0 && firstStall.1)
  precondition(!sample(1,1,14,2).1)
  precondition(!sample(2,1,1,0).1 && health.stallSeconds == 0 && !health.recoveryAttempted)
  precondition(!sample(2,1,2,0).1 && !sample(2,1,3,0).1 && sample(2,1,4,0).1)
  precondition(!sample(2,2,5,0).1 && health.stallSeconds == 0 && !health.recoveryAttempted)
  precondition(!sample(2,2,6,0,false).1 && !sample(2,2,7,0,false).1 && !sample(2,2,8,0,false).1)
  precondition(sample(2,2,9,0,true).1)
  precondition(!sample(2,2,9,0,true,false).1 && !health.recoveryAttempted && health.stallSeconds == 0)
  precondition(!sample(2,2,10,0).1 && !sample(2,2,11,0).1 && !sample(2,2,12,0).1 && sample(2,2,13,0).1)
  precondition(!sample(2,2,14,1).1 && !health.recoveryAttempted)
  precondition(!sample(2,2,1,0).1 && health.stallSeconds == 0)
  func freshChange(_ now: UInt64, _ host: UInt64, _ gen: UInt64 = 7, _ cfg: UInt64 = 8, _ epoch: UInt64 = 9, _ stale: Bool = false) -> Bool {
   R7ContentChangeEvidence.isFresh(now: now, host: host, numer: 1, denom: 1, generation: 7, config: 8, epoch: 9,
     evidenceGeneration: gen, evidenceConfig: cfg, evidenceEpoch: epoch, snapshotStale: stale)
  }
  precondition(freshChange(2_000_000_000, 1_000_000_000))
  precondition(!freshChange(3_000_000_001, 1_000_000_000) && !freshChange(2_000_000_000, 0))
  precondition(!freshChange(2_000_000_000, 1_000_000_000, 6) && !freshChange(2_000_000_000, 1_000_000_000, 7, 7))
  precondition(!freshChange(2_000_000_000, 1_000_000_000, 7, 8, 8) && !freshChange(2_000_000_000, 1_000_000_000, 7, 8, 9, true))
  precondition(!freshChange(999_999_999, 1_000_000_000))
  var staticAfterMotion = R7PresentationHealth()
  for tick in 0...7 {
   let now = UInt64(2 + tick) * 1_000_000_000
   let result = staticAfterMotion.observe(generation: 7, config: 8, running: true, visible: true,
       accepted: UInt64(100 + tick), presented: 3, changingContent: freshChange(now, 1_000_000_000))
   precondition(!result.rearm) // Accepted frames keep advancing long after the last actual sampled change.
  }
  precondition(staticAfterMotion.stallSeconds >= 3 && !staticAfterMotion.recoveryAttempted)
  let freshMotion = staticAfterMotion.observe(generation: 7, config: 8, running: true, visible: true,
      accepted: 108, presented: 3, changingContent: freshChange(10_000_000_000, 9_800_000_000))
  precondition(freshMotion.rearm)
  let footer = FooterMetrics.lines(target:"目标 ≈120",output:"输出 59.5 FPS",generation:"生成 1.0/秒 · 按期合成 0.0/秒",
    budget:"插帧预算不足（需要 124 ms，可用 71 ms）",stalled:"",overdue:"",supplemental:["合成 1/100", "显示器上限"])
  precondition(footer.primary == "目标 ≈120 · 输出 59.5 FPS · 生成 1.0/秒 · 按期合成 0.0/秒")
  precondition(footer.secondary.hasPrefix("插帧预算不足（需要 124 ms，可用 71 ms）") && footer.secondary.contains("合成 1/100"))
  let englishFooter = FooterMetrics.lines(target:"Target ≈120",output:"Output 59.5 FPS",generation:"Generated 1.0/s · on-time 0.0/s",
    budget:"FRC budget limited (needs 124 ms, allows 71 ms)",stalled:"",overdue:"",supplemental:[])
  precondition(englishFooter.primary.contains("Target ≈120") && englishFooter.primary.contains("Output 59.5 FPS") && englishFooter.primary.contains("on-time 0.0/s"))
  precondition(englishFooter.secondary == "FRC budget limited (needs 124 ms, allows 71 ms)")
  precondition(FooterMetrics.lines(target:"",output:"",generation:"",budget:"",stalled:"",overdue:"",supplemental:[]).primary.isEmpty)
  // Untimed display: the note stays on the first line, visible in the default 560 pt workbench;
  // the second line, where the low-output hint is truncated at the tail, does not change.
  precondition(FooterMetrics.output(59.5, untimed: false) == "Output 59.5 FPS" && FooterMetrics.output(nil, untimed: false) == "Output — FPS")
  precondition(FooterMetrics.timing(["intervalP95Ms": 16.666667, "intervalMaxMs": 50.0]) == "95% of frame gaps ≤ 16.7 ms · Longest 50.0 ms")
  precondition(FooterMetrics.timing(["intervalP95Ms": 16.6, "intervalMaxMs": 50.0, "outputPresentationUntimed": true]).isEmpty)
  precondition(FooterMetrics.timing(["intervalP95Ms": 33.3, "intervalMaxMs": 16.6]).isEmpty)
  precondition(FooterMetrics.timing([:]).isEmpty)
  let hd = CGSize(width: 1920, height: 1080)
  precondition(FooterMetrics.processing(hd, source: (3840,2160)) == "Interpolation 1920×1080")
  precondition(FooterMetrics.processing(hd, source: (1920,1080)).isEmpty)
  precondition(FooterMetrics.processing(.zero, source: (3840,2160)).isEmpty)
  precondition(FooterMetrics.fileCoverage(1, guided: true, reduced: 0, source: 24) == "GPU-assisted · 100% coverage")
  precondition(FooterMetrics.fileCoverage(0.8, guided: false, reduced: 0, source: 24) == "Frame generation coverage 80%")
  precondition(FooterMetrics.fileCoverage(1, guided: false, reduced: 48, source: 24) == "Current rate · 100% coverage")
  precondition(FooterMetrics.fileCoverage(1, guided: true, reduced: 24, source: 24).isEmpty)
  precondition(FooterMetrics.fileCoverage(.nan, guided: false, reduced: 0, source: 24).isEmpty)
  let compact = FooterMetrics.fileLines(output: "Output 3840×2160", processing: "", rate: "60 FPS",
      coverage: "GPU-assisted · 100% coverage", lag: "Video delay ≈ 45 ms", fits: { $0.count < 44 })
  precondition(compact.text == "Output 3840×2160 · Video delay ≈ 45 ms\n60 FPS · GPU-assisted · 100% coverage")
  precondition(!compact.detail.contains("\n") && compact.detail.contains("Video delay"))
  let fitted = FooterMetrics.fileLines(output: "Output 3840×2160", processing: "Interpolation 1920×1080", rate: "60 FPS",
      coverage: "90% coverage", lag: "Video delay ≈ 45 ms", fits: { $0.count < 41 })
  precondition(fitted.text.contains("Interpolation 1920×1080") && fitted.detail.contains("Video delay"))
  let untimedOutput = FooterMetrics.output(59.5, untimed: true)
  precondition(untimedOutput.contains("—") && !untimedOutput.contains("59.5") && untimedOutput.contains("no frame timing"))
  let untimedPrimary = FooterMetrics.lines(target:"Target ≈120",output:untimedOutput,generation:"",budget:"",stalled:"",overdue:"",supplemental:[]).primary
  let footerFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
  precondition((untimedPrimary as NSString).size(withAttributes: [.font: footerFont]).width <= 500,
               "untimed FPS note must fit the first footer line of the default workbench")
  precondition(TargetOverlayPolicy.windowInputAligned(viewMode:"enhanced"))
  precondition(TargetOverlayPolicy.windowInputAligned(viewMode:"original"))
  precondition(!TargetOverlayPolicy.windowInputAligned(viewMode:"compare"))
  precondition(TargetOverlayPolicy.outputFrame(target:targetFrame,fullscreen:false,display:primary)==targetFrame)
  precondition(TargetOverlayPolicy.outputFrame(target:targetFrame,fullscreen:true,display:primary)==primary)
  precondition(TargetOverlayPolicy.outputFrame(target:targetFrame,fullscreen:true,display:nil)==nil)
  let savedViewer = "viewer"
  var followOverride = true // Esc changes only session state, not the saved preference.
  precondition(!TargetOverlayPolicy.activeWindowViewer(windowTarget:true,viewerSelected:savedViewer == "viewer",viewerFollowOverride:followOverride))
  precondition(!TargetOverlayPolicy.usesFullscreen(windowTarget:true,explicitViewer:true,interactiveAvailable:false,diagnosticFullscreen:false,viewerFollowOverride:followOverride))
  followOverride = false // A successful new apply clears the override.
  precondition(savedViewer == "viewer" && TargetOverlayPolicy.activeWindowViewer(windowTarget:true,viewerSelected:savedViewer == "viewer",viewerFollowOverride:followOverride))
  precondition(TargetOverlayPolicy.usesFullscreen(windowTarget:true,explicitViewer:true,interactiveAvailable:false,diagnosticFullscreen:false,viewerFollowOverride:followOverride))
  precondition(TargetOverlayPolicy.usesFullscreen(windowTarget:true,explicitViewer:false,interactiveAvailable:true,diagnosticFullscreen:false,viewerFollowOverride:true))
  precondition(TargetOverlayPolicy.usesFullscreen(windowTarget:true,explicitViewer:true,interactiveAvailable:false,diagnosticFullscreen:true,viewerFollowOverride:true))
  let cadenceScreens = [NSRect(x:0,y:0,width:1000,height:800), NSRect(x:1000,y:0,width:1000,height:800)]
  precondition(TargetOverlayPolicy.screenIndex(target:NSRect(x:700,y:50,width:400,height:300),screens:cadenceScreens)==0)
  precondition(TargetOverlayPolicy.screenIndex(target:NSRect(x:900,y:50,width:400,height:300),screens:cadenceScreens)==1)
  precondition(TargetOverlayPolicy.screenIndex(target:NSRect(x:2100,y:50,width:100,height:100),screens:cadenceScreens)==nil)
  precondition(VideoSRAvailability.readyFactors(isFile:false,inputReady:true,factors:[2]) == [])
  precondition(LiveEngineSelection.fromPopup(0,quality:"fast").engine == "rife.metal")
  precondition(LiveEngineSelection.fromPopup(1,quality:"normal").engine == "apple.lowlatency")
  precondition(LiveEngineSelection.fromPopup(2,quality:"quality").model == "vt.frc.quality")
  for index in [-1,3,8] { precondition(LiveEngineSelection.fromPopup(index,quality:"normal").engine == "rife.metal") }
  for engine in ["apple.lowlatency", "apple.frc"] {
   var apple = EnhancementProfile(); apple.configName = engine; apple.configID = "custom:" + engine
   apple.interpolationEngineID = engine; apple.interpolationQuality = "quality"; apple.rate = .multiplier(4); apple.tierID = "custom"
   LiveEngineSelection.normalize(&apple)
   try EnhancementProfileStore.saveCurrent(apple)
   precondition(EnhancementProfileStore.load() == apple && EnhancementProfileStore.loadNamed(engine) == apple,
                "An Apple selection must survive reopening and named-config selection")
   if engine == "apple.lowlatency" {
    precondition(apple.rate == .multiplier(4) && apple.modelID == "vt.llfi.temporal.2")
    apple.sourceKind = "file"; LiveEngineSelection.normalize(&apple)
    precondition(apple.rate == .multiplier(2) && apple.modelID == "vt.llfi.temporal.1")
    apple.sourceKind = "window"; apple.rate = .fixedFPS(numerator:60,denominator:1)
    LiveEngineSelection.normalize(&apple); precondition(apple.rate == .multiplier(2))
   } else {
    precondition(apple.interpolationQuality == "quality" && apple.modelID == "vt.frc.quality")
    apple.sourceKind = "file"; LiveEngineSelection.normalize(&apple)
    precondition(apple.interpolationQuality == "normal" && apple.modelID == "vt.frc.normal")
   }
  }
  precondition(LiveCoverage.modelScheduled(total:100,held:100)==0 && LiveCoverage.modelScheduled(total:100,held:40)==60 && LiveCoverage.modelScheduled(total:0,held:1)==0)
  var tracker=LiveApplyTracker(); let firstRequest=tracker.begin(); let secondRequest=tracker.begin()
  precondition(!tracker.resolve(firstRequest,state:2) && tracker.pending==secondRequest)
  precondition(tracker.resolve(secondRequest,state:1) && tracker.pending==secondRequest)
  precondition(!tracker.resolve(firstRequest,state:0) && tracker.pending==secondRequest)
  precondition(tracker.resolve(secondRequest,state:0) && tracker.pending==nil)
  let third=tracker.begin(); tracker.cancel(); precondition(!tracker.resolve(third,state:2))
  precondition(VideoSRAvailability.readyFactors(isFile:false,inputReady:true,factors:[2,4]) == [4])
  precondition(VideoSRAvailability.readyFactors(isFile:true,inputReady:true,factors:[4,2]) == [2,4])
  precondition(VideoSRAvailability.readyFactors(isFile:true,inputReady:false,factors:[4]) == [])
  var videoSR=EnhancementProfile();videoSR.sourceKind="file";videoSR.scaleEnabled=true;videoSR.scaleEngineID="apple.video-sr";videoSR.outputWidth=1920;videoSR.outputHeight=1080;videoSR.interpolationEnabled=true;videoSR.interpolationEngineID="rife.metal";videoSR.modelID="rife-v4.26";videoSR.rate = .multiplier(2)
  try EnhancementProfileStore.save(videoSR);videoSR.modelID="rife-v4.25"
  precondition(EnhancementProfileStore.load()==videoSR)
  _ = EnhancementText.t("Technology Library","技术库")
  precondition(EnhancementText.translated("技术库",chinese:false)=="Technology Library")
  precondition(EnhancementText.translated("用户来源",chinese:false)=="用户来源")
  print("{\"ok\":true,\"legacyCollisionPreserved\":true,\"presetSeparate\":true,\"editReadback\":true,\"renameAndRestoreMetadata\":true,\"countdownCancelAndIdempotence\":true,\"fpsPreference\":true,\"browserMetadataSelection\":true,\"onscreenOrderUsed\":true,\"competingNormalWindowHidden\":true,\"auxiliaryAndNonzeroTarget\":true,\"offscreenAndOtherOwner\":true,\"nameValidation\":true,\"isolatedLanguagePreferences\":true,\"fileVideoSRCombinationReadback\":true,\"videoSRLiveFactorBoundary\":true,\"r7RecoveryLifecycle\":true,\"workbenchActionStates\":true,\"displayOutputPending\":true,\"scope\":\"isolated store/timer/CG metadata/preferences/actions contract; no GUI or live user config\"}")
 }
}
