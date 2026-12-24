/// Which layer each card of a layout is in, and the heights.
///
/// A new layout can keep it when the cards list other columns or tables have
/// come or gone, so every table is still where the reader last saw it.
public struct DiagramOrder: Sendable, Equatable {
    private struct Place: Sendable, Equatable {
        let layer: Int
        let top: Int
    }

    private var cards: [DiagramNodeID: Place] = [:]
    /// By relationship, the place of its line in each layer it passes, from
    /// the parent outwards.
    private var lines: [String: [Place]] = [:]
    /// Below everything so far. The parts of a diagram have heights of their
    /// own here, so two that a new table joins do not run into each other.
    private var bottom = 0

    mutating func add(_ graph: LayoutGraph, _ layered: LayeredGraph, tops: [Int]) {
        let shift = bottom - (tops.min() ?? 0)
        var places: [Int: Place] = [:]
        for (rank, layer) in layered.layers.enumerated() {
            for node in layer { places[node] = Place(layer: rank, top: tops[node] + shift) }
        }
        for (card, id) in graph.ids.enumerated() { cards[id] = places[card] }
        for (index, edge) in graph.edges.enumerated() {
            guard let count = passedLayers(edge, in: graph) else { continue }
            lines[edge.id] = layered.trunkBends[layered.edgeTrunks[index]].prefix(count).compactMap { places[$0] }
        }
        bottom += zip(tops, layered.heights).reduce(0) { max($0, $1.0 + $1.1 + shift - bottom) } + Ranking.cardGap
    }

    /// Takes over the places that an earlier order gave to a graph with
    /// nothing new in it. Reading them from the result would lose the heights
    /// from before a card was opened, and the order of lines that ran as one
    /// there and may not the next time.
    mutating func add(_ graph: LayoutGraph, from earlier: DiagramOrder) {
        for id in graph.ids { cards[id] = earlier.cards[id] }
        for edge in graph.edges { lines[edge.id] = earlier.lines[edge.id] }
        bottom = max(bottom, earlier.bottom)
    }

    /// Whether every card and line of the graph has its place here. A key of
    /// the same name can go to a table in another layer than before.
    func covers(_ graph: LayoutGraph) -> Bool {
        graph.ids.allSatisfy { cards[$0] != nil } && graph.edges.allSatisfy { knownPlaces(of: $0, in: graph) != nil }
    }

    /// The graph in this order, and the heights. What a card that has grown
    /// would cover moves down, and nothing else that is known moves. A new
    /// card or line goes where its layer has room for it, as near as it can
    /// be to level with what it is joined to. Nil when nothing is known or
    /// two cards of one layer now have a line between them.
    ///
    /// What the cards list decides which lines leave them as one, so the bend
    /// points can be others than before. Each takes the place of the highest
    /// line that it is on.
    func applied(to graph: LayoutGraph) -> (layered: LayeredGraph, tops: [Int])? {
        guard let layers = layers(of: graph) else { return nil }
        var layered = LayeredGraph(graph, ranks: layers)
        var tops: [Int?] = graph.ids.map { cards[$0]?.top } + layered.bendTrunks.map { _ in nil }
        for (index, edge) in graph.edges.enumerated() {
            for (bend, place) in zip(layered.trunkBends[layered.edgeTrunks[index]], knownPlaces(of: edge, in: graph) ?? []) {
                tops[bend] = min(tops[bend] ?? .max, place.top)
            }
        }
        var layerOf = [Int](repeating: 0, count: tops.count)
        for (rank, layer) in layered.layers.enumerated() {
            for node in layer { layerOf[node] = rank }
            layered.layers[rank] = layer.filter { tops[$0] != nil }.sorted { (tops[$0]!, $0) < (tops[$1]!, $1) }
            for (above, node) in zip(layered.layers[rank], layered.layers[rank].dropFirst()) {
                tops[node] = max(tops[node]!, tops[above]! + layered.heights[above] + layered.gap(above, node))
            }
        }
        // Outwards from what has a height, and level with that also behind a
        // full layer that the line has to go around. The graph is connected.
        var levels = tops
        var open = layered.channels.joined().filter { tops[$0.left] == nil || tops[$0.right] == nil }
        while !open.isEmpty {
            // Lines first: cards can go around them more easily.
            for isLine in [true, false] {
                for segment in open {
                    let (node, level): (Int, Int)
                    switch (levels[segment.left], levels[segment.right]) {
                    case (let left?, nil): (node, level) = (segment.right, left + segment.leftPort - segment.rightPort)
                    case (nil, let right?): (node, level) = (segment.left, right + segment.rightPort - segment.leftPort)
                    default: continue
                    }
                    guard isLine == (node >= graph.cards.count) else { continue }
                    let rank = layerOf[node]
                    let (top, position) = Self.room(for: node, near: level, in: layered.layers[rank], of: layered, tops: tops)
                    (levels[node], tops[node]) = (level, top)
                    layered.layers[rank].insert(node, at: position)
                }
            }
            open.removeAll { tops[$0.left] != nil && tops[$0.right] != nil }
        }
        return (layered, tops.compactMap { $0 })
    }

    /// The nearest free height in a layer, and the position there.
    private static func room(
        for node: Int, near wanted: Int, in layer: [Int], of graph: LayeredGraph, tops: [Int?]
    ) -> (top: Int, position: Int) {
        var best: (top: Int, position: Int)?
        for position in 0...layer.count {
            var (least, most) = (Int.min, Int.max)
            if position > 0 {
                let above = layer[position - 1]
                least = tops[above]! + graph.heights[above] + graph.gap(above, node)
            }
            if position < layer.count {
                let below = layer[position]
                most = tops[below]! - graph.gap(node, below) - graph.heights[node]
            }
            guard least <= most else { continue }
            let top = min(max(wanted, least), most)
            if best.map({ abs(top - wanted) < abs($0.top - wanted) }) ?? true { best = (top, position) }
        }
        return best ?? (wanted, layer.count)
    }

    /// The layer of each card, from 0. A new card goes next to one that it has
    /// a line to, a parent to the left and a child to the right, or farther
    /// out when that layer is full or has another one it has a line to. Nil
    /// when two known cards with a line between them would be in one layer.
    private func layers(of graph: LayoutGraph) -> [Int]? {
        var layers = graph.ids.map { cards[$0]?.layer }
        guard layers.contains(where: { $0 != nil }) else { return nil }
        let limit = Ranking.heightLimit(of: graph)
        var heights: [Int: Int] = [:]
        for (card, layer) in layers.enumerated() {
            if let layer { heights[layer, default: 0] += graph.cards[card].height + Ranking.cardGap }
        }
        var neighbours = [[Int]](repeating: [], count: layers.count)
        for edge in graph.edges {
            neighbours[edge.parent].append(edge.child)
            neighbours[edge.child].append(edge.parent)
        }
        var hasChanged = true
        while hasChanged {
            hasChanged = false
            for edge in graph.edges {
                let (card, step): (Int, Int)
                var layer: Int
                switch (layers[edge.parent], layers[edge.child]) {
                case (let parent?, nil): (card, step, layer) = (edge.child, 1, parent + 1)
                case (nil, let child?): (card, step, layer) = (edge.parent, -1, child - 1)
                default: continue
                }
                let height = graph.cards[card].height + Ranking.cardGap
                let taken = Set(neighbours[card].compactMap { layers[$0] })
                while taken.contains(layer) || heights[layer].map({ $0 + height > limit }) ?? false { layer += step }
                layers[card] = layer
                heights[layer, default: 0] += height
                hasChanged = true
            }
        }
        let known = layers.compactMap { $0 }
        guard known.count == layers.count, let first = known.min(),
              graph.edges.allSatisfy({ known[$0.parent] != known[$0.child] }) else { return nil }
        return known.map { $0 - first }
    }

    /// The places of a line. Nil for a new one, and for one that passes
    /// another number of layers than before.
    private func knownPlaces(of edge: LayoutGraph.Edge, in graph: LayoutGraph) -> [Place]? {
        guard let places = lines[edge.id], places.count == passedLayers(edge, in: graph) else { return nil }
        return places
    }

    /// How many layers lie between the two cards. Nil when one of them has no
    /// place, and when both are in one layer.
    private func passedLayers(_ edge: LayoutGraph.Edge, in graph: LayoutGraph) -> Int? {
        guard let parent = cards[graph.ids[edge.parent]], let child = cards[graph.ids[edge.child]],
              parent.layer != child.layer else { return nil }
        return abs(parent.layer - child.layer) - 1
    }
}
