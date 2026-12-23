/// Puts every card in a layer, a column of the diagram, with parents to the
/// left of their children.
enum Ranking {
    /// The gap between two cards of a layer, in points.
    static let cardGap = 28

    /// The layer of each card of a connected graph, from 0 at the left. A
    /// parent is left of its child, unless their edge lies on a cycle and was
    /// chosen to run backwards.
    static func ranks(of graph: LayoutGraph) -> [Int] {
        // An optional key is reversed before one that every row has.
        let arcs = graph.edges.map {
            CycleBreaking.Arc(from: $0.parent, to: $0.child, weight: $0.parentEnd == .zeroOrOne ? 1 : 2)
        }
        let isReversed = CycleBreaking.reversals(nodeCount: graph.cards.count, arcs: arcs)
        var lefts = [[Int]](repeating: [], count: graph.cards.count)
        var rights = lefts
        for (arc, isReversed) in zip(arcs, isReversed) {
            let (left, right) = isReversed ? (arc.to, arc.from) : (arc.from, arc.to)
            rights[left].append(right)
            lefts[right].append(left)
        }

        let ranks = shortened(longestPaths(lefts: lefts, rights: rights), lefts: lefts, rights: rights)
        var layers = Dictionary(grouping: ranks.indices, by: { ranks[$0] }).sorted { $0.key < $1.key }.map(\.value)

        let limit = heightLimit(of: graph.cards)
        layers = spread(layers, moving: { rights[$0].isEmpty }, degree: { lefts[$0].count }, cards: graph.cards, limit: limit)
        layers = spread(
            layers.reversed(), moving: { lefts[$0].isEmpty }, degree: { rights[$0].count }, cards: graph.cards, limit: limit
        ).reversed()

        var result = ranks
        for (rank, layer) in layers.enumerated() {
            for card in layer { result[card] = rank }
        }
        return result
    }

    /// The tallest a layer may be before cards move out of it. A diagram
    /// near the proportions of a window needs the least zooming out to read.
    static func heightLimit(of cards: [CardShape]) -> Int {
        Int(1.6 * Double(cards.reduce(0) { $0 + $1.width * $1.height }).squareRoot())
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
    private static func shortened(_ ranks: [Int], lefts: [[Int]], rights: [[Int]]) -> [Int] {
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
        }
        return ranks
    }

    /// Moves cards of a layer taller than `limit` into the next one, those
    /// with the fewest edges first and, among these, the last by name. Only
    /// cards for which `canMove` holds go, which have nothing on that side:
    /// moving any other would push a long line across the whole diagram.
    private static func spread(
        _ layers: [[Int]], moving canMove: (Int) -> Bool, degree: (Int) -> Int, cards: [CardShape], limit: Int
    ) -> [[Int]] {
        var layers = layers
        var index = 0
        while index < layers.count {
            var height = height(of: layers[index], cards: cards)
            var movable = layers[index].filter(canMove).sorted { (degree($1), $0) < (degree($0), $1) }
            while height > limit, layers[index].count > 1, let card = movable.popLast() {
                layers[index].removeAll { $0 == card }
                if index + 1 == layers.count { layers.append([]) }
                layers[index + 1].append(card)
                height -= cards[card].height + cardGap
            }
            index += 1
        }
        return layers
    }
}
