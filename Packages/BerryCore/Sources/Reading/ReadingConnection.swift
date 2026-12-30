import BerryDriverKit
import Foundation

/// Reads rows of the user's tables on a connection that nothing else of the
/// session uses. The session's own connection, with its transaction, its
/// settings and the statement it runs, is never touched: where no other
/// connection sees the same database, nothing is read.
///
/// The connection opens on first use and stays until `close()`. Where the
/// engine has a read-only mode the connection is in it, and the rows are read
/// with `executeReadOnly` alone. SQL Server and libSQL have none, so there
/// only the statements that are sent keep a reading from changing data.
///
/// Every call returns at once when its task is cancelled, when the session
/// closes and when the SSH tunnel drops. The statement is ended on the server
/// all the same, and the next statement waits for that.
struct ReadingConnection: Sendable {
    /// How long the app waits where the server should have answered.
    struct Patience: Sendable {
        /// Added to a limit that the server has as well, so that the server
        /// ends the statement and the connection stays in use.
        var afterServerLimit: Duration = .seconds(1)
        /// For a statement to end after it was stopped. The connection is
        /// given up then.
        var afterStop: Duration = .seconds(3)
        /// For a statement of the session's own reading to end, before a
        /// catalog read or a plan is given up. That statement can run for as
        /// long as its limit, and someone waits for the answer.
        var forTheConnection: Duration = .seconds(15)
        /// For the last look at the catalog when a reading ends early. Whoever
        /// has stopped it waits for the result.
        var forTheLastLook: Duration = .seconds(1)
    }

    /// For one plan, which reads no row.
    private static let planLimit: Duration = .seconds(10)
    /// For all reads of one `catalog` together.
    private static let catalogLimit: Duration = .seconds(30)

    private let session: Session
    private let connections: PlanConnections
    private let turns: ServerTurns
    let patience: Patience
    /// Told true when a call waits for the connection, which another reading of
    /// the session has, and false once the call has it.
    var onWaitForConnection: @Sendable (Bool) -> Void = { _ in }

    init(session: Session, connections: PlanConnections = .reading) {
        self.init(session: session, connections: connections, turns: .shared)
    }

    /// Takes the line of the servers so that a test has one of its own.
    init(session: Session, connections: PlanConnections, turns: ServerTurns, patience: Patience = Patience()) {
        self.session = session
        self.connections = connections
        self.turns = turns
        self.patience = patience
    }

    /// Runs `statement` while no other one reads rows of the same server.
    ///
    /// `limit` counts from when the statement is sent, not while it waits for
    /// its turn. PostgreSQL, MySQL and MariaDB end the statement themselves
    /// then. The app stops it on every engine, since a server can be out of
    /// reach.
    ///
    /// `onWait` is told true when the statement has to wait for another one on
    /// the server, and false once its turn has come.
    ///
    /// Throws `SidePlanRefused.noConnection` when nothing was sent because
    /// there is no other connection to the session's database,
    /// `SideReadTimedOut` when the statement ran for `limit`, whatever the
    /// server said then, and `ReadingAnswerTooLarge` when the answer has more
    /// than `mostBytes` of text and bytes.
    func rows(
        _ statement: ReadingStatement, limit: Duration, mostBytes: Int, onWait: @escaping @Sendable (Bool) -> Void = { _ in }
    ) async throws -> [[BerryValue]] {
        try await whileOpen { database in
            // Before the turn, so that nobody waits in line for a login.
            try await connections.prepare(for: session, onWait: onWaitForConnection)
            // The connection is not held while the statement waits in line,
            // which can take as long as someone else's statement does: a
            // catalog read or a plan can have it meanwhile. Whoever holds the
            // connection never waits for a turn, so the two cannot wait for
            // each other, and it is free again within `catalogLimit`.
            return try await turns.take(on: ServerPlace(session), {
                try await onConnection(in: database) { connection in
                    let statement = try await statement.form(for: connection)
                    let turn = StatementTurn()
                    return try await bounded(by: limit, stop: { turn.cancel() }) {
                        let events = send(
                            statement.sql, of: statement, on: connection, in: database, limit: limit, stoppedBy: turn
                        )
                        return try await Self.answer(of: events, mostBytes: mostBytes) { turn.cancel() }.rows
                    }
                }
            }, onWait: onWait)
        }
    }

    /// The server's estimated plan. Never runs the statement, so it waits for
    /// no turn. Nil when the server gives none, as for a login that may not
    /// see plans, and when the plan cannot be read.
    ///
    /// Throws `SideConnectionInUse` when a statement of the session's own
    /// reading has the connection for longer than `Patience.forTheConnection`.
    ///
    /// `objects` are the tables of the database: SQLite and MySQL name a table
    /// in a plan as the statement does, and `PlanReader` finds out by them
    /// which one that is.
    func plan(_ statement: ReadingStatement, objects: [SchemaObject] = []) async throws -> PlanGraph? {
        guard let steps = try? QueryService.planSteps(for: statement.sql, detail: .structured, on: session) else { return nil }
        let raw: RawPlan
        do {
            raw = try await onConnection { connection, database in
                let turn = StatementTurn()
                // The driver cannot stop the making of a plan on SQL Server,
                // and a cancel of `turn` does nothing there. The connection is
                // given up when the plan is not made in `afterStop` either.
                return try await bounded(by: Self.planLimit, stop: { turn.cancel() }) {
                    if steps.switchesSession {
                        guard let capturing = connection as? any PlanCapturing else {
                            throw PlanRequestRefused.unsupported(steps.kind)
                        }
                        var bound = steps
                        // As they are: the statement has the names of the
                        // engine already, which `QueryService.capturePlan`
                        // would look for in the form that a person writes.
                        bound.binding = statement.binding
                        return try await capturing.capturePlan(bound, in: database)
                    }
                    let events = send(
                        steps.plan, of: statement, on: connection, in: database, limit: Self.planLimit, stoppedBy: turn
                    )
                    let answer = try await Self.answer(of: events, mostBytes: .max) {}
                    return RawPlan(format: steps.format, columns: answer.columns, rows: answer.rows)
                }
            }
        } catch let error where Self.meansNoPlan(error) {
            return nil
        }
        let reading = PlanReader.read(raw, statement: statement.sql, objects: objects, driver: session.config.driver)
        guard case .plan(let graph, _)? = reading else { return nil }
        return graph
    }

    /// Short reads of the catalog, over before a row is read: on PostgreSQL
    /// they share one transaction, and `rows` cannot be read inside it. They
    /// wait for no turn. Throws `SideConnectionInUse` as `plan` does.
    ///
    /// A read that the server may refuse goes into a `withCatalogReads(on:)`
    /// of its own, since PostgreSQL takes no other one in the same scope after
    /// it.
    func catalog<Value: Sendable>(
        _ body: @escaping @Sendable (any DriverConnection) async throws -> Value
    ) async throws -> Value {
        try await onConnection { connection, _ in
            try await bounded(by: Self.catalogLimit, cancelsWork: true, stop: { connection.cancelCurrentQuery() }) {
                if let bounding = connection as? any StatementBoundingConnection {
                    _ = await bounding.boundEachStatement(by: MetadataConnections.statementTimeout)
                }
                return try await withCatalogReads(on: connection) { try await body(connection) }
            }
        }
    }

    /// Closes the connection, or lets it close with the statement that still
    /// runs. A later call opens another one. It ends no statement: the task of
    /// a reading that nobody wants any more is cancelled first.
    func close() async { await connections.discard(sessionID: session.id) }

    // MARK: - The connection

    /// Runs `work` with the session's reading connection, unless a reading has
    /// it for too long.
    private func onConnection<Value: Sendable>(
        _ work: @escaping @Sendable (any DriverConnection, _ database: String?) async throws -> Value
    ) async throws -> Value {
        try await whileOpen { database in
            try await onConnection(in: database, waitingAtMost: patience.forTheConnection) { try await work($0, database) }
        }
    }

    /// Runs `work` with the session's reading connection, brought to
    /// `database`.
    private func onConnection<Value: Sendable>(
        in database: String?, waitingAtMost bound: Duration? = nil,
        _ work: @escaping @Sendable (any DriverConnection) async throws -> Value
    ) async throws -> Value {
        try await connections.withLease(for: session, waitingAtMost: bound, { connection in
            try await bring(connection, to: database)
            return try await work(connection)
        }, onWait: onWaitForConnection)
    }

    /// Runs `work` with the database that the session is in, until the session
    /// closes or its tunnel drops.
    private func whileOpen<Value: Sendable>(
        _ work: @escaping @Sendable (_ database: String?) async throws -> Value
    ) async throws -> Value {
        let database = try session.databaseForSideConnection()
        try session.gate.requireOpen()
        do {
            return try await promptAnswer(unless: {
                await session.gate.untilClosed()
                throw DriverError.notConnected
            }, of: {
                try await promptAnswer(whileConnected: session.tunnel?.statuses(), of: {
                    try await work(database)
                })
            })
        } catch let error as SideConnectionSpent {
            throw error.reason
        } catch is PlanConnectionUnavailable {
            throw SidePlanRefused.noConnection
        }
    }

    private func bring(_ connection: any DriverConnection, to database: String?) async throws {
        guard let database, (connection as? any CurrentDatabaseAnnouncing)?.announcedDatabase != database else { return }
        do {
            try await bounded(by: Self.planLimit, cancelsWork: true, stop: { connection.cancelCurrentQuery() }) {
                try await connection.setDatabase(database)
            }
        } catch let spent as SideConnectionSpent where spent.reason is SideReadTimedOut {
            throw SideConnectionSpent(reason: SidePlanRefused.noConnection)
        } catch let error where error is SideReadTimedOut || (error is DriverError && !error.isCancellation) {
            throw PlanConnectionUnavailable(reason: error)
        }
    }

    // MARK: - Statements

    /// `text` is that of `statement`, or asks for its plan. A cancel of `turn`
    /// ends it on the server, and one that comes before it is sent keeps it
    /// from being sent.
    ///
    /// Without a read-only mode only a statement that is a read by its text is
    /// sent (`SQLReadProof`).
    private func send(
        _ text: String, of statement: ReadingStatement, on connection: any DriverConnection, in database: String?,
        limit: Duration, stoppedBy turn: StatementTurn
    ) -> AsyncThrowingStream<ResultEvent, any Error> {
        StatementTurn.$offered.withValue(turn) {
            if let reading = connection as? any ReadOnlyExecuting {
                return reading.executeReadOnly(text, parameters: statement.parameters, timeout: limit)
            }
            let driver = session.config.driver
            guard SQLReadProof.isReadOnly([SQLLexer.lex(statement.sql, driver: driver)], driver: driver) else {
                return AsyncThrowingStream { $0.finish(throwing: SidePlanRefused.statement) }
            }
            if let binding = connection as? any ParameterBinding {
                return binding.execute(text, binding: statement.binding, in: database)
            }
            return AsyncThrowingStream { $0.finish(throwing: StatementParameters.Refusal.engine) }
        }
    }

    /// The whole answer. One with more than `mostBytes` is read on without
    /// being kept until the server ends it, for which `stop` asks: only then
    /// is the connection free again.
    static func answer(
        of events: AsyncThrowingStream<ResultEvent, any Error>, mostBytes: Int, stop: () -> Void
    ) async throws -> (columns: [ColumnMeta], rows: [[BerryValue]]) {
        var columns: [ColumnMeta] = []
        var rows: [[BerryValue]] = []
        var bytes = 0
        var isWhole = false
        do {
            for try await event in events {
                switch event {
                case .columns(let named): columns = named
                case .rows(let batch):
                    guard bytes <= mostBytes else { continue }
                    bytes = batch.reduce(bytes) { $0 + $1.payloadBytes }
                    if bytes <= mostBytes {
                        rows += batch
                    } else {
                        rows = []
                        stop()
                    }
                case .complete: isWhole = true
                }
            }
        } catch {
            throw bytes > mostBytes ? ReadingAnswerTooLarge() : error
        }
        guard bytes <= mostBytes else { throw ReadingAnswerTooLarge() }
        // A cancelled consumer ends a stream without an error.
        try Task.checkCancellation()
        // Never a part for the whole.
        guard isWhole else { throw DriverError.interrupted }
        return (columns, rows)
    }

    /// What `work` answers within `limit`. When the time is over or the task
    /// is cancelled, `stop` asks the server to end the statement. `work` is
    /// waited for then, and throws only what the statement ended with, so that
    /// the connection is known to be free. `cancelsWork` is for a driver that
    /// ends a read of its own with the task that asked for it.
    ///
    /// Throws `SideConnectionSpent` when `work` does not return for that
    /// either. It goes on without anyone.
    private func bounded<Value: Sendable>(
        by limit: Duration, cancelsWork: Bool = false, stop: @escaping @Sendable () -> Void,
        _ work: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let first = FirstAnswer<Result<Value, any Error>?>()
        let clock = ContinuousClock()
        let began = clock.now
        let working = Task { () -> (any Error)? in
            do {
                let value = try await work()
                first.give(Result<Value, any Error>.success(value))
                return nil
            } catch {
                first.give(Result<Value, any Error>.failure(error))
                return error
            }
        }
        let serverHasLimit = [.postgres, .mysql].contains(session.config.driver)
        let wait = serverHasLimit ? limit + patience.afterServerLimit : limit
        let timer = Task {
            do { try await sleep(for: wait) } catch { return }
            first.give(nil)
        }
        defer { timer.cancel() }
        let answer = await withTaskCancellationHandler {
            await first.value()
        } onCancel: {
            first.give(nil)
        }
        switch answer {
        case .success(let value)?:
            return value
        case .failure(let error)?:
            // Which error a server gives at its limit depends on the
            // statement: MySQL 8.4.13 answers `SELECT COUNT(*)` as it answers
            // KILL QUERY.
            let isOver = error is DriverError && clock.now - began >= limit
            throw isOver ? SideReadTimedOut() : error
        case nil:
            let reason: any Error = Task.isCancelled ? CancellationError() : SideReadTimedOut()
            stop()
            if cancelsWork { working.cancel() }
            guard let end = await boundedAnswer(within: patience.afterStop, of: { await working.value }),
                  !(end is PlanCleanupFailed)
            else { throw SideConnectionSpent(reason: reason) }
            throw reason
        }
    }

    private static func meansNoPlan(_ error: any Error) -> Bool {
        switch error as? DriverError {
        case .queryFailed?, .unsupported?: true
        default:
            error is PlanRequestRefused || error is PlanPermissionMissing || error is PlanBlockedByLock
                || error is SideReadTimedOut
        }
    }
}

extension Session {
    /// Closes the connection that `TableReading.cost(on:)` opened, for whoever
    /// asked for the cost and starts no reading, and the one of
    /// `RowSearch.Lane.reading`. A statement that still runs on it ends first,
    /// and a later cost or reading opens another one. A reading that goes on
    /// keeps it and closes it at its end.
    public func closeReadingConnection() async {
        guard !ReadingRuns.shared.areGoingOn(in: id) else { return }
        await ReadingConnection(session: self).close()
    }
}

/// The answer of a statement was longer than its reader takes. None of it was
/// kept.
struct ReadingAnswerTooLarge: Error, Equatable {}
