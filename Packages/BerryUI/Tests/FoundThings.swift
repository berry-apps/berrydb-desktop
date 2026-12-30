import BerryDriverKit
import BerryStore
import Foundation

@testable import BerryGraph
@testable import BerryUI

/// Findings and reports for tests of the screen that shows them.
enum FoundThings {
    static let day = Date(timeIntervalSince1970: 1_797_000_000)
    static let longName = "customer_order_line_item_allocation_history_archive_of_all_regions_2019_to_2026"

    static func table(_ name: String, in schema: String? = "shop") -> SchemaObjectKey {
        SchemaObjectKey(database: schema, name: name, kind: "table")
    }

    private static func finding(
        _ place: SchemaAnnotation.Place, _ detail: Finding.Detail, count: Evidence.Count = .exact, source: Evidence.Source = .catalog,
        mark: String? = nil, sql: String? = nil
    ) -> Finding {
        Finding(
            place: place, detail: detail, evidence: Evidence(count: count, source: source, readAt: day), mark: mark, suggestedSQL: sql,
            suggestedFor: .postgres
        )
    }

    private static func place(_ name: String, _ column: String? = nil, in schema: String? = "shop") -> SchemaAnnotation.Place {
        SchemaAnnotation.Place(object: table(name, in: schema), column: column)
    }

    static func withoutKey(_ name: String, in schema: String? = "shop") -> Finding {
        finding(place(name, in: schema), .noPrimaryKey(uniqueKey: nil, isEveryColumnNullable: false), mark: "a")
    }

    static func nearLimit(_ name: String, share: Double = 0.91) -> Finding {
        finding(place(name, "id"), .keyNearLimit(type: "integer", last: Decimal(Int64((2_147_483_647 * share).rounded(.up))), limit: 2_147_483_647, share: share, isCycling: false))
    }

    static func likely(_ name: String, _ column: String, to target: String) -> Finding {
        finding(
            place(name, column), .likelyRelationship(target: TableRef(database: "shop", name: target), column: "id"), count: .estimate,
            source: .names
        )
    }

    static func circle(_ names: [String]) -> Finding {
        finding(place(names[0]), .referenceCycle(names.map { TableRef(database: "shop", name: $0) }))
    }

    static func repeated(_ index: String, of name: String, by other: String) -> Finding {
        finding(
            .index(index, of: table(name)), .indexRepeated(by: other, isSame: true), mark: "a", sql: "DROP INDEX \"shop\".\"\(index)\""
        )
    }

    static func answered(
        _ finding: Finding, _ text: String, setAside: Bool = false, isChanged: Bool? = false, rise: LimitRise? = nil
    ) -> FindingsReport.Item {
        let entry = SchemaAnnotation(
            place: finding.place, field: .finding(finding.check), value: text, state: setAside ? .dismissed : .confirmed, source: .person,
            author: "Ann", changedAt: day
        )
        let answer = FindingAnswer(entry: entry, status: setAside ? .setAside : .answered, isChanged: isChanged, rise: rise)
        return FindingsReport.Item(finding: finding, answer: answer)
    }

    /// What `Ann` said `column` of a table refers to, or does not.
    static func decision(_ name: String, _ column: String, _ target: String, confirmed: Bool) -> SchemaAnnotation {
        SchemaAnnotation(
            place: place(name, column), field: confirmed ? .refersTo : .refersNotTo, value: "shop.\(target) (id)",
            state: confirmed ? .confirmed : .dismissed, source: .person, author: "Ann", changedAt: day
        )
    }

    static func decided(_ entries: [SchemaAnnotation], in schema: SchemaSnapshot) -> DecidedRelationships {
        DecidedRelationships(RelationshipDecisions(entries, engine: schema.engine, collation: nil), in: schema)
    }

    /// `customers`, and `orders` with a column for it.
    static let shop: SchemaSnapshot = {
        typealias Column = SchemaDefinition.Column
        func object(_ name: String, _ columns: [Column]) -> SchemaSnapshot.Object {
            SchemaSnapshot.Object(key: table(name), definition: SchemaDefinition(columns: columns, indexes: []), rules: TableRules())
        }
        let id = Column(name: "id", type: "integer", nullable: false, defaultValue: nil, primaryKey: true)
        let customer = Column(name: "customer", type: "integer", nullable: true, defaultValue: nil, primaryKey: false)
        return SchemaSnapshot(
            engine: .postgres, version: "17", readAt: day, schemas: ["shop"],
            objects: [object("customers", [id]), object("orders", [id, customer])], facts: CatalogFacts(database: "shop", collation: nil, seesEverything: true)
        )
    }()

    static let checks = Finding.Group.allCases.flatMap(\.checks)

    /// All checks ran but for those in `gaps` that name no number of tables.
    static func report(
        _ items: [FindingsReport.Item], pending: [Finding.Check] = [], gaps: [FindingGap] = [],
        noLongerFound: [(entry: SchemaAnnotation, candidate: Finding?)] = [], waiting: IndexesWaiting? = nil, statistics: Date? = day,
        seesEverything: Bool? = nil, schemas: [String]? = nil, decided: Int = 0, relationships: DecidedRelationships? = nil
    ) -> FindingsReport {
        let left = Set(pending).union(gaps.filter { $0.tables == nil }.map(\.check))
        return FindingsReport(
            items: items, ran: checks.filter { !left.contains($0) }, pending: pending, gaps: gaps, noLongerFound: noLongerFound,
            decided: decided, relationships: relationships, waiting: waiting, schemaReadAt: day, statisticsReadAt: statistics, seesEverything: seesEverything, schemas: schemas
        )
    }

    static func report(
        _ findings: [Finding], gaps: [FindingGap] = [], statistics: Date? = day, seesEverything: Bool? = nil
    ) -> FindingsReport {
        report(findings.map { FindingsReport.Item(finding: $0) }, gaps: gaps, statistics: statistics, seesEverything: seesEverything)
    }

    /// What the engine has no numbers for.
    static let sqliteGaps = [Finding.Check.keyNearLimit, .oldTransactionIDs, .constraintOff, .constraintUnchecked, .indexBroken, .indexIdle, .upkeepBehind]
        .map { FindingGap(check: $0, reason: .engineHasNone) }

    static let query = Insight(
        id: "query.full_scan.orders", severity: .warning, category: .query, title: "Full table scan on orders",
        detail: "2 recent queries read all of orders without using an index (per EXPLAIN).", targetName: "orders",
        exampleSQL: "SELECT * FROM orders WHERE status = 'open'"
    )
}
