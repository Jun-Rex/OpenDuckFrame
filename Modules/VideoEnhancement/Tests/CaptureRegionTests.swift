import Foundation
import ScreenCaptureKit

@main struct CaptureRegionTests {
    static func main() throws {
        let box = CGRect(x: 0.25, y: 0.125, width: 0.5, height: 0.5)
        let content = CGRect(x: -1560, y: -468, width: 800, height: 480)
        for scale in [1.0, 1.25, 1.5, 2.0] {
            let crop = try CaptureRegion(box, contentSize: content.size, scale: scale)
            precondition(crop.sourceRect == CGRect(x: 200, y: 60, width: 400, height: 240))
            precondition(crop.pixels == .init(width: Int(400 * scale), height: Int(240 * scale)))
            let expected = CGRect(x: -1360, y: -408, width: 400, height: 240)
            precondition(crop.screenRect(reported: content) == expected)
            precondition(crop.screenRect(reported: expected) == expected)
            precondition(crop.screenRect(reported: content.offsetBy(dx: 400, dy: 70)) == expected.offsetBy(dx: 400, dy: 70))
            precondition(crop.screenRect(reported: CGRect(x: 0, y: 0, width: 801, height: 480)) == nil)
            for window in [true, false] {
                for planar in [true, false] {
                    let c = CaptureStreamConfiguration.make(width: crop.pixels.width, height: crop.pixels.height,
                        biplanar: planar, capFPS: 60, window: window, sourceRect: crop.sourceRect)
                    precondition(c.sourceRect == crop.sourceRect && c.width == crop.pixels.width && c.height == crop.pixels.height)
                    if window { precondition(c.ignoreShadowsSingleWindow) }
                }
            }
        }
        let window = CGRect(x: -1560, y: -500, width: 800, height: 512)
        let moved = CGRect(x: 70, y: 24, width: 960, height: 672)
        precondition(CaptureRegion.contentBounds(window: moved, selectedWindow: window, selectedContent: content)
                     == CGRect(x: 70, y: 56, width: 960, height: 640))
        let plan = try CaptureRegion(box, contentSize: content.size, scale: 2)
        let crop = plan.screenRect(reported: content)!
        precondition(plan.matches(crop, in: content))
        precondition(!plan.matches(crop, in: content.offsetBy(dx: 0.5, dy: 0)))
        precondition(!plan.matches(crop, in: window))
        let surface = CGRect(origin: .zero, size: crop.size)
        func verify(_ rect: CGRect, _ scale: CGFloat = 2) -> CGRect? {
            plan.verifiedScreenRect(reported: content, content: rect, scaleFactor: scale, contentScale: 1, buffer: plan.pixels)
        }
        precondition(verify(surface) == crop)
        precondition(verify(surface.offsetBy(dx: 0.5, dy: 0)) == nil && verify(surface, 1) == nil)
        let resized = try CaptureRegion(box, contentSize: CGSize(width: 960, height: 640), scale: 2)
        precondition(resized.sourceRect == CGRect(x: 240, y: 80, width: 480, height: 320))
        precondition(resized.pixels == .init(width: 960, height: 640))
        let edge = try CaptureRegion(CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5),
                                     contentSize: CGSize(width: 803, height: 483), scale: 2)
        // The output window can't sit on a half point, so neither may the area.
        precondition(edge.sourceRect == CGRect(x: 402, y: 242, width: 401, height: 241))
        precondition(edge.pixels == .init(width: 802, height: 482))
        for i in 0..<200 {
            let x = CGFloat(i) / 997, y = CGFloat(i) / 1009
            let dragged = try CaptureRegion(CGRect(x: x, y: y, width: 0.6 + x / 3, height: 0.6 + y / 3),
                                            contentSize: CGSize(width: 1470, height: 956), scale: 2).sourceRect
            precondition(dragged == dragged.integral && dragged.minX >= x * 1470 - 1e-6 && dragged.maxY <= (y + 0.6 + y / 3) * 956 + 1e-6)
        }
        let exact = try CaptureRegion(CGRect(x: 0.14, y: 0.29, width: 0.16, height: 0.09),
                                      contentSize: CGSize(width: 1000, height: 1000), scale: 1)
        precondition(exact.sourceRect == CGRect(x: 140, y: 290, width: 160, height: 90))
        for bad in [CGRect(x: -0.1, y: 0, width: 0.5, height: 0.5), CGRect(x: 0.5, y: 0, width: 0.51, height: 1),
                    CGRect(x: 0.4, y: 0, width: -0.3, height: 1), CGRect(x: CGFloat.nan, y: 0, width: 1, height: 1)] {
            do { _ = try CaptureRegion(bad, contentSize: content.size, scale: 2); preconditionFailure() }
            catch CaptureRegion.Failure.invalid {}
        }
        for size in [CGSize(width: 159, height: 100), CGSize(width: 200, height: 89)] {
            do { _ = try CaptureRegion(CGRect(x: 0, y: 0, width: 1, height: 1), contentSize: size, scale: 1); preconditionFailure() }
            catch CaptureRegion.Failure.tooSmall {}
        }
        let binding = CaptureStreamBinding(), old = NSObject(), new = NSObject()
        binding.activate(old, generation: 7)
        let delayed = binding.snapshot(old)!
        binding.retire()
        binding.activate(new, generation: 8)
        precondition(!binding.withCurrent(old, generation: delayed) { preconditionFailure() })
        precondition(!binding.withCurrent(new, generation: delayed) { preconditionFailure() })
        print("CaptureRegion: normalized crop, scale, movement, resize, edges, SCK configuration and stale callbacks pass")
    }
}
