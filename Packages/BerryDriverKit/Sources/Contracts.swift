import Foundation

/// Driver contract
public protocol DatabaseDriver: Sendable {
    static var id: DriverID { get }
    static var displayName: String { get }
    static var capabilities: Capabilities { get }
    static var dialect: any SQLDialect { get }

    init()
    func connect(_ config: ConnectionConfig) async throws -> any DriverConnection
}

/// One physical connection. Actor: one connection = one sequential command
/// queue — matching the nature of DB protocols.
public protocol DriverConnection: Actor {
    nonisolated var id: UUID { get }

    /// ALWAYS returns a stream — even for DDL/UPDATE (stream has only `.complete`).
    /// The single SQL execution path. `nonisolated` because it only
    /// creates and returns the stream; the real work runs in a Task on the actor.
    nonisolated func execute(_ sql: String) -> AsyncThrowingStream<ResultEvent, Error>

 /// Cancel the running query — mechanism is DBMS-specific.
    /// `nonisolated` because it must be callable WHILE the actor is busy running a query.
    nonisolated func cancelCurrentQuery()

    func setDatabase(_ name: String) async throws
    nonisolated var introspector: any Introspector { get }
    func ping() async -> Bool
    func close() async
}

/// A connection that can bound each statement it runs by a timeout of that
/// statement alone, leaving no setting on the session. A connection pooler
/// in transaction mode hands the server session to another client between
/// transactions, so a session setting would not stay with this connection
/// and would follow the session to whoever gets it next.
public protocol StatementBoundingConnection: DriverConnection {
    /// From now on, every statement this connection runs inside a catalog
    /// read scope (`CatalogReadScoping`), and on a server that bounds
    /// statements one by one every statement it runs, ends with an error
    /// once it has run longer than `timeout`. Returns false, changing
    /// nothing, when the server offers no such form.
    func boundEachStatement(by timeout: Duration) async -> Bool
}

/// A connection whose server can leave parts out of the definitions it
/// shows, by a setting of the session. Found with
/// `as? any WholeDefinitionReading`, like `StatementBoundingConnection`.
public protocol WholeDefinitionReading: DriverConnection {
    /// Changes the settings that hide something, for the session. Only for a
    /// connection of the app's own that runs no statement of a person, since
    /// such a setting can also decide what a statement means. A server that
    /// refuses the change keeps its settings, and a reader of definitions
    /// still has to look for them. What decides whether a definition can be
    /// written back stays the setting that the server gave the connection.
    func readDefinitionsWhole() async
}

/// A connection to a database that runs inside this process, where a value
/// is made in the memory of the app. Found with `as? any ValueSizeLimiting`.
public protocol ValueSizeLimiting: DriverConnection {
    /// From now on a statement fails that makes or reads a text or a blob of
    /// more than `bytes`, or a row that holds more.
    func limitValues(toBytes bytes: Int) async
}

/// A connection that runs a statement under a read-only mode the server
/// enforces, so a write the statement attempts fails at the server whatever
/// its text looks like: a function with side effects, a user-defined
/// function that writes, or a statement that tries to switch the mode off.
/// Found with `as? any ReadOnlyExecuting`, like `StatementBoundingConnection`.
public protocol ReadOnlyExecuting: DriverConnection {
    /// Applies the connection's read-only settings once, after connect, and
    /// reads them back. Throws `DriverError.readOnlyUnavailable` when the
    /// server refuses a setting or it does not read back as set; the caller
    /// then closes the connection without running anything on it. On
    /// PostgreSQL and MySQL a lost connection or a cancel is thrown as
    /// itself (`DriverError.readOnlySetupFailure(_:)`); SQLite opens a local
    /// file, which is never lost, and reports every failure here as
    /// `readOnlyUnavailable`.
    func prepareReadOnly() async throws

    /// Runs exactly one statement under the read-only mode, bounded by
    /// `timeout` where the server can bound a statement. Finishes with
    /// `DriverError.readOnlyUnavailable`, without running the statement, when
    /// the mode cannot be established, or with the lost connection or the
    /// cancel that kept it from being established; and with the
    /// `ReadOnlyAllowlist` refusal, before the server sees it, when the text
    /// does not start like a read. There is deliberately no fallback to
    /// an unscoped run, unlike `CatalogReadScoping.beginCatalogReads`: these
    /// statements come from outside the app and are safe only because the
    /// server refuses their writes. PostgreSQL refuses it with `unsupported`
    /// inside `withCatalogReads`, whose transaction is already open.
    nonisolated func executeReadOnly(_ sql: String, timeout: Duration) -> AsyncThrowingStream<ResultEvent, Error>

    /// Runs exactly one statement as `executeReadOnly(_:timeout:)` does, with
    /// `parameters` bound to its placeholders in order. A count that does
    /// not match the placeholders fails the statement, or the statement is
    /// refused before it runs where the driver cannot count its placeholders
    /// reliably; a placeholder the driver cannot bind by position is refused
    /// too. `SQLParameter` says which placeholders each driver reads and how
    /// it sends a value.
    nonisolated func executeReadOnly(
        _ sql: String, parameters: [SQLParameter], timeout: Duration
    ) -> AsyncThrowingStream<ResultEvent, Error>
}

extension ReadOnlyExecuting {
    /// For a connection that has no bind path of its own: without
    /// parameters it runs the statement as `executeReadOnly(_:timeout:)`
    /// does; with any, it refuses rather than run the text with its
    /// placeholders unbound. A conformer whose `executeReadOnly(_:timeout:)`
    /// forwards to this method must implement this method itself, or the
    /// two call each other until the stack runs out.
    public nonisolated func executeReadOnly(
        _ sql: String, parameters: [SQLParameter], timeout: Duration
    ) -> AsyncThrowingStream<ResultEvent, Error> {
        guard parameters.isEmpty else {
            return AsyncThrowingStream { $0.finish(throwing: DriverError.unsupported("This connection does not bind parameters.")) }
        }
        return executeReadOnly(sql, timeout: timeout)
    }
}

/// Whether the server holds a transaction open on a connection, as the
/// server itself reports it rather than as the statements' keywords suggest.
public enum ServerTransactionState: Sendable, Equatable {
    /// No transaction is open.
    case none
    /// A transaction is open.
    case open
    /// The connection cannot tell, so whatever the caller has read from the
    /// statements stands.
    case unknown
}

/// A connection that can say whether a transaction is open on its server
/// session. A statement can end a transaction its text does not name, as
/// SQLite does when an error rolls the whole transaction back, so reading
/// keywords alone can report a transaction that is gone, or miss one a
/// failed script left open. Found with `as? any TransactionStateReporting`,
/// like `StatementBoundingConnection`.
public protocol TransactionStateReporting: DriverConnection {
    /// The state after the last statement this connection finished. A
    /// connection that keeps the state itself, as libSQL's does, answers at
    /// once. One that has to ask its server, as SQL Server's does, waits
    /// behind the statements already running or queued on it.
    func serverTransactionState() async -> ServerTransactionState
}

/// A connection on which a statement that is stopped can take the open
/// transaction with it. Found with `as? any TransactionLosingOnStop`. On every
/// other one the transaction stays, or a savepoint brings it back.
public protocol TransactionLosingOnStop: DriverConnection {
    /// Whether a transaction is open now that would be lost. True when the
    /// server does not say. Asked before the app stops a statement by itself,
    /// as for a limit in time; such a statement is waited for instead.
    func losesTransactionOnStop() async -> Bool
    /// Whether an open transaction may be lost, told without a round trip and
    /// also while a statement runs, for a question that a person waits for.
    nonisolated var mayLoseTransactionOnStop: Bool { get }
}

/// How the values of a statement reach the server on a connection.
public enum ValueForm: Sendable, Equatable {
    case parameters
    /// Written into the text by the dialect of the engine.
    case literals
    /// The connection takes no parameters, and the server would read the text
    /// in this character set, in which the literals mean something else.
    case neither(characterSet: String)
}

/// A connection that takes no parameters in some sessions. Found with
/// `as? any ValueFormDeciding`. Every other one takes them always.
public protocol ValueFormDeciding: DriverConnection {
    /// `literals` is the statement with its values written into it. Answered
    /// from what the connection has read of its session, without a statement.
    func valueForm(literals: String) async -> ValueForm
}

/// A connection that finds out whether a transaction is open only by sending
/// statements for it. PostgreSQL and MySQL send the state with every answer
/// (https://www.postgresql.org/docs/current/protocol-message-formats.html#PROTOCOL-MESSAGE-FORMATS-READYFORQUERY,
/// https://dev.mysql.com/doc/dev/mysql-server/latest/page_protocol_basic_ok_packet.html),
/// but PostgresNIO 1.33.0 and MySQLNIO 1.10.0 keep it to themselves; once
/// they hand it on, these connections can be `TransactionStateReporting`.
///
/// Kept apart from that contract, whose callers ask before or after ordinary
/// statements, because each question here costs one or two round trips.
/// `TransactionDialect.mayEndTransactionUnannounced(_:failed:)` says when it
/// is worth them.
public protocol TransactionStateProbing: DriverConnection {
    /// Whether a transaction is open once the statements sent before are
    /// done. It leaves an open transaction as it was. `.unknown` when the
    /// answer does not tell.
    func probeTransactionState() async -> ServerTransactionState
}

/// The catalog reads of one harvest pass or statistics refresh, which a
/// connection can run together, in one transaction.
public struct CatalogReadScope: Hashable, Sendable {
    public let id = UUID()

    public init() {}

    /// The scope the current task reads in. `Task {}` copies it to the task
    /// it starts and `Task.detached` does not (SE-0311, "Task-local value and
    /// tasks which outlive their scope", where `Task {}` is spelled
    /// `async {}`:
    /// https://github.com/swiftlang/swift-evolution/blob/main/proposals/0311-task-locals.md),
    /// so a read made from a detached task inside a scope waits until the
    /// scope ends. A statistics refresh relies on the first, through the task
    /// a connection's `execute` starts, and a test pins it.
    @TaskLocal public static var current: CatalogReadScope?
}

/// A connection that writes the SQL for the numbers of a table, because it
/// depends on the version of the server or takes more than one call of a
/// function. Found with `as? any TableSizeExpressing`, like
/// `StatementBoundingConnection`.
public protocol TableSizeExpressing: DriverConnection {
    /// Two expressions, for the rows that the server gives without counting
    /// and for the bytes of the table with its indexes. NULL where they are
    /// not known.
    /// - Parameters:
    ///   - objectID: SQL for the id of the table. It can name a column of the
    ///     statement around the expressions.
    ///   - catalog: the schema of the catalog views, with its database where
    ///     that is not the current one.
    nonisolated func tableSizeSQL(of objectID: String, in catalog: String) -> (rows: String, bytes: String)
}

/// A connection where the expressions of `TableSizeExpressing` cost too much to
/// be asked for every table.
public protocol AllTableSizesExpressing: TableSizeExpressing {
    /// A statement for the same numbers of all tables of the current database
    /// at once.
    ///
    /// It does not wait for a table that another session is changing: the
    /// numbers of a row with `in_change` = 1 are not whole and say nothing.
    ///
    /// The columns, with one row for each index or heap:
    /// - `object_id`, `index_id`: 0 is a heap and 1 a clustered index, and
    ///   these hold the rows of their table.
    /// - `partition_id`: of its first partition. It is another one once the
    ///   index is made anew.
    /// - `n_rows`, `size_bytes`: NULL where it is not known.
    /// - `in_change`: 1 or 0.
    ///
    /// - Parameter objectIDs: tables that are known to be in change. The
    ///   server can wait for one that is not named.
    nonisolated func tableSizesSQL(leavingOut objectIDs: [Int64]) -> String
}

/// A connection, or an introspector reading through one, whose catalog
/// reads can share one scope.
public protocol CatalogReadScoping: Sendable {
    /// Opens a scope, or returns nil when the reads need none. A scope that
    /// was opened must be ended. One can be opened inside another: a read that
    /// fails in it leaves the outer one usable. Of what is opened or read in
    /// the same scope at once, one runs at a time, so a scope must not wait
    /// for another one beside it.
    func beginCatalogReads() async throws -> CatalogReadScope?
    /// Ends `scope`, committing when `commit` and rolling back otherwise,
    /// whether or not the calling task was cancelled.
    func endCatalogReads(_ scope: CatalogReadScope, commit: Bool) async
}

extension CatalogReadScoping {
    /// Runs `body` with the catalog reads it makes in one scope, which ends
    /// with a commit when `body` returns and with a rollback when it throws,
    /// cancellation included.
    public func withCatalogReads<T>(_ body: () async throws -> T) async throws -> T {
        guard let scope = try await beginCatalogReads() else { return try await body() }
        do {
            let value = try await CatalogReadScope.$current.withValue(scope) { try await body() }
            await endCatalogReads(scope, commit: true)
            return value
        } catch {
            await endCatalogReads(scope, commit: false)
            throw error
        }
    }
}

/// Runs `body`, which reads the catalog through `reader`, in one scope of it,
/// and by itself when `reader` has no scopes.
public func withCatalogReads<T: Sendable>(on reader: any Sendable, _ body: () async throws -> T) async throws -> T {
    guard let scoping = reader as? any CatalogReadScoping else { return try await body() }
    return try await scoping.withCatalogReads(body)
}

/// Introspection metadata — the source for SchemaCatalog.
public protocol Introspector: Sendable {
    func databases() async throws -> [DatabaseInfo]
    func objects(in database: String?) async throws -> [SchemaObject]
    func tableDetail(_ ref: TableRef) async throws -> TableDetail
 /// Quick-info panel stats — separate from `tableDetail` since it's
    /// a distinct, best-effort query (or REST call) per driver, not part of
 /// the column/index/FK introspection every other feature needs.
    func tableStats(_ ref: TableRef) async throws -> TableStats
    func ddl(of object: SchemaObject) async throws -> String

    /// An opaque version of the catalog in `scope`: equal values mean no
    /// table, view, column, index or foreign key changed. Nil when the
    /// engine has nothing cheaper than listing every object, so the caller
    /// lists every time.
    func schemaVersionToken(scope: SchemaScope) async throws -> String?
    /// Every table and view in `scope` with its fingerprint, in one or two
    /// queries, so a caller can tell which objects to fetch in full.
    func objectSummaries(scope: SchemaScope) async throws -> [SchemaObjectSummary]
    /// Every foreign key in `scope`, one element per column pair. The pairs
    /// of one key follow each other in key order, with the constraint's name
    /// or, where a key has none, with their `position`.
    func foreignKeys(scope: SchemaScope) async throws -> [ForeignKeyRelation]
    /// What each view in `scope` reads. A view whose sources cannot be read
    /// is left out: a caller must take it as not known, not as a view that
    /// reads nothing.
    func viewSources(scope: SchemaScope) async throws -> [ViewSources]
    /// Whole foreign keys, each with its columns in order and its actions.
    /// A driver without them throws `DriverError.unsupported`: an empty list
    /// means that there are none.
    func foreignKeyConstraints(_ reach: ForeignKeyReach) async throws -> [ForeignKeyConstraint]
    /// The tables in `scope`, without a `catalog`: no views, and not the
    /// partitions of a partitioned table. For a caller that needs only names
    /// and a count, so a driver whose `objectSummaries` computes fingerprints
    /// can answer with a cheaper query.
    func tableRefs(in scope: SchemaScope) async throws -> [TableRef]
    /// Columns and indexes of `refs` (at most a few hundred per call) in a
    /// few queries; the result may omit a ref that vanished meanwhile.
    func tableDetails(_ refs: [TableRef]) async throws -> [TableDetail]
    /// False while the driver only has the per-table members; the caller
    /// then re-fetches every table on each catalog change.
    var bulkIntrospection: Bool { get }
}

/// The per-table path as defaults, so a driver without bulk queries keeps
/// its previous behaviour: list, then one `tableDetail` per table.
extension Introspector {
    public func schemaVersionToken(scope: SchemaScope) async throws -> String? { nil }

    public func objectSummaries(scope: SchemaScope) async throws -> [SchemaObjectSummary] {
        try await objects(in: nil)
            .filter { $0.kind == .table || $0.kind == .view }
            .map { SchemaObjectSummary(ref: TableRef(database: $0.database, name: $0.name), kind: $0.kind, fingerprint: nil) }
    }

    public func foreignKeys(scope: SchemaScope) async throws -> [ForeignKeyRelation] {
        let tables = try await objectSummaries(scope: scope).filter { $0.kind == .table }.map(\.ref)
        return try await tableDetails(tables).flatMap { detail in
            detail.foreignKeys.map { fk in
                ForeignKeyRelation(
                    source: detail.ref, column: fk.column,
                    target: TableRef(database: fk.referencedSchema ?? detail.ref.database, name: fk.referencedTable),
                    referencedColumn: fk.referencedColumn
                )
            }
        }
    }

    public func viewSources(scope: SchemaScope) async throws -> [ViewSources] { [] }

    public func foreignKeyConstraints(_ reach: ForeignKeyReach) async throws -> [ForeignKeyConstraint] {
        throw DriverError.unsupported("This connection does not list whole foreign keys")
    }

    public func tableRefs(in scope: SchemaScope) async throws -> [TableRef] {
        try await objectSummaries(scope: scope)
            .filter { $0.kind == .table }
            .map { TableRef(database: $0.ref.database, name: $0.ref.name) }
    }

    public func tableDetails(_ refs: [TableRef]) async throws -> [TableDetail] {
        var details: [TableDetail] = []
        details.reserveCapacity(refs.count)
        var listed: Set<TableRef>?
        for ref in refs {
            try Task.checkCancellation()
            do {
                details.append(try await tableDetail(ref))
            } catch {
                // A table dropped between listing and detail is skipped, not
                // fatal: the pass runs against a database that other sessions
                // change. Any other failure, a lost connection or a cancelled
                // statement among them, must reach the caller, or a broken pass
                // would look complete; so a failure is excused only when a fresh
                // listing, read once per call, no longer has the table.
                try Task.checkCancellation()
                if listed == nil {
                    listed = Set(try await objects(in: nil).filter(\.kind.isRelational).map {
                        TableRef(database: $0.database, name: $0.name)
                    })
                }
                if listed?.contains(ref) ?? true { throw error }
            }
        }
        return details
    }

    public var bulkIntrospection: Bool { false }
}
