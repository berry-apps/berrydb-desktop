import BerryDriverKit
import CoreGraphics
import Synchronization
import Testing

@testable import BerryDiagram

extension DiagramSample {
    func arranged(_ content: CardContent = CardContent(), keeping order: DiagramOrder? = nil) throws -> DiagramLayoutResult {
        try DiagramLayout.arrange(model, options: .init(content: content, order: order), measuring: FixedWidthText())
    }
}

@Suite("Layout")
struct DiagramLayoutTests {
    /// Every line starts and ends at the rows of its columns, or at the
    /// header of a card that does not list them.
    private func checkEnds(_ result: DiagramLayoutResult, of model: DiagramModel) throws {
        let tables = Dictionary(uniqueKeysWithValues: model.tables.map { ($0.id, $0) })
        let cards = Dictionary(uniqueKeysWithValues: result.cards.map { ($0.id, $0) })
        #expect(result.cards.count == model.tables.count)
        let drawn = model.relationships.filter { tables[$0.parent] != nil }
        #expect(result.routes.map(\.id) == drawn.map(\.id).sorted())
        let relationships = Dictionary(uniqueKeysWithValues: drawn.map { ($0.id, $0) })
        for route in result.routes {
            let relationship = try #require(relationships[route.id])
            let pairs = relationship.constraint.pairs
            let ends = [
                (relationship.parent, pairs.compactMap(\.referencedColumn), route.points.first, route.parentBranches),
                (relationship.child, pairs.map(\.column), route.points.last, route.childBranches),
            ]
            for (id, columns, end, branches) in ends {
                let (table, card, main) = (try #require(tables[id]), try #require(cards[id]), try #require(end))
                var rows = Set(columns).compactMap { name in
                    card.columns.firstIndex { table.columns[$0].name == name }.map { card.headerHeight + 22 * CGFloat($0) + 11 }
                }
                if rows.isEmpty { rows = [card.headerHeight / 2] }
                let starts = [main] + branches.compactMap(\.first)
                #expect(starts.allSatisfy { $0.x == card.frame.minX || $0.x == card.frame.maxX })
                #expect(starts.count == rows.count)
                for (row, start) in zip(rows.sorted(), starts.sorted { $0.y < $1.y }) {
                    #expect(abs(start.y - card.frame.minY - row) <= 8, "\(route)")
                }
                // Every branch ends on the main line.
                #expect(branches.allSatisfy { $0.last?.y == main.y })
            }
        }
    }

    /// - Parameter isCrowded: whether the cards list no columns, so that more
    ///   lines than fit side by side can meet at one header.
    private func check(_ result: DiagramLayoutResult, of sample: DiagramSample, isCrowded: Bool = false) throws {
        let geometry = LayoutGeometry(result, isCrowded: isCrowded)
        #expect(geometry.faults == [], "\(sample.name)")
        #expect(geometry.bounds.union(result.unrelatedFrame ?? .null) == CGRect(origin: .zero, size: result.size))
        try checkEnds(result, of: sample.model)
    }

    /// No line passes through a card or runs along another.
    @Test(arguments: DiagramSample.all, [DiagramDetail.names, .keys, .all])
    func linesKeepClearOfCardsAndOfEachOther(sample: DiagramSample, detail: DiagramDetail) throws {
        try check(sample.arranged(CardContent(detail: detail)), of: sample, isCrowded: detail == .names)
    }

    @Test func linesKeepClearInRandomDiagrams() throws {
        for seed in 0..<400 {
            let sample = DiagramSample.random(seed: UInt64(seed))
            try check(sample.arranged(), of: sample)
        }
    }

    /// Two runs give the same result, and so does another order of the
    /// server's answer.
    @Test(arguments: DiagramSample.all)
    func theSameModelGivesTheSameLayout(sample: DiagramSample) throws {
        let expected = try sample.arranged()
        let reversed = DiagramModel(
            tables: sample.model.tables.reversed(), relationships: sample.model.relationships.reversed()
        )
        #expect(try sample.arranged() == expected)
        #expect(try DiagramLayout.arrange(reversed, measuring: FixedWidthText()) == expected)
    }

    // MARK: Looks

    /// The most crossings and bends each sample may have, the least share of
    /// level lines, and the least scale at which it fits a view of 1000 by
    /// 700 points, both in percent. Lower the first two and raise the others
    /// when the layout gets better, and never the other way round.
    private static let looks: [String: (crossings: Int, bends: Int, level: Int, fit: Int)] = [
        "chain": (0, 0, 100, 104),
        "crossed ports": (2, 6, 25, 257),
        "generated 200 tables": (1237, 1464, 4, 16),
        "generated 60 tables": (63, 210, 5, 39),
        "hub with 20 children": (0, 38, 5, 81),
        "hub with 20 parents": (0, 38, 5, 60),
        "hub with 40 children": (0, 78, 2, 53),
        "key of two columns": (0, 0, 100, 252),
        "ring of 200": (1, 2, 99, 2),
        "ring of 3": (1, 2, 66, 173),
        "sample database": (1, 28, 25, 82),
        "self-reference": (0, 4, 33, 225),
        "shared key column": (4, 12, 0, 143),
        "shop of 30 tables": (16, 66, 21, 62),
        "swapped rows": (3, 4, 33, 252),
        "three parts": (0, 0, 100, 173),
        "two keys to one table": (0, 2, 50, 253),
        "wide table": (0, 118, 1, 33),
    ]

    @Test(arguments: DiagramSample.all)
    func samplesKeepTheirLooks(sample: DiagramSample) throws {
        let result = try sample.arranged()
        let geometry = LayoutGeometry(result)
        let fit = Int(100 * min(1000 / result.size.width, 700 / result.size.height))
        let level = 100 * geometry.levelRoutes / max(geometry.routes.count, 1)
        let looks = try #require(Self.looks[sample.name], "\(sample.name): (\(geometry.crossings), \(geometry.bends), \(level), \(fit))")
        #expect(geometry.crossings <= looks.crossings)
        #expect(geometry.bends <= looks.bends)
        #expect(level >= looks.level)
        #expect(fit >= looks.fit)
    }

    /// `orders`, `users` or `customers` with twenty tables around it is what
    /// people open first. At 65 percent, 12 point text is still readable.
    @Test func aTableWithTwentyChildrenFitsAWindow() throws {
        let sample = DiagramSample.hub(children: 20)
        let result = try sample.arranged(CardContent(root: DiagramNodeID(TableRef(name: "hub"))))
        #expect(min(1000 / result.size.width, 700 / result.size.height) >= 0.65)
    }

    /// The parts of a diagram fill a window rather than a strip.
    @Test func partsAreNextToEachOther() throws {
        let tables = (0..<12).flatMap { index in
            [SampleTable("p\(index)", ["id*"]), SampleTable("c\(index)", ["id*", "p_id"], keys: [
                .init(columns: ["p_id"], parent: "p\(index)", parentColumns: ["id"]),
            ])]
        }
        let result = try DiagramSample("twelve parts", tables).arranged()
        #expect((1.0...2.4).contains(result.size.width / result.size.height))
        #expect(result.unrelatedFrame == nil)
    }

    @Test func tablesWithoutARelationshipAreInAGridBelow() throws {
        let lone = (0..<7).map { SampleTable("lone_\($0)", ["id*"]) }
        let sample = DiagramSample("lone tables", lone + [
            SampleTable("a", ["id*"]), SampleTable("b", ["id*", "a_id"], keys: [.init(columns: ["a_id"], parent: "a", parentColumns: ["id"])]),
            SampleTable("self", ["id*", "self_id"], keys: [.init(columns: ["self_id"], parent: "self", parentColumns: ["id"])]),
        ])
        let result = try sample.arranged()
        let grid = try #require(result.unrelatedFrame)
        func frame(_ name: String) throws -> CGRect {
            try #require(result.cards.first { $0.id == DiagramNodeID(TableRef(name: name)) }).frame
        }
        for table in lone {
            #expect(grid.contains(try frame(table.detail.ref.name)))
            #expect(try frame(table.detail.ref.name).minY >= grid.minY + DiagramLayoutResult.gridTitleHeight)
        }
        for name in ["a", "b", "self"] { #expect(try frame(name).maxY < grid.minY) }
        // By name, row by row.
        let frames = try lone.map { try frame($0.detail.ref.name) }
        for (one, next) in zip(frames, frames.dropFirst()) { #expect((one.minY, one.minX) < (next.minY, next.minX)) }
        #expect(try DiagramSample("only lone tables", lone).arranged().unrelatedFrame != nil)
    }

    @Test func anEmptyDiagramHasNoSize() throws {
        let result = try DiagramSample("empty", []).arranged()
        #expect(result.size == .zero)
        #expect(result.cards.isEmpty)
    }

    // MARK: The same order again

    @Test(arguments: DiagramSample.all)
    func aLayoutKeepsItsOwnOrder(sample: DiagramSample) throws {
        let first = try sample.arranged()
        let again = try sample.arranged(keeping: first.order)
        #expect(again == first)
    }

    /// With more or fewer columns listed, every table is still in its layer
    /// and between the same two others.
    @Test(arguments: DiagramSample.all, [DiagramDetail.names, .all])
    func anotherDetailKeepsTheOrder(sample: DiagramSample, detail: DiagramDetail) throws {
        let first = try sample.arranged()
        let other = try sample.arranged(CardContent(detail: detail), keeping: first.order)
        try check(other, of: sample, isCrowded: detail == .names)
        for ordered in LayoutGraph(sample.model, measuring: FixedWidthText()).components() where !ordered.edges.isEmpty {
            func layers(_ result: DiagramLayoutResult) -> [[DiagramNodeID]] {
                let cards = result.cards.filter { ordered.ids.contains($0.id) }
                return Dictionary(grouping: cards, by: \.frame.minX).sorted { $0.key < $1.key }
                    .map { $0.value.sorted { $0.frame.minY < $1.frame.minY }.map(\.id) }
            }
            #expect(layers(other) == layers(first))
        }
        // And back to where everything was.
        #expect(try sample.arranged(keeping: other.order) == first)
    }

    /// The reader opens a card: what is under it in its layer makes room, and
    /// every other table stays at its height.
    @Test func aCardThatIsOpenedMovesOnlyWhatIsBelowIt() throws {
        // In one part, since a part that grows can change places with others.
        let samples = (DiagramSample.all.filter { $0.details.count <= 30 } + (0..<100).map { DiagramSample.random(seed: $0) }).filter {
            LayoutGraph($0.model, measuring: FixedWidthText()).components().count { !$0.edges.isEmpty || !$0.selfReferences.isEmpty } == 1
        }
        var opened = 0
        for sample in samples {
            let first = try sample.arranged()
            for card in first.cards.filter({ $0.hiddenColumnCount > 0 }).prefix(6) {
                let open = try sample.arranged(CardContent(expanded: [card.id]), keeping: first.order)
                try check(open, of: sample)
                let places = Dictionary(uniqueKeysWithValues: open.cards.map { ($0.id, $0.frame) })
                let isAlone = first.unrelatedFrame?.contains(card.frame) == true
                let grid = first.unrelatedFrame ?? .null
                for other in first.cards where !isAlone && !grid.contains(other.frame) {
                    let isBelow = other.frame.minX == card.frame.minX && other.frame.minY > card.frame.minY
                    let moved = try #require(places[other.id]).minY - other.frame.minY
                    #expect(isBelow ? moved >= 0 : moved == 0, "\(sample.name) \(card.id) \(other.id)")
                }
                #expect(open.cards.first { $0.id == card.id }?.isExpanded == true)
                #expect(try sample.arranged(keeping: open.order) == first)
                opened += 1
            }
        }
        #expect(opened > 50)
    }

    /// The tables without a relationship are below everything else.
    @Test func aCardThatIsOpenedPushesTheLoneTablesDown() throws {
        let columns = ["id*", "a_id"] + (0..<198).map { "c\($0)" }
        let key = SampleTable.Key(columns: ["a_id"], parent: "a", parentColumns: ["id"])
        let sample = DiagramSample("long", [SampleTable("a", ["id*"]), SampleTable("long", columns, keys: [key]), SampleTable("lone", ["id*"])])
        let first = try sample.arranged()
        let long = try #require(first.cards.first { $0.hiddenColumnCount == 198 })
        let open = try sample.arranged(CardContent(expanded: [long.id]), keeping: first.order)
        let frame = try #require(open.cards.first { $0.id == long.id }).frame
        #expect(frame.height > 200 * 22)
        #expect(try #require(open.unrelatedFrame).minY > frame.maxY)
        try check(open, of: sample)
    }

    /// A key can be dropped and made again under its name for another table,
    /// here together with the table that was alone in its layer. Only the
    /// line is left there, and the earlier diagram has no height for it.
    @Test func aKeyThatNowPassesALayerGetsRoomThere() throws {
        func sample(_ tables: [String], parent: String) -> DiagramSample {
            func key(_ child: String, to parent: String) -> ForeignKeyConstraint {
                ForeignKeyConstraint(
                    source: TableRef(name: child), target: TableRef(name: parent), name: child + "_key", ordinal: 0,
                    pairs: [.init(column: "p_id", referencedColumn: "id")], isEnforced: true, isValidated: true
                )
            }
            return DiagramSample(
                "remade", details: tables.map { SampleTable($0, ["id*", "p_id"]).detail },
                constraints: [key("b", to: "a"), key("c", to: "b"), key("d", to: parent)].filter { tables.contains($0.source.name) }
            )
        }
        let order = try sample(["a", "b", "c", "d"], parent: "c").arranged().order
        let remade = sample(["a", "b", "d"], parent: "a")
        let result = try remade.arranged(keeping: order)
        try check(result, of: remade)
        #expect(result.size.height < 1_000)
    }

    /// Without columns, lines that left a card from different rows leave it
    /// as one. Their order comes back with the columns.
    @Test func theOrderOfTheLinesSurvivesADetailWithoutColumns() throws {
        for seed in 0..<200 {
            let sample = DiagramSample.random(seed: UInt64(seed))
            let first = try sample.arranged()
            let names = try sample.arranged(CardContent(detail: .names), keeping: first.order)
            #expect(try sample.arranged(keeping: names.order) == first, "\(sample.name)")
        }
    }

    @Test func aModelThatTheOrderDoesNotCoverGetsANewOne() throws {
        let order = try DiagramSample.chain.arranged().order
        #expect(try DiagramSample.shop.arranged(keeping: order) == DiagramSample.shop.arranged())
    }

    /// The database gets a table, or loses it again, and every other one is
    /// still where the reader knows it.
    @Test func aTableMoreOrLessLeavesTheOthersInTheirOrder() throws {
        func hub(_ children: Range<Int>, more: [SampleTable] = []) -> DiagramSample {
            DiagramSample("hub", [SampleTable("hub", ["id*", "owner_id"], keys: more.isEmpty ? [] : [
                .init(columns: ["owner_id"], parent: "owner", parentColumns: ["id"]),
            ])] + more + children.map {
                SampleTable("t\(10 + $0)", ["id*", "hub_id"], keys: [.init(columns: ["hub_id"], parent: "hub", parentColumns: ["id"])])
            })
        }
        func layers(_ result: DiagramLayoutResult, without names: Set<String> = []) -> [[DiagramNodeID]] {
            let cards = result.cards.filter { card in !names.contains { card.id.rawValue.hasSuffix($0) } }
            return Dictionary(grouping: cards, by: \.frame.minX).sorted { $0.key < $1.key }
                .map { $0.value.sorted { $0.frame.minY < $1.frame.minY }.map(\.id) }
        }
        let before = try hub(1..<21).arranged()
        let owner = SampleTable("owner", ["id*"])
        // A child in the middle of the alphabet, and a parent at the left of
        // what was the first layer.
        let grown = hub(0..<21, more: [owner])
        let after = try grown.arranged(keeping: before.order)
        try check(after, of: grown)
        #expect(after.cards.count == before.cards.count + 2)
        #expect(layers(after, without: ["t10", "owner"]) == layers(before))
        #expect(try grown.arranged(keeping: after.order) == after)

        let shrunk = try hub(1..<21).arranged(keeping: after.order)
        #expect(layers(shrunk) == layers(before))
    }

    /// The heights of the cards that `before` has too, measured from the
    /// first of them, for each part of it. A card that lists more columns now
    /// may push others down, so its part has none.
    private func heights(_ result: DiagramLayoutResult, of parts: [LayoutGraph], unlessGrownFrom before: DiagramLayoutResult) -> [[CGFloat]?] {
        let frames = Dictionary(uniqueKeysWithValues: result.cards.map { ($0.id, $0.frame) })
        let old = Dictionary(uniqueKeysWithValues: before.cards.map { ($0.id, $0.frame) })
        return parts.map { part in
            guard part.ids.allSatisfy({ frames[$0]?.height == old[$0]?.height }) else { return nil }
            return part.ids.map { frames[$0]!.minY - frames[part.ids[0]]!.minY }
        }
    }

    private func related(_ model: DiagramModel) -> [LayoutGraph] {
        LayoutGraph(model, measuring: FixedWidthText()).components().filter { !$0.edges.isEmpty }
    }

    /// With one table more, every line keeps clear, and the tables of each
    /// part stay where they were to each other.
    @Test func linesKeepClearWhenARandomDiagramGrows() throws {
        var compared = 0
        for seed in 0..<400 {
            let sample = DiagramSample.random(seed: UInt64(seed))
            var model = sample.model
            let last = model.tables.removeLast().id
            model.relationships.removeAll { $0.parent == last || $0.child == last }
            let before = try DiagramLayout.arrange(model, measuring: FixedWidthText())
            let after = try sample.arranged(keeping: before.order)
            try check(after, of: sample)
            let parts = related(model)
            for (now, earlier) in zip(heights(after, of: parts, unlessGrownFrom: before), heights(before, of: parts, unlessGrownFrom: before)) {
                guard let now else { continue }
                compared += 1
                #expect(now == earlier, "\(sample.name)")
            }
        }
        #expect(compared > 200)
    }

    /// Two tables, one of which gets thirty more beside it: far more is new
    /// than known.
    @Test func manyNewNeighboursGoAroundWhatIsThere() throws {
        func hub(_ children: Int) -> DiagramSample {
            DiagramSample("hub", [
                SampleTable("owner", ["id*"]),
                SampleTable("hub", ["id*", "owner_id"], keys: [.init(columns: ["owner_id"], parent: "owner", parentColumns: ["id"])]),
            ] + (0..<children).map {
                SampleTable("t\(10 + $0)", ["id*", "hub_id"], keys: [.init(columns: ["hub_id"], parent: "hub", parentColumns: ["id"])])
            })
        }
        let before = try hub(0).arranged(), grown = hub(30)
        let after = try grown.arranged(keeping: before.order)
        try check(after, of: grown)
        let parts = related(hub(0).model)
        #expect(heights(after, of: parts, unlessGrownFrom: before) == heights(before, of: parts, unlessGrownFrom: before))
        // Not all in one column, which would be a window wide and thirty high.
        #expect(Set(after.cards.map(\.frame.minX)).count >= 4)
        #expect(after.size.height < 1.5 * after.size.width)
    }

    /// Without the table in the middle, two parts are left. Both are as they
    /// were, and it finds its place between them again.
    @Test func aTableThatComesBackJoinsItsPartsAgain() throws {
        let sample = DiagramSample.shop
        let whole = try sample.arranged()
        for table in sample.model.tables {
            var model = sample.model
            model.remove(table.id)
            let without = DiagramSample("without \(table.ref.name)", details: sample.details.filter { $0.ref != table.ref }, constraints: model.relationships.map(\.constraint))
            let less = try without.arranged(keeping: whole.order)
            try check(less, of: without)
            let parts = related(model)
            #expect(heights(less, of: parts, unlessGrownFrom: whole) == heights(whole, of: parts, unlessGrownFrom: whole), "\(table.ref.name)")
            let again = try sample.arranged(keeping: less.order)
            try check(again, of: sample)
            #expect(heights(again, of: parts, unlessGrownFrom: less) == heights(less, of: parts, unlessGrownFrom: less), "\(table.ref.name)")
        }
    }

    /// Two cards of one layer have no line between them until one of them
    /// gets a key to the other.
    @Test func aNewKeyWithinALayerGetsANewOrder() throws {
        let key = SampleTable.Key(columns: ["hub_id"], parent: "hub", parentColumns: ["id"])
        func sample(_ more: [SampleTable.Key]) -> DiagramSample {
            DiagramSample("hub", [
                SampleTable("hub", ["id*"]), SampleTable("a", ["id*", "hub_id"], keys: [key]),
                SampleTable("b", ["id*", "hub_id", "a_id"], keys: [key] + more),
            ])
        }
        let order = try sample([]).arranged().order
        let grown = sample([.init(columns: ["a_id"], parent: "a", parentColumns: ["id"])])
        #expect(try grown.arranged(keeping: order) == grown.arranged())
    }

    // MARK: Limits

    /// Keys that share the column of a tenant start at the column that tells
    /// them apart.
    @Test func eachKeyOfATenantHasALineOfItsOwn() throws {
        let names = (0..<8).map { "p\($0)" }
        let sample = DiagramSample("tenant", names.map { SampleTable($0, ["tenant_id*", "id*"]) } + [
            SampleTable("child", ["id*", "tenant_id"] + names.map { "\($0)_id" }, keys: names.map {
                .init(columns: ["tenant_id", "\($0)_id"], parent: $0, parentColumns: ["tenant_id", "id"])
            }),
        ])
        let result = try sample.arranged()
        try check(result, of: sample)
        #expect(Set(result.routes.compactMap(\.points.last?.y)).count == 8)
    }

    private struct BrokenText: DiagramTextMeasuring {
        let width: CGFloat
        func width(of text: String, as role: DiagramTextRole) -> CGFloat { width }
    }

    @Test(arguments: [CGFloat.nan, .infinity, -.infinity, .greatestFiniteMagnitude, -1])
    func aCardHasAWidthWhateverIsMeasured(width: CGFloat) throws {
        let result = try DiagramLayout.arrange(DiagramSample.shop.model, measuring: BrokenText(width: width))
        #expect(result.cards.allSatisfy { (160...320).contains($0.frame.width) })
    }

    // MARK: Time

    /// Moves on by a second whenever it is read.
    private final class ReadingClock: Clock {
        typealias Instant = ContinuousClock.Instant
        private let start = ContinuousClock().now
        private let readings = Mutex(0)
        let minimumResolution = Duration.seconds(1)

        var now: Instant {
            readings.withLock { count in
                count += 1
                return start.advanced(by: .seconds(count))
            }
        }

        func sleep(until deadline: Instant, tolerance: Duration?) async throws {}
    }

    /// Whenever the time runs out, there is a complete layout to show.
    @Test func theTimeCanRunOutAtAnyPoint() throws {
        let sample = DiagramSample.sampleDatabase
        let complete = try sample.arranged()
        #expect(!complete.stoppedEarly)
        for limit in [0, 1, 2, 5, 10, 20, 50, 100] {
            let result = try DiagramLayout.arrange(
                sample.model, options: .init(timeLimit: .seconds(limit)), measuring: FixedWidthText(), clock: ReadingClock()
            )
            #expect(result.stoppedEarly || result == complete)
            try check(result, of: sample)
        }
        let hurried = try DiagramLayout.arrange(
            sample.model, options: .init(timeLimit: .zero), measuring: FixedWidthText(), clock: ReadingClock()
        )
        #expect(hurried.stoppedEarly)
        let unhurried = try DiagramLayout.arrange(
            sample.model, options: .init(timeLimit: .seconds(1_000_000)), measuring: FixedWidthText(), clock: ReadingClock()
        )
        #expect(unhurried == complete)
    }

    @Test func aCancelledTaskGetsNoLayout() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try DiagramSample.shop.arranged()
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}

@Suite("Finding faults")
struct LayoutGeometryTests {
    /// The checks of the samples have to be able to fail.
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
