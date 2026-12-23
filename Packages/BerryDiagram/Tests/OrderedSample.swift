import CoreGraphics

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
