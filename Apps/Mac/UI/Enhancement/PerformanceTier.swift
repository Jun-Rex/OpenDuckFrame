import Foundation
import IOKit
import Metal

/// What this Mac can carry, read from its hardware rather than from a list of models.
struct MacCapability: Equatable {
    var gpuCores: Int
    /// 7 for M1, 8 for M2, 9 for M3 and M4, 10 for M5. Zero when the GPU is not Apple's own.
    var gpuFamily: Int
    var memoryGB: Int

    static let current: MacCapability = {
        var cores = 0
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AGXAccelerator"))
        if service != 0 {
            cores = (IORegistryEntryCreateCFProperty(service, "gpu-core-count" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? Int) ?? 0
            IOObjectRelease(service)
        }
        let device = MTLCreateSystemDefaultDevice()
        // Raw values reach families newer than the SDK's names.
        let family = (7...15).last { raw in MTLGPUFamily(rawValue: 1000 + raw).map { device?.supportsFamily($0) == true } ?? false } ?? 0
        return MacCapability(gpuCores: cores, gpuFamily: family, memoryGB: Int(ProcessInfo.processInfo.physicalMemory >> 30))
    }()

    /// GPU throughput in M3-core equivalents, fitted to published Metal results.
    var score: Double {
        let perCore: [Int: Double] = [7: 0.75, 8: 0.9, 9: 1.0, 10: 1.5]
        return Double(gpuCores) * (gpuFamily > 10 ? 1.6 : perCore[gpuFamily] ?? 0)
    }
}

enum PerformanceTier: String, CaseIterable {
    case low, medium, high

    init(_ mac: MacCapability) {
        switch mac.score {
        case ...10: self = .low
        case ..<26: self = .medium
        default: self = mac.memoryGB >= 24 ? .high : .medium
        }
    }

    // Set only by the isolated, single-threaded store contract executable.
    nonisolated(unsafe) static var testTier: PerformanceTier?
    private static let hardware = PerformanceTier(.current)
    static var detected: PerformanceTier { testTier ?? hardware }

    /// 4× needs a display that can show 96 pictures a second. Upscaling already doubles
    /// the work for each picture, so 4× is for unscaled output.
    func multiplier(scaling: Bool, displayHz: Double) -> Int {
        self == .high && !scaling && displayHz >= 95 ? 4 : 2
    }

    /// The most pictures to make from each picture of a movie when matching the display:
    /// 24 to 60, or 24 to 120 where that fits.
    func matchRatio(scaling: Bool) -> Double { self == .high && !scaling ? 5 : 2.5 }

    @MainActor var title: String {
        switch self {
        case .low: EnhancementText.t("Low", "低档")
        case .medium: EnhancementText.t("Medium", "中档")
        case .high: EnhancementText.t("High", "高档")
        }
    }

    /// Names typical members and what the tier does. The tier itself comes from the hardware.
    @MainActor var summary: String {
        switch self {
        case .low: EnhancementText.t("MacBook Air and other Macs with a base M1 to M4. Automatic video settings favor detail and may add fewer frames under load.",
                                     "MacBook Air 等 M1 至 M4 基础款。视频自动档优先保留细节，负载高时可减少补帧。")
        case .medium: EnhancementText.t("Base M5 and M6, most Pro chips and M1 Max. On a 60 Hz display, a 24 FPS video can target 60 FPS.",
                                        "M5、M6 基础款、多数 Pro 芯片和 M1 Max。在 60 赫兹屏幕上，24 帧视频可匹配到 60 帧。")
        case .high: EnhancementText.t("M2 Max and later Max chips, and every Ultra. Up to 120 FPS on a 120 Hz display, without upscaling.",
                                      "M2 Max 及之后的 Max 芯片、各代 Ultra。不开超分时，在 120 赫兹屏幕上补到 120 帧。")
        }
    }
}
