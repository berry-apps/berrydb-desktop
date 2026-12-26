import BerryDriverKit
import BerryDriverSQLite
import Foundation
import Testing

@testable import BerryAI
@testable import BerryCore

/// The panel's gate: records every card and answers each with `approves`.
/// `trusts` stands for Run All Safe having been used this turn.
@MainActor
private final class RoutingGate: AIApprovalGate {
    var approves: Bool
    var trusts = false
    /// Runs while a card is open.
    var meanwhile: @MainActor () async -> Void = {}
    private(set) var cards: [String] = []
    private(set) var reasons: [ReadOnlyUnavailableReason] = []

    init(approves: Bool) { self.approves = approves }

    func approve(sql: String, danger: DangerLevel, autoApprovable: Bool) async -> Bool {
        cards.append(sql)
        await meanwhile()
        return approves
    }

    func trustsWithoutCard(sql: String, danger: DangerLevel) -> Bool { trusts }

    func approveOnSessionConnection(
        sql: String, danger: DangerLevel, reason: ReadOnlyUnavailableReason, timeoutSeconds: TimeInterval
    ) async -> Bool {
        cards.append(sql)
        reasons.append(reason)
        return approves
    }
}

/// Stands in for macOS and its question for the owner of the Mac.
private final class OwnerAnswer: OwnerCheck, @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [OwnerQuestion] = []
    private let isConfirmed: Bool

    init(isConfirmed: Bool) { self.isConfirmed = isConfirmed }

    var questions: [OwnerQuestion] { lock.withLock { asked } }

    func confirms(_ question: OwnerQuestion) async -> Bool {
        lock.withLock { asked.append(question) }
        return isConfirmed
    }
}

/// Records each statement and the path it took, and answers it with one
/// row. Serves as a session's own connection and as its read-only one.
private actor RecordingConnection: ReadOnlyExecuting {
    nonisolated let id = UUID()
    private let readOnlyFailure: DriverError?
    private(set) var onSessionPath: [String] = []
    private(set) var onReadOnlyPath: [String] = []

    init(readOnlyFailure: DriverError? = nil) {
        self.readOnlyFailure = readOnlyFailure
    }

    nonisolated func execute(_ sql: String) -> AsyncThrowingStream<ResultEvent, Error> {
        AsyncThrowingStream { continuation in
            Task { await self.run(sql, readOnly: false, continuation) }
        }
    }

    nonisolated func executeReadOnly(_ sql: String, timeout: Duration) -> AsyncThrowingStream<ResultEvent, Error> {
        AsyncThrowingStream { continuation in
            Task { await self.run(sql, readOnly: true, continuation) }
        }
    }

    private func run(_ sql: String, readOnly: Bool, _ continuation: AsyncThrowingStream<ResultEvent, Error>.Continuation) {
        if readOnly {
            onReadOnlyPath.append(sql)
            if let readOnlyFailure {
                continuation.finish(throwing: readOnlyFailure)
                return
            }
        } else {
            onSessionPath.append(sql)
        }
        continuation.yield(.columns([ColumnMeta(name: "id", declaredType: "INTEGER")]))
        continuation.yield(.rows([[.int(1)]]))
        continuation.yield(.complete(QueryStats(rowsAffected: nil, duration: .zero)))
        continuation.finish()
    }

    func prepareReadOnly() async throws {}
    nonisolated func cancelCurrentQuery() {}
    func setDatabase(_ name: String) async throws {}
    nonisolated var introspector: any Introspector { fatalError("unused") }
    func ping() async -> Bool { true }
    func close() async {}
}

/// A session's own connection on an engine without the read-only contract.
private actor PlainRecordingConnection: DriverConnection {
    nonisolated let id = UUID()
    private(set) var onSessionPath: [String] = []

    nonisolated func execute(_ sql: String) -> AsyncThrowingStream<ResultEvent, Error> {
        AsyncThrowingStream { continuation in
            Task {
                await self.record(sql)
                continuation.yield(.complete(QueryStats(rowsAffected: nil, duration: .zero)))
                continuation.finish()
            }
        }
    }

    private func record(_ sql: String) { onSessionPath.append(sql) }
    nonisolated func cancelCurrentQuery() {}
    func setDatabase(_ name: String) async throws {}
    nonisolated var introspector: any Introspector { fatalError("unused") }
    func ping() async -> Bool { true }
    func close() async {}
}

/// The panel's routing closure with a fixed answer; counts its calls and
/// the read-only connection's hand-backs.
@MainActor
private final class Routing {
    enum Answer {
        case readOnly
        case notSupported
        case unavailable(ReadOnlyUnavailableReason)
    }

    let readOnly: RecordingConnection
    let answer: Answer
    private(set) var calls = 0
    private(set) var handedBack: [Bool] = []

    init(_ answer: Answer, readOnly: RecordingConnection = RecordingConnection()) {
        self.answer = answer
        self.readOnly = readOnly
    }

    func route(_ session: Session) async -> ReadOnlyRoute {
        calls += 1
        switch answer {
        case .readOnly:
            return .readOnly(ReadOnlyLease(connection: readOnly) { failed in await self.handBack(failed) })
        case .notSupported:
            return .notSupported
        case .unavailable(let reason):
            return .unavailable(reason)
        }
    }

    private func handBack(_ failed: Bool) { handedBack.append(failed) }
}

@MainActor
@Suite("QueryToolExecutor read-only routing")
struct QueryToolExecutorReadOnlyRoutingTests {
    private func session(main: any DriverConnection, capabilities: Capabilities = Capabilities()) -> Session {
        Session(
            id: UUID(), profileID: nil, isProduction: false,
            config: ConnectionConfig(driver: .sqlite, name: "scripted"),
            connection: main,
            capabilities: capabilities, dialect: SQLiteDialect(),
            driverDisplayName: "Scripted", tunnel: nil, recordHistory: false
        )
    }

    private func executor(
        _ session: Session, gate: RoutingGate, routing: Routing?,
        autoRun: Bool = true, sampleRows: Bool = false, tab: [String] = []
    ) -> QueryToolExecutor {
        var route: (@MainActor (Session) async -> ReadOnlyRoute)?
        if let routing {
            route = { await routing.route($0) }
        }
        return QueryToolExecutor(
            session: session, gate: gate,
            options: .init(allowSampleRows: sampleRows, autoApproveSelects: autoRun),
            onPropose: { _, _ in },
            activeTabStatements: { _ in tab },
            readOnlyRoute: route
        )
    }

    private func runSQL(_ executor: QueryToolExecutor, _ sql: String) async -> ToolOutcome {
        await executor.execute(AIToolCall(id: "c", name: "run_sql", args: ["sql": sql]))
    }

    /// Polls rather than suspends. The deadline is long because the whole
    /// suite runs in parallel on a loaded machine; it only costs time when
    /// the condition never holds.
    private func waitUntil(_ condition: () async -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(150)
        while await !condition() {
            guard ContinuousClock.now < deadline, !Task.isCancelled else {
                Issue.record("condition not met in time")
                return
            }
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    /// The connection is lost and replaced while the card is open, and the
    /// person is told what went with it at another statement.
    @Test(arguments: ["run_sql", "run_tab_statements"])
    func aCardApprovedForALostConnectionSendsNothing(tool: String) async {
        let main = RecordingConnection()
        let session = self.session(main: main, capabilities: Capabilities(transactions: true))
        let sql = "UPDATE t SET name = 'b' WHERE id = 1"
        let gate = RoutingGate(approves: true)
        gate.meanwhile = {
            _ = session.suspend()
            session.gate.resume(refusingNext: [.transactionLost])
            let told = await #expect(throws: DriverError.self) {
                for try await _ in QueryService.execute("SELECT 1", on: session) {}
            }
            #expect(told?.localizedDescription == DriverError.notSent(.transactionLost).localizedDescription)
        }
        let executor = self.executor(session, gate: gate, routing: nil, tab: [sql])
        let call = AIToolCall(id: "c", name: tool, args: ["sql": sql])
        let refused = await executor.execute(call)
        let reason = DriverError.notSent(.connectionDown).localizedDescription
        #expect(refused.resultJSON?.contains(reason) == true, "\(String(describing: refused.resultJSON))")
        #expect(gate.cards == [sql])
        #expect(await main.onSessionPath.isEmpty)

        gate.meanwhile = {}
        _ = await executor.execute(call)
        #expect(await main.onSessionPath == [sql])
        SessionStateTracker.shared.forget(sessionID: session.id)
    }

    @Test func anAutomaticRunGoesToTheReadOnlyConnection() async {
        let main = RecordingConnection()
        let gate = RoutingGate(approves: false)
        let routing = Routing(.readOnly)

        let outcome = await runSQL(executor(session(main: main), gate: gate, routing: routing), "SELECT id FROM t")

        #expect(outcome.status == "ok")
        #expect(gate.cards.isEmpty)
        #expect(await routing.readOnly.onReadOnlyPath == ["SELECT id FROM t LIMIT 1000"])
        #expect(await main.onSessionPath.isEmpty)
    }

    @Test func anAutomaticRunThatCannotUseTheReadOnlyConnectionWaitsForACard() async {
        let main = RecordingConnection()
        let gate = RoutingGate(approves: false)
        let routing = Routing(.unavailable(.sessionState))

        let outcome = await runSQL(executor(session(main: main), gate: gate, routing: routing), "SELECT id FROM t")

        #expect(outcome.status == "denied")
        #expect(gate.reasons == [.sessionState])
        #expect(await main.onSessionPath.isEmpty)
    }

    @Test func onceItsCardIsApprovedTheStatementRunsOnTheSessionConnection() async {
        let main = RecordingConnection()
        let gate = RoutingGate(approves: true)
        let routing = Routing(.unavailable(.connectionFailed("too many connections")))

        let outcome = await runSQL(executor(session(main: main), gate: gate, routing: routing), "SELECT id FROM t")

        #expect(outcome.status == "ok")
        #expect(gate.reasons == [.connectionFailed("too many connections")])
        #expect(await main.onSessionPath == ["SELECT id FROM t LIMIT 1000"])
        #expect(await routing.readOnly.onReadOnlyPath.isEmpty)
    }

    /// A function the classifier cannot see into wrote, and the server
    /// refused it. The model gets the refusal; the statement does not run
    /// again anywhere.
    @Test func aWriteTheServerRefusedIsNeverRetriedOnTheSessionConnection() async {
        let main = RecordingConnection()
        let gate = RoutingGate(approves: true)
        var fields = ServerErrorFields()
        fields.code = "25006"
        fields.detail = "Failing row contains (7, ann@example.com)."
        let refusing = RecordingConnection(readOnlyFailure: .queryFailed(
            message: "cannot execute INSERT in a read-only transaction", code: nil, fields: fields
        ))
        let routing = Routing(.readOnly, readOnly: refusing)

        let outcome = await runSQL(executor(session(main: main), gate: gate, routing: routing), "SELECT write_audit_row()")

        #expect(outcome.status == "error")
        #expect(outcome.resultJSON?.contains("(25006): cannot execute INSERT in a read-only transaction") == true)
        // The model does not get the row the server names.
        #expect(outcome.resultJSON?.contains("example.com") == false)
        #expect(gate.cards.isEmpty)
        #expect(await main.onSessionPath.isEmpty)
    }

    /// Guard: the app's own sample falls back to the session's connection
    /// when the read-only one is lost, but a model's statement does not. It
    /// may already have run before the drop, so the model gets the lost
    /// connection, with no card and no second run, and the dropped
    /// connection goes back as failed for the pool to replace.
    @Test func aModelStatementOnALostReadOnlyConnectionIsNeverRetried() async {
        let main = RecordingConnection()
        let gate = RoutingGate(approves: true)
        let routing = Routing(.readOnly, readOnly: RecordingConnection(readOnlyFailure: .connectionLost("PostgreSQL connection closed")))

        let outcome = await runSQL(executor(session(main: main), gate: gate, routing: routing), "SELECT 1")

        #expect(outcome.status == "error")
        #expect(gate.cards.isEmpty)
        #expect(await main.onSessionPath.isEmpty)
        await waitUntil { routing.handedBack.count == 1 }
        #expect(routing.handedBack == [true])
    }

    /// The read-only mode could not start, so the statement never ran; it
    /// gets the card, as when the connection could not open.
    @Test func aReadOnlyModeThatCannotStartFallsBackToTheCard() async {
        let main = RecordingConnection()
        let gate = RoutingGate(approves: true)
        let refusing = RecordingConnection(readOnlyFailure: .readOnlyUnavailable("BEGIN refused in statement pooling mode"))
        let routing = Routing(.readOnly, readOnly: refusing)

        let outcome = await runSQL(executor(session(main: main), gate: gate, routing: routing), "SELECT id FROM t")

        #expect(outcome.status == "ok")
        #expect(gate.reasons == [.connectionFailed("BEGIN refused in statement pooling mode")])
        #expect(await main.onSessionPath == ["SELECT id FROM t LIMIT 1000"])
    }

    /// Guard: a statement the user approved on its own card, a write among
    /// them, runs on the session's own connection as before.
    @Test func aCardApprovedStatementStaysOnTheSessionConnection() async {
        let main = RecordingConnection()
        let gate = RoutingGate(approves: true)
        let routing = Routing(.readOnly)
        let executor = executor(session(main: main), gate: gate, routing: routing, autoRun: false)

        _ = await runSQL(executor, "SELECT id FROM t")
        _ = await runSQL(executor, "INSERT INTO t (id) VALUES (2)")

        #expect(gate.cards == ["SELECT id FROM t", "INSERT INTO t (id) VALUES (2)"])
        #expect(await main.onSessionPath == ["SELECT id FROM t LIMIT 1000", "INSERT INTO t (id) VALUES (2)"])
        #expect(routing.calls == 0)
    }

    /// Guard: SQL Server and DynamoDB have no read-only connection and keep
    /// running a proven read without a card on their own connection.
    @Test func anEngineWithoutTheContractKeepsAutomaticRunsOnItsConnection() async {
        let viaRouting = PlainRecordingConnection()
        let withoutRouting = PlainRecordingConnection()
        let gate = RoutingGate(approves: false)

        _ = await runSQL(executor(session(main: viaRouting), gate: gate, routing: Routing(.notSupported)), "SELECT id FROM t")
        _ = await runSQL(executor(session(main: withoutRouting), gate: gate, routing: nil), "SELECT id FROM t")

        #expect(gate.cards.isEmpty)
        #expect(await viaRouting.onSessionPath == ["SELECT id FROM t LIMIT 1000"])
        #expect(await withoutRouting.onSessionPath == ["SELECT id FROM t LIMIT 1000"])
    }

    /// The person's next statement is held back once after a lost
    /// transaction. A read they did not start takes nothing of that away.
    @Test func anAutomaticRunLeavesTheRefusalToThePersonsNextStatement() async {
        let main = PlainRecordingConnection()
        let gate = RoutingGate(approves: true)
        let opened = session(main: main, capabilities: Capabilities(transactions: true))
        opened.gate.resume(refusingNext: [.transactionLost])

        let read = await runSQL(executor(opened, gate: gate, routing: Routing(.notSupported)), "SELECT id FROM t")
        #expect(read.status == "ok")
        #expect(gate.cards.isEmpty)
        #expect(await main.onSessionPath == ["SELECT id FROM t LIMIT 1000"])

        let error = await #expect(throws: DriverError.self) {
            for try await _ in QueryService.execute("UPDATE t SET id = 2 WHERE id = 1", on: opened) {}
        }
        #expect(error?.localizedDescription == DriverError.notSent(.transactionLost).localizedDescription)
        #expect(await main.onSessionPath.count == 1)
    }

    /// One the person approved is their statement.
    @Test func anApprovedStatementTakesTheRefusal() async {
        let main = PlainRecordingConnection()
        let gate = RoutingGate(approves: true)
        let opened = session(main: main, capabilities: Capabilities(transactions: true))
        opened.gate.resume(refusingNext: [.transactionLost])

        let write = await runSQL(executor(opened, gate: gate, routing: nil), "UPDATE t SET id = 2 WHERE id = 1")
        #expect(write.status == "error")
        #expect(gate.cards == ["UPDATE t SET id = 2 WHERE id = 1"])
        #expect(await main.onSessionPath.isEmpty)
    }

    /// A route that says an engine with the contract has no read-only
    /// connection is wired wrong; the statement still gets the card rather
    /// than running on the session's own connection without one.
    @Test func aRouteThatDeniesTheContractOfAnEngineThatHasItStillGetsACard() async {
        let main = RecordingConnection()
        let gate = RoutingGate(approves: false)

        let outcome = await runSQL(executor(session(main: main), gate: gate, routing: Routing(.notSupported)), "SELECT id FROM t")

        #expect(outcome.status == "denied")
        #expect(gate.reasons == [.connectionFailed(ReadOnlyUnavailableReason.notSetUpDetail)])
        #expect(await main.onSessionPath.isEmpty)
    }

    /// The route answered once the tool's deadline had passed. A card then
    /// would expire as it showed, and the model would read a denial nobody
    /// made; the call reports the deadline instead.
    @Test func noCardIsShownOnceTheDeadlineHasPassed() async {
        let main = RecordingConnection()
        let gate = RoutingGate(approves: true)
        let clock = TestClock()
        let executor = QueryToolExecutor(
            session: session(main: main), gate: gate,
            onPropose: { _, _ in },
            readOnlyRoute: { _ in
                // The route answers after the deadline has passed on the
                // executor's clock, without waiting for it in real time.
                clock.advance(by: 1)
                return .unavailable(.sessionState)
            },
            executionDeadlineSeconds: 0.1,
            now: { clock.now }
        )

        let outcome = await runSQL(executor, "SELECT id FROM t")

        #expect(outcome.status == "error")
        #expect(outcome.resultJSON?.contains("tool deadline") == true, "\(String(describing: outcome.resultJSON))")
        #expect(gate.cards.isEmpty)
        #expect(await main.onSessionPath.isEmpty)
    }

    @Test func withoutRoutingAnEngineWithTheContractGetsACard() async {
        let main = RecordingConnection()
        let gate = RoutingGate(approves: false)

        let outcome = await runSQL(executor(session(main: main), gate: gate, routing: nil), "SELECT id FROM t")

        #expect(outcome.status == "denied")
        #expect(gate.cards == ["SELECT id FROM t"])
        #expect(await main.onSessionPath.isEmpty)
    }

    /// Run All Safe lets later reads through without a card; they are
    /// automatic runs and go to the read-only connection.
    @Test func aStatementTheGateTrustsGoesThroughTheReadOnlyRoute() async {
        let main = RecordingConnection()
        let gate = RoutingGate(approves: false)
        gate.trusts = true
        let routing = Routing(.readOnly)

        let outcome = await runSQL(executor(session(main: main), gate: gate, routing: routing, autoRun: false), "SELECT id FROM t")

        #expect(outcome.status == "ok")
        #expect(gate.cards.isEmpty)
        #expect(await routing.readOnly.onReadOnlyPath == ["SELECT id FROM t LIMIT 1000"])
        #expect(await main.onSessionPath.isEmpty)
    }

    /// A trust skips the statement's own card, never the card that says the
    /// read-only connection cannot take it.
    @Test func aTrustedStatementThatCannotUseTheReadOnlyConnectionStillGetsACard() async {
        let main = RecordingConnection()
        let gate = RoutingGate(approves: false)
        gate.trusts = true
        let routing = Routing(.unavailable(.sessionState))

        let outcome = await runSQL(executor(session(main: main), gate: gate, routing: routing, autoRun: false), "SELECT id FROM t")

        #expect(outcome.status == "denied")
        #expect(gate.reasons == [.sessionState])
        #expect(await main.onSessionPath.isEmpty)
    }

    /// The statement is built from a quoted table name and a LIMIT, so it
    /// keeps running without a card.
    @Test func sampleRowsUseTheReadOnlyConnectionWhenTheyCan() async {
        let main = RecordingConnection()
        let gate = RoutingGate(approves: false)
        let routing = Routing(.readOnly)
        let executor = executor(session(main: main), gate: gate, routing: routing, sampleRows: true)

        let outcome = await executor.execute(AIToolCall(id: "c", name: "get_sample_rows", args: ["table": "t"]))

        #expect(outcome.status == "ok")
        #expect(await routing.readOnly.onReadOnlyPath == [#"SELECT * FROM "t" LIMIT 20"#])
        #expect(await main.onSessionPath.isEmpty)
        #expect(gate.cards.isEmpty)
    }

    @Test func sampleRowsRunOnTheSessionConnectionWithoutACardOtherwise() async {
        let main = RecordingConnection()
        let gate = RoutingGate(approves: false)
        let executor = executor(
            session(main: main), gate: gate, routing: Routing(.unavailable(.sessionState)), sampleRows: true
        )

        let outcome = await executor.execute(AIToolCall(id: "c", name: "get_sample_rows", args: ["table": "t"]))

        #expect(outcome.status == "ok")
        #expect(await main.onSessionPath == [#"SELECT * FROM "t" LIMIT 20"#])
        #expect(gate.cards.isEmpty)
    }

    /// A read-only connection that dropped says nothing about the sample,
    /// which the app builds itself: it runs on the session's own connection,
    /// as when the read-only mode could not start, and the dropped
    /// connection goes back as failed, so the pool checks it and replaces it.
    @Test func sampleRowsFallBackToTheSessionConnectionWhenTheReadOnlyConnectionIsLost() async throws {
        let main = RecordingConnection()
        let gate = RoutingGate(approves: false)
        let routing = Routing(.readOnly, readOnly: RecordingConnection(readOnlyFailure: .connectionLost("PostgreSQL connection closed")))
        let executor = executor(session(main: main), gate: gate, routing: routing, sampleRows: true)

        let outcome = await executor.execute(AIToolCall(id: "c", name: "get_sample_rows", args: ["table": "t"]))

        #expect(outcome.status == "ok", "\(String(describing: outcome.resultJSON))")
        let payload = try JSONSerialization.jsonObject(with: Data((outcome.resultJSON ?? "{}").utf8)) as? [String: Any]
        #expect(payload?["rows"] as? [[String]] == [["1"]])
        #expect(await routing.readOnly.onReadOnlyPath == [#"SELECT * FROM "t" LIMIT 20"#])
        #expect(await main.onSessionPath == [#"SELECT * FROM "t" LIMIT 20"#])
        #expect(gate.cards.isEmpty)
        await waitUntil { routing.handedBack.count == 1 }
        #expect(routing.handedBack == [true])
    }

    @Test func eachTabStatementThatRunsAutomaticallyGoesToTheReadOnlyConnection() async {
        let main = RecordingConnection()
        let gate = RoutingGate(approves: true)
        let routing = Routing(.readOnly)
        let executor = executor(
            session(main: main), gate: gate, routing: routing,
            tab: ["SELECT id FROM t", "UPDATE t SET id = 2 WHERE id = 1", "SELECT 1"]
        )

        let outcome = await executor.execute(AIToolCall(id: "c", name: "run_tab_statements", args: ["which": "all"]))

        #expect(outcome.status == "ok")
        #expect(gate.cards == ["UPDATE t SET id = 2 WHERE id = 1"])
        #expect(await routing.readOnly.onReadOnlyPath == ["SELECT id FROM t LIMIT 1000", "SELECT 1 LIMIT 1000"])
        #expect(await main.onSessionPath == ["UPDATE t SET id = 2 WHERE id = 1"])
    }

    /// A document store has no read-only connection; its boundary learns
    /// which statements ran without a card, so it can refuse one that
    /// resolves to a write.
    @Test func theDocumentStoreLearnsWhichStatementsRanWithoutACard() async {
        let gate = RoutingGate(approves: true)
        var calls: [(sql: String, autoRun: Bool)] = []
        let executor = QueryToolExecutor(
            gate: gate,
            onPropose: { _, _ in },
            executeStatement: { sql, _, autoRun, _ in
                calls.append((sql, autoRun))
                return .payload(["executed": true])
            }
        )

        _ = await runSQL(executor, "db.users.find({})")
        _ = await runSQL(executor, "db.users.deleteMany({})")

        #expect(calls.map(\.sql) == ["db.users.find({})", "db.users.deleteMany({})"])
        #expect(calls.map(\.autoRun) == [true, false])
        #expect(gate.cards == ["db.users.deleteMany({})"])
    }

    /// Each statement hands the connection back once, so its idle countdown
    /// starts; a refused write counts as a failure, which makes the pool
    /// check that the connection still answers.
    @Test func theConnectionIsHandedBackOncePerStatement() async {
        let main = RecordingConnection()
        let gate = RoutingGate(approves: false)
        let refusing = Routing(.readOnly, readOnly: RecordingConnection(readOnlyFailure: .queryFailed(message: "read-only", code: nil)))
        let healthy = Routing(.readOnly)

        _ = await runSQL(executor(session(main: main), gate: gate, routing: healthy), "SELECT id FROM t")
        _ = await runSQL(executor(session(main: main), gate: gate, routing: refusing), "SELECT write_audit_row()")

        await waitUntil { healthy.handedBack.count == 1 && refusing.handedBack.count == 1 }
        #expect(healthy.handedBack == [false])
        #expect(refusing.handedBack == [true])
    }

    /// The card approves the statement, and macOS confirms who approved it.
    @Test(arguments: [true, false])
    func aWriteNeedsItsCardAndTheOwnerOfTheMac(isConfirmed: Bool) async {
        let main = RecordingConnection()
        let session = Session(
            id: UUID(), profileID: nil, protection: ConnectionProtection(asksForOwner: true),
            config: ConnectionConfig(driver: .sqlite, name: "scripted"), connection: main,
            capabilities: Capabilities(), dialect: SQLiteDialect(),
            driverDisplayName: "Scripted", tunnel: nil, recordHistory: false
        )
        let gate = RoutingGate(approves: true), owner = OwnerAnswer(isConfirmed: isConfirmed)
        let tools = executor(session, gate: gate, routing: nil)
        _ = await OwnerAuthentication.$standIn.withValue(owner) {
            await runSQL(tools, "DELETE FROM t WHERE id = 1")
        }
        #expect(gate.cards == ["DELETE FROM t WHERE id = 1"])
        #expect(owner.questions == [OwnerQuestion(connectionName: "scripted", action: .deleteData)])
        let sent = await main.onSessionPath
        #expect(sent.contains("DELETE FROM t WHERE id = 1") == isConfirmed)
    }

    /// An approval could not make a write run there, so nobody is asked and
    /// the model is told why.
    @Test func aWriteOnAReadOnlyConnectionGetsNoCard() async {
        let main = RecordingConnection()
        let session = Session(
            id: UUID(), profileID: nil, protection: ConnectionProtection(isReadOnly: true),
            config: ConnectionConfig(driver: .sqlite, name: "scripted"), connection: main,
            capabilities: Capabilities(), dialect: SQLiteDialect(),
            driverDisplayName: "Scripted", tunnel: nil, recordHistory: false
        )
        let gate = RoutingGate(approves: true)
        let executor = executor(session, gate: gate, routing: nil, tab: ["SELECT 1", "DROP TABLE t", "SELECT 2"])

        let refused = await runSQL(executor, "DELETE FROM t WHERE id = 1")
        #expect(refused.status == "error")
        #expect(refused.resultJSON?.contains("read-only mode") == true)
        #expect(gate.cards.isEmpty)

        let script = await executor.execute(AIToolCall(id: "c", name: "run_tab_statements", args: ["which": "all"]))
        #expect(script.status == "ok")
        #expect(script.resultJSON?.contains("read-only mode") == true)
        #expect(gate.cards == ["SELECT 1"])
        #expect(await main.onSessionPath.contains { $0.contains("DROP") } == false)
        let proposed = await executor.execute(AIToolCall(id: "c", name: "propose_sql", args: ["sql": "SELECT 1"]))
        #expect(proposed.resultJSON?.contains("read-only mode") == true)
    }
}
