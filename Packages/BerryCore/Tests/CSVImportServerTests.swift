import BerryDriverDynamoDB
import BerryDriverKit
import BerryDriverLibSQL
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// A file is imported on the engines whose statements differ most from the
/// SQL servers', which `GridSaveServerTests` covers: what is stored, and what
/// stays when the import ends early.
private enum CSVImportCheck {
    static func rows(_ sql: String, on session: Session) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }

    /// Imports `text` as a file, `id` and `v` into columns of those names,
    /// and stops after `limit` rows.
    static func importing(
        _ text: String, stoppingAfter limit: Int = .max, batchSize: Int? = nil, into table: TableRef, on session: Session
    ) async throws -> CSVImporter.Result {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("berry-\(UUID().uuidString).csv")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(text.utf8).write(to: url)
        let file = try CSVFile(contentsOf: url)
        return try await Task {
            try await CSVImporter.import(
                records: file.rows(hasHeader: true, removesFormulaProtection: false), into: table,
                mapping: [
                    .init(csvIndex: 0, tableColumn: "id", emptyFields: .text),
                    .init(csvIndex: 1, tableColumn: "v", emptyFields: .asWritten),
                ],
                nullMarker: CSVFile.usualNullMarker, batchSize: batchSize, on: session,
                onProgress: { count in if count >= limit { withUnsafeCurrentTask { $0?.cancel() } } }
            )
        }.value
    }

    static let file = "id,v\r\nk1,\"Ấn, 👍\"\r\nk2,\r\nk3,\"\"\r\nk4,\\N\r\n"
    static let stored: [[BerryValue]] = [
        [.text("k1"), .text("Ấn, 👍")], [.text("k2"), .null], [.text("k3"), .text("")], [.text("k4"), .null],
    ]

    /// On an engine with transactions.
    static func check(_ config: ConnectionConfig) async throws {
        try await GridFilterCheck.withTable(config, type: "TEXT, id TEXT PRIMARY KEY") { session, table in
            let count = "SELECT COUNT(*) FROM \(table.name)"
            let before = try await rows(count, on: session)
            await #expect(throws: CancellationError.self) {
                try await importing(file, stoppingAfter: 2, batchSize: 2, into: table, on: session)
            }
            #expect(try await rows(count, on: session) == before)
            #expect(try await importing(file, into: table, on: session) == .init(insertedRows: 4, failure: nil))
            #expect(try await rows("SELECT id, v FROM \(table.name) WHERE id IS NOT NULL ORDER BY id", on: session) == stored)
        }
    }
}

@Suite("CSV file into SQLite")
struct SQLiteCSVImportTests {
    @Test func aFileIsStoredAsShownOrNotAtAll() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        try await CSVImportCheck.check(.sqlite(path: ":memory:"))
    }
}

@Suite("CSV file into libSQL", .enabled(if: LibSQLTestServer.libsql != nil))
struct LibSQLCSVImportTests {
    @Test func aFileIsStoredAsShownOrNotAtAll() async throws {
        DriverRegistry.register(LibSQLDriver.self)
        let server = try #require(LibSQLTestServer.libsql)
        try await CSVImportCheck.check(.libsql(
            host: "http://\(server.host):\(server.port)", port: server.port, authToken: server.authToken, tlsMode: .disable
        ))
    }
}

@Suite("CSV file into DynamoDB", .enabled(if: DynamoDBTestServer.dynamodb != nil))
struct DynamoDBCSVImportTests {
    @Test func aFileIsStoredAndAnEarlyEndSaysWhatStays() async throws {
        try await DynamoDBGridFilterTests().withTable { session, table in
            func stored(_ id: String) async throws -> [[BerryValue]] {
                try await CSVImportCheck.rows("SELECT \"id\", \"v\" FROM \"\(table.name)\" WHERE \"id\" = '\(id)'", on: session)
            }
            #expect(try await CSVImportCheck.importing(CSVImportCheck.file, into: table, on: session)
                == .init(insertedRows: 4, failure: nil))
            for row in CSVImportCheck.stored { #expect(try await stored(row[0].displayString ?? "") == [row]) }

            let stopped = try await CSVImportCheck.importing("id,v\nl1,a\nl2,b\nl3,c\n", stoppingAfter: 2, into: table, on: session)
            #expect(stopped.insertedRows == 2)
            #expect(stopped.failure?.cause == .stopped)
            #expect(try await stored("l2").count == 1)
            #expect(try await stored("l3").isEmpty)

            // The key is taken.
            let refused = try await CSVImportCheck.importing("id,v\nm1,a\nk1,b\nm2,c\n", into: table, on: session)
            #expect(refused.insertedRows == 1)
            #expect(refused.failure?.line == 3)
            #expect(refused.failure?.cause == .failed)
            #expect(try await stored("m1").count == 1)
            #expect(try await stored("m2").isEmpty)
        }
    }
}
