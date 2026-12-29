import BerryCore
import BerryDiagram
import BerryDriverKit
import BerryStore
import Testing

@testable import BerryGraph

/// A relationship of several columns on its way from the stored schema to what
/// a person decides about it.
@Suite("Relationships over several columns")
struct JointRelationshipTests {
    private static let columns = ["tenant_id", "customer_id"]
    private static let orders = TableRef(database: "public", name: "orders")
    private static let target = RelationshipTarget(table: TableRef(database: "public", name: "customers"), columns: ["tenant_id", "id"])

    /// - Parameter customer: the column of `orders` that has the number.
    private static func shop(customer: String = "customer_id", _ views: [SchemaSnapshot.Object] = []) -> SchemaSnapshot {
        Compared.snapshot(.postgres, [
            Compared.table("customers", [Compared.column("tenant_id", key: true), Compared.column("id", key: true)]),
            Compared.table("orders", [Compared.column("id", key: true), Compared.column("tenant_id"), Compared.column(customer)]),
        ] + views)
    }

    private static func lines(_ snapshot: SchemaSnapshot, confirmed: [DiagramRelationship] = []) throws -> [DiagramRelationship] {
        var model = GraphReader.StoredDiagram(of: snapshot).model
        model.guesses = confirmed
        return try LikelyRelationships.find(in: model, views: snapshot.joinsOfViews)
    }

    @Test func aViewThatJoinsAllColumnsIsAReason() throws {
        func view(_ name: String, _ condition: String) -> SchemaSnapshot.Object {
            Compared.view(name, " SELECT o.id\n   FROM (public.orders o\n     JOIN public.customers c ON (\(condition)));")
        }
        let tenant = "(c.tenant_id = o.tenant_id)", number = "(c.id = o.buyer)"
        #expect(try Self.lines(Self.shop(customer: "buyer", [view("one", tenant), view("other", number)])).isEmpty)
        // One view with both, of a row each.
        let two = " SELECT o.id FROM ((public.orders o JOIN public.customers c ON (\(tenant))) JOIN public.customers b ON ((b.id = o.buyer)));"
        #expect(try Self.lines(Self.shop(customer: "buyer", [Compared.view("two", two), view("any", "\(tenant) OR \(number)")])).isEmpty)
        let found = try Self.lines(Self.shop(customer: "buyer", [view("whole", "(\(tenant) AND \(number))")]))
        #expect(found.map(\.constraint.pairs) == [[
            .init(column: "tenant_id", referencedColumn: "tenant_id"), .init(column: "buyer", referencedColumn: "id"),
        ]])
        #expect(found.map(\.evidence) == [DiagramEvidence(matchesName: false, views: ["public.whole"])])
    }

    /// Its first column alone refers to nothing, so a finding about that one
    /// would be wrong.
    @Test func itIsNoFindingAboutOneColumn() throws {
        #expect(try Self.lines(Self.shop()).count == 1)
        let found = try CatalogChecks.run(on: Self.shop(), dialect: nil, checks: [.likelyRelationship]).found
        #expect(found.isEmpty)
    }

    @Test func aDecisionIsAboutTheLineThatWasFound() throws {
        let snapshot = Self.shop(), store = try Annotated()
        let likely = try #require(try Self.lines(snapshot).first)
        #expect(likely.constraint.pairs.map(\.column) == Self.columns)
        func decide(_ decision: RelationshipDecisions.Decision) throws -> RelationshipDecisions {
            let earlier = RelationshipDecisions(try store.annotations.all(), engine: .postgres, collation: nil)
            let edits = earlier.edits(decision, Self.target, for: Self.columns, in: Annotated.place("orders").object)
            let conflicts = try store.annotations.confirm(edits, by: "An", seen: [:], at: Annotated.now)
            #expect(conflicts.isEmpty)
            return RelationshipDecisions(try store.annotations.all(), engine: .postgres, collation: nil)
        }
        let confirmed = try decide(.confirm).relationships(in: snapshot)
        #expect(confirmed.map(\.id) == [likely.id])
        #expect(try Self.lines(snapshot, confirmed: confirmed).isEmpty)
        let rejected = try decide(.reject)
        #expect(rejected.isRejected(Self.target, for: Self.columns, in: Self.orders) && rejected.relationships(in: snapshot).isEmpty)
    }

    @Test func itsRowsCanBeRead() throws {
        let line = try #require(try Self.lines(Self.shop()).first)
        let reading = try #require(RelationshipCheck.reading(of: line.constraint, in: Self.shop()))
        #expect(reading.measures == [
            .rows, .filled("tenant_id"), .filled("customer_id"),
            .withoutParent(ParentKey(columns: Self.columns, parent: Self.target.table, key: Self.target.columns)),
        ])
    }
}
