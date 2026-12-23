#if !SP_APP_STORE
import Foundation

/// A frozen interval from a single committed plan. Never hold a processor dictionary or pixel buffer.
struct SPPerformanceDraft: Sendable {
    let sample: SPPerformanceSample
    let source, engine, scale: String

    init(sample: SPPerformanceSample, source: ActivitySource, engineID: String, scaleID: String?) {
        self.sample = sample
        self.source = source.rawValue
        engine = switch engineID {
        case "apple.lowlatency": "apple_low"
        case "apple.frc": "apple_frc"
        case "rife.metal": "odf"
        default: "other"
        }
        scale = switch scaleID {
        case nil: "off"
        case "apple.low-sr": "apple_rt"
        case "apple.video-sr": "apple_video"
        default: "other"
        }
    }
}

/// Exactly one preview and one UUID per user-approved submission, including retries.
struct SPPerformanceReport: Encodable, Sendable {
    let schema = 1
    let id, version, source, engine, chip, input, processing, output, scale, reason, cadence, limit: String
    let os, build, multiplier, seconds, sourceFPS, targetFPS, presentedFPS, hz: Int
    let scheduled, generated, original, synthetic, late, deadline, queue, evicted, skipped: Int
    let frameP95, readyP95, bufferMs: Int
    var symptom: String
    var code: String { String(id.prefix(8)).uppercased() }

    init(_ draft: SPPerformanceDraft, version: String, automatic: Bool) {
        id = UUID().uuidString.lowercased()
        self.version = version
        build = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 1
        chip = Self.family
        os = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        source = draft.source
        engine = draft.engine
        scale = draft.scale
        let s = draft.sample
        reason = !automatic && s.reason == "unknown" ? "manual" : s.reason
        symptom = automatic ? "auto" : "no_change"
        input = s.input
        processing = s.processing
        output = s.output
        cadence = s.cadence
        limit = s.limit
        multiplier = s.multiplier
        seconds = s.seconds
        sourceFPS = s.sourceFPS
        targetFPS = s.targetFPS
        presentedFPS = s.presentedFPS
        hz = s.hz
        scheduled = s.scheduled
        generated = s.generated
        original = s.original
        synthetic = s.synthetic
        late = s.late
        deadline = s.deadline
        queue = s.queue
        evicted = s.evicted
        skipped = s.skipped
        frameP95 = s.frameP95
        readyP95 = s.readyP95
        bufferMs = s.bufferMs
    }

    // Only evaluated when opening a preview. Never transmit the model string.
    private static let family: String = {
        var name = [CChar](repeating: 0, count: 128)
        var length = name.count
        guard sysctlbyname("machdep.cpu.brand_string", &name, &length, nil, 0) == 0 else { return "other" }
        let parts = String(decoding: name.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) },
                           as: UTF8.self).lowercased().split(separator: " ")
        return ["m1","m2","m3","m4","m5","m6"].first { parts.contains(Substring($0)) } ?? "other"
    }()
}
#endif
