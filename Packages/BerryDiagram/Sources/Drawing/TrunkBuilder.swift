import CoreGraphics

/// Turns routes into what is drawn of them. The routes of a trunk repeat the
/// part they share. Drawn one by one, that part would be darker, and the
/// round bend of one route would stand next to the straight line of another.
struct TrunkBuilder {
    /// One straight piece between two nodes of a trunk.
    private struct Piece: Hashable {
        let from: CGPoint
        let to: CGPoint

        init(_ one: CGPoint, _ other: CGPoint) {
            (from, to) = Self.isBefore(one, other) ? (one, other) : (other, one)
        }

        static func isBefore(_ one: CGPoint, _ other: CGPoint) -> Bool { (one.x, one.y) < (other.x, other.y) }

        var length: CGFloat { to.x - from.x + abs(to.y - from.y) }
        var middle: CGPoint { CGPoint(x: (from.x + to.x) / 2, y: (from.y + to.y) / 2) }

        /// Whether the point is on the piece and at neither end.
        func passes(_ point: CGPoint) -> Bool {
            from.y == to.y
                ? point.y == from.y && point.x > from.x && point.x < to.x
                : point.x == from.x && point.y > from.y && point.y < to.y
        }
    }

    static func trunks(
        of routes: [DiagramRoute], _ relationships: [String: DiagramRelationship]
    ) -> [DiagramScene.Trunk] {
        let groups = Dictionary(grouping: routes, by: \.trunk).sorted { $0.key < $1.key }.map(\.value)
        let reaches = Reaches(routes)
        let built = groups.map { TrunkBuilder($0, relationships, reaches) }
        let gaps = crossings(of: built)
        return built.indices.map { index in
            let trunk = built[index]
            return DiagramScene.Trunk(
                bounds: trunk.bounds, strokes: trunk.strokes(cutAt: gaps[index]), junctions: trunk.junctions,
                marks: trunk.marks, strikes: trunk.strikes
            )
        }
    }

    private var strokes: [DiagramScene.Stroke] = []
    private var junctions: [CGPoint] = []
    private var marks: [DiagramScene.Mark] = []
    private var strikes: [CGPoint] = []
    /// Where the lines of the trunk end, turn or fork.
    private var nodes: Set<CGPoint> = []
    /// Where the branches of keys of several columns meet.
    private var branchPlaces: Set<CGFloat> = []

    private var bounds: CGRect {
        strokes.lazy.flatMap(\.points).reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
    }

    private init(_ routes: [DiagramRoute], _ relationships: [String: DiagramRelationship], _ reaches: Reaches) {
        for route in routes {
            guard let cardinality = relationships[route.id]?.cardinality else { continue }
            add(.parent(cardinality.parent), at: route.points, branches: route.parentBranches, reaches)
            add(.child(cardinality.child), at: route.points.reversed(), branches: route.childBranches, reaches)
        }
        let mainPieces = Self.pieces(of: routes.map(\.points))
        let mainEnds = Self.ends(of: mainPieces)
        junctions = mainEnds.filter { $0.value.count > 2 }.map(\.key).sorted(by: Piece.isBefore)
        let branches = routes.flatMap { $0.parentBranches + $0.childBranches }
        branchPlaces = Set(branches.compactMap(\.last?.x))
        let pieces = Self.pieces(of: routes.map(\.points) + branches)
        nodes = Set(pieces.flatMap { [$0.from, $0.to] })
        strokes = Self.strokes(of: pieces, stoppingAt: Set(marks.map(\.point)))
        for index in strokes.indices {
            guard let first = strokes[index].points.first, let last = strokes[index].points.last else { continue }
            strokes[index].startInset = inset(at: first, towards: strokes[index].points[1])
            strokes[index].endInset = inset(at: last, towards: strokes[index].points[strokes[index].points.count - 2])
        }
        for route in routes where relationships[route.id]?.constraint.isEnforced == false {
            if let place = Self.strikePlace(of: route, among: routes) { strikes.append(place) }
        }
    }

    // MARK: Marks

    private mutating func add(
        _ kind: DiagramScene.Mark.Kind, at points: [CGPoint], branches: [[CGPoint]], _ reaches: Reaches
    ) {
        guard points.count > 1 else { return }
        let direction: CGFloat = points[1].x > points[0].x ? 1 : -1
        let point = CGPoint(x: branches.first?.last?.x ?? points[0].x, y: points[0].y)
        let mark = DiagramScene.Mark(
            kind: kind, point: point, direction: direction, reach: reaches.reach(at: points[0]),
            isOnBranches: !branches.isEmpty
        )
        if !marks.contains(mark) { marks.append(mark) }
    }

    private func inset(at point: CGPoint, towards next: CGPoint) -> CGFloat {
        marks.first { mark in
            mark.point == point && next.y == point.y && (next.x - point.x) * mark.direction > 0
        }?.length ?? 0
    }

    // MARK: Lines

    /// The lines cut at every point where another one ends or turns, each
    /// piece once.
    private static func pieces(of lines: [[CGPoint]]) -> Set<Piece> {
        let nodes = Set(lines.joined())
        var pieces: Set<Piece> = []
        for line in lines {
            for (from, to) in zip(line, line.dropFirst()) {
                let whole = Piece(from, to)
                let stops = [whole.from] + nodes.filter(whole.passes).sorted(by: Piece.isBefore) + [whole.to]
                for (one, next) in zip(stops, stops.dropFirst()) { pieces.insert(Piece(one, next)) }
            }
        }
        return pieces
    }

    private static func ends(of pieces: Set<Piece>) -> [CGPoint: [CGPoint]] {
        var ends: [CGPoint: [CGPoint]] = [:]
        for piece in pieces {
            ends[piece.from, default: []].append(piece.to)
            ends[piece.to, default: []].append(piece.from)
        }
        return ends
    }

    /// The pieces joined to lines that are as long as they can be: straight
    /// on through a fork, and around a bend where nothing forks. A line that
    /// goes on from the branches of a key starts there, with its mark.
    private static func strokes(of pieces: Set<Piece>, stoppingAt stops: Set<CGPoint>) -> [DiagramScene.Stroke] {
        let ends = ends(of: pieces)
        var open = pieces
        func next(from last: CGPoint, through node: CGPoint) -> CGPoint? {
            guard !stops.contains(node), let others = ends[node]?.filter({ $0 != last }) else { return nil }
            if others.count == 1 { return others[0] }
            return others.first { last.x == node.x ? $0.x == node.x : $0.y == node.y }
        }
        func follow(_ first: CGPoint, _ second: CGPoint) -> [CGPoint] {
            var line = [first, second]
            while let point = next(from: line[line.count - 2], through: line[line.count - 1]),
                  open.remove(Piece(line[line.count - 1], point)) != nil {
                line.append(point)
            }
            return line
        }
        var strokes: [DiagramScene.Stroke] = []
        for piece in pieces.sorted(by: { ($0.from.x, $0.from.y, $0.to.x, $0.to.y) < ($1.from.x, $1.from.y, $1.to.x, $1.to.y) })
        where open.remove(piece) != nil {
            let forwards = follow(piece.from, piece.to)
            let backwards = follow(piece.to, piece.from)
            strokes.append(.init(points: straightened(backwards.reversed() + forwards.dropFirst(2))))
        }
        return strokes
    }

    private static func straightened(_ points: [CGPoint]) -> [CGPoint] {
        points.indices.filter { index in
            guard index > 0, index < points.count - 1 else { return true }
            let (before, after) = (points[index - 1], points[index + 1])
            return before.x != after.x && before.y != after.y
        }.map { points[$0] }
    }

    /// The middle of the longest part that the route has to itself.
    private static func strikePlace(of route: DiagramRoute, among routes: [DiagramRoute]) -> CGPoint? {
        let shared = pieces(of: routes.filter { $0.id != route.id }.map(\.points))
        let whole = zip(route.points, route.points.dropFirst()).map { Piece($0, $1) }
        let own = pieces(of: routes.map(\.points)).filter { piece in
            !shared.contains(piece) && whole.contains { $0.passes(piece.middle) }
        }
        return own.max { ($0.length, $0.from.x, $0.from.y) < ($1.length, $1.from.x, $1.from.y) }?.middle
    }

    // MARK: Crossings

    private struct Gap {
        let place: CGPoint
        /// How much is left out on either side.
        let reach: CGFloat
        let isLevel: Bool
    }

    private struct Upright {
        let x: CGFloat
        let span: ClosedRange<CGFloat>
        let trunk: Int
        let isBranch: Bool
    }

    private static func parts(_ strokes: [DiagramScene.Stroke]) -> [(CGPoint, CGPoint)] {
        strokes.flatMap { zip($0.points, $0.points.dropFirst()) }
    }

    /// For each trunk, where a line of another one passes over it. The level
    /// line gives way, with two exceptions. Next to its own bend it would
    /// leave a hook of a few points behind. And the branches of a key of
    /// several columns give way to every line, because there are many lines
    /// in little room there, and those that arrive matter more.
    private static func crossings(of trunks: [TrunkBuilder]) -> [[Gap]] {
        var uprights: [Upright] = []
        for (index, trunk) in trunks.enumerated() {
            for (from, to) in parts(trunk.strokes) where from.x == to.x {
                uprights.append(Upright(
                    x: from.x, span: min(from.y, to.y)...max(from.y, to.y), trunk: index,
                    isBranch: trunk.branchPlaces.contains(from.x)
                ))
            }
        }
        uprights.sort { ($0.x, $0.trunk) < ($1.x, $1.trunk) }
        var gaps = [[Gap]](repeating: [], count: trunks.count)
        for (index, trunk) in trunks.enumerated() {
            for (from, to) in parts(trunk.strokes) where from.y == to.y {
                let (left, right, y) = (min(from.x, to.x), max(from.x, to.x), from.y)
                // The first upright stroke right of the start, by bisection.
                var (low, high) = (0, uprights.count)
                while low < high {
                    let middle = (low + high) / 2
                    if uprights[middle].x > left { high = middle } else { low = middle + 1 }
                }
                while low < uprights.count, uprights[low].x < right {
                    let upright = uprights[low]
                    low += 1
                    guard upright.trunk != index, upright.span.lowerBound < y, upright.span.upperBound > y else { continue }
                    let place = CGPoint(x: upright.x, y: y)
                    let isAtBend = min(upright.x - left, right - upright.x) < DiagramMetrics.leastPiece
                        && min(y - upright.span.lowerBound, upright.span.upperBound - y) >= DiagramMetrics.leastPiece
                    if !upright.isBranch, !isAtBend {
                        gaps[index].append(Gap(place: place, reach: DiagramMetrics.crossingGap, isLevel: true))
                    } else if !trunks[upright.trunk].nodes.contains(place) {
                        gaps[upright.trunk].append(Gap(place: place, reach: trunk.reach(at: place), isLevel: false))
                    }
                }
            }
        }
        return gaps
    }

    /// The room that the trunk needs above and below a place on a level line,
    /// which is more where it has a mark.
    private func reach(at place: CGPoint) -> CGFloat {
        let isOnMark = marks.contains { mark in
            let distance = (place.x - mark.point.x) * mark.direction
            return mark.point.y == place.y && distance > -2 && distance < max(mark.length, DiagramMetrics.secondBar) + 2
        }
        return isOnMark ? DiagramMetrics.barLength / 2 + 2 : DiagramMetrics.crossingGap
    }

    /// The strokes without what is left out at the gaps. A real gap looks the
    /// same on every ground, which a line in the colour of the canvas would
    /// not.
    private func strokes(cutAt gaps: [Gap]) -> [DiagramScene.Stroke] {
        guard !gaps.isEmpty else { return strokes }
        return strokes.flatMap { stroke in
            var result: [DiagramScene.Stroke] = []
            var current = DiagramScene.Stroke(points: [stroke.points[0]], startInset: stroke.startInset)
            func add(_ point: CGPoint) {
                if point != current.points.last { current.points.append(point) }
            }
            for (from, to) in zip(stroke.points, stroke.points.dropFirst()) {
                let isLevel = from.y == to.y
                let line = isLevel ? from.y : from.x
                let (start, end) = isLevel ? (from.x, to.x) : (from.y, to.y)
                func point(_ along: CGFloat) -> CGPoint {
                    let inside = min(max(along, min(start, end)), max(start, end))
                    return isLevel ? CGPoint(x: inside, y: line) : CGPoint(x: line, y: inside)
                }
                var here: [(at: CGFloat, reach: CGFloat)] = []
                for gap in gaps where gap.isLevel == isLevel && (isLevel ? gap.place.y : gap.place.x) == line {
                    let at = isLevel ? gap.place.x : gap.place.y
                    if at > min(start, end), at < max(start, end) { here.append((at, gap.reach)) }
                }
                let direction: CGFloat = end > start ? 1 : -1
                here.sort { $0.at * direction < $1.at * direction }
                for gap in here {
                    add(point(gap.at - gap.reach * direction))
                    if current.points.count > 1 { result.append(current) }
                    current = DiagramScene.Stroke(points: [point(gap.at + gap.reach * direction)])
                }
                add(to)
            }
            current.endInset = stroke.endInset
            return current.points.count > 1 ? result + [current] : result
        }
    }
}

/// How far the mark at each end of a line may reach up and down without
/// touching the mark of another line at the same side of the card.
private struct Reaches {
    private var heights: [CGFloat: [CGFloat]] = [:]

    init(_ routes: [DiagramRoute]) {
        for route in routes {
            for end in [route.points.first, route.points.last].compactMap({ $0 }) { heights[end.x, default: []].append(end.y) }
        }
        heights = heights.mapValues { Set($0).sorted() }
    }

    func reach(at point: CGPoint) -> CGFloat {
        let others = (heights[point.x] ?? []).filter { $0 != point.y }.map { abs($0 - point.y) }
        let room = ((others.min() ?? .infinity) - DiagramMetrics.lineWidth) / 2 - 0.5
        return max(DiagramMetrics.leastMarkReach, min(DiagramMetrics.barLength / 2, room))
    }
}
