import BerryDriverKit
import CoreGraphics
import Testing

@testable import BerryDiagram

@Suite("What is at a point of a diagram")
struct DiagramTargetTests {
    private func scene(_ sample: DiagramSample, _ content: CardContent = CardContent()) throws -> DiagramScene {
        try DiagramScene(sample.arranged(content), of: sample.model, root: content.root, measuring: FixedWidthText())
    }

    private func id(_ name: String) -> DiagramNodeID { DiagramNodeID(TableRef(name: name)) }

    private func card(_ name: String, in scene: DiagramScene) throws -> DiagramScene.Card {
        try #require(scene.cards.first { $0.id == id(name) })
    }

    private func place(ofColumn column: String, of table: String, in scene: DiagramScene) throws -> CGPoint {
        let row = try #require(try card(table, in: scene).rows.first { $0.name.string == column })
        return CGPoint(x: row.name.x + 4, y: row.name.middle)
    }

    @Test func aCardOrTheNearestLineIsFound() throws {
        let scene = try scene(.chain)
        let card = try card("a", in: scene)
        #expect(scene.target(at: CGPoint(x: card.frame.midX, y: card.frame.midY), zoom: 1) == .table(id("a")))
        let link = try #require(scene.links.first { $0.value.ends == [id("a"), id("b")] })
        let point = try #require(link.value.line?.strokes.first?.points.first)
        #expect(scene.target(at: CGPoint(x: point.x + 20, y: point.y + 4), zoom: 1) == .keys([link.key]))
        #expect(scene.target(at: CGPoint(x: point.x + 20, y: point.y + 8), zoom: 1) == nil)
        // As far away on the screen.
        #expect(scene.target(at: CGPoint(x: point.x + 20, y: point.y + 8), zoom: 0.5) == .keys([link.key]))
        #expect(scene.target(at: CGPoint(x: -40, y: -40), zoom: 1) == nil)
    }

    /// Twenty lines leave the hub as one, and each reaches its child alone.
    @Test func aLineThatKeysShareIsAllOfThem() throws {
        let sample = DiagramSample.hub(children: 20)
        let layout = try sample.arranged()
        let scene = DiagramScene(layout, of: sample.model, measuring: FixedWidthText())
        for route in layout.routes {
            let (start, end) = (try #require(route.points.first), try #require(route.points.last))
            let direction: CGFloat = route.points[1].x > start.x ? 1 : -1
            #expect(scene.target(at: CGPoint(x: start.x + 4 * direction, y: start.y), zoom: 1) == .keys(layout.routes.map(\.id)))
            #expect(scene.target(at: CGPoint(x: end.x - 4 * direction, y: end.y), zoom: 1) == .keys([route.id]))
        }
    }

    @Test func aColumnStandsForItsKeys() throws {
        let scene = try scene(.sampleDatabase)
        func target(_ column: String, _ table: String, zoom: CGFloat = 1) throws -> DiagramTarget? {
            scene.detailedTarget(at: try place(ofColumn: column, of: table, in: scene), zoom: zoom)
        }
        guard case .keys(let own)? = try target("customer_id", "orders") else { throw SampleError() }
        #expect(own.count == 1)
        guard case .keys(let referring)? = try target("id", "orders") else { throw SampleError() }
        #expect(referring.count == 3)
        // Where the columns have no names, the card is all there is.
        #expect(try target("id", "orders", zoom: 0.3) == .table(id("orders")))
        let header = try card("orders", in: scene).name
        #expect(scene.detailedTarget(at: CGPoint(x: header.x, y: header.middle), zoom: 1) == .table(id("orders")))
    }

    private struct SampleError: Error {}

    /// Nothing else on the diagram says where such a key leads.
    @Test func aKeyWithoutALineIsFoundAtItsColumn() throws {
        let sample = DiagramSample.sampleDatabase
        let details = sample.details.filter { $0.ref.name != "customers" }
        let scene = try scene(DiagramSample("without customers", details: details, constraints: sample.constraints))
        guard case .keys(let keys)? = scene.detailedTarget(at: try place(ofColumn: "customer_id", of: "orders", in: scene), zoom: 1)
        else { throw SampleError() }
        #expect(keys.count == 1)
        #expect(scene.links[keys[0]]?.line == nil)
        #expect(scene.links[keys[0]]?.rows[id("orders")]?.count == 1)
    }

    /// The mark beside the card stands for the key, and there is none for a
    /// key with a line.
    @Test func aKeyWithoutALineHasAMarkBesideItsCard() throws {
        let sample = DiagramSample.sampleDatabase
        let details = sample.details.filter { $0.ref.name != "customers" }
        let scene = try scene(DiagramSample("without customers", details: details, constraints: sample.constraints))
        let ends = scene.openEnds(of: id("orders"))
        #expect(ends.count == 1)
        let end = try #require(ends.first)
        let (card, row) = (try card("orders", in: scene), try place(ofColumn: "customer_id", of: "orders", in: scene))
        #expect(end.area.maxX == card.frame.minX && end.area.midY == row.y)
        let place = CGPoint(x: card.frame.minX - 9, y: row.y)
        #expect(scene.openEnd(at: place, zoom: 1) == end.keys)
        #expect(scene.target(at: place, zoom: 1) == .keys(end.keys))
        #expect(scene.openEnd(at: place, zoom: 0.3) == nil)
        #expect(scene.isOpen(.keys(end.keys), zoom: 1) && !scene.isOpen(.keys(end.keys), zoom: 0.3) && !scene.isOpen(.table(card.id), zoom: 1))
        #expect(scene.openEnd(at: CGPoint(x: place.x, y: row.y - 22), zoom: 1) == nil)
        #expect(try DiagramScene(sample.arranged(), of: sample.model, measuring: FixedWidthText()).cards.allSatisfy { $0.openEnds.isEmpty })
    }

    /// Keys that begin with the same column are common where every table has
    /// that of its tenant.
    @Test func aKeyThatSharesItsFirstColumnWithALineIsMarkedAtTheNext() throws {
        let sample = DiagramSample("tenants", [
            SampleTable("tenants", ["id*"]),
            SampleTable("orders", ["id*", "tenant_id", "customer_id"], keys: [
                .init(columns: ["tenant_id"], parent: "tenants", parentColumns: ["id"], onDelete: nil),
                .init(columns: ["tenant_id", "customer_id"], parent: "customers", parentColumns: ["tenant_id", "id"], onDelete: nil),
            ]),
        ])
        let scene = try scene(sample)
        let ends = scene.openEnds(of: id("orders"))
        #expect(ends.map(\.keys) == [[DiagramRelationship.id(of: sample.constraints[1])]])
        #expect(ends.first?.area.midY == (try place(ofColumn: "customer_id", of: "orders", in: scene)).y)
    }

    @Test func onlyALineThatCanBeReadOpensACard() throws {
        for (content, isExpanded) in [(CardContent(), false), (CardContent(expanded: [id("hub")]), true)] {
            let scene = try scene(.hub(children: 2), content)
            let card = try card("hub", in: scene)
            #expect(card.footnote?.string == (isExpanded ? "Show fewer columns" : "2 more columns"))
            #expect(scene.isExpanded(card.id) == isExpanded)
            let place = CGPoint(x: card.frame.midX, y: card.frame.maxY - 5)
            #expect(scene.columnsToggle(at: place, zoom: 0.6) == card.id)
            #expect(scene.columnsToggle(at: place, zoom: 0.5) == nil)
            #expect(scene.columnsToggle(at: CGPoint(x: place.x, y: place.y - 22), zoom: 1) == nil)
        }
        // One that lists every column anyway has nothing to open.
        let whole = try scene(.hub(children: 2), CardContent(root: id("hub"), expanded: [id("hub")]))
        #expect(try card("hub", in: whole).footnote == nil)
        #expect(whole.isExpanded(id("hub")) == nil)
    }

    /// The line of a key drawn over the others is struck through where it is
    /// among them.
    @Test func aLineAloneIsStruckThroughWhereItIsAmongTheOthers() throws {
        let sample = DiagramSample.hub(children: 5)
        for index in sample.constraints.indices {
            let scene = try scene(sample.with(isEnforced: { $0 != index }))
            let alone = scene.links.values.compactMap(\.line).flatMap(\.strikes)
            #expect(alone.count == 1)
            #expect(alone == scene.trunks.flatMap(\.strikes))
        }
    }
}
