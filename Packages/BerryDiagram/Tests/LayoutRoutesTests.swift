import BerryDriverKit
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

    /// A layout whose last pass is done is not one that ran out of time.
    @Test func nothingIsAskedAfterTheLastPass() throws {
        let layered = try #require(OrderedSample(DiagramSample.shop.model).parts.first).layered
        var questions = 0
        _ = Coordinates.tops(of: layered) {
            questions += 1
            return false
        }
        #expect(questions == Coordinates.passLimit - 1)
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
    @Test func aCancelledTaskStopsTheRouting() throws {
        let part = try #require(OrderedSample(DiagramSample.shop.model).parts.first)
        let tops = Coordinates.tops(of: part.layered) { false }
        #expect(throws: CancellationError.self) {
            try PartLayout(part.graph, part.layered, tops: tops) { throw CancellationError() }
        }
        var checks = 0
        _ = PartLayout(part.graph, part.layered, tops: tops) { checks += 1 }
        // Within the channels too, and not only between them.
        #expect(checks > part.layered.layers.count)
    }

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
