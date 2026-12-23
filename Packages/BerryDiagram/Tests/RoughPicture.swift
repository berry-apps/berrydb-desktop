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

/// The parts of a sample in layers with few crossings, as far as the layout
/// goes without coordinates and routed lines.
struct OrderedSample {
    let parts: [(graph: LayoutGraph, layered: LayeredGraph, crossings: Int)]

    init(_ model: DiagramModel, content: CardContent = CardContent()) {
        parts = LayoutGraph(model, content: content, measuring: FixedWidthText()).components().map { graph in
            let ordered = CrossingReduction.reduce(LayeredGraph(graph, ranks: Ranking.ranks(of: graph))) { false }
            return (graph, ordered.graph, ordered.crossings)
        }
    }

    var crossings: Int { parts.reduce(0) { $0 + $1.crossings } }
}

/// A picture of the order alone: each layer a centred stack, and a straight
/// line from row to row. It shows whether the order makes sense before there
/// is a drawing to look at.
struct RoughPicture {
    private static let channelWidth = 90
    private static let margin = 30
    private let sample: OrderedSample
    private let titles: [DiagramNodeID: (name: String, columns: [String])]
    private let size: CGSize

    init(_ sample: OrderedSample, of model: DiagramModel) {
        self.sample = sample
        titles = Dictionary(uniqueKeysWithValues: model.tables.map { ($0.id, ($0.ref.name, $0.columns.map(\.name))) })
        let sizes = sample.parts.map { Self.size(of: $0.graph, $0.layered) }
        size = CGSize(
            width: (sizes.map(\.width).max() ?? 0) + 2 * CGFloat(Self.margin),
            height: sizes.reduce(CGFloat(Self.margin)) { $0 + $1.height + CGFloat(Self.margin) }
        )
    }

    private static func size(of graph: LayoutGraph, _ layered: LayeredGraph) -> CGSize {
        let tops = layered.stackedTops()
        let bottom = tops.indices.map { tops[$0] + layered.heights[$0] }.max() ?? 0
        let widths = layerWidths(graph, layered)
        return CGSize(
            width: widths.reduce(0, +) + channelWidth * (widths.count - 1), height: bottom - (tops.min() ?? 0)
        )
    }

    private static func layerWidths(_ graph: LayoutGraph, _ layered: LayeredGraph) -> [Int] {
        layered.layers.map { layer in layer.filter { !layered.isBend($0) }.map { graph.cards[$0].width }.max() ?? 0 }
    }

    /// The picture as a PNG file, at most 4000 pixels on its longer side.
    func png() throws -> Data {
        let scale = min(2, 4000 / max(size.width, size.height))
        let context = try #require(CGContext(
            data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        // From here on, y runs down, as in the layout.
        context.translateBy(x: 0, y: CGFloat(context.height))
        context.scaleBy(x: scale, y: -scale)

        var top = Self.margin
        for part in sample.parts {
            draw(part.graph, part.layered, top: top, in: context)
            top += Int(Self.size(of: part.graph, part.layered).height) + Self.margin
        }

        let data = NSMutableData()
        let image = try #require(context.makeImage())
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func draw(_ graph: LayoutGraph, _ layered: LayeredGraph, top: Int, in context: CGContext) {
        let widths = Self.layerWidths(graph, layered)
        let tops = layered.stackedTops()
        let shift = top - (tops.min() ?? 0)
        var lefts = [Int](repeating: 0, count: tops.count)
        var rights = lefts
        var x = Self.margin
        for (layer, width) in zip(layered.layers, widths) {
            for node in layer {
                lefts[node] = x
                rights[node] = x + (layered.isBend(node) ? width : graph.cards[node].width)
            }
            x += width + Self.channelWidth
        }

        context.setLineWidth(1.5)
        for segment in layered.channels.joined() {
            context.setStrokeColor(Self.color(of: segment.trunk))
            context.move(to: CGPoint(x: rights[segment.left], y: tops[segment.left] + segment.leftPort + shift))
            context.addLine(to: CGPoint(x: lefts[segment.right], y: tops[segment.right] + segment.rightPort + shift))
            context.strokePath()
        }
        for node in tops.indices where layered.isBend(node) {
            context.setStrokeColor(Self.color(of: layered.bendTrunks[node - layered.cardCount]))
            let y = tops[node] + LayeredGraph.bendHeight / 2 + shift
            context.move(to: CGPoint(x: lefts[node], y: y))
            context.addLine(to: CGPoint(x: rights[node], y: y))
            context.strokePath()
        }
        for (index, card) in graph.cards.enumerated() {
            let frame = CGRect(x: lefts[index], y: tops[index] + shift, width: card.width, height: card.height)
            context.setFillColor(CGColor(gray: 0.97, alpha: 1))
            context.fill(frame)
            context.setStrokeColor(CGColor(gray: 0.6, alpha: 1))
            context.stroke(frame)
            guard let title = titles[graph.ids[index]] else { continue }
            let selfReferences = graph.selfReferences.count { $0.parent == index }
            let name = title.name + String(repeating: " (self)", count: selfReferences)
            write(name, size: 13, at: CGPoint(x: frame.minX + 12, y: frame.minY + 21), in: context)
            for (position, column) in card.columns.enumerated() {
                let y = frame.minY + CGFloat(card.rowMiddle(position)) + 4
                write(title.columns[column], size: 11, at: CGPoint(x: frame.minX + 30, y: y), in: context)
            }
        }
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
