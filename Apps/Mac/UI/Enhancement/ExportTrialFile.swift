import Foundation

/// Copy the completed enhanced movie, including its embedded tracks, without encoding again.
enum ExportTrialFile {
    enum Failure: Error { case original, changed, temporaryFolder }

    static func save(_ clip: URL, to target: URL, sources: [URL], replacing mark: String?) throws {
        let manager = FileManager.default
        let resolved = target.standardizedFileURL.resolvingSymlinksInPath()
        // The app removes the whole trial directory on a range change or close.
        var relation = FileManager.URLRelationship.other
        try manager.getRelationship(&relation, ofDirectoryAt: clip.deletingLastPathComponent().resolvingSymlinksInPath(),
                                    toItemAt: target.deletingLastPathComponent().resolvingSymlinksInPath())
        guard relation == .other else { throw Failure.temporaryFolder }
        let existing = try? manager.attributesOfItem(atPath: target.path)
        guard !sources.contains(where: { source in
            if source.standardizedFileURL.resolvingSymlinksInPath() == resolved { return true }
            guard let existing, let info = try? manager.attributesOfItem(atPath: source.resolvingSymlinksInPath().path) else { return false }
            return existing[.systemNumber] as? UInt64 == info[.systemNumber] as? UInt64
                && existing[.systemFileNumber] as? UInt64 == info[.systemFileNumber] as? UInt64
        }) else { throw Failure.original }
        guard existing == nil || (mark != nil && existing?[.type] as? FileAttributeType == .typeRegular) else {
            throw Failure.changed
        }
        // Stage on the destination volume. An interrupted copy must not leave a partial movie at target.
        let temporary = target.deletingLastPathComponent().appendingPathComponent(".odf-\(UUID().uuidString).partial")
        defer { try? manager.removeItem(at: temporary) }
        try manager.copyItem(at: clip, to: temporary)
        if let mark {
            guard OfflineExportName.mark(target) == mark else { throw Failure.changed }
            _ = try manager.replaceItemAt(target, withItemAt: temporary)
        } else {
            try manager.moveItem(at: temporary, to: target)
        }
    }
}
