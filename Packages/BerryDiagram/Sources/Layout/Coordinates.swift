/// Gives every node of a layered graph its height, with the order of each
/// layer kept.
enum Coordinates {
    static let passLimit = 8

    /// A line that a node is part of. It runs level when the node's top is
    /// `shift` below the neighbour's.
    private struct Pull {
        let neighbour: Int
        let shift: Int
        let weight: Int
    }

    /// The top of every node. Each pass goes through the layers in one
    /// direction and moves the nodes level with their neighbours in the layer
    /// before, and the shortest lines of all passes win. The first pass
    /// always runs. `shouldStop` is asked before each other one, and may throw
    /// to abandon the work.
    static func tops(of graph: LayeredGraph, shouldStop: () throws -> Bool) rethrows -> [Int] {
        var lefts = [[Pull]](repeating: [], count: graph.heights.count)
        var rights = lefts
        for segment in graph.channels.joined() {
            // A bend in the middle of a long line shows more than one next to
            // a card (Gansner et al., section 4 of the paper named in
            // CrossingReduction, which has these weights too).
            let weight = switch (graph.isBend(segment.left), graph.isBend(segment.right)) {
            case (true, true): 8
            case (false, false): 1
            default: 2
            }
            let shift = segment.leftPort - segment.rightPort
            lefts[segment.right].append(Pull(neighbour: segment.left, shift: shift, weight: weight))
            rights[segment.left].append(Pull(neighbour: segment.right, shift: -shift, weight: weight))
        }
        func length(_ tops: [Int]) -> Int {
            graph.channels.joined().reduce(0) {
                $0 + abs(tops[$1.left] + $1.leftPort - tops[$1.right] - $1.rightPort)
            }
        }

        var tops = graph.stackedTops()
        var best = tops
        var bestLength = Int.max
        for pass in 0..<passLimit {
            let toRight = pass.isMultiple(of: 2)
            for layer in toRight ? graph.layers : graph.layers.reversed() {
                place(layer, of: graph, tops: &tops) { node in
                    let pulls = toRight ? lefts[node] : rights[node]
                    return pulls.isEmpty ? lefts[node] + rights[node] : pulls
                }
            }
            // One side at a time carries a height across the whole diagram,
            // and leaves lines to the other side longer than they need to be.
            var settled = tops
            for layer in graph.layers {
                place(layer, of: graph, tops: &settled) { lefts[$0] + rights[$0] }
            }
            let settledLength = length(settled)
            if settledLength < bestLength { (best, bestLength) = (settled, settledLength) }
            if pass + 1 < passLimit, try shouldStop() { break }
        }
        return best
    }

    /// Moves the nodes of one layer to where their lines run up and down the
    /// least in total, with the gaps between them kept.
    ///
    /// Measured from where a node would be in a stack without spare room, the
    /// tops only have to be in ascending order. This is then an isotonic
    /// regression, which pooling neighbours that are out of order solves
    /// exactly (https://en.wikipedia.org/wiki/Isotonic_regression). The best
    /// place for a pool is the median of what its lines ask for, so at least
    /// one line in each pool runs level.
    private static func place(
        _ layer: [Int], of graph: LayeredGraph, tops: inout [Int], pulls: (Int) -> [Pull]
    ) {
        struct Pool {
            var wishes: [(place: Int, weight: Int)]
            var place: Int
            var count: Int
        }
        var stacked: [Int] = []
        var pools: [Pool] = []
        for (index, node) in layer.enumerated() {
            let above = index == 0 ? 0 : layer[index - 1]
            stacked.append(index == 0 ? 0 : stacked[index - 1] + graph.heights[above] + graph.gap(above, node))
            let wishes = pulls(node)
                .map { (place: tops[$0.neighbour] + $0.shift - stacked[index], weight: $0.weight) }
                .sorted { $0 < $1 }
            var pool = Pool(wishes: wishes, place: median(of: wishes) ?? tops[node] - stacked[index], count: 1)
            while let last = pools.last, last.place >= pool.place {
                pools.removeLast()
                pool.wishes = merged(last.wishes, pool.wishes)
                pool.count += last.count
                pool.place = median(of: pool.wishes) ?? last.place
            }
            pools.append(pool)
        }
        var index = 0
        for pool in pools {
            for _ in 0..<pool.count {
                tops[layer[index]] = pool.place + stacked[index]
                index += 1
            }
        }
    }

    private static func merged(
        _ first: [(place: Int, weight: Int)], _ second: [(place: Int, weight: Int)]
    ) -> [(place: Int, weight: Int)] {
        var result: [(place: Int, weight: Int)] = []
        result.reserveCapacity(first.count + second.count)
        var rest = second[...]
        for wish in first {
            while let next = rest.first, next < wish { result.append(rest.removeFirst()) }
            result.append(wish)
        }
        return result + rest
    }

    /// The lower of the two middle values when the weights allow a choice.
    private static func median(of wishes: [(place: Int, weight: Int)]) -> Int? {
        let total = wishes.reduce(0) { $0 + $1.weight }
        var passed = 0
        return wishes.first { wish in
            passed += wish.weight
            return 2 * passed >= total
        }?.place
    }
}
