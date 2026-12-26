import BerryDriverKit
import BerryStore
import Foundation
import SwiftUI
import Testing

@testable import BerryGraph
@testable import BerryUI

/// Every state of the schema comparison, for a person to look at.
@MainActor
@Suite("Schema comparison pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct SchemaComparePictures {
    private static let wide = CGSize(width: 1_100, height: 700)
    private static let narrow = CGSize(width: 620, height: 420)

    private let dev = ComparedShops.profile("Shop development"), staging = ComparedShops.profile("Shop staging")

    private func makeModel(
        twice: Bool = false, hasTarget: Bool = true, _ read: @escaping SchemaCompareModel.Read
    ) -> SchemaCompareModel {
        let all = [dev, staging]
        let model = SchemaCompareModel(source: dev.id, profiles: { all }, storedSchemas: { _ in ["archive", "public"] }, read: read)
        if hasTarget { model.choose(twice ? dev.id : staging.id, for: .target) }
        return model
    }

    private func write(
        _ name: String, size: CGSize = wide, _ model: SchemaCompareModel, selecting table: String? = nil, compares: Bool = true
    ) async throws {
        if compares {
            model.compare()
            let deadline = ContinuousClock.now + .seconds(240)
            while model.isRunning, model.progress.isEmpty {
                guard ContinuousClock.now < deadline else {
                    Issue.record("no result for \(name)")
                    return
                }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        if let table { model.selectedID = SchemaObjectKey(database: "public", name: table, kind: "table") }
        try await ViewSnapshot.write(name, size: size, settle: .milliseconds(400), SchemaCompareView(model: model, onClose: {}))
        model.cancel()
    }

    private var shops: (source: SchemaSnapshot, target: SchemaSnapshot) {
        func orders(_ total: String, _ condition: String) -> SchemaSnapshot.Object {
            var index = TableRules.Index(name: "orders_total", method: "btree", isUnique: false, parts: [.init("total", options: "DESC")])
            index.filter = condition
            return ComparedShops.table("orders", [("id", "bigint"), ("customer_id", "bigint"), ("total", total)], rules: TableRules(
                constraints: [.init(name: "positive", kind: .check, definition: "CHECK (\(condition))")], indexes: [index]
            ))
        }
        let view = { (query: String) in
            SchemaSnapshot.Object(
                key: SchemaObjectKey(database: "public", name: "open_orders", kind: "view"),
                definition: SchemaDefinition(columns: [], indexes: []), rules: TableRules(viewText: query)
            )
        }
        let products = ComparedShops.table("products", [("id", "bigint"), ("title", "text")])
        let source = [
            ComparedShops.table("coupons", [("id", "bigint"), ("code", "text")]),
            ComparedShops.table("customers", [("id", "bigint"), ("email", "text")]), orders("numeric(10,2)", "(total > 0)"), products,
            ComparedShops.table("payroll", [("id", "bigint")]), view("SELECT id FROM orders WHERE total > 0"),
        ]
        let target = [
            ComparedShops.table("customers", [("id", "bigint"), ("email_address", "text")]), orders("numeric(12,2)", "(total >= 0)"), products,
            ComparedShops.table("payroll", [], unread: .refused("permission denied for table payroll")),
            ComparedShops.table("audit_log_of_every_change_made_by_an_operator", [("id", "bigint")]),
            view("SELECT id FROM orders WHERE total > 0 AND NOT is_paid"),
        ]
        return (ComparedShops.snapshot(source), ComparedShops.snapshot(target, version: "16.9"))
    }

    @Test func everyState() async throws {
        let shops = self.shops
        try await write("compare-start", makeModel { _, _, _ in shops }, compares: false)
        try await write("compare-start-narrow", size: Self.narrow, makeModel { _, _, _ in shops }, compares: false)
        // The database is named on one side only.
        for (name, size) in [("compare-one-side", Self.wide), ("compare-one-side-narrow", Self.narrow)] {
            try await write(name, size: size, makeModel(hasTarget: false) { _, _, _ in shops }, compares: false)
        }
        try await write("compare-same-database", makeModel(twice: true) { _, _, _ in shops }, compares: false)
        try await write("compare-reading", makeModel { _, _, report in
            report(.source, .init(done: 400, total: 3_210))
            try await Task.sleep(for: .seconds(600))
            return shops
        })
        try await write("compare-failed", makeModel { _, _, _ in
            throw SchemaSidesReader.SideFailure(side: .target, error: DriverError.connectionLost("The server closed the connection."))
        })
        try await write("compare-equal", makeModel { _, _, _ in (shops.source, shops.source) })
        for (name, size) in [("compare-result", Self.wide), ("compare-result-narrow", Self.narrow)] {
            for table in ["orders", "customers", "coupons"] {
                try await write("\(name)-\(table)", size: size, makeModel { _, _, _ in shops }, selecting: table)
            }
        }
        let hidden = makeModel { _, _, _ in shops }
        hidden.filter = .notCompared
        try await write("compare-not-read", hidden, selecting: "payroll")
        let views = makeModel { _, _, _ in shops }
        views.kinds = .views
        try await write("compare-view", views)

        try await write("compare-failed-narrow", size: Self.narrow, makeModel { _, _, _ in
            throw SchemaSidesReader.SideFailure(side: .source, error: DriverError.connectionLost("The server closed the connection."))
        })
        for (name, size) in [("compare-ignored", Self.wide), ("compare-ignored-narrow", Self.narrow)] {
            let model = makeModel { _, _, _ in shops }
            for difference in SchemaComparison.Ignorable.allCases { model.setIgnored(difference, true) }
            try await write(name, size: size, model, selecting: "orders")
        }

        let many = (0..<5_000).map { ComparedShops.table(String(format: "table_%04d", $0), [("id", "bigint")]) }
        let half = Array(many.enumerated().filter { $0.offset.isMultiple(of: 2) }.map(\.element))
        try await write("compare-large", makeModel { _, _, _ in (ComparedShops.snapshot(many), ComparedShops.snapshot(half)) })
    }

    /// Equal as far as it can be told: other rights, another default collation,
    /// a table that was not read.
    @Test func everyDoubt() async throws {
        func side(_ engine: SchemaSnapshot.Engine, _ collation: String, seesEverything: Bool, isRead: Bool = true) -> SchemaSnapshot {
            let payroll = ComparedShops.table("payroll", [("id", "bigint")], unread: isRead ? nil : .refused("permission denied for table payroll"))
            return SchemaSnapshot(
                engine: engine, version: "17.2", readAt: Date(timeIntervalSince1970: 0), schemas: ["public"],
                objects: [ComparedShops.table("orders", [("id", "bigint")]), payroll],
                facts: CatalogFacts(database: "shop", collation: collation, seesEverything: seesEverything)
            )
        }
        let collations = (
            source: side(.postgres, "C", seesEverything: true), target: side(.postgres, "en_US.UTF-8", seesEverything: true, isRead: false)
        )
        let rights = (source: side(.mysql, "C", seesEverything: false), target: side(.mysql, "C", seesEverything: false))
        for (name, size) in [("wide", Self.wide), ("narrow", Self.narrow)] {
            try await write("compare-doubts-\(name)", size: size, makeModel { _, _, _ in collations })
            try await write("compare-rights-\(name)", size: size, makeModel { _, _, _ in rights })
        }
    }

    /// A date, a file, what they do not hold, and saving a file.
    @Test func everySideThatIsNoServer() async throws {
        let shops = self.shops
        let (from, to) = (Date(timeIntervalSince1970: 1_790_000_000), Date(timeIntervalSince1970: 1_797_000_000))
        var past = SchemaSnapshot(
            engine: .postgres, version: "", readAt: to, schemas: ["public"],
            objects: shops.source.objects.map { object in
                var old = SchemaSnapshot.Object(key: object.key, definition: object.definition, rules: TableRules())
                old.unrecorded = ["columns", "constraints", "indexes", "key_rules", "options"]
                return old
            }, facts: nil
        )
        past.origin = .history
        past.limitedTo = ["public"]
        let recorded = past
        let copy = try SchemaSideFile(name: "shop-of-the-last-release.berryschema.json", data: SchemaFile.data(of: shops.source))
        func model(_ origin: SchemaSideOrigin, spans: RecordedSchemaSpan?) async -> SchemaCompareModel {
            let all = [dev, staging]
            let sources = SchemaSideSources(span: { _ in spans })
            let model = SchemaCompareModel(
                source: dev.id, profiles: { all }, storedSchemas: { _ in ["public"] }, sources: sources,
                read: { _, _, _ in (origin.file?.snapshot ?? recorded, shops.target) }
            )
            await sources.loadSpan(of: dev.id)
            model.put(.init(profileID: origin.file == nil ? dev.id : nil, origin: origin), on: .source)
            model.choose(dev.id, for: .target)
            return model
        }
        let span = RecordedSchemaSpan(from: from, to: to)
        for (name, size) in [("wide", Self.wide), ("narrow", Self.narrow)] {
            try await write("compare-past-\(name)", size: size, model(.recorded(at: to), spans: span), selecting: "customers")
            try await write("compare-past-unrecorded-\(name)", size: size, model(.recorded(at: to), spans: span), selecting: "products")
            let early = await model(.recorded(at: from.addingTimeInterval(-864_000)), spans: span)
            try await write("compare-past-early-\(name)", size: size, early, compares: false)
            try await write("compare-past-empty-\(name)", size: size, model(.recorded(at: to), spans: nil), compares: false)
            try await write("compare-file-\(name)", size: size, model(.file(copy: copy), spans: span), selecting: "customers")
            let refused = await model(.now, spans: span)
            refused.sources.fileFailures[.source] = SchemaCompareText.reason(SchemaFile.Failure.newerVersion(2))
            try await write("compare-file-refused-\(name)", size: size, refused, compares: false)
        }
    }
}
