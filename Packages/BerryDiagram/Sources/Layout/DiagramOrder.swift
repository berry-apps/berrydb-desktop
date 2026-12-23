/// Which layer each card of a layout is in, and the order from top to bottom.
///
/// A new layout can keep it when only what the cards list has changed, so
/// every table is still about where the reader last saw it.
public struct DiagramOrder: Sendable, Equatable {
    private struct Place: Sendable, Equatable {
        let layer: Int
        let position: Int
    }

    private var cards: [DiagramNodeID: Place] = [:]
    /// By relationship, the position of its line in each layer it passes,
    /// from the parent outwards.
    private var lines: [String: [Int]] = [:]

    mutating func add(_ graph: LayoutGraph, _ layered: LayeredGraph) {
        var positions = [Int](repeating: 0, count: layered.heights.count)
        for (rank, layer) in layered.layers.enumerated() {
            for (position, node) in layer.enumerated() {
                positions[node] = position
                if !layered.isBend(node) { cards[graph.ids[node]] = Place(layer: rank, position: position) }
            }
        }
        for (index, edge) in graph.edges.enumerated() {
            guard let count = passedLayers(edge, in: graph) else { continue }
            lines[edge.id] = layered.trunkBends[layered.edgeTrunks[index]].prefix(count).map { positions[$0] }
        }
    }

    /// Takes over the places that an earlier order gave to a graph it was
    /// applied to. Reading them from the result would lose the order of lines
    /// that ran as one there and may not the next time.
    mutating func add(_ graph: LayoutGraph, from earlier: DiagramOrder) {
        for id in graph.ids { cards[id] = earlier.cards[id] }
        for edge in graph.edges { lines[edge.id] = earlier.lines[edge.id] }
    }

    /// The graph in this order. Nil when it has a card or a relationship that
    /// the order does not, and needs a new one.
    ///
    /// What the cards list decides which lines leave them as one, so the bend
    /// points can be others than before. Each takes the position of the first
    /// line that it is on.
    func applied(to graph: LayoutGraph) -> LayeredGraph? {
        let places = graph.ids.compactMap { cards[$0] }
        guard places.count == graph.ids.count, graph.edges.allSatisfy({ edge in
            // Neither is known for a new key between two cards of one layer.
            guard let passed = passedLayers(edge, in: graph) else { return false }
            return passed == lines[edge.id]?.count
        }) else { return nil }

        var layered = LayeredGraph(graph, ranks: places.map(\.layer))
        var positions = places.map(\.position) + layered.bendTrunks.map { _ in Int.max }
        for (index, edge) in graph.edges.enumerated() {
            for (bend, position) in zip(layered.trunkBends[layered.edgeTrunks[index]], lines[edge.id] ?? []) {
                positions[bend] = min(positions[bend], position)
            }
        }
        layered.layers = layered.layers.map { layer in
            layer.sorted { (positions[$0], $0) < (positions[$1], $1) }
        }
        return layered
    }

    /// How many layers lie between the two cards. Nil when one of them has no
    /// place, and when both are in one layer.
    private func passedLayers(_ edge: LayoutGraph.Edge, in graph: LayoutGraph) -> Int? {
        guard let parent = cards[graph.ids[edge.parent]], let child = cards[graph.ids[edge.child]],
              parent.layer != child.layer else { return nil }
        return abs(parent.layer - child.layer) - 1
    }
}
