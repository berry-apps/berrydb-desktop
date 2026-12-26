@testable import BerryCore
import BerryDriverKit
import BerryDriverMySQL
import Foundation
import SwiftUI
import Testing

@testable import BerryUI

@MainActor
@Suite("Pictures of the table designer", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct TableDesignerPictures {
    private static func read(_ name: String, _ type: String, default value: String? = nil) -> ColumnDesign {
        var column = ColumnDesign(name: name, type: type, isNullable: false, defaultValue: value)
        column.definition = ColumnDefinition(name: name, type: type, isNullable: false, defaultValue: value)
        return column
    }

    private static let goesWithLegacyCode = [
        ColumnDependent(column: "legacy_code", kind: .uniqueIndex, name: "orders_open_reference", outcome: .removed),
        ColumnDependent(column: "legacy_code", kind: .constraint, name: "orders_legacy_code_check", outcome: .removed),
    ]

    /// `orders` with edits that can run, and with `isBlocked` some that cannot.
    static func draft(isBlocked: Bool) -> TableDesignDraft {
        var id = read("id", "bigint")
        id.isPrimaryKey = true
        var gross = read("gross", "numeric(12,2)")
        gross.definition?.obstacle = .generated
        var index = IndexDesign(name: "orders_reference", columns: ["reference"], isUnique: true)
        if isBlocked { index.extras = ["NULLS NOT DISTINCT"] }
        var original = TableDesign(
            name: "orders", database: "shop",
            columns: [
                id, read("reference", "character varying(20)", default: "'new'::character varying"), read("total", "integer"),
                gross, read("legacy_code", "text"),
            ],
            indexes: [index],
            foreignKeys: []
        )
        original.dependents = goesWithLegacyCode
        let draft = TableDesignDraft(original)
        draft.design.columns[1].type = "character varying(80)"
        draft.design.columns[2].type = isBlocked ? "bigint" : "smallint"
        draft.design.columns.remove(at: 4)
        if isBlocked {
            draft.design.columns[3].type = "numeric(14,2)"
            draft.design.indexes[0].isUnique = false
        }
        return draft
    }

    func designer(
        _ draft: TableDesignDraft, driver: DriverID = .postgres, others: [String] = [], onAnother: (() -> Void)? = nil
    ) -> some View {
        TableDesignerSheet(
            draft: draft, review: { _, _ in nil }, onClose: {}, onCancel: {},
            alterReview: {
                AlterationReview(plan: TableAlteration(original: draft.original, edited: $0, driver: driver).plan)
            },
            referenceableTables: [], driver: driver, availableSchemas: ["shop"], others: others, onAnother: onAnother
        )
    }

    /// A key of two columns that changed what it does on delete, and a key
    /// that cannot be changed.
    private static func keys() -> TableDesignDraft {
        var pair = ForeignKeyDesign(column: "shop_id", referencedTable: "customers", referencedColumn: "shop_id")
        pair.constraintName = "orders_customer_of_the_same_shop_fkey"
        pair.pairs.append(.init(column: "customer_id", referencedColumn: "id"))
        var unread = ForeignKeyDesign(column: "carrier_id", referencedTable: "carriers", referencedColumn: "id")
        unread.onDelete = nil
        let original = TableDesign(
            name: "orders", database: "shop",
            columns: [read("shop_id", "bigint"), read("customer_id", "bigint"), read("carrier_id", "bigint")],
            foreignKeys: [pair, unread]
        )
        let draft = TableDesignDraft(original)
        draft.design.foreignKeys[0].onDelete = .cascade
        draft.design.foreignKeys[1].onUpdate = .cascade
        return draft
    }

    @Test func picturesOfKeys() async throws {
        for driver in [DriverID.postgres, .mysql] {
            let name = "designer-keys-\(driver.rawValue)"
            try await ViewSnapshot.write(name, size: CGSize(width: 1_000, height: 620), designer(Self.keys(), driver: driver))
            try await ViewSnapshot.write("\(name)-narrow", size: CGSize(width: 480, height: 420), designer(Self.keys(), driver: driver))
            // The narrowest pane, high enough for the keys below the columns.
            try await ViewSnapshot.write("\(name)-narrowest", size: CGSize(width: 320, height: 760), designer(Self.keys(), driver: driver))
        }
    }

    @Test func pictures() async throws {
        for isBlocked in [false, true] {
            let name = isBlocked ? "designer-blocked" : "designer-columns"
            try await ViewSnapshot.write(name, size: CGSize(width: 1_000, height: 620), designer(Self.draft(isBlocked: isBlocked)))
            try await ViewSnapshot.write(
                "\(name)-narrow", size: CGSize(width: 480, height: 420), designer(Self.draft(isBlocked: isBlocked))
            )
            // Two rows of panes beside the assistant, in the smallest window.
            try await ViewSnapshot.write(
                "\(name)-lowest", size: CGSize(width: 320, height: 190), designer(Self.draft(isBlocked: isBlocked))
            )
        }
    }

    /// Every kind of check and constraint, one check with an edit, and a
    /// table whose checks were not read.
    @Test func picturesOfConstraints() async throws {
        func draft(isRead: Bool) -> TableDesignDraft {
            var id = Self.read("id", "bigint")
            id.isPrimaryKey = true
            var key = IndexDesign(name: "orders_pkey", columns: ["id"], isUnique: true)
            key.constraint = IndexConstraint(kind: .primaryKey)
            var unique = IndexDesign(name: "orders_reference_key", columns: ["reference"], isUnique: true)
            unique.constraint = IndexConstraint(kind: .unique)
            var original = TableDesign(
                name: "orders", database: "shop", columns: [id, Self.read("reference", "text"), Self.read("total", "integer")],
                indexes: [key, unique]
            )
            original.keys = KeyFacts(primaryKey: KeySpec(name: "orders_pkey", columns: ["id"], isPrimary: true))
            var old = CheckDesign(name: "orders_total_or_reference_check", condition: "((total > 0) OR (reference IS NOT NULL))")
            old.extras = ["NOT VALID"]
            var hidden = CheckDesign(name: "orders_hidden_check")
            hidden.isRead = false
            original.checks = isRead ? [CheckDesign(name: "orders_total_check", condition: "(total > 0)"), old, hidden] : nil
            let draft = TableDesignDraft(original)
            draft.design.checks?[0].condition = "(total >= 0)"
            return draft
        }
        for (suffix, size) in [("", CGSize(width: 1_000, height: 720)), ("-narrow", CGSize(width: 480, height: 720))] {
            try await ViewSnapshot.write("designer-constraints\(suffix)", size: size, designer(draft(isRead: true)))
            try await ViewSnapshot.write("designer-checks-unread\(suffix)", size: size, designer(draft(isRead: false)))
        }
        // The narrowest pane, high enough for the checks below the columns.
        let narrowest = CGSize(width: 320, height: 900)
        try await ViewSnapshot.write("designer-constraints-narrowest", size: narrowest, designer(draft(isRead: true)))
    }

    /// Read-only mode turned on while the designer is open.
    @Test func pictureOnAReadOnlyConnection() async throws {
        let view = designer(Self.draft(isBlocked: false)).environment(\.isReadOnlyConnection, true)
        try await ViewSnapshot.write("designer-columns-readonly", size: CGSize(width: 1_000, height: 620), view)
    }

    /// A renamed table and a new one that refers to it, each with the other
    /// at hand, and the review of both.
    @Test func picturesOfSeveralTables() async throws {
        let original = TableDesign(name: "orders", database: "shop", columns: [Self.read("id", "bigint"), Self.read("note", "text")])
        let renamed = TableDesignDraft(original)
        renamed.design.name = "purchases"
        renamed.design.columns.append(ColumnDesign(name: "invoice_id", type: "bigint"))
        renamed.isReviewedTogether = true
        var id = ColumnDesign(name: "id", type: "bigint", isNullable: false)
        id.isPrimaryKey = true
        let start = TableDesign(name: "", database: "shop", columns: [id])
        let created = TableDesignDraft(start, createsTable: true)
        created.design.name = "invoices"
        created.design.columns.append(ColumnDesign(name: "purchase_id", type: "bigint"))
        created.design.foreignKeys = [ForeignKeyDesign(column: "purchase_id", referencedTable: "purchases", referencedColumn: "id")]

        let sizes = [("", CGSize(width: 1_000, height: 620)), ("-narrow", CGSize(width: 480, height: 420))]
        for (suffix, size) in sizes {
            try await ViewSnapshot.write("designer-rename\(suffix)", size: size, designer(renamed, others: ["invoices", "shipping_addresses"]))
            try await ViewSnapshot.write("designer-new\(suffix)", size: size, designer(created, others: ["purchases"], onAnother: {}))
        }

        let alteration = TableAlteration(
            original: SchemaDesign(tables: [original]), edited: SchemaDesign(tables: [renamed.design, created.design]), driver: .mysql
        )
        let statements = try alteration.plannedStatements(dialect: MySQLDialect())
        var notes: [Int: String] = [:]
        for (index, statement) in statements.enumerated() { notes[index] = statement.changes.first?.table.name }
        try await SQLiteGridFixture.with(["CREATE TABLE t (id INTEGER PRIMARY KEY)"]) { fixture in
            let model = ReviewChangesSheetModel(
                statements: statements, notes: notes, changesSchema: true, session: fixture.session
            ) { _ in nil }
            try await ViewSnapshot.write("designer-review", size: CGSize(width: 820, height: 600), ReviewChangesSheet(model: model))
        }
    }

    /// The review of a key that the server refuses after the old one is gone,
    /// and of a type that has the table written again.
    @Test func picturesOfWhatAReviewWarnsAbout() async throws {
        let table = "ALTER TABLE `shop`.`orders` "
        let drop = table + "DROP FOREIGN KEY `orders_customer_of_the_same_shop_fkey`"
        let add = table + "ADD CONSTRAINT `orders_customer_of_the_same_shop_fkey` FOREIGN KEY (`shop_id`, `customer_id`) "
            + "REFERENCES `customers` (`shop_id`, `id`) ON DELETE CASCADE"
        let refused = DriverError.queryFailed(
            message: "Cannot add or update a child row: a foreign key constraint fails (`shop`.`#sql-1_2a`, CONSTRAINT "
                + "`orders_customer_of_the_same_shop_fkey` FOREIGN KEY (`shop_id`, `customer_id`) REFERENCES `customers` (`shop_id`, `id`))",
            code: 1452
        )
        var failure = PartialApplyError(
            applied: [drop], failedStatement: add, notRun: [], total: 2,
            failedAt: StatementFailure(index: 1, line: nil, error: refused), failedMayBeApplied: false
        )
        failure.restoring = [add]
        let message = writeFailureMessage(failure, namingTheRest: true)
        let widened = #"ALTER TABLE "shop"."orders" ALTER COLUMN "total" TYPE bigint"#
        try await SQLiteGridFixture.with(["CREATE TABLE t (id INTEGER PRIMARY KEY)"]) { fixture in
            let size = CGSize(width: 820, height: 600)
            let key = ReviewChangesSheetModel(
                statements: [PlannedStatement(sql: drop, risks: [.foreignKeyGap]), PlannedStatement(sql: add)],
                changesSchema: true, session: fixture.session, keepsPart: { true }
            ) { _ in message }
            await key.commit()?.value
            #expect(key.error == message)
            try await ViewSnapshot.write("designer-review-refused", size: size, ReviewChangesSheet(model: key))
            let type = ReviewChangesSheetModel(
                statements: [PlannedStatement(sql: widened, risks: [.tableRewritten])], changesSchema: true, session: fixture.session
            ) { _ in nil }
            try await ViewSnapshot.write("designer-review-rewritten", size: size, ReviewChangesSheet(model: type))
            let uses = RemovedColumnUses(
                table: TableRef(database: "shop", name: "orders"), column: "legacy_code", dependents: Self.goesWithLegacyCode
            )
            let removal = PlannedStatement(
                sql: #"ALTER TABLE "shop"."orders" DROP COLUMN "legacy_code""#,
                risks: [.dataLoss(column: "legacy_code"), .columnUsed(uses)]
            )
            let column = ReviewChangesSheetModel(statements: [removal], changesSchema: true, session: fixture.session) { _ in nil }
            try await ViewSnapshot.write("designer-review-removed", size: size, ReviewChangesSheet(model: column))
            // The sheet itself is this wide and never narrower.
            let crowded = await ReviewChangesSheetModelTests.crowded(on: fixture.session)
            let own = CGSize(width: 720, height: 520)
            try await ViewSnapshot.write("designer-review-crowded", size: own, ReviewChangesSheet(model: crowded))
        }
    }
}
