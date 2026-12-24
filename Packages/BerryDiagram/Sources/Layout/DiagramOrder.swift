/// Which layer each card of a layout is in, and the order from top to bottom.
///
/// A new layout can keep it when the cards list other columns or a few tables
/// have come or gone, so every table is still about where the reader last saw
/// it.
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

    /// Whether nothing in the graph is new.
    func covers(_ graph: LayoutGraph) -> Bool {
        graph.ids.allSatisfy { cards[$0] != nil } && graph.edges.allSatisfy { lines[$0.id] != nil }
    }

    /// The graph in this order. A new card or line comes last in its layer,
    /// so the others stay as they are. Nil when that does not work or most
    /// cards are new.
    ///
    /// What the cards list decides which lines leave them as one, so the bend
    /// points can be others than before. Each takes the position of the first
    /// line that it is on.
    func applied(to graph: LayoutGraph) -> LayeredGraph? {
        guard let layers = layers(of: graph) else { return nil }
        var layered = LayeredGraph(graph, ranks: layers)
        var positions = graph.ids.map { cards[$0]?.position ?? Int.max } + layered.bendTrunks.map { _ in Int.max }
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

    /// The layer of each card, from 0. A new card goes next to one that it has
    /// a line to, a parent to the left and a child to the right. Nil when two
    /// cards with a line between them would be in one layer.
    private func layers(of graph: LayoutGraph) -> [Int]? {
        var layers = graph.ids.map { cards[$0]?.layer }
        guard layers.count(where: { $0 != nil }) * 2 >= layers.count else { return nil }
        var hasChanged = true
        while hasChanged {
            hasChanged = false
            for edge in graph.edges {
                switch (layers[edge.parent], layers[edge.child]) {
                case (let parent?, nil): layers[edge.child] = parent + 1
                case (nil, let child?): layers[edge.parent] = child - 1
                default: continue
                }
                hasChanged = true
            }
        }
        let known = layers.compactMap { $0 }
        guard known.count == layers.count, let first = known.min(),
              graph.edges.allSatisfy({ known[$0.parent] != known[$0.child] }) else { return nil }
        return known.map { $0 - first }
    }

    /// How many layers lie between the two cards. Nil when one of them has no
    /// place, and when both are in one layer.
    private func passedLayers(_ edge: LayoutGraph.Edge, in graph: LayoutGraph) -> Int? {
        guard let parent = cards[graph.ids[edge.parent]], let child = cards[graph.ids[edge.child]],
              parent.layer != child.layer else { return nil }
        return abs(parent.layer - child.layer) - 1
    }
}
