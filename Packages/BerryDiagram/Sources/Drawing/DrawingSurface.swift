import CoreGraphics
import CoreText

/// What the painter draws on: a view, a bitmap or a page, which are all a
/// `CGContext`, or an SVG.
protocol DrawingSurface: AnyObject {
    func setFillColor(_ color: CGColor)
    func setStrokeColor(_ color: CGColor)
    func setLineWidth(_ width: CGFloat)
    func setShouldAntialias(_ isOn: Bool)

    func beginPath()
    func move(to point: CGPoint)
    func addLine(to point: CGPoint)
    func addLines(between points: [CGPoint])
    func addArc(tangent1End: CGPoint, tangent2End: CGPoint, radius: CGFloat)
    func addArc(center: CGPoint, radius: CGFloat, startAngle: CGFloat, endAngle: CGFloat, clockwise: Bool)
    func addRect(_ rect: CGRect)
    func addEllipse(in rect: CGRect)
    func addPath(_ path: CGPath)
    func closePath()
    func drawPath(using mode: CGPathDrawingMode)

    func fill(_ rects: [CGRect])

    /// Where glyphs are drawn. Nil for a surface that takes texts.
    var glyphs: CGContext? { get }
    func write(_ text: SurfaceText)
}

/// A text for a surface that sets it itself.
struct SurfaceText {
    /// What there is room for.
    let shown: String
    let whole: String
    let role: DiagramTextRole
    let fontSize: CGFloat
    let color: DiagramColor
    let origin: CGPoint
    let width: CGFloat
}

extension DrawingSurface {
    func fillPath() { drawPath(using: .fill) }
    func strokePath() { drawPath(using: .stroke) }
}

extension CGContext: DrawingSurface {
    var glyphs: CGContext? { self }
    func write(_ text: SurfaceText) {}
}
