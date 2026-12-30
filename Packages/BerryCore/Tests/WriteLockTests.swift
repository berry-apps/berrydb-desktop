import BerryDriverKit
import BerryDriverTestKit
import Foundation
import SQLite3
import Testing

@testable import BerryCore

/// Work that writes to a SQLite file which another connection writes to as
/// well.
@Suite("Lock for writing on SQLite", .timeLimit(.minutes(5)))
struct WriteLockTests {
    private static let setup = ["CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)", "INSERT INTO t VALUES (1, 'a')"]
    private static let table = TableRef(name: "t")

    private func names(on session: Session) async throws -> [String?] {
        try await BackupRoundTrip.rows("SELECT name FROM t ORDER BY id", on: session).map { $0.first?.displayString }
    }

    /// Names the row 1 "b".
    private func save(on session: Session, observer: BeforeTheSave? = nil) async throws {
        var changes = ChangeSet(table: Self.table, pkColumns: ["id"])
        changes.stageUpdate(pk: ["id": .int(1)], column: "name", value: .text("b"))
        _ = try await changes.apply(on: session, authorization: nil, onSaved: nil, observer: observer)
    }

    /// Imports the rows 1 and 2 as "c" and "d" where rows are compared, and 2
    /// and 3 otherwise, from the lines 2 and 3 and in one batch.
    private func importRows(
        _ mode: CSVImporter.Mode = .add, on session: Session, onProgress: @Sendable (Int) -> Void = { _ in }
    ) async throws -> CSVImporter.Result {
        let first = mode.key == nil ? 2 : 1
        return try await CSVImporter.import(
            records: [
                CSVParser.Record(line: 2, fields: ["\(first)", "c"]), CSVParser.Record(line: 3, fields: ["\(first + 1)", "d"]),
            ],
            into: Self.table,
            mapping: [.init(csvIndex: 0, tableColumn: "id", catalogType: "INTEGER"), .init(csvIndex: 1, tableColumn: "name")],
            mode: mode, on: session, onProgress: onProgress
        )
    }

    /// Writes on a connection of its own that waits for no lock, from a
    /// closure that cannot wait either.
    private static func write(_ sql: String, to path: String) -> Int32 {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open(path, &db) == SQLITE_OK else { return SQLITE_CANTOPEN }
        return sqlite3_exec(db, sql, nil, nil, nil)
    }

    // MARK: Between the first read and the first write

    @Test func nobodySavesBetweenTheReadsOfASaveAndItsUpdate() async throws {
        try await onOneFile(setup: Self.setup) { user, other, _ in
            _ = try await BackupRoundTrip.rows("PRAGMA busy_timeout = 0", on: other)
            try await save(on: user, observer: BeforeTheSave { session in
                let before = try await names(on: session)
                #expect(before == ["a"])
                await #expect(throws: DriverError.self) {
                    try await BackupRoundTrip.rows("INSERT INTO t VALUES (9, 'x')", on: other)
                }
            })
            #expect(try await names(on: other) == ["b"])
        }
    }

    /// The table is read as the rows are loaded beside it, and written to
    /// after that.
    @Test func nobodySavesWhileAnImportComparesItsRows() async throws {
        try await onOneFile(setup: Self.setup) { user, other, folder in
            let path = folder.appendingPathComponent("shop.sqlite").path
            let result = try await importRows(.update(key: ["id"]), on: user) { _ in
                #expect(Self.write("INSERT INTO t VALUES (9, 'x')", to: path) == SQLITE_BUSY)
            }
            #expect(result.failure == nil)
            #expect(try await names(on: other) == ["c", "d"])
        }
    }

    // MARK: Waiting

    /// Adds the row 9 and keeps the lock until half a second after `begun` is
    /// signalled. It does so on a thread of its own: beside all other tests a
    /// task can wait for minutes until one of the threads that all tasks share
    /// is free, and the import waits for the lock meanwhile.
    private static func holdLock(on path: String, until begun: DispatchSemaphore) async -> Bool {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                var db: OpaquePointer?
                defer { sqlite3_close(db) }
                let isLocked = sqlite3_open(path, &db) == SQLITE_OK
                    && sqlite3_exec(db, "BEGIN IMMEDIATE; INSERT INTO t VALUES (9, 'x')", nil, nil, nil) == SQLITE_OK
                continuation.resume(returning: isLocked)
                guard isLocked else { return }
                _ = begun.wait(timeout: .now() + 240)
                // Time for an import that does not wait to read the table.
                Thread.sleep(forTimeInterval: 0.5)
                sqlite3_exec(db, "COMMIT", nil, nil, nil)
            }
        }
    }

    @Test(arguments: [CSVImporter.Mode.add, .update(key: ["id"])])
    func anImportWaitsForAnotherWriter(mode: CSVImporter.Mode) async throws {
        try await onOneFile(setup: Self.setup) { user, other, folder in
            _ = try await BackupRoundTrip.rows("PRAGMA busy_timeout = 30000", on: user)
            let begun = DispatchSemaphore(value: 0)
            let isLocked = await Self.holdLock(on: folder.appendingPathComponent("shop.sqlite").path, until: begun)
            try #require(isLocked)
            begun.signal()
            let result = try await importRows(mode, on: user)
            #expect(result.failure == nil)
            #expect(try await names(on: other) == (mode == .add ? ["a", "c", "d", "x"] : ["c", "d", "x"]))
        }
    }

    @Test func aWaitThatRunsOutChangesNothing() async throws {
        try await onOneFile(setup: Self.setup) { user, other, _ in
            _ = try await BackupRoundTrip.rows("PRAGMA busy_timeout = 0", on: user)
            _ = try await BackupRoundTrip.rows("BEGIN IMMEDIATE", on: other)
            await #expect(throws: DatabaseLockedError()) { try await save(on: user) }
            await #expect(throws: DatabaseLockedError()) { try await importRows(on: user) }
            // One statement gets no transaction of its own.
            await #expect(throws: DatabaseLockedError()) { try await TransactionScope.runApprovedDrops(["DROP TABLE t"], on: user) }
            _ = try await BackupRoundTrip.rows("ROLLBACK", on: other)
            #expect(await !user.hasOpenTransaction())
            #expect(try await names(on: user) == ["a"])
        }
    }

    /// Without a write-ahead log a COMMIT waits for those who read
    /// (https://www.sqlite.org/lockingv3.html#writing).
    @Test func aCommitThatWaitsTooLongForAReaderChangesNothing() async throws {
        try await onOneFile(wal: false, setup: Self.setup) { user, other, _ in
            _ = try await BackupRoundTrip.rows("PRAGMA busy_timeout = 0", on: user)
            _ = try await BackupRoundTrip.rows("BEGIN", on: other)
            #expect(try await names(on: other) == ["a"])
            await #expect(throws: DatabaseLockedError()) { try await save(on: user) }
            _ = try await BackupRoundTrip.rows("COMMIT", on: other)
            #expect(await !user.hasOpenTransaction())
            #expect(try await names(on: user) == ["a"])
        }
    }

    // MARK: Inside the user's transaction

    /// It began without the lock and has read what is no longer the latest, so
    /// every line of the file would be refused alike.
    @Test func aRefusalForTheLockIsNoLinesFault() async throws {
        try await onOneFile(setup: Self.setup) { user, other, _ in
            _ = try await BackupRoundTrip.rows("BEGIN", on: user)
            #expect(try await names(on: user) == ["a"])
            _ = try await BackupRoundTrip.rows("INSERT INTO t VALUES (9, 'x')", on: other)

            let result = try await importRows(on: user)

            #expect(result.insertedRows == 0)
            #expect(result.failure?.line == 2 && result.failure?.lastLine == 3)
            await #expect(throws: DriverError.self) { try await TransactionScope.runApprovedDrops(["DROP TABLE t"], on: user) }
            #expect(await user.hasOpenTransaction())
            _ = try await BackupRoundTrip.rows("ROLLBACK", on: user)
        }
    }
}
