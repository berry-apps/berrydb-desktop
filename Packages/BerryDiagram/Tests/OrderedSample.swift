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

// Without a limit, for the tests that are about something else.

extension Ranking {
    static func ranks(of graph: LayoutGraph) -> [Int] { ranks(of: graph) { false } }
}

extension CrossingReduction {
    static func reduce(
        _ graph: LayeredGraph, shouldStop: () throws -> Bool
    ) rethrows -> (graph: LayeredGraph, crossings: Int) {
        try reduce(graph, checkCancellation: {}, shouldStop: shouldStop)
    }
}

extension ChannelRouting {
    init(_ lines: [Line], move: (_ line: Int, _ onLeft: Bool, _ index: Int, _ distance: Int) -> Bool) {
        self.init(lines, checkCancellation: {}, move: move)
    }
}
