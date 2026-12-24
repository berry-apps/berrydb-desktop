import BerryDriverKit
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

@Suite("Ending a read early")
struct EarlyEndTests {
    /// Says for each statement whether it may be ended early.
    private actor Connection: EarlyEnding {
        nonisolated let id = UUID()
        nonisolated var introspector: any Introspector { RecordedConnection().introspector }

        nonisolated func execute(_ sql: String) -> AsyncThrowingStream<ResultEvent, any Error> { answer(false) }
        nonisolated func execute(
            _ sql: String, in database: String?, until enough: StopRequest
        ) -> AsyncThrowingStream<ResultEvent, any Error> { answer(true) }

        private nonisolated func answer(_ mayEndEarly: Bool) -> AsyncThrowingStream<ResultEvent, any Error> {
            AsyncThrowingStream { continuation in
                continuation.yield(.rows([[.bool(mayEndEarly)]]))
                continuation.yield(.complete(QueryStats(rowsAffected: nil, duration: .zero)))
                continuation.finish()
            }
        }

        nonisolated func cancelCurrentQuery() {}
        func setDatabase(_ name: String) async throws {}
        func ping() async -> Bool { true }
        func close() async {}
    }

    private static func session(on connection: any DriverConnection) -> Session {
        Session(
            id: UUID(), profileID: UUID(), isProduction: false, config: ConnectionConfig(driver: .sqlserver, name: "early"),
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
    func onlyASingleQueryIsEndedEarly(sql: String, isEndedEarly: Bool) async throws {
        let session = Self.session(on: Connection())
        let requests: [(StopRequest?, Bool)] = [(StopRequest(), isEndedEarly), (nil, false)]
        for limit in [1000, nil] {
            for (enough, expected) in requests {
                var answer: [[BerryValue]] = []
                for try await event in QueryService.execute(sql, on: session, autoLimit: limit, until: enough) {
                    if case .rows(let rows) = event { answer += rows }
                }
                #expect(answer == [[.bool(expected)]])
            }
        }
    }

    /// The tab and the history say the same: a write that was sent can have
    /// been carried out before the stop reached the server.
    @MainActor
    @Test(arguments: [
        ("SELECT 2", true, ExecutedStatement.Status.cancelled), ("UPDATE t SET a = 2", true, .unconfirmed),
        ("EXEC p", true, .unconfirmed), ("SELECT 2 EXEC p", true, .unconfirmed),
        ("SELECT 2", false, .notSent), ("UPDATE t SET a = 2", false, .notSent),
    ])
    func aStoppedStatementSaysWhatBecameOfIt(sql: String, isSent: Bool, expected: ExecutedStatement.Status) async throws {
        let held = HeldStatement(sql)
        let connection = RecordedConnection(matching: .contains, hold: held.hold)
        let session = Self.session(on: connection)
        let recorded = try await RecordedHistory.statements(of: session, atLeast: 1) {
            let ahead = isSent ? nil : try await session.gate.enter(.csvImport, alone: true)
            let (buffer, run) = (ResultBuffer(), StatementRun(sql, driver: .sqlserver))
            buffer.consume(QueryService.execute(sql, on: session, autoLimit: nil, run: run), run: run)
            try await until { isSent ? connection.statements.contains(sql) : session.gate.queuedCount == 1 }
            buffer.cancel()
            #expect(buffer.state == .cancelled)
            #expect(buffer.cancellation == expected)
            ahead?.leave()
        }
        #expect(recorded.map(\.status) == [expected])
        #expect(connection.statements.contains(sql) == isSent)
    }

    /// Stopped at any moment before it is sent, it never is.
    @Test func aRunThatWasStoppedDoesNotBegin() {
        let run = StatementRun("DELETE FROM t", driver: .postgres)
        #expect(run.stop() == .notSent)
        #expect(!run.begin())
        #expect(run.stop() == .notSent)
    }
}
