import BerryDriverKit
import Foundation

/// The one way to ask a server for a query plan. The callers come through
/// here by way of `PlanRouter`, which chooses the connection; the assistant
/// calls `capturePlan` itself only to have a proven read measured, on the
/// session's read-only connection.
extension QueryService {
    /// The batches that ask for the plan of `statement`, checked as
    /// `capturePlan` checks them, so that a caller can refuse before it asks
    /// the user anything. Throws `PlanRequestRefused`.
    public static func planSteps(
        for statement: String, kind: PlanKind = .estimated, detail: PlanDetail = .text, on session: Session
    ) throws -> PlanSteps {
        guard session.capabilities.explain else { throw PlanRequestRefused.unsupported(kind) }
        let steps = try session.dialect.planSteps(for: PlanRequest(statement: statement, kind: kind, detail: detail))
        try PlanText.check(steps, driver: session.config.driver)
        return steps
    }

    /// Sends `steps` and returns what the server answered. Nothing of it
    /// enters the history. `runner` sends the plan request to another
    /// connection of the session, as in `execute`, and sees to
    /// `steps.binding` itself.
    ///
    /// `EXPLAIN` put before a text can make the server run a write that the
    /// text hides, so such a request passes the write gate like any other
    /// statement, before it waits for its turn. A request that switches the
    /// session does not: the server runs nothing between the two switches,
    /// and `PlanText` lets through only the text of one statement that a
    /// server plans.
    ///
    /// On the session's own connection the request has a turn of its own
    /// (`SessionGate`). Where a transaction is open it runs behind a
    /// savepoint, because on PostgreSQL an error leaves the whole transaction
    /// only able to roll back.
    ///
    /// A request that switches the session is refused while the session holds
    /// something that ends with its connection, since a session that cannot
    /// be switched back is closed: `PlanRefusedOnSessionState`. A database
    /// chosen with `USE` is no such thing. The plan is made on the same
    /// connection, so in that database, and choosing it again loses nothing.
    ///
    /// `isBackground` marks a request the user did not make. It waits without
    /// being shown, and is sent only when it needs no approval.
    public static func capturePlan(
        _ steps: PlanSteps, on session: Session, via runner: StatementRunner? = nil,
        authorization: WriteAuthorization? = nil, isBackground: Bool = false
    ) async throws -> RawPlan {
        guard session.capabilities.explain else { throw PlanRequestRefused.unsupported(steps.kind) }
        guard steps.kind == .estimated || runner != nil else { throw PlanRequestRefused.wouldRunTheStatement }
        try PlanText.check(steps, driver: session.config.driver)
        guard steps.switchesSession else {
            let answer = try await plan(
                steps, on: session, via: runner, authorization: authorization, isBackground: isBackground
            )
            guard let fallback = steps.fallback, MySQLPlanReader.holdsNoPlan(answer) else { return answer }
            // An approval covers one text, so the gate looks at this one anew.
            var next = PlanSteps(plan: fallback, format: steps.format, kind: steps.kind)
            next.binding = steps.binding
            return try await capturePlan(next, on: session, via: runner, isBackground: isBackground)
        }
        guard runner == nil, let connection = session.connection as? any PlanCapturing else {
            throw PlanRequestRefused.unsupported(steps.kind)
        }
        // Looked at with the turn, so that nothing opens a transaction
        // between the look and the plan.
        return try await session.alone(for: .explain, quietly: isBackground) {
            try await refuseStateLostWithTheConnection(of: session)
            return try await connection.capturePlan(steps.bound(for: session.config.driver), in: session.requiredDatabase)
        }
    }

    /// `capturePlan` on a connection that `PlanConnections` opened for
    /// `session`, in `database` when one is given. That connection holds
    /// nothing of the user's, so the session's state is not looked at here
    /// and its turn not taken; `PlanRouter` has decided that the plan is the
    /// same there. The connection can write, so a plan that runs the
    /// statement is refused.
    ///
    /// Throws `PlanConnectionUnavailable`, before anything of the request is
    /// sent, when the connection cannot be brought to `database`, as after a
    /// rename.
    static func capturePlan(
        _ steps: PlanSteps, of session: Session, onSide connection: any DriverConnection, database: String?,
        authorization: WriteAuthorization?, isBackground: Bool = false
    ) async throws -> RawPlan {
        guard steps.switchesSession else {
            guard steps.kind == .estimated else { throw PlanRequestRefused.wouldRunTheStatement }
            return try await capturePlan(
                steps, on: session,
                via: {
                    StatementParameters.stream($0, binding: steps.binding, driver: session.config.driver) {
                        guard !$1.isEmpty else { return connection.execute($0) }
                        guard let binding = connection as? any ParameterBinding else {
                            return AsyncThrowingStream { $0.finish(throwing: StatementParameters.Refusal.engine) }
                        }
                        return binding.execute($0, binding: $1, in: nil)
                    }
                },
                authorization: authorization, isBackground: isBackground
            )
        }
        guard session.capabilities.explain, steps.kind == .estimated, let capturing = connection as? any PlanCapturing
        else { throw PlanRequestRefused.unsupported(steps.kind) }
        try PlanText.check(steps, driver: session.config.driver)
        do {
            if let database, (connection as? any CurrentDatabaseAnnouncing)?.announcedDatabase != database {
                try await connection.setDatabase(database)
            }
        } catch {
            throw PlanConnectionUnavailable(reason: error)
        }
        do {
            return try await capturing.capturePlan(steps.bound(for: session.config.driver), in: database)
        } catch DriverError.databaseChanged(let expected, let current) {
            throw PlanConnectionUnavailable(reason: DriverError.databaseChanged(expected: expected, current: current))
        }
    }

    /// For an engine that answers `steps.plan` on its own.
    private static func plan(
        _ steps: PlanSteps, on session: Session, via runner: StatementRunner?, authorization: WriteAuthorization?,
        isBackground: Bool
    ) async throws -> RawPlan {
        if isBackground, authorization == nil, level(of: [steps.plan], on: session) != .safe {
            throw PlanRequestRefused.wouldRunTheStatement
        }
        let approval = try await self.authorization(for: [steps.plan], on: session, given: authorization)
        defer { if authorization == nil { approval.finish() } }
        let events: AsyncThrowingStream<ResultEvent, Error>
        var scope: Task<Void, Never>?
        if runner == nil, !isBackground {
            let stream = TransactionScope.stream(
                steps.plan, parameters: steps.binding, on: session, authorization: approval
            )
            events = stream.events
            scope = stream.run
        } else {
            events = execute(
                steps.plan, on: session, autoLimit: nil, recordHistory: false, authorization: approval,
                isBackground: isBackground, parameters: runner == nil ? steps.binding : [], via: runner
            )
        }
        var plan = RawPlan(format: steps.format, columns: [], rows: [])
        do {
            for try await event in events {
                switch event {
                case .columns(let columns): plan.columns = columns
                case .rows(let rows): plan.rows += rows
                case .complete(let stats): plan.duration = stats.duration
                }
            }
            // The stream of a cancelled reader ends without an error.
            try Task.checkCancellation()
        } catch {
            scope?.cancel()
            await scope?.value
            throw error
        }
        await scope?.value
        return plan
    }

    /// The server is asked too: an error or a procedure can open a
    /// transaction without a keyword saying so.
    private static func refuseStateLostWithTheConnection(of session: Session) async throws {
        let tracker = SessionStateTracker.shared
        tracker.recordServerTransactionState(await session.serverTransactionState(), sessionID: session.id)
        try refuseStateHeld(in: tracker, sessionID: session.id)
    }

    /// The same from what is recorded of the session alone.
    static func refuseStateHeld(in tracker: SessionStateTracker, sessionID: UUID) throws {
        let state = tracker.state(for: sessionID)
        if state.hasOpenTransaction { throw PlanRefusedOnSessionState.openTransaction }
        if state.isAutocommitOff { throw PlanRefusedOnSessionState.implicitTransactions }
        if tracker.holdsMoreThanItsDatabase(sessionID: sessionID) { throw PlanRefusedOnSessionState.sessionLocalState }
    }
}

private extension PlanSteps {
    /// For a connection that is sent the request as it is.
    func bound(for driver: DriverID) throws -> PlanSteps {
        guard !binding.isEmpty else { return self }
        let bound = try StatementParameters.bind(plan, to: binding, driver: driver)
        var steps = self
        steps.plan = bound.sql
        steps.binding = bound.values
        return steps
    }
}

/// Whether a text is fit for a plan request. The dialects build the request
/// and cannot tell, since they do not read SQL.
private enum PlanText {
    /// How a statement that SQL Server plans under SHOWPLAN begins. A SET, a
    /// USE or a transaction statement has no plan, and SQL Server carries a
    /// `SET` out also while it shows plans, which is how SHOWPLAN is turned
    /// off
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-showplan-xml-transact-sql).
    private static let plannedLeads: Set<String> = [
        "SELECT", "WITH", "INSERT", "UPDATE", "DELETE", "MERGE", "EXEC", "EXECUTE",
    ]
    /// These hand a text to another data source
    /// (https://learn.microsoft.com/en-us/sql/t-sql/functions/openquery-transact-sql),
    /// and what that one does with it while the plan is made is not known. A
    /// procedure called by a name of four parts is let through: SQL Server
    /// 2022 plans the call without connecting to the linked server.
    private static let remoteCalls: Set<String> = ["OPENQUERY", "OPENROWSET", "OPENDATASOURCE"]

    /// Refuses a text that holds more than one statement as any server reads
    /// it: the second one would run, not be planned. One that can be read in
    /// several ways is left to the write gate, and refused where that is not
    /// asked.
    static func check(_ steps: PlanSteps, driver: DriverID) throws {
        for reading in SQLLexer.readings(steps.plan, driver: driver).readings {
            let statements = reading.statements.filter { $0.tokens.contains { $0.kind != .punctuation(";") } }
            guard statements.count == 1 else { throw PlanRequestRefused.notOneStatement }
            guard steps.switchesSession else { continue }
            var cost = 0
            guard !SQLStatementClassifier.isAmbiguous(reading, driver: driver, steps: &cost) else {
                throw PlanRequestRefused.notOneStatement
            }
            try checkSwitched(statements[0], in: steps.plan)
        }
    }

    /// Between the switches the server is sent the text as it is, so all of
    /// it has to be the one statement.
    private static func checkSwitched(_ statement: SQLStatementTokens, in source: String) throws {
        let words = statement.tokens.map { token in
            token.kind == .word ? token.text(in: source).uppercased() : nil
        }
        let lead = statement.tokens.firstIndex { $0.kind != .punctuation("(") } ?? 0
        guard let first = words[lead], plannedLeads.contains(first), lead == 0 || first == "SELECT" else {
            throw PlanRequestRefused.hasNoPlan
        }
        // SQL Server needs no `;` between statements.
        guard !statement.transactSQLBoundaries.contains(where: { $0 > lead }) else {
            throw PlanRequestRefused.notOneStatement
        }
        // `EXECUTE AS USER = '…'` changes who the session acts as.
        let isExecute = first == "EXEC" || first == "EXECUTE"
        if isExecute, words.count > 1, words[1] == "AS" { throw PlanRequestRefused.hasNoPlan }
        // Leads the statement or follows INSERT.
        var runsProcedure = false
        for (token, word) in zip(statement.tokens, words) {
            if token.depth == 0, word == "EXEC" || word == "EXECUTE" { runsProcedure = true }
            let name = token.kind == .quotedIdentifier
                ? SQLStatementClassifier.unquoted(token.text(in: source)).uppercased() : word
            if let name, remoteCalls.contains(name) { throw PlanRequestRefused.readsAnotherServer }
            // `EXEC ('…') AT linked_server`.
            if runsProcedure, word == "AT", token.depth == 0 { throw PlanRequestRefused.readsAnotherServer }
        }
    }
}
