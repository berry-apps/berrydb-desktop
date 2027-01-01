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

    /// The sign is on the one line that it is about, also where that line runs
    /// with another and where it is drawn alone.
    @Test func aConfirmedLineIsDashedAndHasASign() throws {
        var model = Self.model
        model.guesses[0].evidence?.isConfirmed = true
        let scene = try self.scene(model), dashed = try #require(scene.trunks.first { $0.isDashed })
        #expect(dashed.marks.isEmpty && dashed.strikes.isEmpty && dashed.confirmations.count == 1)
        #expect(scene.links[model.guesses[0].id]?.line?.confirmations == dashed.confirmations)
        #expect(scene.links[model.guesses[1].id]?.line?.confirmations == [])
        #expect(try self.scene(Self.model).trunks.allSatisfy { $0.confirmations.isEmpty })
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

    /// What is left of a dash must not become too small to move the end of it.
    /// The dashes from far away are longer than `dashLength`.
    @Test(arguments: [DiagramMetrics.dashLength, 4 / 0.37, 40] as [CGFloat])
    func dashesEndOnLinesOfEveryLength(dash: CGFloat) {
        for length in 1...1_000 {
            let end = CGPoint(x: 0.1, y: 0.3 + CGFloat(length))
            let dashes = DiagramScene.Stroke(points: [CGPoint(x: 0.1, y: 0.3), end]).dashes(of: dash)
            // A dash and its gap take 1.7 of its length.
            let count = Int((CGFloat(length) / (1.7 * dash)).rounded(.up))
            guard abs(dashes.count - count) <= 1, dashes.last.map({ $0.points[$0.points.count - 1].y <= end.y }) == true else {
                Issue.record("\(dashes.count) dashes of \(dash) on a line of \(length)")
                return
            }
        }
    }

    @Test func aBendAtTheEndOfADashOrAGapIsNoDashOfItsOwn() {
        let atDash = DiagramScene.Stroke(points: [.zero, CGPoint(x: 6, y: 0), CGPoint(x: 6, y: 5)]).dashes(of: 6)
        #expect(atDash.map(\.points.count) == [2, 2] && atDash[0].points[1] == CGPoint(x: 6, y: 0))
        #expect(abs(atDash[1].points[0].y - 4.2) < 0.001 && atDash[1].points[1] == CGPoint(x: 6, y: 5))
        let atGap = DiagramScene.Stroke(points: [.zero, CGPoint(x: 10.2, y: 0), CGPoint(x: 10.2, y: 5)]).dashes(of: 6)
        #expect(atGap.map(\.points) == [[.zero, CGPoint(x: 6, y: 0)], [CGPoint(x: 10.2, y: 0), CGPoint(x: 10.2, y: 5)]])
        #expect(DiagramScene.Stroke(points: [.zero, .zero, CGPoint(x: 4, y: 0)]).dashes(of: 6).map(\.points) == [[.zero, CGPoint(x: 4, y: 0)]])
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

    /// A person who confirms a relationship does not make a rule of the
    /// database, and whoever reads the file must not take it for one.
    @Test(arguments: [DiagramDetail.names, .keys, .all]) func aConfirmedLineIsNoForeignKeyInAFile(_ detail: DiagramDetail) {
        var model = DiagramSample("confirmed", [
            SampleTable("shops", ["region*", "number*"]), SampleTable("customers", ["id*"]),
            SampleTable("orders", ["id*", "customer_id", "shop_region", "shop_number"]),
        ]).model
        func confirmed(_ parent: String, _ pairs: [ForeignKeyConstraint.Pair]) -> DiagramRelationship {
            let key = ForeignKeyConstraint(
                source: TableRef(name: "orders"), target: TableRef(name: parent), ordinal: 0, pairs: pairs, isEnforced: nil, isValidated: nil
            )
            return DiagramRelationship(undeclared: key, evidence: DiagramEvidence(matchesName: true, isConfirmed: true))
        }
        model.guesses = [
            confirmed("customers", [.init(column: "customer_id", referencedColumn: "id")]),
            confirmed("shops", [
                .init(column: "shop_region", referencedColumn: "region"), .init(column: "shop_number", referencedColumn: "number"),
            ]),
        ]
        func lines(_ text: String) -> [Substring] { text.split(separator: "\n") }

        let mermaid = MermaidWriter.text(of: model, detail: detail).text
        #expect(mermaid.contains(#"customers |o..o{ orders : "customer_id (confirmed by a person, no foreign key)""#))
        #expect(mermaid.contains(#"shops |o..o{ orders : "(shop_region, shop_number) (confirmed by a person, no foreign key)""#))
        #expect(lines(mermaid).filter { $0.contains(" : ") && $0.contains("--") }.isEmpty && !mermaid.contains(" FK"))

        let dbml = DBMLWriter.text(of: model, detail: detail).text
        #expect(lines(dbml).filter { $0.hasPrefix("Ref") || $0.contains("ref:") }.isEmpty)
        #expect(lines(dbml).count { $0.hasPrefix("// Confirmed by a person, and not declared as a foreign key: ") } == 2)

        let plain = PlainTextWriter.text(of: model, detail: detail).text
        #expect(plain.contains("  confirmed by a person, not declared as a foreign key: customer_id refers to customers (id)\n"))
        #expect(!plain.contains("referred to by"))
        for text in [mermaid, dbml, plain] { #expect(!text.contains("likely") && !text.contains("Likely"), "\(text)") }
    }

    /// What a person said is not dropped in silence because a table is not
    /// there. A guess of the app is.
    @Test func aConfirmedLineToATableThatIsNotThereIsSaid() {
        var model = DiagramSample("absent", [SampleTable("orders", ["id*", "customer_id"])]).model
        let key = ForeignKeyConstraint(
            source: TableRef(name: "orders"), target: TableRef(name: "customers"), ordinal: 0,
            pairs: [.init(column: "customer_id", referencedColumn: "id")], isEnforced: nil, isValidated: nil
        )
        func texts(isConfirmed: Bool) -> [WrittenDiagram] {
            model.guesses = [DiagramRelationship(undeclared: key, evidence: DiagramEvidence(matchesName: true, isConfirmed: isConfirmed))]
            return [MermaidWriter.text(of: model, detail: .keys), DBMLWriter.text(of: model, detail: .keys)]
        }
        let confirmed = texts(isConfirmed: true)
        #expect(confirmed[0].text.contains(
            #"%% "orders.customer_id" refers to "customers", which is not on this diagram (confirmed by a person, no foreign key)"#
        ))
        #expect(confirmed[1].text.contains(
            #"// Confirmed by a person, and not declared as a foreign key: "orders"."customer_id" refers to "customers"."id", which is not in this file."#
        ))
        for text in confirmed {
            #expect(text.losses.first { $0.kind == .parentNotOnDiagram }?.subjects == ["orders.customer_id"])
        }
        for text in texts(isConfirmed: false) {
            #expect(!text.text.contains("refers to") && !text.losses.contains { $0.kind == .parentNotOnDiagram })
        }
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
