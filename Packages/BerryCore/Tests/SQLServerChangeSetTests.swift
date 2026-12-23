import BerryDriverKit
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// Grid edits and a `TransactionScope` on a real SQL Server from
/// `BERRYDB_TEST_SQLSERVER`. `SQLServerAppTransactionTests` covers what each
/// app path leaves after a failure; these tests cover the statements T-SQL
/// spells differently: `BEGIN TRANSACTION`, a savepoint set with
/// `SAVE TRANSACTION`, and what `XACT_STATE()` tells after an error, and the
/// literals T-SQL reads differently: text outside the code page, `bit`, and
/// `datetime` under a session's date settings. The literal cases judge what
/// the server stores, through `CAST(... AS VARBINARY)` and `DATEPART`, so a
/// conversion that the way back undoes does not pass.
///
/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@Suite("SQL Server change set and transaction scope", .serialized, .enabled(if: TestServer.sqlServer != nil))
struct SQLServerChangeSetTests {
    /// Runs `body` with a session and a table of its own, with `columns`.
    /// `NULL` is spelled out because a DB-Library session leaves
    /// `ANSI_NULL_DFLT_ON` off
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-ansi-null-dflt-on-transact-sql):
    /// on the SQL Server of `Tests/docker/compose.yml` the column refused
    /// NULL without it, and every INSERT of `id` alone failed.
    private func withTable(
        columns: String = "id INT PRIMARY KEY, v NVARCHAR(50) NULL",
        _ body: (Session, String) async throws -> Void
    ) async throws {
        DriverRegistry.register(SQLServerDriver.self)
        let server = try #require(TestServer.sqlServer)
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig(
            driver: .sqlserver, name: "change-set", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        let table = "berry_repro_\(UUID().uuidString.prefix(8).lowercased())"
        // Held until the table is dropped.
        var failure: (any Error)?
        do {
            _ = try await rows("CREATE TABLE \(table) (\(columns))", on: session)
            try await body(session, table)
        } catch {
            failure = error
        }
        _ = try? await rows("IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION", on: session)
        _ = try? await rows("DROP TABLE IF EXISTS \(table)", on: session)
        await manager.close(session.id)
        if let failure { throw failure }
    }

    private func rows(_ sql: String, on session: Session) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }

    @Test func changeSetAppliesInTransaction() async throws {
        try await withTable { session, table in
            var changes = ChangeSet(table: TableRef(name: table), pkColumns: ["id"])
            changes.stageInsert(values: ["id": .int(1), "v": .text("one")])

            let applied = try await changes.apply(on: session)

            #expect(applied.statements == 1)
            #expect(try await rows("SELECT id, v FROM \(table)", on: session) == [[.int(1), .text("one")]])
            #expect(try await rows("SELECT @@TRANCOUNT", on: session) == [[.int(0)]])
        }
    }

    /// The duplicate key leaves the transaction usable, so the savepoint
    /// undoes that statement alone and the rest is saved.
    @Test func continueOnErrorUndoesOnlyTheFailedStatement() async throws {
        try await withTable { session, table in
            let options = TransactionScope.Options(continueOnError: true, recordHistory: false)

            let outcome = try await TransactionScope.run(on: session, options: options) { runner in
                for (offset, id) in [1, 1, 2].enumerated() {
                    try await runner.run("INSERT INTO \(table) (id) VALUES (\(id))", line: offset + 1)
                }
                return (0, .commit)
            }

            #expect(outcome.failures.map(\.line) == [2])
            #expect(outcome.isAtomic)
            #expect(outcome.kept == 2)
            #expect(try await rows("SELECT id FROM \(table) ORDER BY id", on: session) == [[.int(1)], [.int(2)]])
            #expect(try await rows("SELECT @@TRANCOUNT", on: session) == [[.int(0)]])
        }
    }

    /// With `XACT_ABORT ON` any error rolls the transaction back
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-xact-abort-transact-sql).
    /// The run stops there: the statements after it would each be saved.
    @Test func continueOnErrorStopsWhenTheErrorEndedTheTransaction() async throws {
        try await withTable { session, table in
            _ = try await rows("SET XACT_ABORT ON", on: session)
            let options = TransactionScope.Options(continueOnError: true, recordHistory: false)

            let ended = await #expect(throws: TransactionEndedByServer.self) {
                try await TransactionScope.run(on: session, options: options) { runner in
                    for id in [1, 1, 2] { try await runner.run("INSERT INTO \(table) (id) VALUES (\(id))") }
                    return (0, .commit)
                }
            }

            // Any error ends the transaction here, so the test holds only
            // when the first INSERT ran and the second one is what failed.
            #expect(ended?.cause.localizedDescription.contains("duplicate key") == true)
            #expect(try await rows("SELECT id FROM \(table)", on: session) == [])
            #expect(try await rows("SELECT @@TRANCOUNT", on: session) == [[.int(0)]])
            #expect(!SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)
        }
    }

    // MARK: - Literals

    static let sample = "Nguyễn Văn Ấn"

    /// `NVARCHAR` stores UTF-16LE
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/collations/collation-and-unicode-support).
    static func utf16LE(_ text: String) -> Data {
        Data(text.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] })
    }

    /// Text outside code page 1252 in the three positions a grid edit writes
    /// a value: `VALUES`, `SET` and the key's `WHERE`. The fifth character,
    /// U+1EC5, is in neither ISO-8859-1 nor code page 1252.
    @Test func changeSetRoundTripsVietnameseIntoNVarchar() async throws {
        try await withTable { session, table in
            let ref = TableRef(name: table)
            var insert = ChangeSet(table: ref, pkColumns: ["id"])
            insert.stageInsert(values: ["id": .int(1), "v": .text(Self.sample)])
            insert.stageInsert(values: ["id": .int(2), "v": .text("Ấn's")])
            try await insert.apply(on: session)

            var update = ChangeSet(table: ref, pkColumns: ["id"])
            update.stageUpdate(pk: ["id": .int(2)], column: "v", value: .text(Self.sample))
            try await update.apply(on: session)

            let stored: [BerryValue] = [.text(Self.sample), .bytes(Self.utf16LE(Self.sample)), .int(0x1EC5)]
            #expect(
                try await rows(
                    "SELECT id, v, CAST(v AS VARBINARY(200)), UNICODE(SUBSTRING(v, 5, 1)) FROM \(table) ORDER BY id",
                    on: session
                ) == [[.int(1)] + stored, [.int(2)] + stored]
            )

            var delete = ChangeSet(table: ref, pkColumns: ["v"])
            delete.stageDelete(pk: ["v": .text(Self.sample)])
            // Both rows hold the text, and a key is to find one row.
            _ = try await rows("DELETE FROM \(table) WHERE id = 2", on: session)
            try await delete.apply(on: session)
            #expect(try await rows("SELECT id FROM \(table)", on: session) == [])
        }
    }

    /// The same text in `VARCHAR` columns of two code pages, each named by the
    /// column's collation. A UTF-8 collation holds every character, so losing
    /// one means the literal passed through the database's code page first.
    /// Code page 1252 has none of the accented letters here and the server
    /// stores its nearest letter or "?": no literal can keep them, and what
    /// the driver reads back is what the server holds.
    @Test(arguments: [
        ("Latin1_General_100_CI_AS_SC_UTF8", SQLServerChangeSetTests.sample, Data(SQLServerChangeSetTests.sample.utf8)),
        ("SQL_Latin1_General_CP1_CI_AS", "Nguy?n Van ?n", Data("Nguy?n Van ?n".utf8)),
    ])
    func changeSetStoresWhatAVarcharColumnCanHold(collation: String, readBack: String, stored: Data) async throws {
        try await withTable(columns: "id INT PRIMARY KEY, v VARCHAR(100) COLLATE \(collation) NULL") { session, table in
            let ref = TableRef(name: table)
            var changes = ChangeSet(table: ref, pkColumns: ["id"])
            changes.stageInsert(values: ["id": .int(1), "v": .text(Self.sample)])
            changes.stageInsert(values: ["id": .int(2), "v": .text("x")])
            changes.stageUpdate(pk: ["id": .int(2)], column: "v", value: .text(Self.sample))
            try await changes.apply(on: session)

            #expect(
                try await rows("SELECT v, CAST(v AS VARBINARY(200)) FROM \(table) ORDER BY id", on: session)
                    == Array(repeating: [.text(readBack), .bytes(stored)], count: 2)
            )
        }
    }

    /// Two rows whose `VARCHAR` keys differ, one of them outside ASCII; an
    /// edit of that one leaves the other alone. "ß" equals "ss" under the
    /// Unicode rules an `N'...'` literal brings to a SQL collation, whose own
    /// rules keep them apart. A literal without the prefix turns the second
    /// key into the first where the column's code page holds more than the
    /// database's. Code page 1258 stores "ễ" as "ê" and a combining tilde, so
    /// the key matches by code point only if the client and the server both
    /// leave the two apart when they convert it; an edit that matches no row
    /// fails nothing.
    @Test(arguments: [
        ("SQL_Latin1_General_CP1_CI_AS", "Strasse", "Straße"),
        ("Latin1_General_100_CI_AS_SC_UTF8", "Nguy?n Van ?n", SQLServerChangeSetTests.sample),
        ("Vietnamese_CI_AS", "Nguyên", "Nguy\u{EA}\u{303}n"),
    ])
    func editByAVarcharKeyTouchesOneRow(collation: String, other: String, key: String) async throws {
        try await withTable(columns: "k VARCHAR(100) COLLATE \(collation) PRIMARY KEY, n INT NULL") { session, table in
            let ref = TableRef(name: table)
            var insert = ChangeSet(table: ref, pkColumns: ["k"])
            insert.stageInsert(values: ["k": .text(other), "n": .int(1)])
            insert.stageInsert(values: ["k": .text(key), "n": .int(2)])
            try await insert.apply(on: session)

            // The key as the driver reads it, which is what a grid edit holds.
            let read = try #require(try await rows("SELECT k FROM \(table) WHERE n = 2", on: session).first?.first)
            guard case .text(let readKey) = read else {
                Issue.record("the key came back as \(read)")
                return
            }
            // Scalar by scalar: `String` equality ignores how a letter is composed.
            #expect(Array(readKey.unicodeScalars) == Array(key.unicodeScalars))

            var update = ChangeSet(table: ref, pkColumns: ["k"])
            update.stageUpdate(pk: ["k": read], column: "n", value: .int(3))
            try await update.apply(on: session)
            #expect(
                try await rows("SELECT k, n FROM \(table) ORDER BY n", on: session)
                    == [[.text(other), .int(1)], [.text(key), .int(3)]]
            )

            var delete = ChangeSet(table: ref, pkColumns: ["k"])
            delete.stageDelete(pk: ["k": read])
            try await delete.apply(on: session)
            #expect(try await rows("SELECT k, n FROM \(table)", on: session) == [[.text(other), .int(1)]])
        }
    }

    /// Another client wrote letters that code page 1252 lacks over the ASCII
    /// text that was read. A comparison in that code page turns them into
    /// "?" or the nearest letter and finds nothing changed.
    @Test(arguments: [
        ("Latin1_General_100_CI_AS_SC_UTF8", "Nguy?n Van ?n", SQLServerChangeSetTests.sample),
        ("Latin1_General_100_CI_AS_SC_UTF8", "co", "cơ"),
        ("Vietnamese_CI_AS", "co", "cơ"),
    ])
    func aChangeToLettersOfAnotherCodePageIsAConflict(collation: String, read: String, theirs: String) async throws {
        try await withTable(columns: "id INT PRIMARY KEY, v VARCHAR(100) COLLATE \(collation) NULL") { session, table in
            _ = try await rows("INSERT INTO \(table) VALUES (1, '\(read)')", on: session)
            var update = ChangeSet(table: TableRef(name: table), pkColumns: ["id"], catalogTypes: ["v": "varchar"])
            update.stageUpdate(pk: ["id": .int(1)], column: "v", value: .text("mine"), original: .text(read))
            _ = try await rows("UPDATE \(table) SET v = N'\(theirs)'", on: session)
            await #expect(throws: RowConflictError.self) { try await update.apply(on: session) }
            #expect(try await rows("SELECT v FROM \(table)", on: session) == [[.text(theirs)]])

            _ = try await rows("UPDATE \(table) SET v = '\(read)'", on: session)
            try await update.apply(on: session)
            #expect(try await rows("SELECT v FROM \(table)", on: session) == [[.text("mine")]])
        }
    }

    /// CSV import writes every field through the same literal.
    @Test func csvImportStoresVietnameseAsWritten() async throws {
        try await withTable { session, table in
            let result = try await CSVImporter.import(
                records: [CSVParser.Record(line: 2, fields: ["1", Self.sample])],
                into: TableRef(name: table),
                mapping: [
                    CSVImporter.ColumnMapping(csvIndex: 0, tableColumn: "id"),
                    CSVImporter.ColumnMapping(csvIndex: 1, tableColumn: "v"),
                ],
                on: session
            )

            #expect(result.failure == nil)
            #expect(result.insertedRows == 1)
            #expect(
                try await rows("SELECT v, CAST(v AS VARBINARY(200)) FROM \(table)", on: session)
                    == [[.text(Self.sample), .bytes(Self.utf16LE(Self.sample))]]
            )
        }
    }

    /// T-SQL has no `TRUE` and `FALSE` constants: `bit` takes 1 and 0, and
    /// the strings 'TRUE' and 'FALSE'
    /// (https://learn.microsoft.com/en-us/sql/t-sql/data-types/bit-transact-sql),
    /// so a bare `TRUE` is read as a column name.
    @Test func changeSetUpdatesBitColumn() async throws {
        try await withTable(columns: "id INT PRIMARY KEY, flag BIT NULL") { session, table in
            let ref = TableRef(name: table)
            var insert = ChangeSet(table: ref, pkColumns: ["id"])
            insert.stageInsert(values: ["id": .int(1), "flag": .bool(true)])
            insert.stageInsert(values: ["id": .int(2), "flag": .bool(false)])
            try await insert.apply(on: session)
            #expect(
                try await rows("SELECT id, flag FROM \(table) ORDER BY id", on: session)
                    == [[.int(1), .bool(true)], [.int(2), .bool(false)]]
            )

            var update = ChangeSet(table: ref, pkColumns: ["id"])
            update.stageUpdate(pk: ["id": .int(1)], column: "flag", value: .bool(false))
            update.stageUpdate(pk: ["id": .int(2)], column: "flag", value: .bool(true))
            try await update.apply(on: session)
            #expect(
                try await rows("SELECT id, flag FROM \(table) ORDER BY id", on: session)
                    == [[.int(1), .bool(false)], [.int(2), .bool(true)]]
            )

            var delete = ChangeSet(table: ref, pkColumns: ["id", "flag"])
            delete.stageDelete(pk: ["id": .int(2), "flag": .bool(true)])
            try await delete.apply(on: session)
            #expect(try await rows("SELECT id FROM \(table)", on: session) == [[.int(1)]])
        }
    }

    /// A `datetime` and a date written while the session reads dates day
    /// first. `SET LANGUAGE British` sets that order too
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-language-transact-sql).
    /// The day is below 13 and differs from the month, so a literal read in
    /// the session's order stores another date instead of failing. The time
    /// is 37 ticks of 1/300 second past the second, which `datetime` shows as
    /// .123. The last step matches the row by the value the driver read, as
    /// a grid edit of a table keyed by a `datetime` does.
    @Test(arguments: ["SET DATEFORMAT dmy", "SET LANGUAGE British"])
    func datetimeLiteralIgnoresDateFormatAndLanguage(setting: String) async throws {
        try await withTable(columns: "id INT PRIMARY KEY, at DATETIME NULL, d DATETIME NULL") { session, table in
            _ = try await rows(setting, on: session)
            let ref = TableRef(name: table)
            // 2024-03-04 05:06:07 UTC.
            let moment = Date(timeIntervalSince1970: 1_709_528_767 + 37.0 / 300.0)

            var insert = ChangeSet(table: ref, pkColumns: ["id"])
            insert.stageInsert(values: [
                "id": .int(1),
                "at": .timestamp(moment, hasTimezone: false),
                "d": .date(DateComponents(year: 2024, month: 3, day: 4)),
            ])
            try await insert.apply(on: session)

            let parts = ["year", "month", "day", "hour", "minute", "second", "millisecond"]
                .map { "DATEPART(\($0), at)" }.joined(separator: ", ")
            #expect(
                try await rows(
                    "SELECT \(parts), DATEPART(year, d), DATEPART(month, d), DATEPART(day, d) FROM \(table)",
                    on: session
                ) == [[2024, 3, 4, 5, 6, 7, 123, 2024, 3, 4].map { BerryValue.int($0) }]
            )

            let read = try #require(try await rows("SELECT at FROM \(table)", on: session).first?.first)
            var update = ChangeSet(table: ref, pkColumns: ["at"])
            update.stageUpdate(pk: ["at": read], column: "id", value: .int(2))
            try await update.apply(on: session)
            #expect(try await rows("SELECT id FROM \(table)", on: session) == [[.int(2)]])
        }
    }
}
