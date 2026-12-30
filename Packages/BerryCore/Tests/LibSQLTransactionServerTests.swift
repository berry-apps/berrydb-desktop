import BerryDriverKit
import BerryDriverLibSQL
import BerryDriverTestKit
import Foundation
import Testing
import os

@testable import BerryCore

/// The user's transaction on a real sqld, which reports its state with every
/// answer inside one.
@Suite("Manual transaction on libSQL", .serialized, .enabled(if: LibSQLTestServer.libsql != nil), .oneAtATimeOnLibSQL, .timeLimit(.minutes(1)))
@MainActor
struct LibSQLTransactionServerTests {
    private func rows(_ sql: String, on session: Session) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }

    /// Runs `body` with a table `(id, parent)` whose `parent` has to be a row
    /// of the table once the transaction commits.
    private func withTable(_ body: (Session, _ table: String) async throws -> Void) async throws {
        DriverRegistry.register(LibSQLDriver.self)
        let server = try #require(LibSQLTestServer.libsql)
        let manager = ConnectionManager()
        let session = try await manager.open(.libsql(
            host: "http://\(server.host):\(server.port)", port: server.port, authToken: server.authToken, tlsMode: .disable
        ))
        let table = "berry_tx_\(UUID().uuidString.prefix(8).lowercased())"
        var failure: (any Error)?
        do {
            _ = try await rows(
                "CREATE TABLE \(table) (id INTEGER PRIMARY KEY, parent INT REFERENCES \(table) (id) DEFERRABLE INITIALLY DEFERRED)",
                on: session
            )
            try await body(session, table)
        } catch {
            failure = error
        }
        _ = try? await rows("ROLLBACK", on: session)
        _ = try? await rows("DROP TABLE IF EXISTS \(table)", on: session)
        await manager.close(session.id)
        if let failure { throw failure }
    }

    @Test(arguments: [true, false])
    func aTypedRollbackTellsTheGrids(toSavepoint: Bool) async throws {
        try await withTable { session, table in
            let (undone, continuation) = AsyncStream<Void>.makeStream()
            let transaction = TransactionController(session: session)
            transaction.onRollback = { continuation.yield() }
            #expect(await transaction.begin(session: session))
            for sql in ["INSERT INTO \(table) (id) VALUES (1)", "SAVEPOINT berry_user", "INSERT INTO \(table) (id) VALUES (2)"] {
                _ = try await rows(sql, on: session)
            }

            _ = try await rows(toSavepoint ? "ROLLBACK TO berry_user" : "ROLLBACK", on: session)

            var iterator = undone.makeAsyncIterator()
            await iterator.next()
            #expect(transaction.isActive == toSavepoint)
            #expect(await transaction.commit(session: session))
            let saved: [[BerryValue]] = toSavepoint ? [[.int(1)]] : []
            #expect(try await rows("SELECT id FROM \(table)", on: session) == saved)
        }
    }

    /// After 5 seconds, and only for another connection that waits to write.
    @Test func theServerEndsATransactionThatKeepsAnotherWriterWaiting() async throws {
        try await withTable { session, table in
            func send(_ sql: String, on session: Session) async throws {
                for try await _ in session.connection.execute(sql) {}
            }
            try await send("BEGIN", on: session)
            try await send("INSERT INTO \(table) (id) VALUES (1)", on: session)
            let manager = ConnectionManager()
            let other = try await manager.open(session.config)
            var failure: (any Error)?
            do { try await send("INSERT INTO \(table) (id) VALUES (2)", on: other) } catch { failure = error }
            await manager.close(other.id)
            if let failure { throw failure }

            let ended = await #expect(throws: DriverError.self) {
                try await send("INSERT INTO \(table) (id) VALUES (3)", on: session)
            }
            #expect(ended?.isStopByServer == true)
            try await send("ROLLBACK", on: session)
            #expect(try await rows("SELECT id FROM \(table)", on: session) == [[.int(2)]])
        }
    }

    /// The count before an import has no limit in a transaction, which would
    /// be gone with a request that is given up.
    @Test func theTransactionSurvivesTheCountBeforeAnImport() async throws {
        try await withTable { session, table in
            let view = table + "_many", many = 2_000_000
            _ = try await rows("""
                CREATE VIEW \(view) AS WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n LIMIT \(many)) SELECT i FROM n
                """, on: session)
            var failure: (any Error)?
            do {
                let stopped = try await QueryService.count(of: TableRef(name: view), on: session, within: .milliseconds(1))
                #expect(stopped == nil)
                let transaction = TransactionController(session: session)
                #expect(await transaction.begin(session: session))
                _ = try await rows("INSERT INTO \(table) (id) VALUES (1)", on: session)
                let counted = try await QueryService.count(of: TableRef(name: view), on: session, within: .milliseconds(1))
                #expect(counted == many)
                #expect(await transaction.commit(session: session))
                #expect(try await rows("SELECT id FROM \(table)", on: session) == [[.int(1)]])
            } catch { failure = error }
            _ = try? await rows("ROLLBACK", on: session)
            _ = try? await rows("DROP VIEW \(view)", on: session)
            if let failure { throw failure }
        }
    }

    /// Another connection wants to save between the reads of a save and its
    /// UPDATE. It waits, and both are saved.
    @Test func nobodySavesBetweenTheReadsOfASaveAndItsUpdate() async throws {
        try await withTable { session, table in
            _ = try await rows("INSERT INTO \(table) (id) VALUES (1)", on: session)
            let manager = ConnectionManager()
            let other = try await manager.open(session.config)
            let waiting = OSAllocatedUnfairLock<Task<Void, any Error>?>(initialState: nil)
            var changes = ChangeSet(table: TableRef(name: table), pkColumns: ["id"])
            changes.stageUpdate(pk: ["id": .int(1)], column: "parent", value: .int(1))
            var failure: (any Error)?
            do {
                _ = try await changes.apply(on: session, authorization: nil, onSaved: nil, observer: BeforeTheSave { session in
                    _ = try await rows("SELECT id FROM \(table)", on: session)
                    let insert = Task { _ = try await rows("INSERT INTO \(table) (id) VALUES (2)", on: other) }
                    waiting.withLock { $0 = insert }
                    // Time for it to be saved where nothing keeps it waiting.
                    try await Task.sleep(for: .milliseconds(300))
                })
                try await waiting.withLock { $0 }?.value
            } catch {
                failure = error
            }
            await manager.close(other.id)
            if let failure { throw failure }
            #expect(try await rows("SELECT id, parent FROM \(table) ORDER BY id", on: session) == [[.int(1), .int(1)], [.int(2), .null]])
        }
    }

    /// A refused COMMIT leaves the transaction open, so it can be mended and
    /// committed again (https://www.sqlite.org/foreignkeys.html#fk_deferred).
    @Test func aRefusedCommitKeepsTheTransaction() async throws {
        try await withTable { session, table in
            let transaction = TransactionController(session: session)
            #expect(await transaction.begin(session: session))
            _ = try await rows("INSERT INTO \(table) VALUES (1, 99)", on: session)

            #expect(await !transaction.commit(session: session))
            #expect(transaction.isActive)

            _ = try await rows("INSERT INTO \(table) VALUES (99, NULL)", on: session)
            #expect(await transaction.commit(session: session))
            #expect(!transaction.isActive)
            #expect(try await rows("SELECT id FROM \(table) ORDER BY id", on: session) == [[.int(1)], [.int(99)]])
        }
    }
}
