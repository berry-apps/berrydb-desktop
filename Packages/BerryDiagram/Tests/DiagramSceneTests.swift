import BerryDriverKit
import CoreGraphics
import Testing

@testable import BerryDiagram

@Suite("Scene")
struct DiagramSceneTests {
    private func scene(_ sample: DiagramSample, _ content: CardContent = CardContent()) throws -> DiagramScene {
        try DiagramScene(sample.arranged(content), of: sample.model, root: content.root, measuring: FixedWidthText())
    }

    private func card(_ name: String, in scene: DiagramScene) throws -> DiagramScene.Card {
        try #require(scene.cards.first { $0.name.string == name })
    }

    // MARK: Cards

    @Test(arguments: DiagramSample.all)
    func everyTextIsInsideItsCard(sample: DiagramSample) throws {
        for detail in [DiagramDetail.names, .keys, .all] {
            for card in try scene(sample, CardContent(detail: detail)).cards {
                let inside = card.frame.insetBy(dx: 12, dy: 8)
                let texts = [card.name, card.schema, card.footnote].compactMap { $0 } + card.rows.flatMap { [$0.name, $0.type] }
                for text in texts {
                    #expect(text.x >= inside.minX && text.x + text.width <= inside.maxX)
                    #expect(text.middle > inside.minY && text.middle < inside.maxY)
                }
                for row in card.rows { #expect(row.name.x + row.name.width + 12 <= row.type.x) }
            }
        }
    }

    @Test func aCardSaysWhichColumnsAreKeys() throws {
        let scene = try scene(.sampleDatabase)
        func symbols(_ table: String) throws -> [String: DiagramScene.KeySymbol?] {
            Dictionary(uniqueKeysWithValues: try card(table, in: scene).rows.map { ($0.name.string, $0.symbol) })
        }
        #expect(try symbols("orders") == [
            "id": .primary, "customer_id": .foreign, "shipping_address_id": .foreign, "billing_address_id": .foreign,
        ])
        #expect(try symbols("product_suppliers") == ["product_id": .primaryAndForeign, "supplier_id": .primaryAndForeign])
        let billing = try #require(try card("orders", in: scene).rows.last)
        #expect(billing.type.string == "INTEGER?")
    }

    @Test func aCardCountsTheColumnsItLeavesOut() throws {
        let scene = try scene(DiagramSample("counts", [
            SampleTable("one", ["id*", "a"]), SampleTable("several", ["id*", "a", "b"]), SampleTable("none", ["id*"]),
        ]))
        #expect(try card("one", in: scene).footnote?.string == "1 more column")
        #expect(try card("several", in: scene).footnote?.string == "2 more columns")
        #expect(try card("none", in: scene).footnote == nil)
        #expect(scene.gridTitle?.string == "No relationships")
    }

    @Test func aCardSaysWhyItHasNoColumns() throws {
        let states: [(DiagramTableState, String?)] = [
            (.loading, "Reading columns…"), (.noAccess, "No permission to read columns"), (.missing, "No longer exists"),
            (.failed("The server closed the connection."), "The server closed the connection."), (.loaded, nil),
        ]
        let model = DiagramModel(tables: states.enumerated().map { index, state in
            let ref = TableRef(name: "t\(index)")
            return DiagramTable(id: .init(ref), ref: ref, state: state.0)
        }, relationships: [])
        let layout = try DiagramLayout.arrange(model, measuring: FixedWidthText())
        let scene = DiagramScene(layout, of: model, measuring: FixedWidthText())
        #expect(scene.cards.map(\.footnote?.string) == states.map(\.1))
    }

    @Test func aSchemaIsNamedAndNumberedOnlyWhenThereAreSeveral() throws {
        func scene(_ schemas: [String]) throws -> DiagramScene {
            let details = schemas.enumerated().map { index, schema in
                TableDetail(ref: TableRef(database: schema, name: "t\(index)"), columns: [], indexes: [], foreignKeys: [])
            }
            let model = DiagramModel(details: details, constraints: [])
            return DiagramScene(try DiagramLayout.arrange(model, measuring: FixedWidthText()), of: model, measuring: FixedWidthText())
        }
        let one = try scene(["public", "public"])
        #expect(one.cards.allSatisfy { $0.group == nil && $0.schema == nil })
        let two = try scene(["sales", "billing", "sales"])
        #expect(Dictionary(uniqueKeysWithValues: two.cards.map { ($0.name.string, $0.group) }) == ["t0": 1, "t1": 0, "t2": 1])
        #expect(try card("t1", in: two).schema?.string == "billing")
    }

    /// A type can be thousands of characters long, and gives way to the name.
    @Test func aLongTypeLeavesTheNameReadable() throws {
        let columns = [
            ColumnInfo(name: "state", declaredType: String(repeating: "x", count: 5000), isNullable: false, defaultValue: nil, isPrimaryKey: true),
            ColumnInfo(name: String(repeating: "n", count: 200), declaredType: "TEXT", isNullable: false, defaultValue: nil, isPrimaryKey: true),
        ]
        let model = DiagramModel(
            details: [TableDetail(ref: TableRef(name: "t"), columns: columns, indexes: [], foreignKeys: [])], constraints: []
        )
        let scene = DiagramScene(try DiagramLayout.arrange(model, measuring: FixedWidthText()), of: model, measuring: FixedWidthText())
        let rows = try card("t", in: scene).rows
        #expect(rows[0].name.width == 35)
        #expect(rows[1].type.width == 28)
    }

    // MARK: Lines

    @Test func theMarksSayHowManyRowsEachEndHas() throws {
        let scene = try scene(.sampleDatabase)
        func kinds(at table: String, _ column: String) throws -> [DiagramScene.Mark.Kind] {
            let card = try card(table, in: scene)
            let row = try #require(card.rows.first { $0.name.string == column })
            return scene.trunks.flatMap(\.marks).filter { mark in
                guard abs(mark.point.y - row.name.middle) <= 8 else { return false }
                return mark.point.x == card.frame.minX || mark.point.x == card.frame.maxX
            }.map(\.kind)
        }
        #expect(try kinds(at: "orders", "customer_id") == [.child(.zeroOrMany)])
        #expect(try kinds(at: "payments", "order_id") == [.child(.zeroOrOne)])
        // Three tables refer to an order, and all of them have to.
        #expect(try kinds(at: "orders", "id") == [.parent(.exactlyOne)])
        // An address belongs to orders that need one for shipping and may
        // have one for the bill.
        #expect(Set(try kinds(at: "addresses", "id").map { "\($0)" }).count == 2)
    }

    /// Every piece of a line is drawn once, and nothing is missing but the
    /// gaps at crossings.
    @Test(arguments: DiagramSample.all)
    func theStrokesCoverTheRoutesOnce(sample: DiagramSample) throws {
        let layout = try sample.arranged()
        let geometry = LayoutGeometry(layout)
        let scene = DiagramScene(layout, of: sample.model, measuring: FixedWidthText())
        var drawn: CGFloat = 0
        for stroke in scene.trunks.flatMap(\.strokes) {
            for (from, to) in zip(stroke.points, stroke.points.dropFirst()) { drawn += abs(from.x - to.x) + abs(from.y - to.y) }
        }
        var whole: CGFloat = 0
        for (_, strokes) in Dictionary(grouping: geometry.strokes, by: \.trunk) {
            for level in [true, false] {
                var lines: [(at: CGFloat, from: CGFloat, to: CGFloat)] = []
                for stroke in strokes where stroke.isLevel == level {
                    lines.append(
                        level ? (stroke.from.y, stroke.from.x, stroke.to.x) : (stroke.from.x, stroke.from.y, stroke.to.y)
                    )
                }
                lines.sort { ($0.at, $0.from) < ($1.at, $1.from) }
                var end: (at: CGFloat, to: CGFloat) = (-1, 0)
                for (at, from, to) in lines {
                    if at != end.at { end = (at, from) }
                    whole += max(0, to - max(from, end.to))
                    end.to = max(end.to, to)
                }
            }
        }
        let gaps = whole - drawn
        #expect(gaps <= CGFloat(geometry.crossings) * 2 * (DiagramMetrics.barLength / 2 + 2) + 0.01)
        #expect((gaps > 0) == (geometry.crossings > 0), "\(gaps) for \(geometry.crossings)")
        #expect(scene.trunks.allSatisfy { $0.strokes.allSatisfy { $0.points.count > 1 } })
    }

    /// Where a trunk forks there is a dot, and where two lines cross there is
    /// none, so the two cannot be taken for each other.
    @Test func forksHaveADot() throws {
        #expect(try scene(.chain).trunks.allSatisfy(\.junctions.isEmpty))
        let hub = try scene(.hub(children: 20))
        #expect(hub.trunks.count == 1)
        #expect(hub.trunks[0].junctions.count == 16)
        #expect(try scene(.compositeKey).trunks.allSatisfy(\.junctions.isEmpty))
    }

    /// The line to a mark ends where the mark begins.
    @Test func aMarkDrawsItsPartOfTheLine() throws {
        for sample in DiagramSample.all {
            for trunk in try scene(sample).trunks {
                let insets = trunk.strokes.flatMap { [$0.startInset, $0.endInset] }.filter { $0 > 0 }
                #expect(insets.sorted() == trunk.marks.map(\.length).filter { $0 > 0 }.sorted(), "\(sample.name)")
            }
        }
    }

    /// The marks of two lines in one row are smaller, so that they do not
    /// run into each other.
    @Test func marksOfOneCardKeepApart() throws {
        for sample in DiagramSample.all {
            let marks = try scene(sample).trunks.flatMap(\.marks)
            for (index, one) in marks.enumerated() {
                for other in marks[(index + 1)...] where one.point.x == other.point.x && one.point.y != other.point.y {
                    #expect(abs(one.point.y - other.point.y) > one.reach + other.reach, "\(sample.name)")
                }
            }
        }
    }

    /// A mark needs room for itself and for the bend after it.
    @Test func marksEndBeforeTheLineBends() throws {
        for sample in DiagramSample.all {
            for trunk in try scene(sample).trunks {
                for stroke in trunk.strokes where stroke.points.count > 2 {
                    let points = stroke.points
                    for (first, second, inset) in [
                        (points[0], points[1], stroke.startInset), (points[points.count - 1], points[points.count - 2], stroke.endInset),
                    ] where inset > 0 {
                        #expect(abs(first.x - second.x) >= inset + 5, "\(sample.name)")
                    }
                }
            }
        }
    }

    @Test func onlyAKeyThatIsKnownNotToBeEnforcedIsStruckThrough() throws {
        func strikes(_ isEnforced: Bool?) throws -> [CGPoint] {
            let tables = [SampleTable("a", ["id*"]), SampleTable("b", ["id*", "a_id"])]
            let key = ForeignKeyConstraint(
                source: TableRef(name: "b"), target: TableRef(name: "a"), ordinal: 0,
                pairs: [.init(column: "a_id", referencedColumn: "id")], isEnforced: isEnforced, isValidated: nil
            )
            return try scene(DiagramSample("keys", details: tables.map(\.detail), constraints: [key])).trunks.flatMap(\.strikes)
        }
        #expect(try strikes(true) == [])
        #expect(try strikes(nil) == [])
        #expect(try strikes(false).count == 1)
    }

    /// The strike says something about one key, so it is on a part that only
    /// this key has, and clear of the marks at the ends.
    @Test(arguments: [DiagramSample.chain, .hub(children: 2), .hub(children: 5), .compositeKey, .sampleDatabase, .shop])
    func aStrikeIsOnTheLineOfItsKey(sample: DiagramSample) throws {
        func passes(_ route: DiagramRoute, _ place: CGPoint) -> Bool {
            zip(route.points, route.points.dropFirst()).contains { one, other in
                (min(one.x, other.x)...max(one.x, other.x)).contains(place.x)
                    && (min(one.y, other.y)...max(one.y, other.y)).contains(place.y)
            }
        }
        let layout = try sample.arranged()
        for index in sample.constraints.indices {
            let scene = DiagramScene(layout, of: sample.with(isEnforced: { $0 != index }).model, measuring: FixedWidthText())
            let strikes = scene.trunks.flatMap(\.strikes)
            #expect(strikes.count == 1)
            let place = try #require(strikes.first)
            let id = DiagramRelationship.id(of: sample.constraints[index])
            #expect(layout.routes.filter { passes($0, place) }.map(\.id) == [id], "\(sample.name)")
            for mark in scene.trunks.flatMap(\.marks) where mark.point.y == place.y {
                let distance = (place.x - mark.point.x) * mark.direction
                #expect(distance < 0 || distance > mark.extent, "\(sample.name)")
            }
        }
    }

    /// A warehouse enforces none of its keys. To find a place for the strikes
    /// takes about as long as the lines do, and not a hundred times as long.
    @Test func manyKeysThatAreNotEnforcedTakeNoLonger() throws {
        func time(isEnforced: Bool) throws -> Duration {
            let sample = DiagramSample.hub(children: 200).with(isEnforced: { _ in isEnforced })
            let layout = try sample.arranged()
            // The best of three, because other work on the machine only adds.
            let times = (0..<3).map { _ in
                ContinuousClock().measure { _ = DiagramScene(layout, of: sample.model, measuring: FixedWidthText()) }
            }
            return try #require(times.min())
        }
        #expect(try time(isEnforced: false) / time(isEnforced: true) < 25)
    }

    /// Where one line passes another there is a gap, also between two lines
    /// close to each other and where a line passes its own other end.
    @Test(arguments: DiagramSample.all + [linesInTheWay])
    func noLineRunsThroughAnother(sample: DiagramSample) throws {
        typealias Piece = (trunk: Int, from: CGPoint, to: CGPoint)
        let trunks = try scene(sample).trunks
        var levels: [Piece] = [], uprights: [Piece] = []
        for (index, trunk) in trunks.enumerated() {
            for stroke in trunk.strokes {
                for (one, other) in zip(stroke.points, stroke.points.dropFirst()) {
                    let isInOrder = (one.x, one.y) < (other.x, other.y)
                    let piece = isInOrder ? (index, one, other) : (index, other, one)
                    if one.y == other.y { levels.append(piece) } else { uprights.append(piece) }
                }
            }
        }
        /// Whether the trunk forks or ends there.
        func isJoined(_ trunk: Int, _ place: CGPoint) -> Bool {
            trunks[trunk].junctions.contains(place) || trunks[trunk].strokes.contains { $0.points.contains(place) }
        }
        for level in levels {
            for upright in uprights where upright.from.x > level.from.x && upright.from.x < level.to.x {
                guard upright.from.y < level.from.y, upright.to.y > level.from.y else { continue }
                let place = CGPoint(x: upright.from.x, y: level.from.y)
                #expect(isJoined(level.trunk, place) || isJoined(upright.trunk, place), "\(sample.name) at \(place)")
            }
        }
        // Nor through its marks.
        for (index, trunk) in trunks.enumerated() {
            for mark in trunk.marks {
                let end = mark.point.x + mark.direction * mark.extent
                for upright in uprights where upright.trunk != index {
                    guard upright.from.x > min(mark.point.x, end), upright.from.x <= max(mark.point.x, end) else { continue }
                    #expect(
                        upright.to.y <= mark.point.y - mark.reach || upright.from.y >= mark.point.y + mark.reach,
                        "\(sample.name) at \(mark.point)"
                    )
                }
            }
        }
    }

    /// The branch to `code` passes the row of `id`, which has two lines.
    private static let linesInTheWay = DiagramSample("lines in the way", [
        SampleTable("accounts", ["tenant_id*", "id!", "code*"]),
        SampleTable("cards", ["id*", "tenant_id", "account_code"], keys: [
            .init(columns: ["tenant_id", "account_code"], parent: "accounts", parentColumns: ["tenant_id", "code"]),
        ]),
        SampleTable("logins", ["id*", "account_id"], keys: [.init(columns: ["account_id"], parent: "accounts", parentColumns: ["id"])]),
        SampleTable("notes", ["id*", "account_id?"], keys: [.init(columns: ["account_id"], parent: "accounts", parentColumns: ["id"])]),
    ])

    @Test func theTableTheDiagramIsAboutComesFirst() throws {
        let root = DiagramNodeID(TableRef(name: "suppliers"))
        let scene = try scene(.sampleDatabase, CardContent(root: root))
        #expect(scene.cards[scene.cardsByImportance[0]].isRoot)
        #expect(scene.cards.count(where: \.isRoot) == 1)
        #expect(scene.cardsByImportance.sorted() == Array(scene.cards.indices))
        #expect(try card("suppliers", in: scene).rows.count == 4)
    }
}
