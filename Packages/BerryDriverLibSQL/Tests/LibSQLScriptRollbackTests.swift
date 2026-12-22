import BerryDriverKit
@testable import BerryDriverLibSQL
import Foundation
import os
import Testing

/// A script step that makes SQLite roll back the whole transaction, and the
/// transaction state the connection reports to the app afterwards.
@Suite("libSQL script rollback")
struct LibSQLScriptRollbackTests {
    @Test func batchConditionEncodesNestedAndIsAutocommit() throws {
        let step = HranaBatchStep(
            condition: .and([.ok(step: 2), .isAutocommit]),
            stmt: HranaStatement(sql: "SELECT 1", args: nil, want_rows: false)
        )
        let data = try JSONEncoder().encode(step)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let condition = try #require(json["condition"] as? [String: Any])
        #expect(condition["type"] as? String == "and")
        let conds = try #require(condition["conds"] as? [[String: Any]])
        #expect(conds.count == 2)
        #expect(conds[0]["type"] as? String == "ok")
        #expect(conds[0]["step"] as? Int == 2)
        #expect(conds[1]["type"] as? String == "is_autocommit")
        #expect(conds[1].count == 1)
    }
}

extension LibSQLScriptRollbackTests {
    struct OutcomeCase: Sendable, CustomTestStringConvertible {
        let label: String
        let probes: [LibSQLProbeResult]
        let failedIndex: Int?
        let startedInTransaction: Bool
        let isAutocommitAfter: Bool
        let expected: LibSQLTransactionOutcome

        var testDescription: String { label }
    }

    static let outcomeCases: [OutcomeCase] = [
        OutcomeCase(
            label: "no step failed", probes: [.skipped], failedIndex: nil,
            startedInTransaction: true, isAutocommitAfter: true, expected: .unchanged
        ),
        OutcomeCase(
            label: "transaction still open after the failure", probes: [.skipped], failedIndex: 1,
            startedInTransaction: true, isAutocommitAfter: false, expected: .unchanged
        ),
        OutcomeCase(
            label: "first step rolls back the transaction open before the script", probes: [.skipped],
            failedIndex: 0, startedInTransaction: true, isAutocommitAfter: true, expected: .priorTransactionLost
        ),
        OutcomeCase(
            label: "later step rolls back the transaction open before the script", probes: [.skipped, .skipped],
            failedIndex: 2, startedInTransaction: true, isAutocommitAfter: true, expected: .priorTransactionLost
        ),
        OutcomeCase(
            label: "script committed, reopened, then rolled back its own transaction",
            probes: [.ran, .skipped], failedIndex: 2, startedInTransaction: true, isAutocommitAfter: true,
            expected: .scriptTransactionRolledBack
        ),
        OutcomeCase(
            label: "script committed before the failing step", probes: [.skipped, .ran], failedIndex: 2,
            startedInTransaction: true, isAutocommitAfter: true, expected: .unchanged
        ),
        OutcomeCase(
            label: "failure in autocommit with no transaction anywhere", probes: [.ran], failedIndex: 1,
            startedInTransaction: false, isAutocommitAfter: true, expected: .unchanged
        ),
        OutcomeCase(
            label: "script opened its own transaction and a step rolled it back", probes: [.skipped],
            failedIndex: 1, startedInTransaction: false, isAutocommitAfter: true,
            expected: .scriptTransactionRolledBack
        ),
        OutcomeCase(
            label: "failed probe before the failing step counts as in a transaction", probes: [.failed],
            failedIndex: 1, startedInTransaction: false, isAutocommitAfter: true,
            expected: .scriptTransactionRolledBack
        ),
        OutcomeCase(
            label: "failed probe with no proof the earlier transaction ended blocks", probes: [.skipped, .failed],
            failedIndex: 2, startedInTransaction: true, isAutocommitAfter: true, expected: .priorTransactionLost
        ),
        OutcomeCase(
            label: "missing probe result counts as failed", probes: [], failedIndex: 1,
            startedInTransaction: true, isAutocommitAfter: true, expected: .priorTransactionLost
        ),
    ]

    @Test(arguments: outcomeCases)
    func transactionOutcomeCaseTable(_ outcomeCase: OutcomeCase) {
        let outcome = LibSQLTransactionOutcome.afterBatch(
            probeResults: outcomeCase.probes,
            failedIndex: outcomeCase.failedIndex,
            startedInTransaction: outcomeCase.startedInTransaction,
            isAutocommitAfter: outcomeCase.isAutocommitAfter
        )
        #expect(outcome == outcomeCase.expected)
    }

    struct HeuristicCase: Sendable, CustomTestStringConvertible {
        let script: [String]
        let startedInTransaction: Bool
        let endsInTransaction: Bool
        let probes: [LibSQLProbeResult]

        var testDescription: String { script.joined(separator: "; ") }
    }

    static let heuristicCases: [HeuristicCase] = [
        HeuristicCase(
            script: ["SAVEPOINT a", "INSERT INTO t VALUES (1)", "RELEASE a", "INSERT INTO t VALUES (2)"],
            startedInTransaction: false, endsInTransaction: false, probes: [.skipped, .skipped, .ran]
        ),
        HeuristicCase(
            script: ["SAVEPOINT a", "SAVEPOINT b", "RELEASE SAVEPOINT A"],
            startedInTransaction: false, endsInTransaction: false, probes: [.skipped, .skipped]
        ),
        HeuristicCase(
            script: ["SAVEPOINT a", "SAVEPOINT b", "RELEASE b"],
            startedInTransaction: false, endsInTransaction: true, probes: [.skipped, .skipped]
        ),
        HeuristicCase(
            script: ["BEGIN", "SAVEPOINT a", "RELEASE a"],
            startedInTransaction: false, endsInTransaction: true, probes: [.skipped, .skipped]
        ),
        HeuristicCase(
            script: ["SAVEPOINT a", "ROLLBACK TO a", "SELECT 1"],
            startedInTransaction: false, endsInTransaction: true, probes: [.skipped, .skipped]
        ),
        HeuristicCase(
            script: ["SAVEPOINT \"Mixed Name\"", "RELEASE \"mixed name\""],
            startedInTransaction: false, endsInTransaction: false, probes: [.skipped]
        ),
        HeuristicCase(
            script: ["RELEASE earlier", "SELECT 1"],
            startedInTransaction: true, endsInTransaction: true, probes: [.skipped]
        ),
        HeuristicCase(
            script: ["INSERT INTO t VALUES (1)", "COMMIT", "BEGIN", "SELECT 1"],
            startedInTransaction: true, endsInTransaction: true, probes: [.skipped, .ran, .skipped]
        ),
        HeuristicCase(
            script: ["BEGIN", "ROLLBACK", "SELECT 1"],
            startedInTransaction: false, endsInTransaction: false, probes: [.skipped, .ran]
        ),
        // The two statements below arrive one per request during an import
        // that goes on past errors, so the savepoint they name was opened by
        // an earlier request.
        HeuristicCase(
            script: ["ROLLBACK TO SAVEPOINT earlier"],
            startedInTransaction: true, endsInTransaction: true, probes: []
        ),
        HeuristicCase(
            script: ["RELEASE SAVEPOINT earlier"],
            startedInTransaction: true, endsInTransaction: true, probes: []
        ),
    ]

    @Test(arguments: heuristicCases)
    func savepointAwareHeuristicTable(_ heuristicCase: HeuristicCase) {
        var model = LibSQLTransactionModel(inTransaction: heuristicCase.startedInTransaction)
        let probes = model.simulatedProbeResults(for: heuristicCase.script)
        #expect(model.inTransaction == heuristicCase.endsInTransaction)
        #expect(probes == heuristicCase.probes)
    }
}

// MARK: - A scripted Hrana server

/// Answers each pipeline after the connect handshake with the next scripted
/// response, in order, and records what each pipeline sent.
private final class ScriptedHranaServer: @unchecked Sendable {
    struct Sent {
        let baton: String?
        let requests: [[String: Any]]

        var types: [String] { requests.compactMap { $0["type"] as? String } }

        /// The batch steps of the first request, if it is a batch.
        var batchSteps: [[String: Any]] {
            ((requests.first?["batch"] as? [String: Any])?["steps"] as? [[String: Any]]) ?? []
        }

        var firstSQL: String? { (requests.first?["stmt"] as? [String: Any])?["sql"] as? String }
    }

    let host = "rollback-\(UUID().uuidString).test"
    private let lock = NSLock()
    private var responses: [[String: Any]]
    private var sent: [Sent] = []
    private var answeredHandshake = false

    init(responses: [[String: Any]]) {
        self.responses = responses
    }

    var pipelines: [Sent] { lock.withLock { sent } }

    func register(answersAutocommitConditionProbe: Bool = true) {
        LibSQLStubURLProtocol.register(
            host: host, answersAutocommitConditionProbe: answersAutocommitConditionProbe
        ) { [self] request, body in
            guard let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
            else { throw URLError(.badURL) }
            return (response, try JSONSerialization.data(withJSONObject: answer(body)))
        }
    }

    func unregister() {
        LibSQLStubURLProtocol.unregister(host: host)
    }

    func connect() async throws -> LibSQLConnection {
        try await LibSQLDriver.connect(
            .libsql(host: "https://\(host)"),
            sessionConfiguration: LibSQLStubURLProtocol.sessionConfiguration()
        )
    }

    private func answer(_ body: Data?) throws -> [String: Any] {
        guard let body,
              let json = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              let requests = json["requests"] as? [[String: Any]]
        else { throw URLError(.cannotParseResponse) }
        return try lock.withLock {
            if !answeredHandshake {
                answeredHandshake = true
                return ["results": [Hrana.execute(), Hrana.close()]]
            }
            sent.append(Sent(baton: json["baton"] as? String, requests: requests))
            guard !responses.isEmpty else { throw URLError(.resourceUnavailable) }
            return responses.removeFirst()
        }
    }
}

/// Builders for Hrana 3 response JSON.
private enum Hrana {
    enum Step {
        case ok(rows: [Int] = [], affected: Int = 0)
        case failed(String)
        case skipped
    }

    static func execute(affected: Int = 0) -> [String: Any] {
        ["type": "ok", "response": ["type": "execute", "result": result(rows: [], affected: affected)]]
    }

    static func close() -> [String: Any] {
        ["type": "ok", "response": ["type": "close"]]
    }

    static func autocommit(_ isAutocommit: Bool) -> [String: Any] {
        ["type": "ok", "response": ["type": "get_autocommit", "is_autocommit": isAutocommit]]
    }

    static func requestError(_ message: String) -> [String: Any] {
        ["type": "error", "error": ["message": message]]
    }

    static func batch(_ steps: [Step]) -> [String: Any] {
        var results: [Any] = []
        var errors: [Any] = []
        for step in steps {
            switch step {
            case .ok(let rows, let affected):
                results.append(result(rows: rows, affected: affected))
                errors.append(NSNull())
            case .failed(let message):
                results.append(NSNull())
                errors.append(["message": message, "code": "SQLITE_CONSTRAINT"])
            case .skipped:
                results.append(NSNull())
                errors.append(NSNull())
            }
        }
        return [
            "type": "ok",
            "response": ["type": "batch", "result": ["step_results": results, "step_errors": errors]],
        ]
    }

    static func pipeline(baton: String?, _ results: [[String: Any]]) -> [String: Any] {
        ["baton": baton ?? NSNull(), "base_url": NSNull(), "results": results]
    }

    private static func result(rows: [Int], affected: Int) -> [String: Any] {
        [
            "cols": rows.isEmpty ? [] : [["name": "v", "decltype": "INTEGER"]],
            "rows": rows.map { [["type": "integer", "value": String($0)]] },
            "affected_row_count": affected,
            "last_insert_rowid": NSNull(),
        ]
    }
}

private func collect(_ stream: AsyncThrowingStream<ResultEvent, Error>) async throws -> [ResultEvent] {
    var events: [ResultEvent] = []
    for try await event in stream {
        events.append(event)
    }
    return events
}

/// The events a stream yielded before it threw, and the error's text.
private func collectFailure(_ stream: AsyncThrowingStream<ResultEvent, Error>) async -> ([ResultEvent], String?) {
    var events: [ResultEvent] = []
    do {
        for try await event in stream {
            events.append(event)
        }
        return (events, nil)
    } catch let error as DriverError {
        return (events, error.detail)
    } catch {
        return (events, error.localizedDescription)
    }
}

private func intValues(_ events: [ResultEvent]) -> [Int64] {
    events.flatMap { event -> [Int64] in
        guard case .rows(let rows) = event else { return [] }
        return rows.compactMap { row in
            if case .int(let value) = row.first { return value }
            return nil
        }
    }
}

private let uniqueFailure = "UNIQUE constraint failed: t.v"
private var begun: [String: Any] { Hrana.pipeline(baton: "b1", [Hrana.execute(), Hrana.autocommit(false)]) }
private var insertedInTransaction: [String: Any] { Hrana.pipeline(baton: "b2", [Hrana.execute(affected: 1), Hrana.autocommit(false)]) }

// MARK: - Scripts against the scripted server

extension LibSQLScriptRollbackTests {
    /// The statements of an import that goes on past errors, one request
    /// each: a savepoint around every statement, released after a success,
    /// rolled back to and then released after a failure. Every request until
    /// `COMMIT` has to carry the baton of the one before it. The server
    /// refuses `get_autocommit` after each `RELEASE`, so the driver has to
    /// decide by itself that a release inside `BEGIN` ends nothing.
    @Test func savepointPerStatementKeepsTheStreamUntilCommit() async throws {
        let transactions = LibSQLDriver.dialect.transactions
        let begin = try #require(transactions.begin)
        let commit = try #require(transactions.commit)
        let savepoint = try #require(transactions.savepoint("sp"))
        let rollbackTo = try #require(transactions.rollbackToSavepoint("sp"))
        let release = try #require(transactions.releaseSavepoint("sp"))
        let autocommitUnknown = Hrana.requestError("no answer")
        let server = ScriptedHranaServer(responses: [
            Hrana.pipeline(baton: "b1", [Hrana.execute(), Hrana.autocommit(false)]),
            Hrana.pipeline(baton: "b2", [Hrana.execute(), Hrana.autocommit(false)]),
            Hrana.pipeline(baton: "b3", [Hrana.execute(affected: 1), Hrana.autocommit(false)]),
            Hrana.pipeline(baton: "b4", [Hrana.execute(), autocommitUnknown]),
            Hrana.pipeline(baton: "b5", [autocommitUnknown]),
            Hrana.pipeline(baton: "b6", [Hrana.execute(), Hrana.autocommit(false)]),
            Hrana.pipeline(baton: "b7", [Hrana.requestError(uniqueFailure), Hrana.autocommit(false)]),
            Hrana.pipeline(baton: "b8", [Hrana.execute(), Hrana.autocommit(false)]),
            Hrana.pipeline(baton: "b9", [Hrana.execute(), autocommitUnknown]),
            Hrana.pipeline(baton: "b10", [autocommitUnknown]),
            Hrana.pipeline(baton: nil, [Hrana.execute(), Hrana.autocommit(true)]),
        ])
        server.register()
        defer { server.unregister() }
        let conn = try await server.connect()
        defer { Task { await conn.close() } }

        for sql in [begin, savepoint, "INSERT INTO t VALUES (1)", release, savepoint] {
            _ = try await collect(conn.execute(sql))
        }
        let (_, failure) = await collectFailure(conn.execute("INSERT INTO t VALUES (1)"))
        #expect(failure?.contains(uniqueFailure) == true)
        for sql in [rollbackTo, release] {
            _ = try await collect(conn.execute(sql))
        }
        #expect(await conn.serverTransactionState() == .open)
        _ = try await collect(conn.execute(commit))

        #expect(await conn.serverTransactionState() == ServerTransactionState.none)
        let expectedBatons: [String?] = [nil, "b1", "b2", "b3", "b4", "b5", "b6", "b7", "b8", "b9", "b10"]
        #expect(server.pipelines.map(\.baton) == expectedBatons)
    }

    @Test func batchStepRollbackInsideOpenTransactionBlocksUntilRollback() async throws {
        let server = ScriptedHranaServer(responses: [
            begun,
            insertedInTransaction,
            // sqld keeps the stream after `get_autocommit`, so the answer
            // carries a baton even though the transaction is gone.
            Hrana.pipeline(baton: "b3", [Hrana.batch([.failed(uniqueFailure), .skipped, .skipped]), Hrana.autocommit(true)]),
            Hrana.pipeline(baton: nil, [Hrana.close()]),
            Hrana.pipeline(baton: nil, [Hrana.execute(affected: 1), Hrana.close()]),
        ])
        server.register()
        defer { server.unregister() }
        let conn = try await server.connect()
        defer { Task { await conn.close() } }

        _ = try await collect(conn.execute("BEGIN"))
        _ = try await collect(conn.execute("INSERT INTO t VALUES (1)"))
        let (_, failure) = await collectFailure(conn.execute("INSERT OR ROLLBACK INTO t VALUES (1); SELECT 1"))
        let message = try #require(failure)
        #expect(message.contains(uniqueFailure))
        #expect(message.localizedCaseInsensitiveContains("rolled back"))

        let sentBeforeRefusal = server.pipelines.count
        let (_, refusal) = await collectFailure(conn.execute("INSERT INTO t VALUES (2)"))
        #expect(refusal?.localizedCaseInsensitiveContains("ROLLBACK") == true)
        #expect(server.pipelines.count == sentBeforeRefusal)

        _ = try await collect(conn.execute("ROLLBACK"))
        #expect(server.pipelines.count == sentBeforeRefusal)
        _ = try await collect(conn.execute("INSERT INTO t VALUES (2)"))

        let pipelines = server.pipelines
        #expect(pipelines.count == 5)
        #expect(pipelines[2].baton == "b2")
        #expect(pipelines[2].types == ["batch", "get_autocommit"])
        #expect(pipelines[3].baton == "b3")
        #expect(pipelines[3].types == ["close"])
        #expect(pipelines[4].baton == nil)
    }

    @Test func batchThatCommitsBeforeFailingStepDoesNotFlagLostTransaction() async throws {
        let server = ScriptedHranaServer(responses: [
            begun,
            Hrana.pipeline(baton: nil, [Hrana.batch([.ok(), .ok(), .failed(uniqueFailure)]), Hrana.autocommit(true)]),
            Hrana.pipeline(baton: nil, [Hrana.execute(affected: 1), Hrana.close()]),
        ])
        server.register()
        defer { server.unregister() }
        let conn = try await server.connect()
        defer { Task { await conn.close() } }

        _ = try await collect(conn.execute("BEGIN"))
        let (_, failure) = await collectFailure(conn.execute("COMMIT; INSERT OR ROLLBACK INTO t VALUES (1)"))
        let message = try #require(failure)
        #expect(message.contains(uniqueFailure))
        #expect(!message.localizedCaseInsensitiveContains("rolled back"))

        _ = try await collect(conn.execute("INSERT INTO t VALUES (2)"))
        #expect(server.pipelines.count == 3)
        #expect(await conn.serverTransactionState() == ServerTransactionState.none)
    }

    @Test func batchOpeningItsOwnTransactionReportsRollbackNotice() async throws {
        let server = ScriptedHranaServer(responses: [
            Hrana.pipeline(baton: nil, [Hrana.batch([.ok(), .skipped, .failed(uniqueFailure)]), Hrana.autocommit(true)]),
            Hrana.pipeline(baton: nil, [Hrana.execute(affected: 1), Hrana.close()]),
        ])
        server.register()
        defer { server.unregister() }
        let conn = try await server.connect()
        defer { Task { await conn.close() } }

        let (_, failure) = await collectFailure(conn.execute("BEGIN; INSERT OR ROLLBACK INTO t VALUES (1)"))
        let message = try #require(failure)
        #expect(message.contains(uniqueFailure))
        #expect(message.localizedCaseInsensitiveContains("rolled back"))

        _ = try await collect(conn.execute("INSERT INTO t VALUES (2)"))
        #expect(server.pipelines.count == 2)
        #expect(await conn.serverTransactionState() == ServerTransactionState.none)
    }

    @Test func batchStepErrorWithTransactionStillOpenKeepsBaton() async throws {
        let server = ScriptedHranaServer(responses: [
            begun,
            Hrana.pipeline(baton: "b2", [
                Hrana.batch([.ok(affected: 1), .skipped, .failed("no such table: missing")]), Hrana.autocommit(false),
            ]),
            Hrana.pipeline(baton: "b3", [Hrana.execute(affected: 1), Hrana.autocommit(false)]),
        ])
        server.register()
        defer { server.unregister() }
        let conn = try await server.connect()
        defer { Task { await conn.close() } }

        _ = try await collect(conn.execute("BEGIN"))
        let (_, failure) = await collectFailure(conn.execute("INSERT INTO t VALUES (1); INSERT INTO missing VALUES (1)"))
        let message = try #require(failure)
        #expect(message.contains("no such table"))
        #expect(!message.localizedCaseInsensitiveContains("rolled back"))
        #expect(await conn.serverTransactionState() == .open)

        _ = try await collect(conn.execute("INSERT INTO t VALUES (2)"))
        #expect(server.pipelines[2].baton == "b2")
    }

    @Test func releaseOfOutermostSavepointBeforeFailingStepIsNotReportedAsRollback() async throws {
        let server = ScriptedHranaServer(responses: [
            Hrana.pipeline(baton: nil, [
                Hrana.batch([.ok(), .skipped, .ok(affected: 1), .skipped, .ok(), .ok(), .failed("no such table: missing")]),
                Hrana.autocommit(true),
            ]),
            Hrana.pipeline(baton: nil, [Hrana.execute(affected: 1), Hrana.close()]),
        ])
        server.register()
        defer { server.unregister() }
        let conn = try await server.connect()
        defer { Task { await conn.close() } }

        let (_, failure) = await collectFailure(conn.execute(
            "SAVEPOINT a; INSERT INTO t VALUES (1); RELEASE a; INSERT INTO missing VALUES (1)"
        ))
        let message = try #require(failure)
        #expect(message.contains("no such table"))
        #expect(!message.localizedCaseInsensitiveContains("rolled back"))

        _ = try await collect(conn.execute("INSERT INTO t VALUES (2)"))
        #expect(server.pipelines.count == 2)
    }

    @Test func savepointOpenedEarlierThenReleasedDoesNotBlockConnection() async throws {
        let server = ScriptedHranaServer(responses: [
            begun,
            Hrana.pipeline(baton: nil, [Hrana.batch([.ok(), .ok(), .failed(uniqueFailure)]), Hrana.autocommit(true)]),
            Hrana.pipeline(baton: nil, [Hrana.execute(affected: 1), Hrana.close()]),
        ])
        server.register()
        defer { server.unregister() }
        let conn = try await server.connect()
        defer { Task { await conn.close() } }

        _ = try await collect(conn.execute("SAVEPOINT a"))
        let (_, failure) = await collectFailure(conn.execute("RELEASE a; INSERT OR ROLLBACK INTO t VALUES (1)"))
        let message = try #require(failure)
        #expect(!message.localizedCaseInsensitiveContains("rolled back"))

        _ = try await collect(conn.execute("INSERT INTO t VALUES (2)"))
        #expect(server.pipelines.count == 3)
        #expect(await conn.serverTransactionState() == ServerTransactionState.none)
    }

    @Test func probeStepsAreHiddenAndUserResultsKeepOrder() async throws {
        let server = ScriptedHranaServer(responses: [
            begun,
            Hrana.pipeline(baton: "b2", [
                Hrana.batch([.ok(rows: [10]), .skipped, .ok(rows: [20]), .ok(rows: [1]), .ok(rows: [30])]),
                Hrana.autocommit(false),
            ]),
        ])
        server.register()
        defer { server.unregister() }
        let conn = try await server.connect()
        defer { Task { await conn.close() } }

        _ = try await collect(conn.execute("BEGIN"))
        let events = try await collect(conn.execute("SELECT 10; SELECT 20; SELECT 30"))
        #expect(intValues(events) == [10, 20, 30])
        #expect(events.filter { if case .complete = $0 { true } else { false } }.count == 3)

        let steps = server.pipelines[1].batchSteps
        let sql = steps.map { ($0["stmt"] as? [String: Any])?["sql"] as? String }
        #expect(sql == ["SELECT 10", "SELECT 1", "SELECT 20", "SELECT 1", "SELECT 30"])
        #expect(steps[1]["stmt"].flatMap { ($0 as? [String: Any])?["want_rows"] as? Bool } == false)
        let conditions = steps.map { $0["condition"] as? [String: Any] }
        #expect(conditions[0] == nil)
        for (index, okStep) in [(1, 0), (2, 0), (3, 2), (4, 2)] {
            let condition = try #require(conditions[index])
            if index % 2 == 1 {
                #expect(condition["type"] as? String == "and")
                let conds = try #require(condition["conds"] as? [[String: Any]])
                #expect(conds.first?["type"] as? String == "ok")
                #expect(conds.first?["step"] as? Int == okStep)
                #expect(conds.last?["type"] as? String == "is_autocommit")
            } else {
                #expect(condition["type"] as? String == "ok")
                #expect(condition["step"] as? Int == okStep)
            }
        }
    }

    @Test func missingAutocommitResultUsesFreshBaton() async throws {
        let server = ScriptedHranaServer(responses: [
            begun,
            Hrana.pipeline(baton: "b2", [Hrana.batch([.ok(affected: 1), .skipped, .ok(affected: 1)])]),
            Hrana.pipeline(baton: "b3", [Hrana.autocommit(false)]),
            Hrana.pipeline(baton: "b4", [Hrana.execute(affected: 1), Hrana.autocommit(false)]),
        ])
        server.register()
        defer { server.unregister() }
        let conn = try await server.connect()
        defer { Task { await conn.close() } }

        _ = try await collect(conn.execute("BEGIN"))
        _ = try await collect(conn.execute("INSERT INTO t VALUES (1); INSERT INTO t VALUES (2)"))
        #expect(await conn.serverTransactionState() == .open)
        _ = try await collect(conn.execute("INSERT INTO t VALUES (3)"))

        let pipelines = server.pipelines
        #expect(pipelines[2].types == ["get_autocommit"])
        #expect(pipelines[2].baton == "b2")
        #expect(pipelines[3].baton == "b3")
    }

    @Test func missingAutocommitResultWithoutBatonTreatsTransactionAsLost() async throws {
        let server = ScriptedHranaServer(responses: [
            begun,
            Hrana.pipeline(baton: nil, [Hrana.batch([.ok(affected: 1), .skipped, .ok(affected: 1)])]),
        ])
        server.register()
        defer { server.unregister() }
        let conn = try await server.connect()
        defer { Task { await conn.close() } }

        _ = try await collect(conn.execute("BEGIN"))
        let (events, failure) = await collectFailure(conn.execute("COMMIT; INSERT INTO t VALUES (2)"))
        #expect(events.filter { if case .complete = $0 { true } else { false } }.count == 2)
        #expect(failure?.localizedCaseInsensitiveContains("rolled back") == true)
        #expect(await conn.serverTransactionState() == .open)

        let (_, refusal) = await collectFailure(conn.execute("INSERT INTO t VALUES (3)"))
        #expect(refusal?.localizedCaseInsensitiveContains("ROLLBACK") == true)
        #expect(server.pipelines.count == 2)
    }

    @Test func serverWithoutAutocommitConditionFallsBackToSavepointAwareHeuristic() async throws {
        let server = ScriptedHranaServer(responses: [
            Hrana.pipeline(baton: nil, [Hrana.requestError("unknown variant `is_autocommit`"), Hrana.close()]),
            Hrana.pipeline(baton: nil, [
                Hrana.batch([.ok(), .ok(affected: 1), .ok(), .failed(uniqueFailure)]), Hrana.autocommit(true),
            ]),
            Hrana.pipeline(baton: nil, [Hrana.execute(affected: 1), Hrana.close()]),
        ])
        server.register(answersAutocommitConditionProbe: false)
        defer { server.unregister() }
        let conn = try await server.connect()
        defer { Task { await conn.close() } }

        let (_, failure) = await collectFailure(conn.execute(
            "SAVEPOINT a; INSERT INTO t VALUES (1); RELEASE a; INSERT OR ROLLBACK INTO t VALUES (1)"
        ))
        let message = try #require(failure)
        #expect(message.contains(uniqueFailure))
        #expect(!message.localizedCaseInsensitiveContains("rolled back"))
        _ = try await collect(conn.execute("INSERT INTO t VALUES (2)"))

        let pipelines = server.pipelines
        #expect(pipelines.count == 3)
        let steps = pipelines[1].batchSteps
        #expect(steps.count == 4)
        let conditionTypes = steps.compactMap { ($0["condition"] as? [String: Any])?["type"] as? String }
        #expect(conditionTypes == ["ok", "ok", "ok"])
    }

    @Test func serverWithoutAutocommitConditionStillBlocksLostTransaction() async throws {
        let server = ScriptedHranaServer(responses: [
            Hrana.pipeline(baton: nil, [Hrana.requestError("unknown variant `is_autocommit`"), Hrana.close()]),
            begun,
            Hrana.pipeline(baton: "b2", [
                Hrana.batch([.ok(affected: 1), .failed(uniqueFailure)]), Hrana.autocommit(true),
            ]),
            Hrana.pipeline(baton: nil, [Hrana.close()]),
        ])
        server.register(answersAutocommitConditionProbe: false)
        defer { server.unregister() }
        let conn = try await server.connect()
        defer { Task { await conn.close() } }

        _ = try await collect(conn.execute("BEGIN"))
        let (_, failure) = await collectFailure(conn.execute(
            "INSERT INTO t VALUES (1); INSERT OR ROLLBACK INTO t VALUES (1)"
        ))
        let message = try #require(failure)
        #expect(message.contains(uniqueFailure))
        #expect(message.localizedCaseInsensitiveContains("rolled back"))
        #expect(await conn.serverTransactionState() == .open)

        let sentBeforeRefusal = server.pipelines.count
        let (_, refusal) = await collectFailure(conn.execute("INSERT INTO t VALUES (2)"))
        #expect(refusal?.localizedCaseInsensitiveContains("ROLLBACK") == true)
        #expect(server.pipelines.count == sentBeforeRefusal)

        let pipelines = server.pipelines
        #expect(pipelines[2].batchSteps.count == 2)
        #expect(pipelines[3].baton == "b2")
        #expect(pipelines[3].types == ["close"])
    }

    @Test func lostTransactionReportsOpenStateUntilRollback() async throws {
        let server = ScriptedHranaServer(responses: [
            begun,
            Hrana.pipeline(baton: nil, [Hrana.batch([.ok(affected: 1), .skipped, .failed(uniqueFailure)]), Hrana.autocommit(true)]),
        ])
        server.register()
        defer { server.unregister() }
        let conn = try await server.connect()
        defer { Task { await conn.close() } }

        _ = try await collect(conn.execute("BEGIN"))
        _ = await collectFailure(conn.execute("INSERT INTO t VALUES (1); INSERT OR ROLLBACK INTO t VALUES (1)"))
        #expect(await conn.serverTransactionState() == .open)
        _ = await collectFailure(conn.execute("INSERT INTO t VALUES (2)"))
        #expect(await conn.serverTransactionState() == .open)
    }

    @Test func stateIsNoneAfterRollbackUnlocksConnection() async throws {
        let server = ScriptedHranaServer(responses: [
            begun,
            Hrana.pipeline(baton: nil, [Hrana.batch([.ok(affected: 1), .skipped, .failed(uniqueFailure)]), Hrana.autocommit(true)]),
        ])
        server.register()
        defer { server.unregister() }
        let conn = try await server.connect()
        defer { Task { await conn.close() } }

        _ = try await collect(conn.execute("BEGIN"))
        _ = await collectFailure(conn.execute("INSERT INTO t VALUES (1); INSERT OR ROLLBACK INTO t VALUES (1)"))
        _ = try await collect(conn.execute("ROLLBACK"))
        #expect(await conn.serverTransactionState() == ServerTransactionState.none)
    }

    @Test func stateIsNoneAfterAutocommitScript() async throws {
        let server = ScriptedHranaServer(responses: [
            Hrana.pipeline(baton: nil, [Hrana.batch([.ok(affected: 1), .ok(affected: 1)]), Hrana.close()]),
            begun,
            Hrana.pipeline(baton: nil, [Hrana.execute(), Hrana.autocommit(true)]),
        ])
        server.register()
        defer { server.unregister() }
        let conn = try await server.connect()
        defer { Task { await conn.close() } }

        #expect(await conn.serverTransactionState() == ServerTransactionState.none)
        _ = try await collect(conn.execute("INSERT INTO t VALUES (1); INSERT INTO t VALUES (2)"))
        #expect(await conn.serverTransactionState() == ServerTransactionState.none)
        _ = try await collect(conn.execute("BEGIN"))
        #expect(await conn.serverTransactionState() == .open)
        _ = try await collect(conn.execute("COMMIT"))
        #expect(await conn.serverTransactionState() == ServerTransactionState.none)
    }

    @Test func scriptOpenedTransactionLostWithStreamReportsNotice() async throws {
        let server = ScriptedHranaServer(responses: [
            Hrana.pipeline(baton: nil, [Hrana.batch([.ok(), .skipped, .ok(affected: 1)]), Hrana.autocommit(false)]),
            Hrana.pipeline(baton: nil, [Hrana.execute(affected: 1), Hrana.close()]),
        ])
        server.register()
        defer { server.unregister() }
        let conn = try await server.connect()
        defer { Task { await conn.close() } }

        let (events, failure) = await collectFailure(conn.execute("BEGIN; INSERT INTO t VALUES (1)"))
        #expect(events.filter { if case .complete = $0 { true } else { false } }.count == 2)
        #expect(failure == "The transaction this script opened was rolled back because the server ended the stream.")
        #expect(await conn.serverTransactionState() == ServerTransactionState.none)

        _ = try await collect(conn.execute("INSERT INTO t VALUES (2)"))
        #expect(server.pipelines.count == 2)
    }
}
