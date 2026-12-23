import BerryDriverKit
import Testing

@testable import BerryDiagram

@Suite("Layers without time")
struct RankingLimitTests {
    /// However early the time runs out, parents are left of their children.
    @Test func theLayersAreRightWheneverItStops() {
        let graph = LayoutGraph(DiagramSample.generated(tables: 60, keys: 59, seed: 3).model, measuring: FixedWidthText())
        let isReversed = CycleBreaking.reversals(nodeCount: graph.cards.count, arcs: graph.edges.map {
            .init(from: $0.parent, to: $0.child, isRequired: $0.parentEnd == .exactlyOne)
        })
        for limit in 0..<20 {
            var questions = 0
            let ranks = Ranking.ranks(of: graph) {
                questions += 1
                return questions > limit
            }
            for (edge, isReversed) in zip(graph.edges, isReversed) {
                #expect((ranks[edge.parent] < ranks[edge.child]) != isReversed)
            }
        }
    }

    @Test func aCancelledTaskStopsTheLayers() {
        let graph = LayoutGraph(DiagramSample.hub(children: 40).model, measuring: FixedWidthText())
        #expect(throws: CancellationError.self) { try Ranking.ranks(of: graph) { throw CancellationError() } }
    }
}

@Suite("Breaking loops")
struct CycleBreakingTests {
    private typealias Arc = CycleBreaking.Arc

    /// Whether taking away nodes without an arc in, one after another, takes
    /// away all of them.
    private func isAcyclic(_ nodeCount: Int, _ arcs: [(from: Int, to: Int)]) -> Bool {
        var incoming = [Int](repeating: 0, count: nodeCount)
        for arc in arcs { incoming[arc.to] += 1 }
        var ready = (0..<nodeCount).filter { incoming[$0] == 0 }
        var removed = 0
        while let node = ready.popLast() {
            removed += 1
            for arc in arcs where arc.from == node {
                incoming[arc.to] -= 1
                if incoming[arc.to] == 0 { ready.append(arc.to) }
            }
        }
        return removed == nodeCount
    }

    @Test func aGraphWithoutLoopsKeepsEveryArc() {
        let arcs = [Arc(from: 2, to: 1, isRequired: false), Arc(from: 2, to: 0, isRequired: true), Arc(from: 1, to: 0, isRequired: false)]
        #expect(CycleBreaking.reversals(nodeCount: 3, arcs: arcs) == [false, false, false])
    }

    @Test func theOptionalKeyOfALoopIsTheOneReversed() {
        for optional in 0..<3 {
            let arcs = (0..<3).map { Arc(from: $0, to: ($0 + 1) % 3, isRequired: $0 != optional) }
            #expect(CycleBreaking.reversals(nodeCount: 3, arcs: arcs) == (0..<3).map { $0 == optional })
        }
    }

    /// `customers` and `addresses` refer to each other, one key that every
    /// row has against two optional ones.
    @Test func severalOptionalKeysAreReversedBeforeOneThatIsRequired() {
        let arcs = [Arc(from: 1, to: 0, isRequired: true), Arc(from: 0, to: 1, isRequired: false), Arc(from: 0, to: 1, isRequired: false)]
        #expect(CycleBreaking.reversals(nodeCount: 2, arcs: arcs) == [false, true, true])
    }

    @Test func aRequiredKeyIsReversedOnlyWhenTheOptionalOnesDoNotSuffice() {
        var random = SeededRandom(seed: 4)
        var counted = 0
        for _ in 0..<1000 {
            let nodeCount = 2 + random.number(below: 8)
            let arcs = (0..<3 * nodeCount).compactMap { _ -> Arc? in
                let (from, to) = (random.number(below: nodeCount), random.number(below: nodeCount))
                return from == to ? nil : Arc(from: from, to: to, isRequired: random.number(below: 3) == 0)
            }
            let required = arcs.filter { $0.isRequired }.map { (from: $0.from, to: $0.to) }
            guard isAcyclic(nodeCount, required), !isAcyclic(nodeCount, arcs.map { (from: $0.from, to: $0.to) }) else { continue }
            counted += 1
            let reversals = CycleBreaking.reversals(nodeCount: nodeCount, arcs: arcs)
            #expect(!zip(arcs, reversals).contains { $0.isRequired && $1 })
        }
        #expect(counted > 100)
    }

    @Test func aLongLoopNeedsOneReversal() {
        let arcs = (0..<5000).map { Arc(from: $0, to: ($0 + 1) % 5000, isRequired: true) }
        #expect(CycleBreaking.reversals(nodeCount: 5000, arcs: arcs).count { $0 } == 1)
    }

    @Test func randomGraphsHaveNoLoopLeft() {
        var random = SeededRandom(seed: 3)
        for _ in 0..<300 {
            let nodeCount = Int.random(in: 2...12, using: &random)
            let arcs = (0..<Int.random(in: 1...30, using: &random)).compactMap { _ -> Arc? in
                let from = Int.random(in: 0..<nodeCount, using: &random), to = Int.random(in: 0..<nodeCount, using: &random)
                return from == to ? nil : Arc(from: from, to: to, isRequired: Bool.random(using: &random))
            }
            let reversals = CycleBreaking.reversals(nodeCount: nodeCount, arcs: arcs)
            let kept = zip(arcs, reversals).map { $1 ? (from: $0.to, to: $0.from) : (from: $0.from, to: $0.to) }
            #expect(isAcyclic(nodeCount, kept))
        }
    }
}

@Suite("Layers")
struct RankingTests {
    /// Every layer has a card, and every key but the reversed ones of a loop
    /// runs from a layer to one further right.
    @Test(arguments: DiagramSample.all)
    func parentsAreLeftOfTheirChildren(sample: DiagramSample) {
        for part in OrderedSample(sample.model).parts {
            let (graph, layered) = (part.graph, part.layered)
            let ranks = Ranking.ranks(of: graph)
            #expect(Set(ranks) == Set(0..<layered.layers.count))
            let arcs = graph.edges.map {
                CycleBreaking.Arc(from: $0.parent, to: $0.child, isRequired: $0.parentEnd == .exactlyOne)
            }
            let reversals = CycleBreaking.reversals(nodeCount: graph.cards.count, arcs: arcs)
            for (edge, isReversed) in zip(graph.edges, reversals) {
                #expect(isReversed ? ranks[edge.child] < ranks[edge.parent] : ranks[edge.parent] < ranks[edge.child])
            }
        }
    }

    /// `customers` and `addresses` refer to each other, one way optionally.
    @Test func anOptionalKeyRunsBackwardsInALoop() throws {
        let graph = LayoutGraph(DiagramSample.shop.model, measuring: FixedWidthText())
        let ranks = Ranking.ranks(of: graph)
        func rank(_ name: String) throws -> Int {
            ranks[try #require(graph.ids.firstIndex(of: DiagramNodeID(TableRef(name: name))))]
        }
        #expect(try rank("customers") < rank("addresses"))
    }

    @Test(arguments: [(DiagramSample.hub(children: 20), 4), (.hub(children: 40), 5), (.hub(parents: 20), 4)])
    func theLeavesOfAHubFillSeveralLayers(sample: DiagramSample, layerCount: Int) throws {
        let part = try #require(OrderedSample(sample.model).parts.first)
        let (graph, layered, crossings) = (part.graph, part.layered, part.crossings)
        let limit = Ranking.heightLimit(of: graph)
        let cards = layered.layers.map { layer in layer.filter { !layered.isBend($0) } }
        #expect(cards.count == layerCount)
        #expect(cards.allSatisfy { Ranking.height(of: $0, cards: graph.cards) <= limit || $0.count == 1 })
        #expect(crossings == 0)
    }

    /// The bend points of the lines to the further layers are shared.
    @Test func aTrunkPassesALayerOnce() throws {
        let layered = try #require(OrderedSample(DiagramSample.hub(children: 20).model).parts.first).layered
        #expect(layered.trunks.count == 1)
        #expect(layered.layers.map { layer in layer.count { layered.isBend($0) } } == [0, 1, 1, 0])
    }

    /// The line to the second layer of children passes between those of the
    /// first, about level with the hub, and not around all of them.
    @Test func aTrunkPassesThroughTheMiddleOfALayer() throws {
        let layered = try #require(OrderedSample(DiagramSample.hub(children: 20).model).parts.first).layered
        let place = try #require(layered.layers[1].firstIndex { layered.isBend($0) })
        #expect((2...5).contains(place))
    }

    /// The two ends of a line have to be told apart by their marks, so an
    /// optional key does not share the line of one that every row has.
    @Test func keysWithDifferentParentEndsHaveTheirOwnTrunks() throws {
        let layered = try #require(OrderedSample(DiagramSample.twoKeysToOneTable.model).parts.first).layered
        #expect(layered.trunks.map(\.parentEnd) == [.exactlyOne, .zeroOrOne])
    }
}

@Suite("Input of the layout")
struct LayoutGraphTests {
    /// Nothing keeps a model put together by hand from listing an id twice.
    @Test func whatIsListedTwiceCountsOnce() {
        let model = DiagramSample.compositeKey.model
        let twice = DiagramModel(tables: model.tables + model.tables, relationships: model.relationships + model.relationships)
        #expect(LayoutGraph(twice, measuring: FixedWidthText()) == LayoutGraph(model, measuring: FixedWidthText()))
    }
}

@Suite("Crossings")
struct CrossingReductionTests {
    /// Counts by comparing every pair of segments, for the fast count to
    /// agree with.
    private func crossingsPairByPair(_ segments: [LayeredGraph.Segment], tops: [Int]) -> Int {
        var count = 0
        for (index, first) in segments.enumerated() {
            for second in segments[(index + 1)...] {
                let left = tops[first.left] + first.leftPort - tops[second.left] - second.leftPort
                let right = tops[first.right] + first.rightPort - tops[second.right] - second.rightPort
                if left.signum() * right.signum() < 0 { count += 1 }
            }
        }
        return count
    }

    @Test func theFastCountAgreesWithComparingEveryPair() {
        var random = SeededRandom(seed: 5)
        var total = 0
        for _ in 0..<1000 {
            let lefts = Int.random(in: 1...6, using: &random), rights = Int.random(in: 1...6, using: &random)
            let tops = (0..<lefts).map { $0 * 100 } + (0..<rights).map { $0 * 100 }
            let segments = (0..<Int.random(in: 0...16, using: &random)).map { index in
                LayeredGraph.Segment(
                    left: Int.random(in: 0..<lefts, using: &random), leftPort: 11 + 22 * Int.random(in: 0...2, using: &random),
                    right: lefts + Int.random(in: 0..<rights, using: &random),
                    rightPort: 11 + 22 * Int.random(in: 0...2, using: &random), trunk: index
                )
            }
            let expected = crossingsPairByPair(segments, tops: tops)
            #expect(CrossingReduction.crossings(in: segments, tops: tops) == expected)
            total += expected
        }
        #expect(total > 1000)
    }

    /// Whatever the order of the cards, two pairs of lines cross here, and a
    /// count by cards would see only one.
    @Test func linesIntoOneCardCrossByTheOrderOfItsRows() throws {
        let part = try #require(OrderedSample(DiagramSample.crossedPorts.model).parts.first)
        let (layered, crossings) = (part.layered, part.crossings)
        #expect(layered.trunks.count == 2)
        #expect(crossings == 2)
    }

    /// The most crossings each sample may have. Lower a number when the
    /// layout gets better, and never raise one.
    private static let limits = [
        "crossed ports": 2, "swapped rows": 3, "ring of 3": 1, "ring of 200": 1, "sample database": 1, "shop of 30 tables": 21,
        "generated 60 tables": 64, "generated 200 tables": 1264,
    ]

    @Test(arguments: DiagramSample.all)
    func samplesKeepTheirCrossingsLow(sample: DiagramSample) {
        let ordered = OrderedSample(sample.model)
        let counted = ordered.parts.reduce(0) { $0 + CrossingReduction.crossings(in: $1.layered) }
        #expect(counted == ordered.crossings)
        #expect(ordered.crossings <= Self.limits[sample.name] ?? 0, "\(sample.name): \(ordered.crossings)")
    }

    /// The order of a server's answer is no part of the schema.
    @Test(arguments: DiagramSample.all)
    func theOrderOfTheInputHasNoEffect(sample: DiagramSample) {
        let expected = OrderedSample(sample.model)
        var random = SeededRandom(seed: 9)
        for _ in 0..<3 {
            let shuffled = OrderedSample(DiagramModel(
                tables: sample.model.tables.shuffled(using: &random),
                relationships: sample.model.relationships.shuffled(using: &random)
            ))
            #expect(shuffled.parts.map(\.graph) == expected.parts.map(\.graph))
            #expect(shuffled.parts.map(\.layered) == expected.parts.map(\.layered))
        }
    }

    /// However early the time runs out, the first sweep is complete, and a
    /// later one that was cut short does not make the result worse.
    @Test func theFirstSweepRunsEvenWithoutTimeLeft() {
        let graph = LayoutGraph(DiagramSample.shop.model, measuring: FixedWidthText())
        let start = LayeredGraph(graph, ranks: Ranking.ranks(of: graph))
        let first = CrossingReduction.reduce(start) { true }
        #expect(first.crossings < CrossingReduction.crossings(in: start))
        for limit in 0..<100 {
            var questions = 0
            let stopped = CrossingReduction.reduce(start) {
                questions += 1
                return questions > limit
            }
            #expect(stopped.crossings <= first.crossings)
            #expect(stopped.graph.layers.map { $0.sorted() } == start.layers.map { $0.sorted() })
        }
    }

    @Test func aCancelledTaskStopsTheSweeps() {
        let graph = LayoutGraph(DiagramSample.shop.model, measuring: FixedWidthText())
        let start = LayeredGraph(graph, ranks: Ranking.ranks(of: graph))
        #expect(throws: CancellationError.self) {
            try CrossingReduction.reduce(start) { throw CancellationError() }
        }
        // In the middle of a sweep too.
        var questions = 0
        #expect(throws: CancellationError.self) {
            try CrossingReduction.reduce(start) {
                questions += 1
                if questions == start.layers.count + 1 { throw CancellationError() }
                return false
            }
        }
        #expect(questions == start.layers.count + 1)
    }
}
