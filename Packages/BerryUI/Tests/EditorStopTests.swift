import BerryDriverKit
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Observation
import Testing

@testable import BerryCore
@testable import BerryUI

/// What was sent when Stop came stays sent; nothing more is sent after it.
@MainActor
@Suite("Stop in the SQL editor")
struct EditorStopTests {
    static func session(on connection: any DriverConnection, isProduction: Bool = false) -> Session {
        Session(
            id: UUID(), profileID: nil, isProduction: isProduction, config: ConnectionConfig(driver: .sqlite, name: "shop"),
            connection: connection, capabilities: Capabilities(transactions: true), dialect: SQLiteDialect(),
            driverDisplayName: "SQLite", tunnel: nil, recordHistory: false
        )
    }

    static func finished(_ document: EditorDocument) async throws {
        for _ in 0..<3_000 where document.isRunning { try await Task.sleep(nanoseconds: 10_000_000) }
        try #require(!document.isRunning)
    }

    /// The first statement has just ended and the second has not begun.
    @Test func nothingRunsAfterAStopBetweenTwoStatements() async throws {
        let first = HeldStatement("SELECT")
        let connection = RecordedConnection(matching: .contains, hold: first.hold)
        let session = Self.session(on: connection)
        let document = EditorDocument(title: "Two", text: "SELECT 1; INSERT INTO t VALUES (1)")
        document.run(.all, on: session)
        for _ in 0..<3_000 where document.results.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        let buffer = try #require(document.results.first?.buffer)
        withObservationTracking { _ = buffer.state } onChange: {
            Task(priority: .high) { @MainActor in document.cancel(session: nil) }
        }
        first.release()
        try await Self.finished(document)
        #expect(buffer.state == .complete)
        #expect(!connection.statements.contains { $0.contains("INSERT") })

        // The next run is not a stopped one.
        document.run(.all, on: session)
        try await Self.finished(document)
        #expect(connection.statements.contains { $0.contains("INSERT") })
    }

    @Test func nothingRunsAfterAStopWhileAStatementRuns() async throws {
        let first = HeldStatement("SELECT")
        let connection = RecordedConnection(matching: .contains, hold: first.hold)
        let document = EditorDocument(title: "Two", text: "SELECT 1; INSERT INTO t VALUES (1)")
        document.run(.all, on: Self.session(on: connection))
        for _ in 0..<3_000 where connection.statements.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        document.cancel(session: nil)
        first.release()
        try await Self.finished(document)
        #expect(document.results.map(\.buffer.state) == [.cancelled])
        #expect(!connection.statements.contains { $0.contains("INSERT") })
    }

    @Test func nothingRunsAfterAStopBeforeTheFirstStatement() async throws {
        let connection = RecordedConnection(matching: .contains)
        let document = EditorDocument(title: "Write", text: "INSERT INTO t VALUES (1)")
        document.run(.all, on: Self.session(on: connection))
        document.cancel(session: nil)
        try await Self.finished(document)
        #expect(connection.statements == [])
    }

    /// The transaction is being opened when Stop comes.
    @Test func nothingRunsAfterAStopWhileTheTransactionBegins() async throws {
        let begin = HeldStatement("BEGIN")
        let connection = RecordedConnection(matching: .contains, hold: begin.hold)
        let session = Self.session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let transaction = TransactionController()
        transaction.autoCommit = false
        let document = EditorDocument(title: "Write", text: "INSERT INTO t VALUES (1)")
        let run = Task { await document.run(.all, on: session, within: transaction) }
        for _ in 0..<3_000 where connection.statements.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        document.cancel(session: nil)
        begin.release()
        await run.value
        try await Self.finished(document)
        #expect(connection.statements.count == 1)

        await document.run(.all, on: session, within: transaction)
        try await Self.finished(document)
        #expect(connection.statements.last?.contains("INSERT") == true)
    }

    /// Some rows have arrived already.
    @Test func aStoppedStatementIsNotShownAsFinished() async throws {
        let buffer = ResultBuffer()
        buffer.consume(AsyncThrowingStream { $0.yield(.rows([[.int(1)]])) })
        for _ in 0..<3_000 where buffer.rowCount == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        buffer.cancel()
        await buffer.waitUntilFinished()
        #expect(buffer.state == .cancelled)
    }

    /// The end of the statement has arrived when Stop comes, but its stream is
    /// still open. A delete must not look as if it never ran.
    @Test func aStatementThatHadEndedIsNotShownAsCancelled() async throws {
        let buffer = ResultBuffer()
        buffer.consume(AsyncThrowingStream { $0.yield(.complete(QueryStats(rowsAffected: 3, duration: .zero))) })
        for _ in 0..<3_000 where buffer.stats == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        buffer.cancel()
        await buffer.waitUntilFinished()
        #expect(buffer.state == .complete)
        #expect(buffer.stats?.rowsAffected == 3)
    }
}
