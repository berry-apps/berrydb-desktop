import BerryCore
import BerryDriverKit
import BerryDriverPostgres
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryUI

/// The Import CSV tab as it looks, for a person to look at.
@MainActor
@Suite("CSV import pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct ImportCSVPictures {
    private static let wide = CGSize(width: 900, height: 640), narrow = CGSize(width: 520, height: 640)

    private func open(_ text: String, _ body: (ImportCSVModel) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ImportCSVPictures-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("customers.csv")
        try Data(text.utf8).write(to: url)
        let model = ImportCSVModel(driver: .postgres)
        model.open(url)
        await model.reading?.value
        try await body(model)
    }

    private func write(_ model: ImportCSVModel, _ name: String, size: CGSize = wide) async throws {
        let tables = [SchemaObject(kind: .table, name: "customers", database: "public")]
        try await ViewSnapshot.write(
            name, size: size,
            ImportCSVSheet(
                model: model, tables: tables, loadTarget: { _ in ImportTarget() }, schemas: ["audit", "public"],
                creation: { (try? $0.statements(driver: .postgres, dialect: PostgresDialect()).joined(separator: "\n")) ?? "" },
                onImport: {}, onClose: {}
            )
        )
    }

    private func choose(_ keys: [UniqueKey], in model: ImportCSVModel) async {
        let columns = ["id", "email", "name", "city"].map {
            ColumnInfo(name: $0, declaredType: "text", isNullable: $0 != "id", defaultValue: nil, isPrimaryKey: $0 == "id")
        }
        await model.choose(SchemaObject(kind: .table, name: "customers", database: "public"), target: { _ in
            ImportTarget(columns: columns, keys: keys, undoesRows: true)
        })
    }

    @Test func rowsThatAreThereAlready() async throws {
        let file = "id,email,name\n1,an@example.com,An\n2,binh@example.com,\n3,chi@example.com,Chi\n"
        try await open(file) { model in
            let keys = [UniqueKey(name: "customers_pkey", columns: ["id"]), UniqueKey(name: "customers_email", columns: ["email"])]
            await choose(keys, in: model)
            model.choose(way: .update)
            try await write(model, "csv-update")
            try await write(model, "csv-update-narrow", size: Self.narrow)
            model.choose(target: nil, for: 1)
            model.choose(way: .skip, key: keys[1])
            try await write(model, "csv-key-missing")
            model.choose(way: .update, key: keys[0])
            let (saved, save) = AsyncStream<Void>.makeStream()
            model.run { report in
                report(3)
                for await _ in saved {}
                return ImportOutcome(text: "", kind: .cancelled)
            }
            try await until { await model.rowsDone != nil }
            try await write(model, "csv-saving")
            save.finish()
            try await until { await !model.isRunning }
            model.choose(way: .replace)
            model.run { _ in ImportOutcome(text: "Rows deleted: 12. Rows added: 3.", kind: .done) }
            try await until { await model.outcome != nil }
            try await write(model, "csv-replace")
            await choose([], in: model)
            try await write(model, "csv-no-key")
        }
    }

    @Test func aNewTable() async throws {
        let file = "ID,Full name,Order,Zip,Price,Active,Since\n1,An,A-1,00123,12.50,true,2026-01-31\n2,,A-2,70000,3,false,2025-12-01\n"
        try await open(file) { model in
            model.chooseNewTable(schemas: ["audit", "public"])
            let table = try #require(model.newTable)
            await table.profiling?.value
            table.columns[0].isKey = true
            try await write(model, "csv-new-table")
            try await write(model, "csv-new-table-narrow", size: Self.narrow)
            table.columns[1].isNullable = false
            table.columns[4].chosenKind = .wholeNumber
            table.columns[2].isIncluded = false
            try await write(model, "csv-new-table-problems")
        }
        try await open(file) { model in
            model.chooseNewTable(schemas: ["audit", "public"])
            await model.newTable?.profiling?.value
            let left = SchemaObject(kind: .table, name: "customers")
            model.run { _ in ImportOutcome(text: "Import failed at line 3: refused", kind: .failed, leftTable: left) }
            try await until { await model.outcome != nil }
            try await write(model, "csv-new-table-left")
        }
    }
}
