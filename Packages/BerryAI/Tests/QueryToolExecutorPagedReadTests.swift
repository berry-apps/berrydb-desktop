import BerryDriverKit
import BerryDriverSQLite
import Foundation
import Testing

@testable import BerryAI
@testable import BerryCore

@MainActor
private final class ApprovingGate: AIApprovalGate {
    func approve(sql: String, danger: DangerLevel, autoApprovable: Bool) async -> Bool { true }
}

/// Ends every read before its end, as a paged connection does once a filter
/// matched nothing in the pages it was allowed.
private actor StoppedShortConnection: DriverConnection {
    nonisolated let id = UUID()

    nonisolated func execute(_ sql: String) -> AsyncThrowingStream<ResultEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.complete(QueryStats(
                rowsAffected: nil, duration: .zero, resume: PageCursor(sql: sql, position: 1)
            )))
            continuation.finish()
        }
    }

    nonisolated func cancelCurrentQuery() {}
    func setDatabase(_ name: String) async throws {}
    nonisolated var introspector: any Introspector { fatalError("unused") }
    func ping() async -> Bool { true }
    func close() async {}
}

@MainActor
@Suite("QueryToolExecutor on a read that stopped early")
struct QueryToolExecutorPagedReadTests {
    /// Without the flag the model reads "no rows" as "nothing matches".
    @Test func aReadThatStoppedBeforeItsEndIsReportedAsTruncated() async throws {
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false,
            config: ConnectionConfig(driver: .sqlite, name: "scripted"),
            connection: StoppedShortConnection(), capabilities: Capabilities(), dialect: SQLiteDialect(),
            driverDisplayName: "Scripted", tunnel: nil, recordHistory: false
        )
        let executor = QueryToolExecutor(
            session: session, gate: ApprovingGate(),
            options: .init(allowSampleRows: false, autoApproveSelects: true),
            onPropose: { _, _ in }
        )
        let outcome = await executor.execute(AIToolCall(id: "c", name: "run_sql", args: ["sql": "SELECT id FROM t"]))
        let json = try #require(outcome.resultJSON)
        let payload = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        #expect((payload["rows"] as? [Any])?.isEmpty == true)
        #expect(payload["truncated"] as? Bool == true)
    }
}
