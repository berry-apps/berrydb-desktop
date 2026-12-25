import BerryCore
import BerryDriverKit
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

    /// `orders` with edits that can run, and with `isBlocked` some that cannot.
    private static func draft(isBlocked: Bool) -> TableDesignDraft {
        var id = read("id", "bigint")
        id.isPrimaryKey = true
        var gross = read("gross", "numeric(12,2)")
        gross.definition?.obstacle = .generated
        let original = TableDesign(
            name: "orders", database: "shop",
            columns: [
                id, read("reference", "character varying(20)", default: "'new'::character varying"), read("total", "integer"),
                gross, read("legacy_code", "text"),
            ],
            indexes: [IndexDesign(name: "orders_reference", columns: ["reference"], isUnique: true)],
            foreignKeys: []
        )
        let draft = TableDesignDraft(original)
        draft.design.columns[1].type = "character varying(80)"
        draft.design.columns[2].type = "smallint"
        draft.design.columns.remove(at: 4)
        if isBlocked { draft.design.columns[3].type = "numeric(14,2)" }
        return draft
    }

    private func designer(_ draft: TableDesignDraft, driver: DriverID = .postgres) -> some View {
        TableDesignerSheet(
            draft: draft, review: { _, _ in nil }, onClose: {}, onCancel: {},
            alterReview: {
                AlterationReview(plan: TableAlteration(original: draft.original, edited: $0, driver: driver).plan)
            },
            referenceableTables: [], driver: driver, availableSchemas: ["shop"]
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
        }
    }

    @Test func pictures() async throws {
        for isBlocked in [false, true] {
            let name = isBlocked ? "designer-blocked" : "designer-columns"
            try await ViewSnapshot.write(name, size: CGSize(width: 1_000, height: 620), designer(Self.draft(isBlocked: isBlocked)))
            try await ViewSnapshot.write(
                "\(name)-narrow", size: CGSize(width: 480, height: 420), designer(Self.draft(isBlocked: isBlocked))
            )
        }
    }
}
