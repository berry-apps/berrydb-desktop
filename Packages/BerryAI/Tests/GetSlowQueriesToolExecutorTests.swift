import BerryStore
import Foundation
import Testing
@testable import BerryAI

@Suite("get_slow_queries client tool")
struct GetSlowQueriesToolExecutorTests {
    private func entry(sql: String, ms: Int) -> QueryHistoryEntry {
        QueryHistoryEntry(profileID: nil, sql: sql, startedAt: Date(), durationMS: ms, status: "success")
    }

    @MainActor
    @Test func returnsTheGivenQueriesAsFormattedJSON() async {
        var seenLimit: Int?
        let executor = GetSlowQueriesToolExecutor(slowestQueries: { limit in
            seenLimit = limit
            return [self.entry(sql: "SELECT * FROM orders", ms: 420)]
        })

        let outcome = await executor.execute(AIToolCall(id: "c1", name: "get_slow_queries", args: [:]))

        #expect(outcome.status == "ok")
        #expect(seenLimit == GetSlowQueriesToolExecutor.readLimit)
        #expect(outcome.resultJSON?.contains("orders") == true)
        #expect(outcome.resultJSON?.contains("\"duration_ms\":420") == true)
    }

    /// The panel says for every text whether the conversation gets values.
    @MainActor
    @Test(arguments: [false, true])
    func aStatementComesWithoutItsValuesWhereTheModelGetsNone(isMasked: Bool) async {
        let executor = GetSlowQueriesToolExecutor(
            slowestQueries: { _ in [self.entry(sql: "SELECT 'zqann'", ms: 420), self.entry(sql: "SELECT 'zqann', 2", ms: 9)] },
            withoutValues: { isMasked ? $0.replacingOccurrences(of: "zqann", with: "VALUE_1") : nil }
        )

        let outcome = await executor.execute(AIToolCall(id: "c1", name: "get_slow_queries", args: [:]))

        let json = outcome.resultJSON ?? ""
        #expect(json.contains("SELECT 'VALUE_1'") == isMasked)
        #expect(json.contains("zqann") == !isMasked)
        #expect(json.components(separatedBy: MaskedStatements.note).count == (isMasked ? 2 : 1), "said once")
        #expect(json.contains("\"duration_ms\":420"))
    }

    @MainActor
    @Test(arguments: [(nil, 10), ("500", 50), ("0", 1)] as [(String?, Int)])
    func clampsAnOutOfRangeLimitArgument(limit: String?, expected: Int) async {
        let entries = (1...60).map { entry(sql: "SELECT \($0)", ms: $0) }
        let executor = GetSlowQueriesToolExecutor(slowestQueries: { _ in entries })
        let args = limit.map { ["limit": $0] } ?? [:]

        let outcome = await executor.execute(AIToolCall(id: "c1", name: "get_slow_queries", args: args))

        #expect(outcome.resultJSON?.components(separatedBy: "duration_ms").count == expected + 1)
    }

    /// The slowest entries can all be requests, and the answer has statements
    /// all the same.
    @MainActor
    @Test func givesNoRequestAndSaysSo() async {
        let request = entry(sql: #"{"Operation": "Query", "TableName": "orders", "ExpressionAttributeValues": {":pk": {"S": "zqann"}}}"#, ms: 900)
        let statement = entry(sql: "SELECT 1", ms: 5)
        let call = AIToolCall(id: "c1", name: "get_slow_queries", args: ["limit": "1"])

        let onSQL = await GetSlowQueriesToolExecutor(slowestQueries: { _ in [request, statement] }).execute(call).resultJSON ?? ""
        #expect(!onSQL.contains("zqann") && onSQL.contains("SELECT 1"), "\(onSQL)")
        #expect(onSQL.contains(StoredRequest.note(1)), "\(onSQL)")

        // On a document store every entry is a request, whatever its text.
        let script = entry(sql: "db.users.find({name: 'zqann'})", ms: 7)
        let executor = GetSlowQueriesToolExecutor(slowestQueries: { _ in [request, script] }, isRequest: { _ in true })
        let onStore = await executor.execute(call).resultJSON ?? ""
        #expect(!onStore.contains("zqann") && onStore.contains(StoredRequest.note(2)), "\(onStore)")
    }

    @MainActor
    @Test func aDeniedLeaseNeverInvokesTheQuery() async {
        var invoked = false
        let executor = GetSlowQueriesToolExecutor(slowestQueries: { _ in
            invoked = true
            return []
        })
        let deniedLease = AIExecutionLease(validate: { false })

        let outcome = await executor.execute(
            AIToolCall(id: "c1", name: "get_slow_queries", args: [:]), lease: deniedLease
        )

        #expect(outcome == .denied)
        #expect(invoked == false)
    }
}
