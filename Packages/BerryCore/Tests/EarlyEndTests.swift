import BerryDriverKit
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
            connection: connection, capabilities: Capabilities(), dialect: TestSQLDialect(),
            driverDisplayName: "Early", tunnel: nil, recordHistory: true
        )
    }

    /// What follows a query in its batch would not run.
    @Test(arguments: [
        ("SELECT * FROM t", true), ("WITH x AS (SELECT 1 AS a) SELECT a FROM x;", true),
        ("SELECT * FROM t UPDATE t SET a = 1", false), ("SELECT * FROM t; DELETE FROM t", false),
        ("WITH x AS (SELECT * FROM t) DELETE FROM x OUTPUT deleted.a", false), ("EXEC p", false),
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

    @Test func aStoppedStatementIsNotRecordedAsDone() async throws {
        let session = Self.session(on: Connection())
        let recorded = try await RecordedHistory.statements(of: session) {
            let events = QueryService.execute("SELECT 2", on: session, autoLimit: nil, via: { _ in
                AsyncThrowingStream { $0.yield(.rows([[.int(2)]])) }
            })
            let reading = Task { for try await _ in events {} }
            try await Task.sleep(nanoseconds: 50_000_000)
            reading.cancel()
            _ = await reading.result
            // The entry is made by a task that nothing waits for.
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(recorded.map(\.status) == [.cancelled])
    }
}
