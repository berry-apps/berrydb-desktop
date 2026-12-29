import BerryDriverKit
import BerryDriverPostgres
import BerryGraph
import Foundation
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

/// The review of a schema change with its notes, before and after a check.
@MainActor
@Suite("Pictures of a schema review", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct SchemaReviewPictures {
    private static let orders = TableRef(database: "shop", name: "orders")

    private static func statements() -> [PlannedStatement] {
        let index = IndexSpec(name: "orders_reference", columns: ["shop_id", "reference"], isUnique: true)
        let key = ForeignKeySpec(constraintName: "orders_customer_fkey", column: "customer_id", referencedTable: "customers", referencedColumn: "id")
        return [
            PlannedStatement(
                sql: #"ALTER TABLE "shop"."orders" DROP COLUMN "legacy_code""#,
                changes: [.dropColumn(orders, ColumnSpec(name: "legacy_code", type: "text"))]
            ),
            PlannedStatement(
                sql: #"CREATE UNIQUE INDEX "orders_reference" ON "shop"."orders" ("shop_id", "reference")"#,
                changes: [.createIndex(orders, index)]
            ),
            PlannedStatement(
                sql: #"ALTER TABLE "shop"."orders" ADD CONSTRAINT "orders_customer_fkey" FOREIGN KEY ("customer_id") REFERENCES "customers" ("id")"#,
                changes: [.addForeignKey(orders, key)]
            ),
        ]
    }

    private static func details(isKnown: Bool) -> SchemaReviewDetails {
        var reach = SchemaReach()
        var facts = SchemaFacts()
        if isKnown {
            reach.isSchemaRead = true
            reach.views = [TableRef(database: "shop", name: "open_orders"), TableRef(database: "reports", name: "orders_by_month")]
            reach.unreadViews = 1
            let shop = ListedRoutines.catalog(ListedRoutines.shop, views: ListedRoutines.views).using(orders)
            reach.routines = RoutineReach(
                of: [PlannedStatement(sql: "x", changes: [.dropColumn(orders, ColumnSpec(name: "total", type: "numeric"))])],
                users: RoutineReach.User.all(in: shop, of: orders),
                canBeMissing: shop.canBeMissing, searched: shop.searched, listGaps: [], views: reach.views, driver: .postgres
            )
            reach.routines?.readAt = shop.readAt
            reach.queries = (1...7).map { "SELECT legacy_code, total FROM shop.orders WHERE shop_id = \($0) ORDER BY total DESC LIMIT 50" }
            let use = SchemaFacts.Use(sessions: 2, oldest: .seconds(754))
            facts = SchemaFacts(tables: [orders: .init(rows: 1_284_000, bytes: 734_003_200, use: use)], replicas: 1)
        }
        let version = isKnown ? "17.2" : nil
        return SchemaReviewDetails(
            statements: statements(), driver: .postgres, dialect: PostgresDialect(),
            sources: .init(
                version: { version }, facts: { _, _ in facts }, reach: { _ in reach },
                check: { requirement, _ in
                    if case .unique = requirement.rule { return .found }
                    return .notChecked(.tookTooLong)
                },
                open: { _ in }
            )
        )
    }

    /// Twelve warnings, which must leave room for the statements and Commit.
    @Test func pictureOfManyWarnings() async throws {
        let statements = (1...6).map { number -> PlannedStatement in
            let column = "legacy_code_\(number)"
            let uses = RemovedColumnUses(table: Self.orders, column: column, dependents: [
                ColumnDependent(column: column, kind: .index, name: "orders_\(column)_idx", outcome: .removed),
                ColumnDependent(column: column, kind: .other, name: "view shop.open_orders_\(number)", outcome: .refused),
            ])
            return PlannedStatement(
                sql: "ALTER TABLE \"shop\".\"orders\" DROP COLUMN \"\(column)\"", risks: [.columnUsed(uses)],
                changes: [.dropColumn(Self.orders, ColumnSpec(name: column, type: "text"))]
            )
        }
        try await SQLiteGridFixture.with(["CREATE TABLE t (id INTEGER PRIMARY KEY)"]) { fixture in
            let model = ReviewChangesSheetModel(statements: statements, changesSchema: true, session: fixture.session) { _ in nil }
            #expect(model.warnings.count >= 12)
            let sheet = ReviewChangesSheet(model: model)
            try await ViewSnapshot.write("schema-review-many-warnings", size: CGSize(width: 820, height: 600), sheet)
        }
    }

    @Test func pictures() async throws {
        try await SQLiteGridFixture.with(["CREATE TABLE t (id INTEGER PRIMARY KEY)"]) { fixture in
            for (name, isKnown) in [("schema-review", true), ("schema-review-unknown", false)] {
                let details = Self.details(isKnown: isKnown)
                await details.load()
                let model = ReviewChangesSheetModel(
                    statements: Self.statements(), changesSchema: true, details: details, session: fixture.session
                ) { _ in nil }
                let size = CGSize(width: 820, height: 600)
                try await ViewSnapshot.write(name, size: size, ReviewChangesSheet(model: model))
                await details.check()?.value
                try await ViewSnapshot.write("\(name)-checked", size: size, ReviewChangesSheet(model: model))
                // Below the statements, where the sheet has to be scrolled.
                for width in [720, 400] {
                    let section = SchemaReviewSection(details: details)
                    try await ViewSnapshot.write("\(name)-section-\(width)", size: CGSize(width: width, height: 560), section)
                }
            }
        }
    }

    /// A table of a SQLite file that has to be copied, as the designer reviews
    /// it: the settings, the steps and the warnings before them.
    @Test func pictureOfACopiedTable() async throws {
        let setup = [
            "CREATE TABLE orders (id INTEGER PRIMARY KEY AUTOINCREMENT, code TEXT, total INT CHECK (total >= 0))",
            "CREATE UNIQUE INDEX orders_code ON orders (code)", "INSERT INTO orders (code, total) VALUES ('7', 1), ('8', 2)",
            "CREATE TABLE lines (id INTEGER PRIMARY KEY, order_id INT REFERENCES orders (id))",
        ]
        try await SQLiteGridFixture.with(setup) { fixture in
            let table = TableRef(name: "orders")
            let original = try await TableDesign.load(table, from: fixture.session.introspector)
            var edited = original
            let place = try #require(edited.columns.firstIndex { $0.name == "code" })
            edited.columns[place].type = "INTEGER"
            let change = TableAlteration(original: original, edited: edited, driver: .sqlite)
            let planned = try change.plannedStatements(dialect: SQLiteDialect())
            #expect(SchemaReviewText.copiesTable(planned))
            let facts = SchemaFacts(tables: [table: .init(rows: 2, isCounted: true, storage: "delete")])
            let details = SchemaReviewDetails(
                statements: planned, driver: .sqlite, dialect: SQLiteDialect(),
                sources: .init(
                    version: { "3.54.0" }, facts: { _, _ in facts }, reach: { _ in SchemaReach() },
                    check: { _, _ in .noneFound }, open: { _ in }
                )
            )
            await details.load()
            let model = ReviewChangesSheetModel(
                statements: planned, changesSchema: true, details: details, session: fixture.session
            ) { _ in nil }
            let size = CGSize(width: 820, height: 600)
            try await ViewSnapshot.write("schema-review-copied-table", size: size, ReviewChangesSheet(model: model))
        }
    }

    /// The option above the statements, in both positions.
    @Test func picturesOfTheOption() async throws {
        let table = Self.orders
        let build = SchemaChange.createIndex(table, IndexSpec(name: "orders_total", columns: ["total"]))
        let usual = PlannedStatement(sql: "CREATE INDEX \"orders_total\" ON \"shop\".\"orders\" (\"total\")", changes: [build])
        let gentle = [
            PlannedStatement(sql: "SET lock_timeout = '0s'", online: .noLockLimit),
            PlannedStatement(
                sql: "CREATE INDEX CONCURRENTLY \"orders_total\" ON \"shop\".\"orders\" (\"total\")", changes: [build],
                online: .concurrentIndex(TableRef(database: "shop", name: "orders_total"))
            ),
        ]
        try await SQLiteGridFixture.with(["CREATE TABLE t (id INTEGER PRIMARY KEY)"]) { fixture in
            for isOn in [true, false] {
                let choice = ReviewChangesSheetModel.OnlineChoice(change: .postgres, isOn: isOn) { isOnline in
                    ReviewChangesSheetModel.Content(statements: isOnline ? gentle : [usual]) { _ in nil }
                }
                let model = ReviewChangesSheetModel(choice: choice, session: fixture.session)
                try await ViewSnapshot.write(
                    "schema-review-online-\(isOn ? "on" : "off")", size: CGSize(width: 820, height: 600), ReviewChangesSheet(model: model)
                )
            }
        }
    }
}
