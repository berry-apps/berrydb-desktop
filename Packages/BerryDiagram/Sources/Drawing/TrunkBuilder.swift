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

    /// - Returns: what is drawn of all routes, and each one alone by the id
    ///   of its relationship, to be drawn over the others.
    static func trunks(
        of routes: [DiagramRoute], _ relationships: [String: DiagramRelationship]
    ) -> (all: [DiagramScene.Trunk], alone: [String: DiagramScene.Trunk]) {
        let groups = Dictionary(grouping: routes, by: \.trunk).sorted { $0.key < $1.key }.map(\.value)
        let reaches = Reaches(routes)
        let built = groups.map { TrunkBuilder($0, relationships, reaches) }
        let gaps = crossings(of: built)
        var alone: [String: DiagramScene.Trunk] = [:]
        for (group, trunk) in zip(groups, built) {
            for route in group {
                // Its signs are where they are on the shared line.
                alone[route.id] = TrunkBuilder([route], relationships, reaches).trunk(
                    cutAt: [], strikes: trunk.strikes.filter { $0.key == route.id }, confirmations: trunk.confirmations.filter { $0.key == route.id }
                )
            }
        }
        return (zip(built, gaps).map { $0.trunk(cutAt: $1, strikes: $0.strikes, confirmations: $0.confirmations) }, alone)
    }

    private func trunk(cutAt gaps: [Gap], strikes: [String: CGPoint], confirmations: [String: CGPoint]) -> DiagramScene.Trunk {
        DiagramScene.Trunk(
            bounds: bounds, strokes: strokes(cutAt: gaps), junctions: junctions, marks: marks,
            strikes: strikes.values.sorted(by: Piece.isBefore), isDashed: isLikely,
            confirmations: confirmations.values.sorted(by: Piece.isBefore)
        )
    }

    private var strokes: [DiagramScene.Stroke] = []
    private var junctions: [CGPoint] = []
    private var marks: [DiagramScene.Mark] = []
    /// It has no marks either: nothing is known of the numbers of rows.
    private let isLikely: Bool
    /// By relationship.
    private var strikes: [String: CGPoint] = [:], confirmations: [String: CGPoint] = [:]
    /// Where the lines of the trunk end, turn or fork.
    private var nodes: Set<CGPoint> = []
    /// Where the branches of keys of several columns meet.
    private var branchPlaces: Set<CGFloat> = []

    private var bounds: CGRect {
        strokes.lazy.flatMap(\.points).reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
    }

    private init(_ routes: [DiagramRoute], _ relationships: [String: DiagramRelationship], _ reaches: Reaches) {
        isLikely = routes.contains { relationships[$0.id]?.isLikely == true }
        for route in routes {
            guard let key = relationships[route.id], key.keyCount == nil, !key.isLikely else { continue }
            let cardinality = key.cardinality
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
        strikes = signPlaces(of: routes) { relationships[$0.id]?.constraint.isEnforced == false }
        confirmations = signPlaces(of: routes) { relationships[$0.id]?.isConfirmed == true }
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
        pieces(of: lines, cutAt: Set(lines.joined()))
    }

    private static func pieces(of lines: [[CGPoint]], cutAt nodes: Set<CGPoint>) -> Set<Piece> {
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

    /// For each route that `hasSign` holds for, the middle of the longest
    /// part that it has to itself and that is clear of the marks. Routes that
    /// run as one all the way, which only a crowded header has, share it.
    private func signPlaces(of routes: [DiagramRoute], where hasSign: (DiagramRoute) -> Bool) -> [String: CGPoint] {
        guard routes.contains(where: hasSign) else { return [:] }
        let nodes = Set(routes.flatMap(\.points))
        let pieces = routes.map { Self.pieces(of: [$0.points], cutAt: nodes) }
        var uses: [Piece: Int] = [:]
        for piece in pieces.joined() { uses[piece, default: 0] += 1 }
        var places: [String: CGPoint] = [:]
        for (route, pieces) in zip(routes, pieces) where hasSign(route) {
            let fewest = pieces.compactMap { uses[$0] }.min()
            let own = pieces.filter { uses[$0] == fewest }.map(clearOfMarks)
            places[route.id] = own.max { ($0.length, $0.from.x, $0.from.y) < ($1.length, $1.from.x, $1.from.y) }?.middle
        }
        return places
    }

    /// The part of a piece between the marks or the forks at its ends.
    private func clearOfMarks(_ piece: Piece) -> Piece {
        guard piece.from.y == piece.to.y else { return piece }
        var left = piece.from.x + (junctions.contains(piece.from) ? DiagramMetrics.junctionRadius : 0)
        var right = piece.to.x - (junctions.contains(piece.to) ? DiagramMetrics.junctionRadius : 0)
        for mark in marks where mark.point.y == piece.from.y {
            guard mark.point.x >= piece.from.x, mark.point.x <= piece.to.x else { continue }
            if mark.direction > 0 {
                left = max(left, mark.point.x + mark.extent)
            } else {
                right = min(right, mark.point.x - mark.extent)
            }
        }
        // Nothing is clear: a place of no length, which any other one beats.
        guard left < right else { return Piece(piece.middle, piece.middle) }
        return Piece(CGPoint(x: left, y: piece.from.y), CGPoint(x: right, y: piece.from.y))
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

    /// For each trunk, where another line passes over it. That can be its own,
    /// when a key of several columns refers to its own table. The level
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
                    guard upright.span.lowerBound < y, upright.span.upperBound > y else { continue }
                    let place = CGPoint(x: upright.x, y: y)
                    if upright.trunk == index, trunk.nodes.contains(place) { continue }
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
            return mark.point.y == place.y && distance > -2 && distance < mark.extent + 2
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
                // Along the line, whichever way it runs.
                let direction: CGFloat = end > start ? 1 : -1
                var here: [ClosedRange<CGFloat>] = []
                for gap in gaps where gap.isLevel == isLevel && (isLevel ? gap.place.y : gap.place.x) == line {
                    let at = isLevel ? gap.place.x : gap.place.y
                    guard at > min(start, end), at < max(start, end) else { continue }
                    here.append(at * direction - gap.reach...at * direction + gap.reach)
                }
                for gap in Self.joined(here) {
                    add(point(gap.lowerBound * direction))
                    if current.points.count > 1 { result.append(current) }
                    current = DiagramScene.Stroke(points: [point(gap.upperBound * direction)])
                }
                add(to)
            }
            current.endInset = stroke.endInset
            return current.points.count > 1 ? result + [current] : result
        }
    }

    /// The gaps in order, and as one where no more than a speck is left
    /// between them. Two lines in one row are closer to each other than the
    /// gap beside a mark is long.
    private static func joined(_ gaps: [ClosedRange<CGFloat>]) -> [ClosedRange<CGFloat>] {
        var result: [ClosedRange<CGFloat>] = []
        for gap in gaps.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = result.last, gap.lowerBound - last.upperBound < DiagramMetrics.lineWidth {
                result[result.count - 1] = last.lowerBound...max(last.upperBound, gap.upperBound)
            } else {
                result.append(gap)
            }
        }
        return result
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
