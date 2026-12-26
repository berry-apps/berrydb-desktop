/// A connected graph with its cards in layers and its lines cut into
/// segments between neighbouring layers.
///
/// A line that passes a layer has a bend point there, which takes up room
/// like a card does, so the line has a way past the cards of that layer.
/// Lines that leave one parent row together form a trunk and share their
/// bend points: a table with forty children would otherwise pull forty
/// parallel lines through the diagram.
struct LayeredGraph: Sendable, Equatable {
    static let bendHeight = 10
    /// The gaps in a layer next to a bend point, in points.
    static let cardToBendGap = 14
    /// Lines next to each other are as far apart as the rows of a card, so
    /// those that end at rows next to each other all run level.
    static let bendGap = CardShape.rowHeight - bendHeight
    /// The least room that a line takes up in a layer it passes.
    static let passingHeight = bendHeight + cardToBendGap

    /// What the lines of a trunk have in common.
    struct Trunk: Sendable, Hashable {
        let parent: Int
        let parentRows: [Int]
        let parentMain: Int
        /// False when the line runs backwards, because the parent lies to
        /// the right of the child.
        let leavesRight: Bool
        let parentEnd: DiagramCardinality.ParentEnd
        /// A likely relationship never runs as one line with a key.
        let isLikely: Bool

        init(_ edge: LayoutGraph.Edge, leavesRight: Bool) {
            parent = edge.parent
            parentRows = edge.parentRows
            parentMain = edge.parentMain
            self.leavesRight = leavesRight
            parentEnd = edge.parentEnd
            isLikely = edge.isLikely
        }
    }

    struct Segment: Sendable, Equatable {
        /// Nodes, and where the line meets them, below their tops.
        let left: Int
        let leftPort: Int
        let right: Int
        let rightPort: Int
        let trunk: Int
    }

    /// Nodes are the cards, under their own indexes, and then the bend
    /// points, for which this holds the trunk.
    let cardCount: Int
    let bendTrunks: [Int]
    let heights: [Int]
    let trunks: [Trunk]
    /// The bend points of each trunk, from the parent outwards.
    let trunkBends: [[Int]]
    /// The trunk of each edge. An edge passes as many of its bend points as
    /// there are layers between its cards.
    let edgeTrunks: [Int]
    /// The segments between each layer and the next.
    let channels: [[Segment]]
    /// The nodes of each layer, from top to bottom.
    var layers: [[Int]]

    init(_ graph: LayoutGraph, ranks: [Int]) {
        cardCount = graph.cards.count
        var layers = [[Int]](repeating: [], count: (ranks.max() ?? -1) + 1)
        for (card, rank) in ranks.enumerated() { layers[rank].append(card) }
        var heights = graph.cards.map(\.height)
        var bendTrunks: [Int] = []
        var channels = [[Segment]](repeating: [], count: max(layers.count - 1, 0))
        var trunks: [Trunk] = []
        var trunkIndexes: [Trunk: Int] = [:]
        var bends: [[Int]] = []
        var edgeTrunks: [Int] = []

        for edge in graph.edges {
            let leavesRight = ranks[edge.child] > ranks[edge.parent]
            let trunk = Trunk(edge, leavesRight: leavesRight)
            let index = trunkIndexes[trunk] ?? trunks.count
            if index == trunks.count {
                trunkIndexes[trunk] = index
                trunks.append(trunk)
                bends.append([])
            }
            edgeTrunks.append(index)

            let step = leavesRight ? 1 : -1
            func connect(_ near: (node: Int, port: Int), to far: (node: Int, port: Int), from rank: Int) {
                let (left, right) = leavesRight ? (near, far) : (far, near)
                channels[min(rank, rank + step)].append(Segment(
                    left: left.node, leftPort: left.port, right: right.node, rightPort: right.port, trunk: index
                ))
            }
            /// Where the trunk is after `count` bend points.
            func point(after count: Int) -> (node: Int, port: Int) {
                count == 0 ? (edge.parent, edge.parentPort) : (bends[index][count - 1], Self.bendHeight / 2)
            }

            let bendCount = abs(ranks[edge.child] - ranks[edge.parent]) - 1
            while bends[index].count < bendCount {
                let passed = bends[index].count
                let node = heights.count
                heights.append(Self.bendHeight)
                bendTrunks.append(index)
                layers[ranks[edge.parent] + step * (passed + 1)].append(node)
                connect(point(after: passed), to: (node, Self.bendHeight / 2), from: ranks[edge.parent] + step * passed)
                bends[index].append(node)
            }
            connect(
                point(after: bendCount), to: (edge.child, edge.childPort), from: ranks[edge.parent] + step * bendCount
            )
        }

        self.heights = heights
        self.bendTrunks = bendTrunks
        self.trunks = trunks
        self.trunkBends = bends
        self.edgeTrunks = edgeTrunks
        self.channels = channels
        self.layers = layers
    }

    func isBend(_ node: Int) -> Bool { node >= cardCount }

    /// The top of every node when each layer is stacked in its order without
    /// spare room, with the middles of the layers at the same height.
    func stackedTops() -> [Int] {
        var tops = [Int](repeating: 0, count: heights.count)
        for layer in layers { stack(layer, into: &tops) }
        return tops
    }

    func stack(_ layer: [Int], into tops: inout [Int]) {
        var top = 0
        var previous: Int?
        for node in layer {
            if let previous { top += heights[previous] + gap(previous, node) }
            tops[node] = top
            previous = node
        }
        let middle = (top + (previous.map { heights[$0] } ?? 0)) / 2
        for node in layer { tops[node] -= middle }
    }

    func gap(_ above: Int, _ below: Int) -> Int {
        switch (isBend(above), isBend(below)) {
        case (false, false): Ranking.cardGap
        case (true, true): Self.bendGap
        default: Self.cardToBendGap
        }
    }
}
