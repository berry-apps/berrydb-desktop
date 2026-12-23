import BerryDriverKit
import CoreGraphics
import Testing

@testable import BerryDiagram

@Suite("Coordinates")
struct CoordinatesTests {
    @Test(arguments: DiagramSample.all)
    func theOrderAndTheGapsAreKept(sample: DiagramSample) {
        for layered in OrderedSample(sample.model).parts.map(\.layered) {
            let tops = Coordinates.tops(of: layered) { false }
            for layer in layered.layers {
                for (above, below) in zip(layer, layer.dropFirst()) {
                    #expect(tops[below] - tops[above] >= layered.heights[above] + layered.gap(above, below))
                }
            }
        }
    }

    /// A line past other layers is easy to follow only while it is straight.
    @Test(arguments: [DiagramSample.chain, .hub(children: 40), .hub(parents: 20), .ring(200)])
    func longLinesAreStraight(sample: DiagramSample) {
        for layered in OrderedSample(sample.model).parts.map(\.layered) {
            let tops = Coordinates.tops(of: layered) { false }
            for segment in layered.channels.joined() where layered.isBend(segment.left) && layered.isBend(segment.right) {
                #expect(tops[segment.left] == tops[segment.right])
            }
        }
    }

    @Test func theFirstPassRunsEvenWithoutTimeLeft() throws {
        let layered = try #require(OrderedSample(DiagramSample.shop.model).parts.first).layered
        var passes = 0
        let tops = Coordinates.tops(of: layered) {
            passes += 1
            return true
        }
        #expect(passes == 1)
        #expect(tops != layered.stackedTops())
    }

    @Test func aCancelledTaskStopsThePasses() throws {
        let layered = try #require(OrderedSample(DiagramSample.shop.model).parts.first).layered
        #expect(throws: CancellationError.self) {
            try Coordinates.tops(of: layered) { throw CancellationError() }
        }
    }
}

@Suite("Lines in a channel")
struct ChannelRoutingTests {
    private typealias Line = ChannelRouting.Line

    @Test func levelLinesNeedNoTrack() {
        let routing = ChannelRouting([Line(lefts: [10], rights: [10]), Line(lefts: [40], rights: [40])]) { _, _, _, _ in false }
        #expect(routing.courses == [.level, .level])
        #expect(routing.trackCount == 0)
    }

    @Test func aLineLeavesWhereAnotherEnteredOnlyFurtherLeft() {
        let lines = [Line(lefts: [0], rights: [100]), Line(lefts: [100], rights: [200])]
        let routing = ChannelRouting(lines) { _, _, _, _ in false }
        #expect(routing.courses == [.one(track: 1), .one(track: 0)])
    }

    @Test func runsThatDoNotOverlapShareATrack() {
        let lines = [Line(lefts: [0], rights: [50]), Line(lefts: [100], rights: [150])]
        #expect(ChannelRouting(lines) { _, _, _, _ in false }.trackCount == 1)
    }

    /// Neither line can be left of the other. Moving an end by 4 points
    /// solves it without a further bend.
    @Test func swappedLinesAreMovedApart() {
        let swapped = [Line(lefts: [100], rights: [200]), Line(lefts: [200], rights: [100])]
        let routing = ChannelRouting(swapped) { line, onLeft, _, distance in line == 0 && onLeft && distance == 4 }
        #expect(routing.lines == [Line(lefts: [104], rights: [200]), Line(lefts: [200], rights: [100])])
        #expect(routing.courses == [.one(track: 1), .one(track: 0)])
    }

    @Test func aSwappedLineThatCannotMoveGetsTwoRuns() {
        let swapped = [Line(lefts: [100], rights: [200]), Line(lefts: [200], rights: [100])]
        let routing = ChannelRouting(swapped) { _, _, _, _ in false }
        #expect(routing.lines == swapped)
        #expect(routing.courses == [.two(left: 0, joint: 150, right: 2), .one(track: 1)])
    }

    /// A trunk carries several relationships, so the single line gives way.
    @Test func aTrunkIsNotTheOneToMove() {
        let lines = [Line(lefts: [100], rights: [200, 300]), Line(lefts: [200], rights: [100])]
        let routing = ChannelRouting(lines) { _, _, _, _ in false }
        #expect(routing.courses == [.one(track: 1), .two(left: 0, joint: 150, right: 2)])
    }
}

@Suite("Routes")
struct RoutesTests {
    /// The rows a route starts and ends at, and its other branches.
    private func check(_ route: DiagramRoute, _ edge: LayoutGraph.Edge, in part: PartLayout) {
        #expect(route.id == edge.id)
        let ends = [
            (edge.parent, edge.parentRows, edge.parentPort, route.points.first, route.parentBranches),
            (edge.child, edge.childRows, edge.childPort, route.points.last, route.childBranches),
        ]
        for (card, rows, port, point, branches) in ends {
            let frame = part.frames[card]
            let starts = [(port, point)] + zip(rows.filter { $0 != port }, branches.map(\.first))
            #expect(starts.count == rows.count)
            for (row, start) in starts {
                #expect(start.map { $0.x == frame.minX || $0.x == frame.maxX } == true)
                #expect(start.map { abs($0.y - frame.minY - CGFloat(row)) <= 8 } == true, "\(route)")
            }
            // Every branch ends on the main line.
            for branch in branches { #expect(branch.last?.y == point?.y) }
        }
    }

    private func check(_ sample: DiagramSample, _ content: CardContent = CardContent()) {
        for ordered in OrderedSample(sample.model, content: content).parts {
            let part = ordered.placed
            #expect(LayoutGeometry(frames: part.frames, routes: part.routes).faults == [], "\(sample.name)")
            #expect(part.routes.count == ordered.graph.edges.count + ordered.graph.selfReferences.count)
            for (route, edge) in zip(part.routes, ordered.graph.edges + ordered.graph.selfReferences) { check(route, edge, in: part) }
        }
    }

    /// No line passes through a card or runs along another, and each meets
    /// the cards at the rows of its columns.
    @Test(arguments: DiagramSample.all, [DiagramDetail.names, .keys, .all])
    func linesKeepClearOfCardsAndOfEachOther(sample: DiagramSample, detail: DiagramDetail) {
        check(sample, CardContent(detail: detail))
    }

    @Test func linesKeepClearInRandomDiagrams() {
        for seed in 0..<400 { check(.random(seed: UInt64(seed))) }
    }

    /// The check above has to be able to fail.
    @Test func faultsAreFound() {
        func route(_ trunk: Int, _ points: [(Int, Int)]) -> DiagramRoute {
            DiagramRoute(id: "", trunk: trunk, points: points.map { CGPoint(x: $0.0, y: $0.1) }, parentBranches: [], childBranches: [])
        }
        let card = CGRect(x: 100, y: 0, width: 100, height: 100)
        func faults(_ frames: [CGRect], _ routes: [DiagramRoute]) -> Int { LayoutGeometry(frames: frames, routes: routes).faults.count }
        #expect(faults([card, card.offsetBy(dx: 100, dy: 0)], [route(0, [(0, 50), (100, 50)])]) == 0)
        #expect(faults([card, card.offsetBy(dx: 99, dy: 0)], []) == 1)
        #expect(faults([card], [route(0, [(0, 50), (300, 50)])]) == 1)
        #expect(faults([card], [route(0, [(150, -50), (150, 150)])]) == 1)
        #expect(faults([], [route(0, [(0, 0), (50, 50)])]) == 1)
        #expect(faults([], [route(0, [(0, 0), (50, 0)]), route(1, [(40, 0), (90, 0)])]) == 1)
        #expect(faults([], [route(0, [(0, 0), (0, 50)]), route(1, [(2, 40), (2, 90)])]) == 1)
        #expect(faults([], [route(0, [(0, 0), (50, 0)]), route(0, [(40, 0), (90, 0)])]) == 0)
        #expect(faults([], [route(0, [(0, 0), (50, 0)]), route(1, [(25, -20), (25, 90)])]) == 0)
    }
}
