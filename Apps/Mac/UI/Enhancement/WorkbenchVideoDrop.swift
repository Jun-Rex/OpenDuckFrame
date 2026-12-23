import AppKit
import UniformTypeIdentifiers

/// Use the same formats as the player's Open With list.
@MainActor final class WorkbenchVideoDrop: NSView {
    static let extensions = Set(SPDefaultPlayer.formats.filter(\.isVideo).flatMap(\.exts))
    static let videoTypes: [UTType] = [.movie, .video, .mpeg4Movie, .quickTimeMovie]
        + extensions.sorted().compactMap { SPDefaultPlayer.resolveType(ext: $0, isVideo: true) }

    var openVideo: (([URL]) -> Void)? {
        didSet {
            if openVideo == nil { unregisterDraggedTypes() }
            else { registerForDraggedTypes([.fileURL]) }
        }
    }

    static func videoURLs(from pasteboard: NSPasteboard) -> [URL]? {
        guard let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !urls.isEmpty, urls.allSatisfy({ url in
                  let ext = url.pathExtension.lowercased()
                  return !url.hasDirectoryPath && (extensions.contains(ext) ||
                      UTType(filenameExtension: ext)?.conforms(to: .movie) == true)
              }) else { return nil }
        return urls
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard sender.draggingSourceOperationMask.contains(.copy),
              Self.videoURLs(from: sender.draggingPasteboard) != nil else { return [] }
        layer?.borderColor = NSColor.controlAccentColor.cgColor
        layer?.borderWidth = 3
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { layer?.borderWidth = 0 }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        layer?.borderWidth = 0
        guard let openVideo, let urls = Self.videoURLs(from: sender.draggingPasteboard) else { return false }
        openVideo(urls)
        return true
    }
}
