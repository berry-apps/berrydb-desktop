import CoreGraphics
import CoreText
import Foundation
import ImageIO
import Testing

@testable import BerryDiagram

/// Every character is seven points wide, so the layout under test is the same
/// on every Mac.
struct FixedWidthText: DiagramTextMeasuring {
    func width(of text: String, as role: DiagramTextRole) -> CGFloat { CGFloat(7 * text.count) }
}

/// The parts of a sample in layers with few crossings.
struct OrderedSample {
    struct Part {
        let graph: LayoutGraph
        let layered: LayeredGraph
        let crossings: Int

        /// With coordinates and routes.
        var placed: PartLayout { PartLayout(graph, layered, tops: Coordinates.tops(of: layered) { false }) }
    }

    let parts: [Part]

    init(_ model: DiagramModel, content: CardContent = CardContent()) {
        parts = LayoutGraph(model, content: content, measuring: FixedWidthText()).components().map { graph in
            let ordered = CrossingReduction.reduce(LayeredGraph(graph, ranks: Ranking.ranks(of: graph))) { false }
            return Part(graph: graph, layered: ordered.graph, crossings: ordered.crossings)
        }
    }

    var crossings: Int { parts.reduce(0) { $0 + $1.crossings } }
}

/// A plain picture of a layout: rectangles with names, and lines without
/// their marks. It shows whether a layout makes sense before there is a
/// drawing to look at.
struct RoughPicture {
    struct Card {
        let frame: CGRect
        let title: String
        /// The columns and how far their middles are below the top.
        let rows: [(name: String, middle: CGFloat)]
    }

    private static let margin: CGFloat = 30
    private let cards: [Card]
    private let routes: [DiagramRoute]
    private let bounds: CGRect

    init(cards: [Card], routes: [DiagramRoute]) {
        self.cards = cards
        self.routes = routes
        bounds = LayoutGeometry(frames: cards.map(\.frame), routes: routes).bounds.insetBy(dx: -Self.margin, dy: -Self.margin)
    }

    /// The parts of a sample, one below the other.
    init(_ sample: OrderedSample, of model: DiagramModel) {
        let tables = Dictionary(uniqueKeysWithValues: model.tables.map { ($0.id, $0) })
        var cards: [Card] = []
        var routes: [DiagramRoute] = []
        var top: CGFloat = 0
        for (index, part) in sample.parts.enumerated() {
            let layout = part.placed
            let bounds = LayoutGeometry(frames: layout.frames, routes: layout.routes).bounds
            let offset = CGVector(dx: -bounds.minX, dy: top - bounds.minY)
            top += bounds.height + Self.margin
            for (card, frame) in layout.frames.enumerated() {
                let table = tables[part.graph.ids[card]]
                let shape = part.graph.cards[card]
                cards.append(Card(
                    frame: frame.offsetBy(dx: offset.dx, dy: offset.dy), title: table?.ref.name ?? "",
                    rows: shape.columns.enumerated().map { (table?.columns[$1].name ?? "", CGFloat(shape.rowMiddle($0))) }
                ))
            }
            for var route in layout.routes {
                route.move(by: offset)
                route.trunk += 1000 * index
                routes.append(route)
            }
        }
        self.init(cards: cards, routes: routes)
    }

    /// The picture as a PNG file, at most 4000 pixels on its longer side.
    func png() throws -> Data {
        let scale = min(2, 4000 / max(bounds.width, bounds.height))
        let context = try #require(CGContext(
            data: nil, width: Int(bounds.width * scale), height: Int(bounds.height * scale), bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        // From here on, y runs down, as in the layout.
        context.translateBy(x: 0, y: CGFloat(context.height))
        context.scaleBy(x: scale, y: -scale)
        context.translateBy(x: -bounds.minX, y: -bounds.minY)

        for card in cards {
            context.setFillColor(CGColor(gray: 0.97, alpha: 1))
            context.fill(card.frame)
            context.setStrokeColor(CGColor(gray: 0.6, alpha: 1))
            context.stroke(card.frame)
            write(card.title, size: 13, at: CGPoint(x: card.frame.minX + 12, y: card.frame.minY + 21), in: context)
            for row in card.rows {
                write(row.name, size: 11, at: CGPoint(x: card.frame.minX + 30, y: card.frame.minY + row.middle + 4), in: context)
            }
        }
        // On top of the cards, so that a line through one shows.
        context.setLineWidth(1.5)
        for route in routes {
            context.setStrokeColor(Self.color(of: route.trunk))
            for line in [route.points] + route.parentBranches + route.childBranches {
                context.addLines(between: line)
                context.strokePath()
            }
            // A dot at the child, or nobody could tell the two ends apart.
            if let end = route.points.last {
                context.setFillColor(Self.color(of: route.trunk))
                context.fillEllipse(in: CGRect(x: end.x - 3, y: end.y - 3, width: 6, height: 6))
            }
        }

        let data = NSMutableData()
        let image = try #require(context.makeImage())
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private static func color(of trunk: Int) -> CGColor {
        let colors: [(CGFloat, CGFloat, CGFloat)] = [
            (0.18, 0.44, 0.87), (0.70, 0.33, 0), (0.18, 0.49, 0.20), (0.76, 0.18, 0.27), (0.48, 0.29, 0.79), (0.06, 0.5, 0.53),
        ]
        let (red, green, blue) = colors[trunk % colors.count]
        return CGColor(red: red, green: green, blue: blue, alpha: 1)
    }

    private func write(_ text: String, size: CGFloat, at point: CGPoint, in context: CGContext) {
        let font = CTFontCreateWithName("Helvetica" as CFString, size, nil)
        let attributes = [kCTFontAttributeName: font] as CFDictionary
        guard let string = CFAttributedStringCreate(nil, text as CFString, attributes) else { return }
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.textPosition = point
        CTLineDraw(CTLineCreateWithAttributedString(string), context)
    }
}
