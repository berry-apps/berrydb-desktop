import BerryDriverKit
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

@Suite("Statement run")
struct StatementRunTests {
    /// A server that does not answer a stop of `sql`, and ends it when a test
    /// says so. It answers any other statement at once.
    private actor DeafConnection: DriverConnection {
        nonisolated let id = UUID()
        nonisolated var introspector: any Introspector { RecordedConnection().introspector }
        private nonisolated let held: HeldStatement

        init(holding sql: String) { held = HeldStatement(sql) }

        nonisolated func execute(_ sql: String) -> AsyncThrowingStream<ResultEvent, any Error> {
            StatementTurn.stream(stop: { _ in }) { statement, continuation in
                guard statement.begin() else { return }
                await self.held.hold(sql)
                continuation.yield(.complete(QueryStats(rowsAffected: 3, duration: .zero)))
                continuation.finish()
            }
        }

        nonisolated func release() { held.release() }
        nonisolated func cancelCurrentQuery() {}
        func setDatabase(_ name: String) async throws {}
        func ping() async -> Bool { true }
        func close() async {}
    }

    private static func session(on connection: any DriverConnection, driver: DriverID) -> Session {
        Session(
            id: UUID(), profileID: UUID(), isProduction: false, config: ConnectionConfig(driver: driver, name: "early"),
            connection: connection, capabilities: Capabilities(transactions: true), dialect: SQLServerDialect(),
            driverDisplayName: "Early", tunnel: nil, recordHistory: true
        )
    }

    /// What follows a query in its batch would not run.
    @Test(arguments: [
        ("SELECT * FROM t", true), ("WITH x AS (SELECT 1 AS a) SELECT a FROM x;", true),
        ("SELECT * FROM t UPDATE t SET a = 1", false), ("SELECT * FROM t; DELETE FROM t", false),
        ("WITH x AS (SELECT * FROM t) DELETE FROM x OUTPUT deleted.a", false), ("EXEC p", false),
        ("SELECT * FROM t REVERT", false), ("SELECT * FROM t DEALLOCATE c", false), ("SELECT * FROM t THROW", false),
        ("SELECT * FROM t ENABLE TRIGGER r ON t", false),
    ])
    func onlyASingleQueryIsEndedEarly(sql: String, isEndedEarly: Bool) {
        for (driver, expected) in [(DriverID.sqlserver, isEndedEarly), (.postgres, false)] {
            let run = StatementRun()
            #expect(run.begin(sql, driver: driver))
            run.fill()
            #expect(run.handOver { StatementTurn.next().isFull } == expected)
        }
    }

    /// What the tab and the history say of `sql`, stopped by `stop` once it
    /// was sent, or while an import holds the connection.
    @MainActor
    private func outcome(
        of sql: String, driver: DriverID = .sqlserver, isSent: Bool = true,
        on connection: any DriverConnection, stop: (ResultBuffer) async throws -> Void
    ) async throws -> (state: ResultBuffer.State, statuses: [ExecutedStatement.Status]) {
        let session = Self.session(on: connection, driver: driver)
        let (buffer, run) = (ResultBuffer(), StatementRun())
        let recorded = try await RecordedHistory.statements(of: session, atLeast: 1) {
            let ahead = isSent ? nil : try await within { try await session.gate.enter(.csvImport, alone: true) }
            defer { ahead?.leave() }
            buffer.consume(QueryService.execute(sql, on: session, autoLimit: nil, run: run), run: run)
            try await until { isSent ? run.wasSent : session.gate.queuedCount == 1 }
            try await stop(buffer)
            try await within { await buffer.waitUntilFinished() }
        }
        #expect(run.wasSent == isSent)
        return (buffer.state, [buffer.cancellation] + recorded.map(\.status))
    }

    /// A reader that leaves does not hear what became of a write.
    @MainActor
    @Test(arguments: [
        ("SELECT 2", DriverID.sqlserver, true, ExecutedStatement.Status.cancelled),
        ("SELECT f(a) FROM (SELECT 1 AS a) AS x WHERE (a = 2)", .postgres, true, .cancelled),
        ("UPDATE t SET a = 2", .sqlserver, true, .unconfirmed), ("SELECT 2 EXEC p", .sqlserver, true, .unconfirmed),
        ("SELECT 2", .sqlserver, false, .notCarriedOut), ("UPDATE t SET a = 2", .sqlserver, false, .notCarriedOut),
    ])
    func aReaderThatLeavesKnowsWhatIsCertain(
        sql: String, driver: DriverID, isSent: Bool, expected: ExecutedStatement.Status
    ) async throws {
        let held = HeldStatement(sql)
        defer { held.release() }
        let connection = RecordedConnection(matching: .contains, hold: held.hold)
        let ended = try await outcome(of: sql, driver: driver, isSent: isSent, on: connection) { $0.cancel() }
        #expect(ended.state == .cancelled)
        #expect(ended.statuses == [expected, expected])
        #expect(connection.statements.contains(sql) == isSent)
    }

    /// The server's answer says that it ended the statement. What that leaves
    /// depends on the engine and the statement.
    @MainActor
    @Test(arguments: [
        ("UPDATE t SET a = 2", DriverID.sqlserver, ExecutedStatement.Status.unconfirmed),
        ("DELETE FROM t", .postgres, .notCarriedOut), ("INSERT INTO t SELECT * FROM u", .sqlite, .notCarriedOut),
        ("WITH x AS (SELECT 1 AS a) INSERT INTO t SELECT a FROM x", .postgres, .notCarriedOut),
        ("UPDATE t SET a = 2", .mysql, .unconfirmed), ("DELETE FROM t", .libsql, .unconfirmed),
        ("UPDATE t SET a = 2; DELETE FROM t", .postgres, .unconfirmed), ("EXEC p", .sqlserver, .unconfirmed),
        ("CALL p()", .postgres, .unconfirmed),
        ("CREATE TABLE t (a INT)", .postgres, .unconfirmed),
        ("SELECT my_function()", .postgres, .cancelled), ("SELECT my_function()", .mysql, .cancelled),
        ("SELECT comment FROM t", .postgres, .cancelled), ("SELECT pg_notify('a', 'b')", .postgres, .unconfirmed),
        ("SELECT 1 AS a INTO t", .postgres, .unconfirmed),
        ("INSERT INTO t SELECT dblink_exec('x', 'DELETE FROM u')", .postgres, .unconfirmed),
        ("INSERT INTO \"t\" (\"a\") SELECT a FROM u", .postgres, .notCarriedOut),
        ("INSERT INTO app.http (a) VALUES (1)", .postgres, .notCarriedOut),
        ("INSERT INTO schedule (a) VALUES (1)", .sqlite, .notCarriedOut),
        ("INSERT INTO t (a) VALUES (http('x'))", .postgres, .unconfirmed),
    ])
    func theServersAnswerSaysWhatBecameOfIt(
        sql: String, driver: DriverID, expected: ExecutedStatement.Status
    ) async throws {
        let held = HeldStatement(sql)
        defer { held.release() }
        let connection = RecordedConnection(matching: .contains, hold: held.hold)
        let ended = try await outcome(of: sql, driver: driver, on: connection) { $0.stop(within: hangLimit) }
        #expect(ended.state == .cancelled)
        #expect(ended.statuses == [expected, expected])
    }

    /// The stop came too late, which is not a guess: the server says so.
    @MainActor
    @Test func aStatementThatEndedFirstWasCarriedOut() async throws {
        let connection = DeafConnection(holding: "DELETE")
        defer { connection.release() }
        let ended = try await outcome(of: "DELETE FROM t", on: connection) { buffer in
            buffer.stop(within: hangLimit)
            #expect(buffer.state == .running)
            #expect(buffer.isStopping)
            connection.release()
            try await within { await buffer.waitUntilFinished() }
            #expect(buffer.isStopping)
            #expect(buffer.stats?.rowsAffected == 3)
        }
        #expect(ended.state == .complete)
        #expect(ended.statuses.last == .success)
    }

    enum Impatience: CaseIterable { case pressedAgain, limitPassed }

    @MainActor
    @Test(arguments: Impatience.allCases)
    func withoutAnAnswerItMayHaveBeenCarriedOut(why: Impatience) async throws {
        let connection = DeafConnection(holding: "DELETE")
        defer { connection.release() }
        let ended = try await outcome(of: "DELETE FROM t", on: connection) { buffer in
            switch why {
            case .pressedAgain:
                buffer.stop(within: hangLimit)
                buffer.stop(within: hangLimit)
                #expect(buffer.state == .cancelled)
            case .limitPassed:
                buffer.stop(within: .milliseconds(1))
                try await until { await buffer.state == .cancelled }
            }
        }
        #expect(ended.statuses == [.unconfirmed, .unconfirmed])
    }

    /// Its answer changes nothing for the user.
    @MainActor
    @Test func aStoppedReadDoesNotWaitForTheServer() async throws {
        let connection = DeafConnection(holding: "SELECT 2")
        defer { connection.release() }
        let ended = try await outcome(of: "SELECT 2", on: connection) { buffer in
            buffer.stop(within: hangLimit)
            #expect(buffer.state == .cancelled)
        }
        #expect(ended.statuses == [.cancelled, .cancelled])
    }

    /// The reader's task has not begun by then, so the stream does not hear
    /// of it.
    @MainActor
    @Test(arguments: [true, false])
    func aStatementStoppedRightAfterItsStartIsNotSent(staysToHear: Bool) async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = Self.session(on: connection, driver: .sqlserver)
        let (buffer, run) = (ResultBuffer(), StatementRun())
        let recorded = try await RecordedHistory.statements(of: session, atLeast: 1) {
            buffer.consume(QueryService.execute("DELETE FROM t", on: session, autoLimit: nil, run: run), run: run)
            if staysToHear { buffer.stop(within: hangLimit) } else { buffer.cancel() }
            #expect(buffer.state == .cancelled)
            try await within { await buffer.waitUntilFinished() }
        }
        #expect([buffer.cancellation] + recorded.map(\.status) == [.notCarriedOut, .notCarriedOut])
        #expect(!connection.statements.contains("DELETE FROM t"))
    }

    /// The sender has settled the end before the reader took the last of it.
    @MainActor
    @Test func aStatementThatIsOverIsReadToItsEndWhateverIsPressed() async throws {
        let (buffer, run) = (ResultBuffer(), StatementRun())
        #expect(run.begin("DELETE FROM t", driver: .postgres))
        let (stream, sender) = AsyncThrowingStream.makeStream(of: ResultEvent.self, throwing: (any Error).self)
        buffer.consume(stream, run: run)
        sender.yield(.complete(QueryStats(rowsAffected: 3, duration: .zero)))
        sender.finish()
        #expect(run.succeed() == .success)
        buffer.stop(within: hangLimit)
        buffer.stop(within: hangLimit)
        try await within { await buffer.waitUntilFinished() }
        #expect(buffer.state == .complete)
        #expect(buffer.isStopping)
        #expect(buffer.stats?.rowsAffected == 3)
    }

    /// Stopped at any moment before it is sent, it never is.
    @Test func aRunThatWasStoppedDoesNotBegin() {
        let run = StatementRun()
        #expect(!run.stop())
        #expect(!run.begin("DELETE FROM t", driver: .postgres))
        #expect(run.cancellation() == .notCarriedOut)
    }
}
