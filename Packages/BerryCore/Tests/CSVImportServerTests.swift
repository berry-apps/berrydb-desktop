import BerryDriverDynamoDB
import BerryDriverKit
import BerryDriverLibSQL
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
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

    /// A statement of 1000 rows is refused for two of them, and the first is
    /// named. `value` does not fit the column `v`; without one both rows have a
    /// key that is there already.
    static func findsTheRefusedRow(
        _ config: ConnectionConfig, value: String? = nil, key: String = "PRIMARY KEY"
    ) async throws {
        try await GridFilterCheck.withTable(config, type: "VARCHAR(20)") { session, table in
            try await GridFilterCheck.run("DROP TABLE \(table.name)", on: session)
            try await GridFilterCheck.run("CREATE TABLE \(table.name) (id INT NOT NULL \(key), v INT)", on: session)
            try await GridFilterCheck.run("INSERT INTO \(table.name) (id) VALUES (5000)", on: session)
            for place in [1, 501, 618, 999] {
                let lines = (1...1_000).map { row in
                    guard row == place || row == 1_000 else { return "\(row),1" }
                    return value.map { "\(row),\($0)" } ?? "5000,1"
                }
                let file = "id,v\n" + lines.joined(separator: "\n") + "\n"
                let result = try await importing(file, batchSize: 1_000, into: table, on: session)
                #expect(result.insertedRows == 0 && result.failure?.line == place + 1 && result.failure?.lastLine == place + 1)
                #expect(try await rows("SELECT id FROM \(table.name)", on: session) == [[.int(5000)]])
            }
        }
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

    /// FAIL keeps the rows before the refused one, and ROLLBACK ends the
    /// transaction (https://www.sqlite.org/lang_conflict.html).
    @Test(arguments: ["", " ON CONFLICT FAIL", " ON CONFLICT ROLLBACK"])
    func theRefusedRowOfALargeStatementIsFound(conflict: String) async throws {
        DriverRegistry.register(SQLiteDriver.self)
        try await CSVImportCheck.findsTheRefusedRow(.sqlite(path: ":memory:"), key: "PRIMARY KEY\(conflict)")
    }
}

@Suite("CSV file into PostgreSQL", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty))
struct PostgresCSVImportTests {
    @Test(arguments: TestServer.postgresFamily)
    func theRefusedRowOfALargeStatementIsFound(server: TestServer) async throws {
        DriverRegistry.register(PostgresDriver.self)
        try await CSVImportCheck.findsTheRefusedRow(GridFilterCheck.config(.postgres, server))
        try await CSVImportCheck.findsTheRefusedRow(GridFilterCheck.config(.postgres, server), value: "x")
    }
}

@Suite("CSV file into SQL Server", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct SQLServerCSVImportTests {
    /// A failed conversion ends the transaction, and a duplicate key does not.
    @Test(arguments: TestServer.sqlServerFamily)
    func theRefusedRowOfALargeStatementIsFound(server: TestServer) async throws {
        DriverRegistry.register(SQLServerDriver.self)
        try await CSVImportCheck.findsTheRefusedRow(GridFilterCheck.config(.sqlserver, server))
        try await CSVImportCheck.findsTheRefusedRow(GridFilterCheck.config(.sqlserver, server), value: "x")
    }
}

@Suite("CSV file into libSQL", .enabled(if: LibSQLTestServer.libsql != nil), .oneAtATimeOnLibSQL)
struct LibSQLCSVImportTests {
    @Test func aFileIsStoredAsShownOrNotAtAll() async throws {
        DriverRegistry.register(LibSQLDriver.self)
        let server = try #require(LibSQLTestServer.libsql)
        try await CSVImportCheck.check(.libsql(
            host: "http://\(server.host):\(server.port)", port: server.port, authToken: server.authToken, tlsMode: .disable
        ))
    }

    @Test func theRefusedRowOfALargeStatementIsFound() async throws {
        DriverRegistry.register(LibSQLDriver.self)
        let server = try #require(LibSQLTestServer.libsql)
        try await CSVImportCheck.findsTheRefusedRow(.libsql(
            host: "http://\(server.host):\(server.port)", port: server.port, authToken: server.authToken, tlsMode: .disable
        ))
    }
}

/// What the server keeps, against what the import says.
@Suite("CSV file into MySQL and MariaDB", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLCSVImportTests {
    @Test(arguments: TestServer.mysqlFamily)
    func theRefusedRowOfALargeStatementIsFound(server: TestServer) async throws {
        DriverRegistry.register(MySQLDriver.self)
        try await CSVImportCheck.findsTheRefusedRow(GridFilterCheck.config(.mysql, server))
        try await CSVImportCheck.findsTheRefusedRow(GridFilterCheck.config(.mysql, server), value: "x")
    }

    @Test(arguments: TestServer.mysqlFamily)
    func theEngineDecidesWhichRowsStay(server: TestServer) async throws {
        DriverRegistry.register(MySQLDriver.self)
        for (engine, inserted, stored) in [("MyISAM", 3, 5), ("MEMORY", 3, 5), ("InnoDB", 0, 1)] {
            try await GridFilterCheck.withTable(
                GridFilterCheck.config(.mysql, server), type: "VARCHAR(191), id INT UNIQUE", options: " ENGINE = \(engine)"
            ) { session, table in
                try await GridFilterCheck.run("INSERT INTO \(table.name) (id) VALUES (5)", on: session)
                let file = "id,v\n1,a\n2,b\n3,c\n4,d\n5,e\n6,f\n"

                // The second statement stores 4 and is refused at 5.
                let result = try await CSVImportCheck.importing(file, batchSize: 3, into: table, on: session)

                #expect(result.insertedRows == inserted, "\(engine)")
                let isKept = inserted > 0
                #expect(result.failure?.cause == (isKept ? .failedPartway(maximum: 2) : .failed), "\(engine)")
                #expect(result.failure?.line == (isKept ? 5 : 6), "\(engine)")
                let ids = try await CSVImportCheck.rows("SELECT id FROM \(table.name) WHERE id IS NOT NULL", on: session)
                #expect(ids.count == stored, "\(engine)")
            }
        }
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
