import CoreGraphics
import Foundation

/// Moves edges and lines onto whole pixels, which keeps them sharp at every
/// zoom. The layout has whole points, and those are whole pixels only at 100
/// and 200 percent.
struct PixelGrid {
    /// Pixels in a point across and down, and where the origin is.
    private let scale: CGSize
    private let origin: CGPoint
    let isOn: Bool

    /// - Parameters:
    ///   - context: nil for a file that is drawn later.
    ///   - isOn: false for paper, which has no pixels.
    init(_ context: CGContext?, isOn: Bool) {
        let transform = context?.userSpaceToDeviceSpaceTransform ?? .identity
        scale = CGSize(width: transform.a, height: transform.d)
        origin = CGPoint(x: transform.tx, y: transform.ty)
        self.isOn = isOn && transform.b == 0 && transform.c == 0 && transform.a != 0 && transform.d != 0
    }

    /// A line width of whole pixels, and at least one.
    func width(_ width: CGFloat) -> CGFloat {
        guard isOn else { return width }
        return max(1, (width * abs(scale.width)).rounded()) / abs(scale.width)
    }

    /// The radius of a corner, or 0 for one that would be too small to see.
    func corner(_ radius: CGFloat) -> CGFloat {
        isOn && radius * abs(scale.width) < 2.5 ? 0 : radius
    }

    /// How many straight pieces a quarter of a circle needs to be within a
    /// tenth of a pixel of it.
    func pieces(ofQuarter radius: CGFloat) -> Int {
        let pixels = radius * abs(scale.width)
        guard pixels > 0.2 else { return 1 }
        return Int((.pi / 4 / acos(1 - 0.1 / pixels)).rounded(.up))
    }

    /// The nearest place between two pixels, for the edge of an area.
    func edge(x: CGFloat) -> CGFloat {
        isOn ? ((x * scale.width + origin.x).rounded() - origin.x) / scale.width : x
    }

    func edge(y: CGFloat) -> CGFloat {
        isOn ? ((y * scale.height + origin.y).rounded() - origin.y) / scale.height : y
    }

    func rect(_ rect: CGRect) -> CGRect {
        let (left, top) = (edge(x: rect.minX), edge(y: rect.minY))
        return CGRect(x: left, y: top, width: edge(x: rect.maxX) - left, height: edge(y: rect.maxY) - top)
    }

    /// The nearest middle for a line of this width, whose two edges are then
    /// between pixels.
    func middle(_ point: CGPoint, width: CGFloat) -> CGPoint {
        guard isOn else { return point }
        let half = (width * abs(scale.width)).rounded().truncatingRemainder(dividingBy: 2) == 0 ? 0 : 0.5
        func moved(_ value: CGFloat, _ scale: CGFloat, _ origin: CGFloat) -> CGFloat {
            ((value * scale + origin - half).rounded() + half - origin) / scale
        }
        return CGPoint(x: moved(point.x, scale.width, origin.x), y: moved(point.y, scale.height, origin.y))
    }
}
