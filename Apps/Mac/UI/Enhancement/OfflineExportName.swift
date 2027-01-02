import Foundation

// Filled in once by inspection and only read afterwards.
extension SPOfflineMediaInfo: @unchecked Sendable {}

/// Names an exported copy the same way in the export window and the `odf` command.
enum OfflineExportName {
    /// Tells the file someone agreed to replace from anything put there later.
    static func mark(_ url: URL) -> String? {
        guard let file = try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path),
              let number = file[.systemFileNumber] as? UInt64, let size = file[.size] as? UInt64,
              let date = file[.modificationDate] as? Date else { return nil }
        return "\(number)-\(size)-\(Int(date.timeIntervalSince1970))"
    }

    static func rate(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(format: "%.2f", value)
    }

    /// The file name without its extension, such as "Trip 4K 48fps".
    static func copy(of source: URL, upscale: SPOfflineUpscale, rate: Double?, slowdown: Int = 1, cleanup: SPOfflineCleanup = .none, animation: Bool = false,
                     sharpened: Bool = false, bitrate: SPOfflineBitrate = .high) -> String {
        var name = [source.deletingPathExtension().lastPathComponent]
        if upscale.rawValue != 0 { name.append(upscale.rawValue == 2160 ? "4K" : "1440p") }
        if let rate { name.append("\(Int(rate.rounded()))fps") }
        if slowdown > 1 { name.append("slow\(slowdown)x") }
        if let word = [SPOfflineCleanup.noise: "denoised", .lightNoise: "lightly denoised", .compression: "cleaned"][cleanup] { name.append(word) }
        if animation { name.append("animation") }
        if sharpened { name.append("sharp") }
        if let word = [SPOfflineBitrate.medium: "smaller", .low: "smallest"][bitrate] { name.append(word) }
        return name.joined(separator: " ")
    }
}
