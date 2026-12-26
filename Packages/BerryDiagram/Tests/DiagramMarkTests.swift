import BerryDriverKit
import CoreGraphics
import Testing

@testable import BerryDiagram

/// What a diagram shows of changes that nobody has carried out yet.
@Suite("Marks of planned changes")
struct DiagramMarkTests {
    private static let customers = DiagramNodeID(TableRef(name: "customers"))
    private static let orders = DiagramNodeID(TableRef(name: "orders"))

    /// `orders` has a key to `customers` and one to `regions`, which is not
    /// on the diagram.
    private static let model: DiagramModel = {
        let keys = [
            SampleTable.Key(columns: ["customer_id"], parent: "customers", parentColumns: ["id"]),
            SampleTable.Key(columns: ["region_id"], parent: "regions", parentColumns: ["id"]),
        ]
        return DiagramSample("planned", [
            SampleTable("customers", ["id*", "name", "note"]),
            SampleTable("orders", ["id*", "customer_id", "region_id", "text"], keys: keys),
        ]).model
    }()

    private func scene(_ model: DiagramModel, content: CardContent = CardContent()) throws -> DiagramScene {
        let options = DiagramLayout.Options(content: content)
        let layout = try DiagramLayout.arrange(model, options: options, measuring: FixedWidthText())
        return DiagramScene(layout, of: model, measuring: FixedWidthText())
    }

    /// The model with marks on tables, on columns and on the keys to tables.
    private func marked(
        tables: [DiagramNodeID: DiagramMark] = [:], columns: [String: DiagramMark] = [:], keys: [String: DiagramMark] = [:]
    ) -> DiagramModel {
        var model = Self.model
        for index in model.tables.indices {
            model.tables[index].mark = tables[model.tables[index].id]
            for column in model.tables[index].columns.indices {
                let name = model.tables[index].ref.name + "." + model.tables[index].columns[column].name
                model.tables[index].columns[column].mark = columns[name]
            }
        }
        for index in model.relationships.indices {
            model.relationships[index].mark = keys[model.relationships[index].constraint.target.name]
        }
        return model
    }

    @Test func withoutAPlanNothingIsMarked() throws {
        let scene = try self.scene(Self.model)
        #expect(scene.badges.isEmpty && !scene.hasPlans)
    }

    @Test func aTableAndItsColumnsAreMarkedBesideTheirNames() throws {
        let scene = try self.scene(marked(tables: [Self.orders: .changed], columns: ["orders.customer_id": .removed]))
        #expect(scene.hasPlans)
        let card = try #require(scene.cards.first { $0.id == Self.orders })
        let row = try #require(card.rows.first { $0.name.string == "customer_id" })
        #expect(scene.badges.map(\.mark) == [.changed, .removed])
        #expect(scene.badges.map(\.place.y) == [card.name.middle, row.name.middle])
        // In the margin, so that it hides neither the name nor the symbol.
        for badge in scene.badges {
            #expect(badge.place.x > card.frame.minX && badge.place.x < card.frame.minX + CGFloat(CardShape.margin))
        }
        #expect(scene.badges.map { $0.corner == nil } == [false, true])
    }

    @Test func aPlannedKeyIsMarkedOnItsLine() throws {
        let scene = try self.scene(marked(keys: ["customers": .added]))
        let badge = try #require(scene.badges.first)
        #expect(scene.badges.count == 1 && badge.mark == .added)
        let key = try #require(Self.model.relationships.first { $0.constraint.target.name == "customers" })
        let line = try #require(scene.links[key.id]?.line)
        let isOnLine = line.strokes.contains { stroke in
            zip(stroke.points, stroke.points.dropFirst()).contains { from, to in
                let x = min(from.x, to.x) - 0.01...max(from.x, to.x) + 0.01
                let y = min(from.y, to.y) - 0.01...max(from.y, to.y) + 0.01
                return x.contains(badge.place.x) && y.contains(badge.place.y)
            }
        }
        #expect(isOnLine)
        #expect(scene.cards.allSatisfy { !$0.frame.contains(badge.place) })
    }

    @Test func aPlannedKeyToATableElsewhereMarksItsColumn() throws {
        // `orders` is marked as well: a key belongs to its table.
        let scene = try self.scene(marked(tables: [Self.orders: .changed], keys: ["regions": .removed]))
        let card = try #require(scene.cards.first { $0.id == Self.orders })
        let row = try #require(card.rows.first { $0.name.string == "region_id" })
        #expect(scene.badges.contains { $0.mark == .removed && $0.place.y == row.name.middle })
        #expect(scene.badges.count == 2)
    }

    @Test func aColumnWithTwoReasonsHasOneMark() throws {
        let scene = try self.scene(marked(
            tables: [Self.orders: .changed], columns: ["orders.region_id": .changed], keys: ["regions": .added]
        ))
        #expect(scene.badges.map(\.mark) == [.changed, .changed])
    }

    @Test func aMarkedColumnIsListedThoughTheCardLeavesOthersOut() throws {
        func names(_ scene: DiagramScene) -> [String] {
            scene.cards.first { $0.id == Self.customers }?.rows.map(\.name.string) ?? []
        }
        let keys = CardContent(detail: .keys)
        let plain = try scene(Self.model, content: keys)
        #expect(names(plain) == ["id"])
        let plan = marked(tables: [Self.customers: .changed], columns: ["customers.note": .added])
        let planned = try scene(plan, content: keys)
        #expect(names(planned) == ["id", "note"])
        let some = try scene(plan, content: CardContent(detail: .keys, columns: [Self.customers: ["name"]]))
        #expect(names(some) == ["name", "note"])
        // Only names were asked for, and the mark of the table says it.
        let short = try scene(plan, content: CardContent(detail: .names))
        #expect(names(short).isEmpty && short.badges.map(\.mark) == [.changed])
    }

    private struct Pixels {
        let context: CGContext
        let zoom: CGFloat
        let center: CGPoint

        /// The colors in a square around a point of the scene, by how many
        /// pixels have them.
        func around(_ point: CGPoint, reach: CGFloat) -> [DiagramColor: Int] {
            guard let data = context.data else { return [:] }
            let middleX = Int(CGFloat(context.width) / 2 + (point.x - center.x) * 2 * zoom)
            let middleY = Int(CGFloat(context.height) / 2 + (point.y - center.y) * 2 * zoom)
            let span = Int(reach * 2)
            var counts: [DiagramColor: Int] = [:]
            for y in (middleY - span)...(middleY + span) where y >= 0 && y < context.height {
                for x in (middleX - span)...(middleX + span) where x >= 0 && x < context.width {
                    let pixel = data.advanced(by: y * context.bytesPerRow + 4 * x).assumingMemoryBound(to: UInt8.self)
                    let (red, green, blue) = (UInt32(pixel[0]), UInt32(pixel[1]), UInt32(pixel[2]))
                    counts[DiagramColor(red << 16 | green << 8 | blue), default: 0] += 1
                }
            }
            return counts
        }
    }

    private func pixels(of scene: DiagramScene, zoom: CGFloat, aids: DiagramAids? = nil) throws -> Pixels {
        let size = CGSize(width: scene.size.width * zoom + 80, height: scene.size.height * zoom + 80)
        let picture = try WindowPicture(scene, size: size, zoom: zoom, aids: aids)
        return Pixels(
            context: picture.context, zoom: zoom, center: CGPoint(x: scene.size.width / 2, y: scene.size.height / 2)
        )
    }

    /// Far away a card is only its name, and its mark is at the corner then.
    @Test(arguments: [0.2, 0.5, 1, 2] as [CGFloat], DiagramMark.allCases)
    func aMarkIsThereAtEveryZoom(zoom: CGFloat, mark: DiagramMark) throws {
        let scene = try self.scene(marked(tables: [Self.customers: mark]))
        let badge = try #require(scene.badges.first)
        let color = DiagramPalette.light.color(of: mark)
        for aids in [nil, DiagramAids(selected: .table(Self.orders))] {
            let drawn = try pixels(of: scene, zoom: zoom, aids: aids)
            let isFar = DiagramCloseness(zoom: zoom) == .names
            let place = try #require(isFar ? badge.corner : badge.place)
            #expect((drawn.around(place, reach: 6)[color] ?? 0) > 10)
        }
    }

    /// Of what is only dark or bright, each sign leaves a different amount.
    @Test func theSignsDifferWithoutColour() throws {
        var bright: [Int] = []
        for mark in DiagramMark.allCases {
            let scene = try self.scene(marked(tables: [Self.customers: mark]))
            let badge = try #require(scene.badges.first)
            let drawn = try pixels(of: scene, zoom: 2)
            // Inside the disc, where only the sign has the color of a card.
            bright.append(drawn.around(badge.place, reach: 5)[DiagramPalette.light.card] ?? 0)
        }
        #expect(Set(bright).count == DiagramMark.allCases.count)
        #expect(bright.allSatisfy { $0 > 0 })
    }
}
