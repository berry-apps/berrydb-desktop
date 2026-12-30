import BerryDriverKit
import Foundation

/// A connection for unit tests that answers statements from a script and
/// records every call it is given: the statement, the entry point it came
/// through, its timeout, how many parameters it carried and the catalog read
/// scope it ran in. Connections can share one `Log`, so a test can assert
/// that a statement went to one connection and never to another without a
/// database server, which CI does not run.
///
/// It conforms to the read-only, statement-bounding, parameter-binding,
/// catalog-read-scope and transaction-state contracts that callers look for
/// with `as?`, so it cannot stand in for a connection without the read-only
/// contract. It does not conform to `PartitionQuerying`, so a caller that requires
/// partition queries treats it as a connection without them.
/// The read-only path works unless a test scripts a failure for it; the
/// per-statement bound and the catalog read scope are off until a test
/// scripts them, so by default they answer what a server without them does.
/// The server transaction state is `.unknown` until a test reports another,
/// so by default it changes nothing a caller has read from the statements.
/// The same holds for what a probe for that state finds. A stopped statement
/// costs no transaction, and parameters are taken, until a test says
/// otherwise. It does not say which database is current until a test does or
/// `setDatabase` succeeds.
public actor RecordedConnection: StatementBoundingConnection, ReadOnlyExecuting, CatalogReadScoping,
    TransactionStateReporting, TransactionStateProbing, TransactionLosingOnStop, ValueFormDeciding,
    CurrentDatabaseAnnouncing, ParameterBinding {
    /// How a statement is matched against a reply's text.
    public enum Matching: Sendable {
        /// The statement equals the reply's text once runs of whitespace are
        /// collapsed and both ends trimmed. A statement no reply matches
        /// fails with `Failure.unexpectedStatement`.
        case exact
        /// The statement contains the reply's text. A statement no reply
        /// matches completes without rows.
        case contains
    }

    /// The method a call came through.
    public enum EntryPoint: Sendable, Hashable {
        case execute
        case prepareReadOnly
        case executeReadOnly
        /// A read of whole foreign keys through the introspector.
        case foreignKeyConstraints(ForeignKeyReach)
        /// A read of a table's statistics through the introspector.
        case tableStats
    }

    /// One recorded call.
    public struct Call: Sendable, Equatable {
        public let connection: UUID
        public let entryPoint: EntryPoint
        /// Nil for `prepareReadOnly` and what is read through the
        /// introspector, which run no statement of the caller's.
        public let sql: String?
        /// The timeout an `executeReadOnly` call was given, or the bound
        /// `boundEachStatement` had set when any other call was made; nil
        /// for `prepareReadOnly`.
        public let timeout: Duration?
        public let parameterCount: Int
        /// `CatalogReadScope.current` in the task that made the call.
        public let scope: CatalogReadScope?

        public init(
            connection: UUID, entryPoint: EntryPoint, sql: String?, timeout: Duration?, parameterCount: Int,
            scope: CatalogReadScope?
        ) {
            self.connection = connection
            self.entryPoint = entryPoint
            self.sql = sql
            self.timeout = timeout
            self.parameterCount = parameterCount
            self.scope = scope
        }
    }

    /// A scripted answer to the statements that match `match`.
    public struct Reply: Sendable {
        enum Outcome: Sendable {
            case rows(columns: [String], rows: [[BerryValue]])
            case complete(rowsAffected: Int64?)
            case failure(any Error)
        }

        public let match: String
        let outcome: Outcome
        var isForOneStatement = false

        /// This answer for one statement. The next that matches gets the
        /// reply behind it, so a test can script an answer that changes.
        public var once: Reply {
            var reply = self
            reply.isForOneStatement = true
            return reply
        }

        /// Answers with `columns` and `rows`, then completes.
        public static func rows(_ match: String, columns: [String], rows: [[BerryValue]]) -> Reply {
            Reply(match: match, outcome: .rows(columns: columns, rows: rows))
        }

        /// Completes without a result set, as a statement that returns no
        /// rows does.
        public static func completes(_ match: String) -> Reply {
            Reply(match: match, outcome: .complete(rowsAffected: RowCountStub.rowsAffected(by: match)))
        }

        /// Completes having changed `rows` rows; nil is a server that does
        /// not say how many.
        public static func affects(_ match: String, rows: Int64?) -> Reply {
            Reply(match: match, outcome: .complete(rowsAffected: rows))
        }

        /// Fails with `error`. The default is the error a server gives for a
        /// catalog view the user may not read.
        public static func fails(
            _ match: String, with error: any Error = DriverError.queryFailed(message: "permission denied", code: nil)
        ) -> Reply {
            Reply(match: match, outcome: .failure(error))
        }
    }

    public enum Failure: Error, Equatable {
        /// An exact script held no reply for this statement.
        case unexpectedStatement(String)
    }

    /// A scope that was ended, and whether it was committed.
    public struct EndedScope: Sendable, Equatable {
        public let scope: CatalogReadScope
        public let commit: Bool

        public init(scope: CatalogReadScope, commit: Bool) {
            self.scope = scope
            self.commit = commit
        }
    }

    /// The calls of one or more connections, in the order they were made.
    /// A lock rather than an actor, so a test reads it without awaiting and
    /// a call is recorded before its stream yields anything.
    public final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [Call] = []

        public init() {}

        /// Every call of every connection writing to this log.
        public var calls: [Call] { lock.withLock { entries } }

        /// The calls of the connection `id`, in order.
        public func calls(on id: UUID) -> [Call] { calls.filter { $0.connection == id } }

        func append(_ call: Call) { lock.withLock { entries.append(call) } }
    }

    /// State the nonisolated entry points read and the test inspects, behind
    /// a lock for the same reason as `Log`.
    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var bound: Duration?
        private var opened: [CatalogReadScope] = []
        private var ended: [EndedScope] = []
        private var transactionState = ServerTransactionState.unknown
        private var transactionStateReads = 0
        private var probedState = ServerTransactionState.unknown
        private var probes = 0
        private var losesOnStop = false
        private var form = ValueForm.parameters
        private var cancels = 0
        private var pinged = 0
        private var currentDatabase: String?
        private var closed = false
        private var usedReplies: Set<Int> = []

        var isClosed: Bool { lock.withLock { closed } }
        func close() { lock.withLock { closed = true } }

        var database: String? {
            get { lock.withLock { currentDatabase } }
            set { lock.withLock { currentDatabase = newValue } }
        }

        var statementBound: Duration? {
            get { lock.withLock { bound } }
            set { lock.withLock { bound = newValue } }
        }

        var openedScopes: [CatalogReadScope] { lock.withLock { opened } }
        var endedScopes: [EndedScope] { lock.withLock { ended } }

        var serverTransactionState: ServerTransactionState {
            get { lock.withLock { transactionState } }
            set { lock.withLock { transactionState = newValue } }
        }

        var cancelRequests: Int { lock.withLock { cancels } }
        func requestCancel() { lock.withLock { cancels += 1 } }

        var pings: Int { lock.withLock { pinged } }
        func ping() { lock.withLock { pinged += 1 } }

        var serverTransactionStateReads: Int { lock.withLock { transactionStateReads } }

        func readServerTransactionState() -> ServerTransactionState {
            lock.withLock {
                transactionStateReads += 1
                return transactionState
            }
        }

        var probedTransactionState: ServerTransactionState {
            get { lock.withLock { probedState } }
            set { lock.withLock { probedState = newValue } }
        }

        var transactionStateProbes: Int { lock.withLock { probes } }

        var valueForm: ValueForm {
            get { lock.withLock { form } }
            set { lock.withLock { form = newValue } }
        }

        var losesTransactionOnStop: Bool {
            get { lock.withLock { losesOnStop } }
            set { lock.withLock { losesOnStop = newValue } }
        }

        func probeTransactionState() -> ServerTransactionState {
            lock.withLock {
                probes += 1
                return probedState
            }
        }

        /// False when that reply was given before.
        func use(replyAt index: Int) -> Bool { lock.withLock { usedReplies.insert(index).inserted } }

        func open(_ scope: CatalogReadScope) { lock.withLock { opened.append(scope) } }
        func end(_ scope: EndedScope) { lock.withLock { ended.append(scope) } }
    }

    public nonisolated let id: UUID
    public nonisolated let log: Log
    private let matching: Matching
    private let replies: [Reply]
    private let scopesReads: Bool
    private let boundsStatements: Bool
    private let readOnlySetup: (any Error)?
    private let hold: (@Sendable (String) async -> Void)?
    private nonisolated let tableDetail: TableDetail?
    private nonisolated let holdTableDetail: (@Sendable () async -> Void)?
    private nonisolated let tableStats: TableStats?
    private nonisolated let foreignKeys: [ForeignKeyConstraint]?
    private nonisolated let state = State()

    /// - Parameters:
    ///   - replies: tried in order; the first that matches answers.
    ///   - log: shared with other connections to record their calls in one
    ///     order.
    ///   - scopesReads: `beginCatalogReads` opens a scope, as a connection
    ///     that reads the catalog in one transaction does; otherwise it
    ///     returns nil.
    ///   - boundsStatements: `boundEachStatement` accepts the bound;
    ///     otherwise it returns false and changes nothing.
    ///   - readOnlySetup: thrown by `prepareReadOnly`, as a server that
    ///     refuses the read-only mode makes a driver do.
    ///   - hold: awaited with each statement after it is recorded and before
    ///     it is answered, so a test can keep a statement running.
    ///   - tableDetail: what the introspector answers for any table, without
    ///     a recorded call. Nil makes it fail.
    ///   - holdTableDetail: awaited before that answer.
    ///   - tableStats: the statistics of any table. Each read is recorded.
    ///     Nil makes it fail.
    ///   - foreignKeys: the keys of the scripted database, of which the
    ///     introspector answers those within the reach it is asked for. Each
    ///     read is recorded. Nil makes it fail.
    public init(
        id: UUID = UUID(), matching: Matching = .exact, replies: [Reply] = [], log: Log = Log(),
        scopesReads: Bool = false, boundsStatements: Bool = false, readOnlySetup: (any Error)? = nil,
        hold: (@Sendable (String) async -> Void)? = nil, tableDetail: TableDetail? = nil,
        holdTableDetail: (@Sendable () async -> Void)? = nil,
        tableStats: TableStats? = nil, foreignKeys: [ForeignKeyConstraint]? = nil
    ) {
        self.id = id
        self.matching = matching
        self.replies = replies
        self.log = log
        self.scopesReads = scopesReads
        self.boundsStatements = boundsStatements
        self.readOnlySetup = readOnlySetup
        self.hold = hold
        self.tableDetail = tableDetail
        self.holdTableDetail = holdTableDetail
        self.tableStats = tableStats
        self.foreignKeys = foreignKeys
    }

    /// This connection's calls, in order.
    public nonisolated var calls: [Call] { log.calls(on: id) }

    /// The text of every statement this connection was given, in order.
    public nonisolated var statements: [String] { calls.compactMap(\.sql) }

    /// The bound `boundEachStatement` set, if it accepted one.
    public nonisolated var statementBound: Duration? { state.statementBound }

    public nonisolated var openedScopes: [CatalogReadScope] { state.openedScopes }

    public nonisolated var endedScopes: [EndedScope] { state.endedScopes }

    /// How many times `serverTransactionState()` was asked. Counted apart
    /// from `calls`, since asking runs no statement.
    public nonisolated var serverTransactionStateReads: Int { state.serverTransactionStateReads }

    /// How many times `probeTransactionState()` was asked. A real connection
    /// sends statements for each.
    public nonisolated var transactionStateProbes: Int { state.transactionStateProbes }

    /// How many times `cancelCurrentQuery()` was called.
    public nonisolated var cancelRequests: Int { state.cancelRequests }
    /// How often `ping()` was asked.
    public nonisolated var pings: Int { state.pings }

    public nonisolated var isClosed: Bool { state.isClosed }

    // MARK: DriverConnection

    public nonisolated func execute(_ sql: String) -> AsyncThrowingStream<ResultEvent, Error> {
        run(sql, entryPoint: .execute, timeout: nil, parameterCount: 0)
    }

    public nonisolated func execute(
        _ sql: String, binding: [TypedParameter], in database: String?
    ) -> AsyncThrowingStream<ResultEvent, Error> {
        run(sql, entryPoint: .execute, timeout: nil, parameterCount: binding.count)
    }

    /// Only counted: a statement here ends when its stream does.
    public nonisolated func cancelCurrentQuery() { state.requestCancel() }
    /// Recorded as the `USE` it stands for.
    public func setDatabase(_ name: String) async throws {
        for try await _ in execute("USE \(name)") {}
        state.database = name
    }

    public nonisolated var announcedDatabase: String? { state.database }

    /// What `announcedDatabase` answers from now on.
    public nonisolated func announceDatabase(_ name: String?) { state.database = name }

    public nonisolated var introspector: any Introspector {
        ScriptedIntrospector(detail: tableDetail, holdDetail: holdTableDetail, stats: tableStats, foreignKeys: foreignKeys) { entryPoint in
            self.log.append(Call(
                connection: self.id, entryPoint: entryPoint, sql: nil,
                timeout: self.state.statementBound, parameterCount: 0, scope: CatalogReadScope.current
            ))
        }
    }
    public func ping() async -> Bool {
        state.ping()
        return true
    }
    public func close() async { state.close() }

    // MARK: StatementBoundingConnection

    public func boundEachStatement(by timeout: Duration) async -> Bool {
        guard boundsStatements else { return false }
        state.statementBound = timeout
        return true
    }

    // MARK: ReadOnlyExecuting

    public func prepareReadOnly() async throws {
        log.append(Call(
            connection: id, entryPoint: .prepareReadOnly, sql: nil, timeout: nil, parameterCount: 0,
            scope: CatalogReadScope.current
        ))
        if let readOnlySetup { throw readOnlySetup }
    }

    public nonisolated func executeReadOnly(
        _ sql: String, timeout: Duration
    ) -> AsyncThrowingStream<ResultEvent, Error> {
        run(sql, entryPoint: .executeReadOnly, timeout: timeout, parameterCount: 0)
    }

    public nonisolated func executeReadOnly(
        _ sql: String, parameters: [SQLParameter], timeout: Duration
    ) -> AsyncThrowingStream<ResultEvent, Error> {
        run(sql, entryPoint: .executeReadOnly, timeout: timeout, parameterCount: parameters.count)
    }

    // MARK: CatalogReadScoping

    public func beginCatalogReads() async throws -> CatalogReadScope? {
        guard scopesReads else { return nil }
        let scope = CatalogReadScope()
        state.open(scope)
        return scope
    }

    public func endCatalogReads(_ scope: CatalogReadScope, commit: Bool) async {
        state.end(EndedScope(scope: scope, commit: commit))
    }

    // MARK: TransactionStateReporting

    /// Sets what `serverTransactionState()` answers from now on, as a server
    /// would report after the statements a test scripts.
    public func reportServerTransactionState(_ serverState: ServerTransactionState) {
        state.serverTransactionState = serverState
    }

    public func serverTransactionState() async -> ServerTransactionState {
        state.readServerTransactionState()
    }

    // MARK: TransactionStateProbing

    /// Sets what `probeTransactionState()` answers from now on.
    public func reportProbedTransactionState(_ probedState: ServerTransactionState) {
        state.probedTransactionState = probedState
    }

    public func probeTransactionState() async -> ServerTransactionState {
        state.probeTransactionState()
    }

    // MARK: TransactionLosingOnStop

    /// Sets what `losesTransactionOnStop()` and `mayLoseTransactionOnStop`
    /// answer from now on.
    public func reportTransactionLossOnStop(_ isLost: Bool) { state.losesTransactionOnStop = isLost }

    public func losesTransactionOnStop() async -> Bool { state.losesTransactionOnStop }

    public nonisolated var mayLoseTransactionOnStop: Bool { state.losesTransactionOnStop }

    // MARK: ValueFormDeciding

    /// Sets what `valueForm(literals:)` answers from now on.
    public func reportValueForm(_ form: ValueForm) { state.valueForm = form }

    public func valueForm(literals: String) async -> ValueForm { state.valueForm }

    // MARK: Running a statement

    /// Records the call and answers it from a task the stream starts, as a
    /// driver does. The scope is read inside that task, so a test of a
    /// caller that relies on the task inheriting `CatalogReadScope.current`
    /// sees what a driver would.
    private nonisolated func run(
        _ sql: String, entryPoint: EntryPoint, timeout: Duration?, parameterCount: Int
    ) -> AsyncThrowingStream<ResultEvent, Error> {
        let bound = timeout ?? state.statementBound
        return StatementTurn.stream { statement, continuation in
            guard statement.begin() else { return }
            defer { statement.end() }
            self.log.append(Call(
                connection: self.id, entryPoint: entryPoint, sql: sql, timeout: bound,
                parameterCount: parameterCount, scope: CatalogReadScope.current
            ))
            if let hold = self.hold { await hold(sql) }
            if Task.isCancelled { return continuation.finish(throwing: DriverError.cancelled) }
            guard let reply = self.reply(to: sql) else {
                if self.matching == .exact {
                    continuation.finish(throwing: Failure.unexpectedStatement(sql))
                } else {
                    continuation.yield(.complete(QueryStats(
                        rowsAffected: RowCountStub.rowsAffected(by: sql), duration: .zero
                    )))
                    continuation.finish()
                }
                return
            }
            switch reply.outcome {
            case .failure(let error):
                continuation.finish(throwing: error)
            case .rows(let columns, let rows):
                continuation.yield(.columns(columns.map { ColumnMeta(name: $0, declaredType: "") }))
                continuation.yield(.rows(rows))
                continuation.yield(.complete(QueryStats(rowsAffected: nil, duration: .zero)))
                continuation.finish()
            case .complete(let rowsAffected):
                continuation.yield(.complete(QueryStats(rowsAffected: rowsAffected, duration: .zero)))
                continuation.finish()
            }
        }
    }

    private nonisolated func reply(to sql: String) -> Reply? {
        let statement = Self.normalized(sql)
        for (index, reply) in replies.enumerated() {
            let isMatch = switch matching {
            case .exact: Self.normalized(reply.match) == statement
            case .contains: sql.contains(reply.match)
            }
            if isMatch, !reply.isForOneStatement || state.use(replyAt: index) { return reply }
        }
        return nil
    }

    private static func normalized(_ sql: String) -> String {
        sql.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// `BerryCore`'s `TransactionScope` asks a connection that reports no
/// transaction state whether one is open by setting a savepoint. A connection
/// that completes every statement answers yes, so a test of a session without
/// a transaction scripts the other answer.
extension RecordedConnection {
    private static let probeName = "berrydb_apply_"

    /// The statements this connection was given besides those that name the
    /// scope's own savepoint.
    public nonisolated var statementsWithoutProbe: [String] {
        statements.filter { !$0.contains(Self.probeName) }
    }
}

extension RecordedConnection.Reply {
    /// Answers that question as the engine of `transactions` does while no
    /// transaction is open. For a connection with `Matching.contains`, and
    /// before any reply that matches a savepoint.
    public static func noTransactionIsOpen(_ transactions: TransactionDialect) -> Self {
        let name = "berrydb_apply_"
        let refused = switch transactions.savepointOutsideTransaction {
        case .forgotten: transactions.releaseSavepoint(name)
        case .unavailable, .refused, .opensTransaction: transactions.savepoint(name)
        }
        return .fails(
            refused ?? name, with: DriverError.queryFailed(message: "no transaction is open", code: nil)
        )
    }

    /// Answers what a change of the structure asks before it limits the wait
    /// for a lock, on every engine that has such a limit. For a connection
    /// with `Matching.contains`.
    public static let lockWaits: [RecordedConnection.Reply] = [
        ("current_setting('lock_timeout')", "2s"), ("@@SESSION.lock_wait_timeout", "50"), ("@@LOCK_TIMEOUT", "-1"),
    ].map { Self.rows($0.0, columns: ["limit"], rows: [[.text($0.1)]]) }
}

/// Fails every read but those that a test scripts, so a test whose code
/// introspects through a recorded connection fails that test instead of
/// crashing the shared test process.
private struct ScriptedIntrospector: Introspector {
    let detail: TableDetail?
    let holdDetail: (@Sendable () async -> Void)?
    let stats: TableStats?
    let foreignKeys: [ForeignKeyConstraint]?
    let recordRead: @Sendable (RecordedConnection.EntryPoint) -> Void
    private var refusal: DriverError { .unsupported("RecordedConnection scripts statements, not introspection") }

    func databases() async throws -> [DatabaseInfo] { throw refusal }
    func objects(in database: String?) async throws -> [SchemaObject] { throw refusal }
    func tableDetail(_ ref: TableRef) async throws -> TableDetail {
        await holdDetail?()
        guard let detail else { throw refusal }
        return detail
    }
    func tableStats(_ ref: TableRef) async throws -> TableStats {
        recordRead(.tableStats)
        guard let stats else { throw refusal }
        return stats
    }
    func ddl(of object: SchemaObject) async throws -> String { throw refusal }

    /// Tables are compared whole. A key names its tables without a catalog,
    /// so a caller that asks with one gets nothing and its test shows it.
    func foreignKeyConstraints(_ reach: ForeignKeyReach) async throws -> [ForeignKeyConstraint] {
        recordRead(.foreignKeyConstraints(reach))
        guard let foreignKeys else { throw refusal }
        return foreignKeys.filter { key in
            switch reach {
            case .touching(let tables): tables.contains(key.source) || tables.contains(key.target)
            case .from(let tables): tables.contains(key.source)
            case .inScope(.allUserSchemas): true
            case .inScope(.schemas(let names)): key.source.database.map(names.contains) ?? false
            }
        }
    }
}
