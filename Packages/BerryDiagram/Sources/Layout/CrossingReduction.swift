/// Orders the nodes of each layer so that few lines cross, by the sweeps of
/// Gansner, Koutsofios, North and Vo, "A Technique for Drawing Directed
/// Graphs", section 3 (https://www.graphviz.org/documentation/TSE93.pdf).
/// Positions are those of the rows the lines attach to, not of the cards:
/// two lines into one card cross or not by the order of its columns, which
/// is the user's and never changes.
struct CrossingReduction {
    static let sweepLimit = 24
    /// The sweeps without an improvement after which another is not expected
    /// to bring one.
    static let patience = 4

    private var graph: LayeredGraph
    private var tops: [Int]
    /// The segments on either side of each node.
    private let leftSegments: [[LayeredGraph.Segment]]
    private let rightSegments: [[LayeredGraph.Segment]]

    /// The graph with the best order found, and how many crossings it has.
    /// The first sweep and the step that shortens lines always run.
    /// `shouldStop` is asked after each sweep, and may throw to abandon the
    /// work.
    static func reduce(
        _ graph: LayeredGraph, shouldStop: () throws -> Bool
    ) rethrows -> (graph: LayeredGraph, crossings: Int) {
        var reduction = CrossingReduction(graph)
        reduction.orderByVisit()
        var best = reduction.graph
        var bestScore = reduction.score()
        var sweepsWithoutGain = 0
        for sweep in 0..<sweepLimit {
            reduction.sweep(toRight: sweep.isMultiple(of: 2), reversingTies: sweep % 4 >= 2)
            let score = reduction.score()
            if (score.crossings, score.length) < (bestScore.crossings, bestScore.length) {
                (best, bestScore, sweepsWithoutGain) = (reduction.graph, score, 0)
            } else {
                sweepsWithoutGain += 1
            }
            if try shouldStop() || sweepsWithoutGain == patience { break }
        }
        reduction.graph = best
        reduction.tops = best.stackedTops()
        reduction.shortenLines()
        let score = reduction.score()
        if (score.crossings, score.length) < (bestScore.crossings, bestScore.length) {
            (best, bestScore) = (reduction.graph, score)
        }
        return (best, bestScore.crossings)
    }

    private init(_ graph: LayeredGraph) {
        self.graph = graph
        tops = graph.stackedTops()
        var leftSegments = [[LayeredGraph.Segment]](repeating: [], count: graph.heights.count)
        var rightSegments = leftSegments
        for segment in graph.channels.joined() {
            rightSegments[segment.left].append(segment)
            leftSegments[segment.right].append(segment)
        }
        self.leftSegments = leftSegments
        self.rightSegments = rightSegments
    }

    // MARK: Counting

    /// How many pairs of lines cross in the whole graph.
    static func crossings(in graph: LayeredGraph) -> Int {
        let tops = graph.stackedTops()
        return graph.channels.reduce(0) { $0 + crossings(in: $1, tops: tops) }
    }

    /// How many pairs of segments between two layers cross. Two that share an
    /// end do not, so the lines of one trunk never count against each other.
    ///
    /// With the segments sorted by their left ends, the crossings are the
    /// inversions of their right ends (Barth, Jünger and Mutzel, "Simple and
    /// Efficient Bilayer Cross Counting", https://doi.org/10.7155/jgaa.00088).
    /// A merge sort counts these.
    static func crossings(in segments: [LayeredGraph.Segment], tops: [Int]) -> Int {
        var ends = segments
            .map { (left: tops[$0.left] + $0.leftPort, right: tops[$0.right] + $0.rightPort) }
            .sorted { $0 < $1 }
            .map(\.right)
        var merged = ends
        var inversions = 0
        var width = 1
        while width < ends.count {
            for start in stride(from: 0, to: ends.count, by: 2 * width) {
                let middle = min(start + width, ends.count)
                let end = min(start + 2 * width, ends.count)
                var (first, second) = (start, middle)
                for position in start..<end {
                    if second == end || (first < middle && ends[first] <= ends[second]) {
                        merged[position] = ends[first]
                        first += 1
                    } else {
                        merged[position] = ends[second]
                        second += 1
                        inversions += middle - first
                    }
                }
            }
            swap(&ends, &merged)
            width *= 2
        }
        return inversions
    }

    private func score() -> (crossings: Int, length: Int) {
        var crossings = 0
        var length = 0
        for channel in graph.channels {
            crossings += Self.crossings(in: channel, tops: tops)
            for segment in channel {
                length += abs(tops[segment.left] + segment.leftPort - tops[segment.right] - segment.rightPort)
            }
        }
        return (crossings, length)
    }

    // MARK: Ordering

    /// The order to start from: each layer in the order a breadth-first walk
    /// from the cards without a parent first comes to its nodes. The walk
    /// takes the lines of a card from its top row down.
    private mutating func orderByVisit() {
        var isVisited = [Bool](repeating: false, count: graph.heights.count)
        var layerOf = isVisited.map { _ in 0 }
        for (rank, layer) in graph.layers.enumerated() {
            for node in layer { layerOf[node] = rank }
        }
        var layers = [[Int]](repeating: [], count: graph.layers.count)
        for root in isVisited.indices where leftSegments[root].isEmpty {
            var queue = [root]
            isVisited[root] = true
            var next = 0
            while next < queue.count {
                let node = queue[next]
                next += 1
                layers[layerOf[node]].append(node)
                for segment in rightSegments[node].sorted(by: { ($0.leftPort, $0.right) < ($1.leftPort, $1.right) })
                where !isVisited[segment.right] {
                    isVisited[segment.right] = true
                    queue.append(segment.right)
                }
            }
        }
        graph.layers = layers
        tops = graph.stackedTops()
    }

    /// Orders every layer but the first by its neighbours in the layer
    /// before it, going to the right or to the left, and then exchanges
    /// neighbouring nodes wherever that removes a crossing.
    private mutating func sweep(toRight: Bool, reversingTies: Bool) {
        let ranks = Array(graph.layers.indices.dropFirst(toRight ? 1 : 0).dropLast(toRight ? 0 : 1))
        for rank in toRight ? ranks : ranks.reversed() {
            sortByMedian(rank, towardsLeft: toRight, reversingTies: reversingTies)
        }
        var hasGained = true
        while hasGained {
            hasGained = false
            for rank in graph.layers.indices where exchangeNeighbours(in: rank) { hasGained = true }
        }
    }

    /// A node without a line on that side keeps its place.
    private mutating func sortByMedian(_ rank: Int, towardsLeft: Bool, reversingTies: Bool) {
        let layer = graph.layers[rank]
        var medians: [(median: Double, place: Int)] = []
        for (place, node) in layer.enumerated() {
            guard let median = Self.median(of: ends(of: node, towardsLeft: towardsLeft)) else { continue }
            medians.append((median, place))
        }
        let places = medians.map(\.place)
        medians.sort {
            $0.median != $1.median ? $0.median < $1.median : ($0.place < $1.place) != reversingTies
        }
        for (place, entry) in zip(places, medians) { graph.layers[rank][place] = layer[entry.place] }
        graph.stack(graph.layers[rank], into: &tops)
    }

    /// Where the lines on one side of a node end, from the top down.
    private func ends(of node: Int, towardsLeft: Bool) -> [Int] {
        towardsLeft
            ? leftSegments[node].map { tops[$0.left] + $0.leftPort }.sorted()
            : rightSegments[node].map { tops[$0.right] + $0.rightPort }.sorted()
    }

    /// The weighted median of the paper: of an even count above two, the
    /// middle value on the side where the values lie closer together weighs
    /// more.
    private static func median(of values: [Int]) -> Double? {
        guard let first = values.first, let last = values.last else { return nil }
        let middle = values.count / 2
        if !values.count.isMultiple(of: 2) { return Double(values[middle]) }
        let (lower, upper) = (values[middle - 1], values[middle])
        let (below, above) = (lower - first, last - upper)
        if below + above == 0 { return Double(lower + upper) / 2 }
        return Double(lower * above + upper * below) / Double(below + above)
    }

    /// Exchanges two neighbours in a layer wherever fewer lines then cross.
    /// Returns whether it did. Each exchange removes a crossing, so repeating
    /// this ends.
    private mutating func exchangeNeighbours(in rank: Int) -> Bool {
        let layer = graph.layers[rank]
        guard layer.count > 1 else { return false }
        var nodes = layer.map {
            (node: $0, left: ends(of: $0, towardsLeft: true), right: ends(of: $0, towardsLeft: false))
        }
        var hasExchanged = false
        for place in 1..<nodes.count {
            let (above, below) = (nodes[place - 1], nodes[place])
            let now = Self.pairs(above.left, over: below.left) + Self.pairs(above.right, over: below.right)
            let exchanged = Self.pairs(below.left, over: above.left) + Self.pairs(below.right, over: above.right)
            if exchanged < now {
                nodes.swapAt(place - 1, place)
                hasExchanged = true
            }
        }
        if hasExchanged {
            graph.layers[rank] = nodes.map(\.node)
            graph.stack(graph.layers[rank], into: &tops)
        }
        return hasExchanged
    }

    /// Exchanges neighbours in a layer where that makes their lines shorter
    /// and adds no crossing. The sweeps leave this out: the bend point of a
    /// trunk has the same median as the trunk's children, so it stays where
    /// it started, and the line to the next layer goes around all of them
    /// instead of between them.
    private mutating func shortenLines() {
        for _ in 0..<Self.patience {
            var hasExchanged = false
            for rank in graph.layers.indices {
                let places = Array(graph.layers[rank].indices.dropFirst())
                // Both ways, so a node can cross the whole layer in one round.
                for place in places + places.reversed() where shortensLines(exchanging: place, in: rank) {
                    graph.layers[rank].swapAt(place - 1, place)
                    graph.stack(graph.layers[rank], into: &tops)
                    hasExchanged = true
                }
            }
            if !hasExchanged { return }
        }
    }

    private func shortensLines(exchanging place: Int, in rank: Int) -> Bool {
        let (above, below) = (graph.layers[rank][place - 1], graph.layers[rank][place])
        let top = tops[above]
        let gap = graph.gap(above, below)
        let now = length(of: above, at: top) + length(of: below, at: top + graph.heights[above] + gap)
        let exchanged = length(of: below, at: top) + length(of: above, at: top + graph.heights[below] + gap)
        guard exchanged < now else { return false }
        var addedCrossings = 0
        for towardsLeft in [true, false] {
            let upper = ends(of: above, towardsLeft: towardsLeft), lower = ends(of: below, towardsLeft: towardsLeft)
            addedCrossings += Self.pairs(lower, over: upper) - Self.pairs(upper, over: lower)
        }
        return addedCrossings <= 0
    }

    /// How far, up or down, the lines of a node run when its top is at `top`.
    private func length(of node: Int, at top: Int) -> Int {
        leftSegments[node].reduce(0) { $0 + abs(top + $1.rightPort - tops[$1.left] - $1.leftPort) }
            + rightSegments[node].reduce(0) { $0 + abs(top + $1.leftPort - tops[$1.right] - $1.rightPort) }
    }

    /// How many lines cross when a node with far ends at `upper` is above one
    /// with far ends at `lower`: the pairs in which the first ends further
    /// down.
    private static func pairs(_ upper: [Int], over lower: [Int]) -> Int {
        var count = 0
        var passed = 0
        for end in upper {
            while passed < lower.count, lower[passed] < end { passed += 1 }
            count += passed
        }
        return count
    }
}
