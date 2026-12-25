import BerryDriverKit
import CoreGraphics
import Testing

@testable import BerryDiagram

/// How a relationship that no key declares looks, and what the texts say of it.
@Suite("Lines of likely relationships")
struct LikelyLineTests {
    /// `orders` has a key to `customers`, `archive` and `reviews` do not.
    private static let model: DiagramModel = {
        let key = [SampleTable.Key(columns: ["customer_id"], parent: "customers", parentColumns: ["id"])]
        var model = DiagramSample("likely", [
            SampleTable("customers", ["id*", "name"]), SampleTable("orders", ["id*", "customer_id"], keys: key),
            SampleTable("archive", ["id*", "customer_id"]), SampleTable("reviews", ["id*", "customer_id", "text"]),
        ]).model
        model.guesses = (try? LikelyRelationships.find(in: model)) ?? []
        return model
    }()

    private func scene(_ model: DiagramModel) throws -> DiagramScene {
        DiagramScene(try DiagramLayout.arrange(model, measuring: FixedWidthText()), of: model, measuring: FixedWidthText())
    }

    @Test func aLikelyLineIsDashedAndApartFromThatOfAKey() throws {
        let scene = try self.scene(Self.model)
        #expect(Self.model.guesses.count == 2)
        #expect(scene.trunks.map(\.isDashed).sorted { !$0 && $1 } == [false, true])
        let dashed = try #require(scene.trunks.first { $0.isDashed })
        // A mark would say how many rows there can be.
        #expect(dashed.marks.isEmpty && dashed.strikes.isEmpty)
        for guess in Self.model.guesses { #expect(scene.links[guess.id]?.line?.isDashed == true) }
        // The column is on the card, without the symbol of a foreign key.
        let row = try #require(scene.cards.first { $0.name.string == "archive" }?.rows.first { $0.name.string == "customer_id" })
        #expect(row.symbol == nil)
    }

    @Test func withoutGuessesTheDiagramIsAsBefore() throws {
        var plain = Self.model
        plain.guesses = []
        let scene = try self.scene(plain)
        #expect(scene.trunks.count == 1 && scene.trunks.allSatisfy { !$0.isDashed })
        #expect(scene.gridTitle != nil)
    }

    @Test func dashesCoverTheLineAndGoAroundItsBends() throws {
        let points = [CGPoint(x: 0, y: 0), CGPoint(x: 21, y: 0), CGPoint(x: 21, y: 40), CGPoint(x: 90, y: 40)]
        let dashes = DiagramScene.Stroke(points: points).dashes(of: 6)
        func length(_ line: [CGPoint]) -> CGFloat {
            zip(line, line.dropFirst()).reduce(0) { $0 + abs($1.0.x - $1.1.x) + abs($1.0.y - $1.1.y) }
        }
        #expect(dashes.dropLast().allSatisfy { abs(length($0.points) - 6) < 0.001 })
        #expect(dashes.count == 13)
        #expect(dashes.contains { $0.points.contains(CGPoint(x: 21, y: 0)) && $0.points.count == 3 })
        // A shorter line is there all the same.
        #expect(DiagramScene.Stroke(points: [.zero, CGPoint(x: 4, y: 0)]).dashes(of: 6).count == 1)
    }

    @Test func aTableThatIsTakenOffTakesItsLikelyLinesAlong() {
        var model = Self.model
        model.remove(DiagramNodeID(TableRef(name: "customers")))
        #expect(model.guesses.isEmpty && model.relationships.count == 1)
    }

    @Test func theTextsNeverWriteALikelyRelationshipAsAKey() {
        let mermaid = MermaidWriter.text(of: Self.model, detail: .keys).text
        #expect(mermaid.contains(#"customers |o..o{ archive : "customer_id (likely, no foreign key)""#))
        #expect(mermaid.split(separator: "\n").count { $0.contains(" : ") && $0.contains("--") } == 1)
        #expect(mermaid.components(separatedBy: " FK").count == 2)
        let dbml = DBMLWriter.text(of: Self.model, detail: .keys).text
        #expect(dbml.contains(#"// Likely, and not declared as a foreign key: "archive"."customer_id" refers to "customers"."id"."#))
        #expect(dbml.split(separator: "\n").count { $0.hasPrefix("Ref") } == 1)
    }

    @Test func pathsAndJoinsFollowKeysOnly() throws {
        let keys = Self.model.relationships.map(\.constraint)
        #expect(try DiagramPaths(from: TableRef(name: "archive"), to: TableRef(name: "orders"), in: keys).paths.isEmpty)
        #expect(Self.model.absentParents(of: Self.model.relationships).isEmpty)
    }

    @Test func aCaptionHasRoomBelowThePicture() throws {
        let scene = try self.scene(Self.model)
        let text = String(repeating: "dashed ", count: 200)
        let captioned = scene.captioned(text, measuring: FixedWidthText())
        #expect(captioned.size.height > scene.size.height && captioned.size.width > scene.size.width)
        #expect(captioned.cards == scene.cards)
        let svg = DiagramPainter(fonts: .system).svg(of: scene.captioned("Dashed lines", measuring: FixedWidthText()), palette: .picture, margin: 24)
        #expect(svg.contains("Dashed lines"))
    }
}
