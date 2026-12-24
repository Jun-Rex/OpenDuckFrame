import Foundation

struct CaptureRegion: Equatable, Sendable {
    enum Failure: LocalizedError {
        case invalid, tooSmall, unverified
        var errorDescription: String? {
            switch self {
            case .invalid: return "增强区域必须位于来源内容范围内，请重新框选。"
            case .unverified: return "无法确认来源内容的位置，请重新选择窗口或显示器。"
            case .tooSmall: return "增强区域至少需要 160 × 90 像素，请扩大选区。"
            }
        }
    }

    let contentSize: CGSize
    let scale: CGFloat
    let sourceRect: CGRect
    let pixels: CaptureResizePolicy.Size

    init(_ region: CGRect, contentSize: CGSize, scale: CGFloat) throws {
        guard region.size.width > 0, region.size.height > 0,
              region.minX >= 0, region.minY >= 0, region.maxX <= 1, region.maxY <= 1,
              contentSize.width > 0, contentSize.height > 0, scale > 0,
              contentSize.width * scale < CGFloat(Int.max), contentSize.height * scale < CGFloat(Int.max)
        else { throw Failure.invalid }
        self.contentSize = contentSize
        self.scale = scale
        // Snap inward to whole points, ignoring floating-point noise. AppKit moves a window off a half
        // point, and the picture is only shown where window and area match exactly.
        func span(_ start: CGFloat, _ end: CGFloat, _ length: CGFloat) -> (CGFloat, Int) {
            let first = (start * length).nextDown.nextDown.rounded(.up)
            let last = (end * length).nextUp.nextUp.rounded(.down)
            return (first, Int((last - first) * scale) & ~1)
        }
        let (x, w) = span(region.minX, region.maxX, contentSize.width)
        let (y, h) = span(region.minY, region.maxY, contentSize.height)
        guard w >= 160, h >= 90 else { throw Failure.tooSmall }
        pixels = .init(width: w, height: h)
        sourceRect = CGRect(x: x, y: y, width: CGFloat(w) / scale, height: CGFloat(h) / scale)
    }

    // Keep the measured content insets; a title bar is not a fixed height.
    static func contentBounds(window: CGRect, selectedWindow: CGRect, selectedContent: CGRect) -> CGRect? {
        if selectedWindow.size == selectedContent.size { return window }
        guard selectedWindow.contains(selectedContent) else { return nil }
        return CGRect(x: window.minX + (selectedContent.minX - selectedWindow.minX),
                      y: window.minY + (selectedContent.minY - selectedWindow.minY),
                      width: window.width - (selectedWindow.width - selectedContent.width),
                      height: window.height - (selectedWindow.height - selectedContent.height))
    }

    func matches(_ screen: CGRect, in bounds: CGRect) -> Bool {
        bounds.size == contentSize && screen == sourceRect.offsetBy(dx: bounds.minX, dy: bounds.minY)
    }

    func verifiedScreenRect(reported: CGRect, content: CGRect, scaleFactor: CGFloat, contentScale: CGFloat,
                            buffer: CaptureResizePolicy.Size) -> CGRect? {
        guard buffer == pixels, scaleFactor == scale, contentScale == 1,
              content.origin == .zero, content.size == sourceRect.size else { return nil }
        return screenRect(reported: reported)
    }

    // screenRect is global. Never apply the source offset twice.
    func screenRect(reported: CGRect) -> CGRect? {
        if reported.size == sourceRect.size { return reported }
        guard reported.size == contentSize else { return nil }
        return sourceRect.offsetBy(dx: reported.minX, dy: reported.minY)
    }
}
