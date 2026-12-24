/// Puts every card in a layer, a column of the diagram, with parents to the
/// left of their children.
enum Ranking {
    /// The gap between two cards of a layer, in points.
    static let cardGap = 28

    /// The layer of each card of a connected graph, from 0 at the left. A
    /// parent is left of its child, unless their edge lies on a cycle and was
    /// chosen to run backwards. That holds however early `shouldStop` says so,
    /// and it may throw to abandon the work.
    static func ranks(of graph: LayoutGraph, shouldStop: () throws -> Bool) rethrows -> [Int] {
        // An optional key is reversed before one that every row has.
        let arcs = graph.edges.map {
            CycleBreaking.Arc(from: $0.parent, to: $0.child, isRequired: $0.parentEnd == .exactlyOne)
        }
        let isReversed = CycleBreaking.reversals(nodeCount: graph.cards.count, arcs: arcs)
        var lefts = [[Int]](repeating: [], count: graph.cards.count)
        var rights = lefts
        for (arc, isReversed) in zip(arcs, isReversed) {
            let (left, right) = isReversed ? (arc.to, arc.from) : (arc.from, arc.to)
            rights[left].append(right)
            lefts[right].append(left)
        }

        let longest = longestPaths(lefts: lefts, rights: rights)
        let ranks = try shortened(longest, lefts: lefts, rights: rights, shouldStop: shouldStop)
        var layers = Dictionary(grouping: ranks.indices, by: { ranks[$0] }).sorted { $0.key < $1.key }.map(\.value)

        let limit = heightLimit(of: graph)
        layers = try spread(layers, of: graph, limit: limit, shouldStop: shouldStop) { rights[$0].isEmpty }
        layers = try spread(layers.reversed(), of: graph, limit: limit, shouldStop: shouldStop) { lefts[$0].isEmpty }.reversed()

        var result = ranks
        for (rank, layer) in layers.enumerated() {
            for card in layer { result[card] = rank }
        }
        return result
    }

    /// The tallest a layer may be before cards move out of it. A diagram
    /// near the proportions of a window needs the least zooming out to read.
    static func heightLimit(of graph: LayoutGraph) -> Int {
        var widths = graph.cards.map(\.width)
        for card in Set(graph.selfReferences.map(\.parent)) {
            widths[card] += SelfReference.overhang(of: graph.selfReferences.count { $0.parent == card })
        }
        let area = zip(graph.cards, widths).reduce(0) { $0 + $1.0.height * $1.1 }
        return Int(1.6 * Double(area).squareRoot())
    }

    static func height(of layer: [Int], cards: [CardShape]) -> Int {
        layer.reduce(0) { $0 + cards[$1].height } + cardGap * max(layer.count - 1, 0)
    }

    private static func longestPaths(lefts: [[Int]], rights: [[Int]]) -> [Int] {
        var ranks = [Int](repeating: 0, count: lefts.count)
        var waiting = lefts.map(\.count)
        var ready = lefts.indices.filter { lefts[$0].isEmpty }
        while let card = ready.popLast() {
            for right in rights[card] {
                ranks[right] = max(ranks[right], ranks[card] + 1)
                waiting[right] -= 1
                if waiting[right] == 0 { ready.append(right) }
            }
        }
        return ranks
    }

    /// Moves each card as far towards the side where it has more edges as
    /// its neighbours allow. Every move shortens the edges in total, so the
    /// loop ends.
    private static func shortened(
        _ ranks: [Int], lefts: [[Int]], rights: [[Int]], shouldStop: () throws -> Bool
    ) rethrows -> [Int] {
        var ranks = ranks
        var hasMoved = true
        while hasMoved {
            hasMoved = false
            for card in ranks.indices where lefts[card].count != rights[card].count {
                let target = lefts[card].count > rights[card].count
                    ? lefts[card].map { ranks[$0] + 1 }.max()
                    : rights[card].map { ranks[$0] - 1 }.min()
                if let target, target != ranks[card] {
                    ranks[card] = target
                    hasMoved = true
                }
            }
            if hasMoved, try shouldStop() { break }
        }
        return ranks
    }

    /// Moves cards of a layer taller than `limit` into the next one, those
    /// with the fewest edges first and, among these, from the last row that
    /// their lines attach to upwards. Only cards for which `canMove` holds
    /// go, which have nothing on that side: moving any other would push a
    /// long line across the whole diagram.
    ///
    /// The lines that pass a layer take up room in it. A card with a line of
    /// its own leaves that behind when it goes, so a layer can stay too tall
    /// whatever goes. It keeps cards for half the limit then: the lines of
    /// one card per layer would be longer than the diagram is made shorter.
    private static func spread(
        _ layers: [[Int]], of graph: LayoutGraph, limit: Int, shouldStop: () throws -> Bool, moving canMove: (Int) -> Bool
    ) rethrows -> [[Int]] {
        var edges = [[Int]](repeating: [], count: graph.cards.count)
        for (index, edge) in graph.edges.enumerated() {
            edges[edge.parent].append(index)
            edges[edge.child].append(index)
        }
        let farRows = graph.cards.indices.map { card in
            edges[card].map { graph.edges[$0].parent == card ? graph.edges[$0].childPort : graph.edges[$0].parentPort }.min() ?? 0
        }
        let trunks = graph.edges.map { LayeredGraph.Trunk($0, leavesRight: true) }
        var layerOf = [Int](repeating: 0, count: graph.cards.count)
        for (index, layer) in layers.enumerated() {
            for card in layer { layerOf[card] = index }
        }

        var layers = layers
        var index = 0
        while index < layers.count {
            var height = Self.height(of: layers[index], cards: graph.cards)
            var passing = Set(graph.edges.indices.filter { edge in
                let (one, other) = (layerOf[graph.edges[edge].parent], layerOf[graph.edges[edge].child])
                return min(one, other) < index && index < max(one, other)
            }.map { trunks[$0] })
            var movable = layers[index].filter(canMove).sorted {
                (-edges[$0].count, farRows[$0], $0) < (-edges[$1].count, farRows[$1], $1)
            }
            while height + LayeredGraph.passingHeight * passing.count > limit, height > limit / 2,
                  layers[index].count > 1, let card = movable.popLast() {
                if try shouldStop() { return layers }
                layers[index].removeAll { $0 == card }
                if index + 1 == layers.count { layers.append([]) }
                layers[index + 1].append(card)
                layerOf[card] = index + 1
                height -= graph.cards[card].height + cardGap
                passing.formUnion(edges[card].map { trunks[$0] })
            }
            index += 1
        }
        return layers
    }
}
