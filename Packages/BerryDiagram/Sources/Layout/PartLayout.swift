import CoreGraphics

/// The line of one relationship, from its parent to its child. Every two
/// points that follow each other are at one height or one above the other.
public struct DiagramRoute: Sendable, Equatable, Codable {
    /// The id of the relationship.
    public let id: String
    /// Routes with the same number leave the parent as one line.
    public internal(set) var trunk: Int
    public internal(set) var points: [CGPoint]
    /// The lines from the other columns of a key of several to where they
    /// meet the main one.
    public internal(set) var parentBranches: [[CGPoint]]
    public internal(set) var childBranches: [[CGPoint]]

    mutating func move(by offset: CGVector) {
        func moved(_ points: [CGPoint]) -> [CGPoint] {
            points.map { CGPoint(x: $0.x + offset.dx, y: $0.y + offset.dy) }
        }
        points = moved(points)
        parentBranches = parentBranches.map(moved)
        childBranches = childBranches.map(moved)
    }
}

/// A part of the diagram with the places of its cards and lines.
struct PartLayout: Sendable, Equatable {
    /// The room from the cards to the first track, and at a child, whose
    /// mark is larger.
    private static let margin = 16
    private static let childMargin = 24
    private static let trackWidth = 10

    /// In the order of the cards of the graph.
    let frames: [CGRect]
    /// In the order of its edges, and then of its self-references.
    let routes: [DiagramRoute]

    /// The smallest rectangle around the cards and the lines.
    var bounds: CGRect {
        let around = frames.reduce(CGRect.null) { $0.union($1) }
        return routes.lazy.flatMap(\.points).reduce(around) { $0.union(CGRect(origin: $1, size: .zero)) }
    }

    /// Every step has to run for there to be a layout, so this has no time
    /// limit, but `checkCancellation` may throw to abandon it.
    init(
        _ graph: LayoutGraph, _ layered: LayeredGraph, tops: [Int], checkCancellation: () throws -> Void
    ) rethrows {
        var ends = LineEnds(graph, layered, tops: tops)
        let channels = try layered.channels.indices.map { channel in
            ends.straighten(channel: channel)
            let nets = ends.channels[channel]
            let lines = nets.map { net in
                ChannelRouting.Line(lefts: net.lefts.map { ends.height(of: $0) }, rights: net.rights.map { ends.height(of: $0) })
            }
            return try ChannelRouting(lines, checkCancellation: checkCancellation) { line, onLeft, index, distance in
                ends.move(onLeft ? nets[line].lefts[index] : nets[line].rights[index], by: distance)
            }
        }

        // The branches and loops on either side of each card.
        var leftBranches = [Int](repeating: 0, count: graph.cards.count)
        var rightBranches = leftBranches
        for end in ends.ends {
            if end.isOnRight {
                rightBranches[end.card] = max(rightBranches[end.card], end.branch)
            } else {
                leftBranches[end.card] = max(leftBranches[end.card], end.branch)
            }
        }
        var loops = [[Int]](repeating: [], count: graph.cards.count)
        for (index, loop) in graph.selfReferences.enumerated() { loops[loop.parent].append(index) }

        // Across, layer by layer: how wide a channel is depends on its lines.
        var lefts = [Int](repeating: 0, count: graph.cards.count)
        var trackStarts: [Int] = []
        var x = 0
        for (rank, layer) in layered.layers.enumerated() {
            let cards = layer.filter { !layered.isBend($0) }
            for card in cards { lefts[card] = x }
            // Loops may reach into the margin before the first track, up to
            // where a track to its left would be.
            let free = rank < channels.count ? Self.margin - Self.trackWidth / 2 : 0
            x += cards.map {
                graph.cards[$0].width + rightBranches[$0] + max(0, SelfReference.overhang(of: loops[$0].count) - free)
            }.max() ?? 0
            guard rank < channels.count else { break }
            let nets = ends.channels[rank]
            x += Self.margin(beside: nets.flatMap(\.lefts), ends: ends)
            trackStarts.append(x + Self.trackWidth / 2)
            x += Self.trackWidth * channels[rank].trackCount + Self.margin(beside: nets.flatMap(\.rights), ends: ends)
            x += layered.layers[rank + 1].filter { !layered.isBend($0) }.map { leftBranches[$0] }.max() ?? 0
        }

        frames = graph.cards.indices.map { card in
            CGRect(x: lefts[card], y: tops[card], width: graph.cards[card].width, height: graph.cards[card].height)
        }

        func side(_ end: LineEnds.End) -> Int { lefts[end.card] + (end.isOnRight ? graph.cards[end.card].width : 0) }
        func branches(of index: Int) -> [[CGPoint]] {
            let end = ends.ends[index]
            let meeting = side(end) + (end.isOnRight ? end.branch : -end.branch)
            return end.rows.indices.filter { $0 != end.main }.map { row in
                let height = ends.height(of: index, row: row)
                return [
                    CGPoint(x: side(end), y: height), CGPoint(x: meeting, y: height),
                    CGPoint(x: meeting, y: ends.height(of: .card(end: index))),
                ]
            }
        }
        func route(_ id: String, from parent: Int, to child: Int, by corners: [CGPoint]) -> DiagramRoute {
            let start = CGPoint(x: side(ends.ends[parent]), y: ends.height(of: .card(end: parent)))
            let end = CGPoint(x: side(ends.ends[child]), y: ends.height(of: .card(end: child)))
            return DiagramRoute(
                id: id, trunk: parent, points: Self.simplified([start] + corners + [end]),
                parentBranches: branches(of: parent), childBranches: branches(of: child)
            )
        }

        var routes: [DiagramRoute] = []
        var rankOf = [Int](repeating: 0, count: graph.cards.count)
        for (rank, layer) in layered.layers.enumerated() {
            for node in layer where !layered.isBend(node) { rankOf[node] = rank }
        }
        for (index, edge) in graph.edges.enumerated() {
            let trunk = layered.edgeTrunks[index]
            let leavesRight = layered.trunks[trunk].leavesRight
            let passed = abs(rankOf[edge.child] - rankOf[edge.parent]) - 1
            let ports = [.card(end: ends.edges[index].parent)]
                + layered.trunkBends[trunk].prefix(passed).map { LineEnds.Port.bend($0) }
                + [.card(end: ends.edges[index].child)]
            var corners: [CGPoint] = []
            for (step, (near, far)) in zip(ports, ports.dropFirst()).enumerated() {
                let channel = leavesRight ? rankOf[edge.parent] + step : rankOf[edge.parent] - step - 1
                guard let line = ends.channels[channel].firstIndex(where: { $0.trunk == trunk }) else { continue }
                func point(_ track: Int, _ height: Int) -> CGPoint {
                    CGPoint(x: trackStarts[channel] + Self.trackWidth * track, y: height)
                }
                let (from, to) = (ends.height(of: near), ends.height(of: far))
                switch channels[channel].courses[line] {
                case .level: break
                case .one(let track): corners += [point(track, from), point(track, to)]
                case .two(let left, let joint, let right):
                    let (first, second) = leavesRight ? (left, right) : (right, left)
                    corners += [point(first, from), point(first, joint), point(second, joint), point(second, to)]
                }
            }
            routes.append(route(edge.id, from: ends.edges[index].parent, to: ends.edges[index].child, by: corners))
        }

        // A loop goes around the shorter ones of its card.
        func height(_ index: Int) -> Int {
            abs(ends.height(of: .card(end: ends.loops[index].parent)) - ends.height(of: .card(end: ends.loops[index].child)))
        }
        for (index, loop) in graph.selfReferences.enumerated() {
            let card = loop.parent
            let inside = loops[card].count { (height($0), $0) < (height(index), index) }
            let (parent, child) = ends.loops[index]
            let x = lefts[card] + graph.cards[card].width + rightBranches[card] + SelfReference.overhang(of: inside + 1)
            routes.append(route(loop.id, from: parent, to: child, by: [
                CGPoint(x: x, y: ends.height(of: .card(end: parent))), CGPoint(x: x, y: ends.height(of: .card(end: child))),
            ]))
        }
        self.routes = routes
    }

    private static func margin(beside ports: [LineEnds.Port], ends: LineEnds) -> Int {
        ports.contains { port in
            guard case .card(let end) = port else { return false }
            return ends.ends[end].isChild
        } ? childMargin : margin
    }

    /// Leaves out the points that a line passes without a turn.
    private static func simplified(_ points: [CGPoint]) -> [CGPoint] {
        var result: [CGPoint] = []
        for point in points where point != result.last {
            if result.count > 1 {
                let (first, last) = (result[result.count - 2], result[result.count - 1])
                if (first.x == last.x && last.x == point.x) || (first.y == last.y && last.y == point.y) {
                    result.removeLast()
                }
            }
            result.append(point)
        }
        return result
    }
}
