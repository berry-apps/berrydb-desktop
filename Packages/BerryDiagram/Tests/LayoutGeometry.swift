import CoreGraphics

@testable import BerryDiagram

/// What is wrong with a finished layout, found from its rectangles and lines
/// alone.
struct LayoutGeometry {
    let frames: [CGRect]
    let routes: [DiagramRoute]
    /// Whether lines may run together into a side of a card that more than
    /// five share. They do not fit next to each other there.
    let isCrowded: Bool

    init(frames: [CGRect], routes: [DiagramRoute], isCrowded: Bool = false) {
        self.frames = frames
        self.routes = routes
        self.isCrowded = isCrowded
    }

    init(_ result: DiagramLayoutResult, isCrowded: Bool = false) {
        self.init(frames: result.cards.map(\.frame), routes: result.routes, isCrowded: isCrowded)
    }

    struct Stroke: Hashable {
        let trunk: Int
        let from: CGPoint
        let to: CGPoint
        var isLevel: Bool { from.y == to.y }

        /// In the order of the coordinates, so that a stroke that two routes
        /// of a trunk share is counted once.
        init(trunk: Int, _ one: CGPoint, _ other: CGPoint) {
            self.trunk = trunk
            (from, to) = (one.x, one.y) < (other.x, other.y) ? (one, other) : (other, one)
        }
    }

    var strokes: [Stroke] {
        Array(Set(routes.flatMap { route in
            ([route.points] + route.parentBranches + route.childBranches).flatMap { line in
                zip(line, line.dropFirst()).map { Stroke(trunk: route.trunk, $0, $1) }
            }
        }))
    }

    /// Every fault in words, to read in a test's failure.
    var faults: [String] { overlappingCards + slantedStrokes + strokesThroughCards + overlappingStrokes }

    private var overlappingCards: [String] {
        frames.indices.flatMap { index in
            frames[(index + 1)...].filter { $0.intersects(frames[index]) }.map { "cards \(frames[index]) and \($0)" }
        }
    }

    private var slantedStrokes: [String] {
        strokes.filter { $0.from.x != $0.to.x && $0.from.y != $0.to.y }.map { "slanted \($0)" }
    }

    /// A line may touch the edge of a card, where it starts, and no more.
    private var strokesThroughCards: [String] {
        strokes.flatMap { stroke in
            frames.filter { frame in
                stroke.from.x < frame.maxX && stroke.to.x > frame.minX
                    && min(stroke.from.y, stroke.to.y) < frame.maxY && max(stroke.from.y, stroke.to.y) > frame.minY
            }.map { "\(stroke) passes through \($0)" }
        }
    }

    /// Lines of two trunks closer than 3 points for any distance.
    private var overlappingStrokes: [String] {
        let all = strokes
        func faults(_ strokes: [Stroke], at: (CGPoint) -> CGFloat, along: (CGPoint) -> CGFloat) -> [String] {
            let sorted = strokes.sorted { at($0.from) < at($1.from) }
            var found: [String] = []
            for (index, stroke) in sorted.enumerated() {
                for other in sorted[(index + 1)...] {
                    if at(other.from) - at(stroke.from) >= 3 { break }
                    if other.trunk != stroke.trunk, along(stroke.from) < along(other.to), along(other.from) < along(stroke.to),
                       !meetInCrowd(stroke, other), !startAtOneColumn(stroke, other) {
                        found.append("\(stroke) on \(other)")
                    }
                }
            }
            return found
        }
        return faults(all.filter(\.isLevel), at: \.y, along: \.x) + faults(all.filter { !$0.isLevel }, at: \.x, along: \.y)
    }

    private func meetInCrowd(_ one: Stroke, _ other: Stroke) -> Bool {
        guard isCrowded, one.isLevel,
              let end = [one.from, one.to].first(where: { $0 == other.from || $0 == other.to }) else { return false }
        let trunks = routes.filter { route in
            [route.points.first, route.points.last].contains { point in
                point.map { $0.x == end.x && abs($0.y - end.y) <= 16 } ?? false
            }
        }.map(\.trunk)
        return Set(trunks).count > 5
    }

    /// Whether both are the short pieces at a column that several keys have
    /// besides the one that tells them apart. They are one line on purpose.
    private func startAtOneColumn(_ one: Stroke, _ other: Stroke) -> Bool {
        !columnStarts(of: one).isDisjoint(with: columnStarts(of: other))
    }

    /// Where the branches of the stroke's trunk that begin with it start.
    private func columnStarts(of stroke: Stroke) -> Set<CGPoint> {
        var starts: Set<CGPoint> = []
        for route in routes where route.trunk == stroke.trunk {
            for branch in route.parentBranches + route.childBranches where branch.count > 1 {
                if Stroke(trunk: stroke.trunk, branch[0], branch[1]) == stroke { starts.insert(branch[0]) }
            }
        }
        return starts
    }

    // MARK: Looks

    /// The places where lines of two trunks cross.
    var crossings: Int {
        let all = strokes
        let uprights = all.filter { !$0.isLevel }
        var count = 0
        for level in all where level.isLevel {
            count += uprights.count {
                $0.trunk != level.trunk && $0.from.x > level.from.x && $0.from.x < level.to.x
                    && $0.from.y < level.from.y && $0.to.y > level.from.y
            }
        }
        return count
    }

    /// The turns of all routes.
    var bends: Int { routes.reduce(0) { $0 + $1.points.count - 2 } }
    var levelRoutes: Int { routes.count { $0.points.count == 2 } }

    var bounds: CGRect {
        strokes.reduce(frames.reduce(.null) { $0.union($1) }) {
            $0.union(CGRect(x: $1.from.x, y: min($1.from.y, $1.to.y), width: $1.to.x - $1.from.x, height: abs($1.to.y - $1.from.y)))
        }
    }
}
