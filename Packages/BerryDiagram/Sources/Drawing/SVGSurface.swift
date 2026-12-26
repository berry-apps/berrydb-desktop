import CoreGraphics
import Foundation

/// Collects what the painter draws as an SVG of paths and texts.
final class SVGSurface: DrawingSurface {
    private var elements: [String] = []
    private var path = CGMutablePath()
    private var fill = "", stroke = ""
    private var lineWidth: CGFloat = 1

    let glyphs: CGContext? = nil

    /// - Parameter area: what of the drawing the file shows, in points.
    ///
    /// Attributes and no style sheet: programs for slides and drawings read
    /// the former only.
    func document(of area: CGRect) -> String {
        let (width, height) = (Self.number(area.width), Self.number(area.height))
        let box = [area.minX, area.minY].map(Self.number).joined(separator: " ") + " \(width) \(height)"
        let start = #"<svg xmlns="http://www.w3.org/2000/svg" width="\#(width)" height="\#(height)" viewBox="\#(box)" xml:space="preserve">"#
        return ([start] + elements + ["</svg>"]).joined(separator: "\n") + "\n"
    }

    // MARK: Colours and lines

    func setFillColor(_ color: CGColor) { fill = Self.hex(color) }
    func setStrokeColor(_ color: CGColor) { stroke = Self.hex(color) }
    func setLineWidth(_ width: CGFloat) { lineWidth = width }
    func setShouldAntialias(_ isOn: Bool) {}

    // MARK: Paths

    func beginPath() { path = CGMutablePath() }
    func move(to point: CGPoint) { path.move(to: point) }
    func addLine(to point: CGPoint) { path.addLine(to: point) }
    func addLines(between points: [CGPoint]) { path.addLines(between: points) }
    func addArc(tangent1End: CGPoint, tangent2End: CGPoint, radius: CGFloat) {
        path.addArc(tangent1End: tangent1End, tangent2End: tangent2End, radius: radius)
    }
    func addArc(center: CGPoint, radius: CGFloat, startAngle: CGFloat, endAngle: CGFloat, clockwise: Bool) {
        path.addArc(center: center, radius: radius, startAngle: startAngle, endAngle: endAngle, clockwise: clockwise)
    }
    func addRect(_ rect: CGRect) { path.addRect(rect) }
    func addEllipse(in rect: CGRect) { path.addEllipse(in: rect) }
    func addPath(_ other: CGPath) { path.addPath(other) }
    func closePath() { path.closeSubpath() }

    func fill(_ rects: [CGRect]) {
        beginPath()
        path.addRects(rects)
        fillPath()
    }

    func drawPath(using mode: CGPathDrawingMode) {
        defer { beginPath() }
        guard !path.isEmpty else { return }
        let isFilled = mode != .stroke, isStroked = mode != .fill
        var attributes = #" fill="\#(isFilled ? fill : "none")""#
        if isStroked { attributes += #" stroke="\#(stroke)" stroke-width="\#(Self.number(lineWidth))""# }
        elements.append(#"<path d="\#(Self.data(of: path))"\#(attributes)/>"#)
    }

    private static func data(of path: CGPath) -> String {
        var data = ""
        path.applyWithBlock { pointer in
            let element = pointer.pointee
            let (letter, count) = switch element.type {
            case .moveToPoint: ("M", 1)
            case .addLineToPoint: ("L", 1)
            case .addQuadCurveToPoint: ("Q", 2)
            case .addCurveToPoint: ("C", 3)
            case .closeSubpath: ("Z", 0)
            @unknown default: ("", 0)
            }
            let points = (0..<count).map { number(element.points[$0].x) + " " + number(element.points[$0].y) }
            data += letter + points.joined(separator: " ")
        }
        return data
    }

    // MARK: Texts

    /// The width is that of the fonts on this Mac: another font is set to it,
    /// so no text runs over the edge of its card.
    func write(_ text: SurfaceText) {
        guard text.width > 0 else { return }
        let place = #"x="\#(Self.number(text.origin.x))" y="\#(Self.number(text.origin.y))" textLength="\#(Self.number(text.width))""#
        let font = #"font-family="\#(Self.family(of: text.role))" font-size="\#(Self.number(text.fontSize))"\#(Self.weight(of: text.role))"#
        let title = text.shown == text.whole ? "" : "<title>\(Self.escaped(text.whole))</title>"
        elements.append(
            #"<text \#(place) lengthAdjust="spacingAndGlyphs" \#(font) fill="\#(text.color.hex)">\#(title)\#(Self.escaped(text.shown))</text>"#
        )
    }

    private static func family(of role: DiagramTextRole) -> String {
        role == .columnType || role == .noteCode
            ? "ui-monospace, SFMono-Regular, Menlo, Consolas, monospace"
            : "-apple-system, BlinkMacSystemFont, system-ui, 'Segoe UI', Roboto, Helvetica, Arial, sans-serif"
    }

    private static func weight(of role: DiagramTextRole) -> String {
        switch role {
        case .tableName, .noteStrong: #" font-weight="600""#
        case .noteEmphasis: #" font-style="italic""#
        case .primaryKeyName: #" font-weight="500""#
        case .schemaName, .columnName, .columnType, .footnote, .note, .noteCode: ""
        }
    }

    /// Most control characters cannot be written in XML at all
    /// (https://www.w3.org/TR/xml/#charsets), and a reader refuses the whole
    /// file for one.
    private static func escaped(_ text: String) -> String {
        var result = ""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\u{0}"..<" ", "\u{FFFE}", "\u{FFFF}": result += "\u{FFFD}"
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    // MARK: Numbers

    private static func number(_ value: CGFloat) -> String {
        let hundredths = Int((value * 100).rounded())
        let (whole, rest) = (abs(hundredths) / 100, abs(hundredths) % 100)
        let fraction = rest == 0 ? "" : rest % 10 == 0 ? ".\(rest / 10)" : rest < 10 ? ".0\(rest)" : ".\(rest)"
        return (hundredths < 0 ? "-" : "") + "\(whole)" + fraction
    }

    private static func hex(_ color: CGColor) -> String {
        let parts = (color.components ?? []).prefix(3).map { UInt32(($0 * 255).rounded()) }
        return parts.count == 3 ? DiagramColor(parts[0] << 16 | parts[1] << 8 | parts[2]).hex : "none"
    }
}

extension DiagramColor {
    fileprivate var hex: String {
        "#" + [red, green, blue].map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
    }
}
