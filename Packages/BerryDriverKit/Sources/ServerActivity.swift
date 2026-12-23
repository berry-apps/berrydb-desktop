import Foundation

/// A server's own identifier of one session: a backend process id on
/// PostgreSQL, a connection id on MySQL and MariaDB, a session id on SQL
/// Server. Kept as text, so an engine whose identifiers are not numbers can
/// use the same type.
public struct ServerSessionID: Hashable, Sendable, CustomStringConvertible {
    public let text: String

    public init(text: String) {
        self.text = text
    }

    public init(_ number: Int64) {
        text = String(number)
    }

    public var description: String { text }
}

/// A session's identifier together with the engine's marker of when the
/// session began, since a server gives the identifier of an ended session to
/// a later one.
public struct ServerSessionKey: Hashable, Sendable {
    public let id: ServerSessionID
    /// The session's start as the engine prints it: `backend_start` on
    /// PostgreSQL, `login_time` on SQL Server. Only ever compared with the
    /// marker of the same session read again. Nil where the engine's list
    /// has no such column, as on MySQL and MariaDB.
    public let start: String?

    public init(id: ServerSessionID, start: String?) {
        self.id = id
        self.start = start
    }
}

/// A connection that knows the identifier its server gave its session.
/// Found with `as? any ServerSessionIdentifying`, like
/// `StatementBoundingConnection`.
public protocol ServerSessionIdentifying: AnyObject, Sendable {
    /// Read without waiting for a statement the connection is running. Nil
    /// when the identifier could not be read, and once the connection is
    /// closed, because the server may give the identifier to another
    /// session from then on.
    nonisolated var serverSessionID: ServerSessionID? { get }
}

/// What a session the app itself opened is used for.
public enum OwnSessionRole: Hashable, Sendable {
    /// The connection the editor, grids and designers run on.
    case main
    case metadata
    case monitor
    case plan
    /// Opened while a diagram of tables is, to read their keys and columns.
    case diagram
    case aiReadOnly
    /// Opened to look at what a saved profile's user may do, and closed
    /// after that.
    case privilegeCheck
    /// Opened by the MCP relay inside the app.
    case mcpRelay
    /// Opened by an MCP helper process, known only by the application name
    /// it gave the server.
    case mcpHelper

    /// True when a connection of this process holds the session, which the
    /// app knows from the connection itself. An application name is sent by
    /// the client, so any program can claim one.
    public var isHeldByThisProcess: Bool {
        self != .mcpHelper
    }
}

/// What a session is doing, in terms shared by every engine.
public enum SessionActivityState: Hashable, Sendable {
    case active
    case idle
    case idleInTransaction
    case waiting
    case background
    case unknown

    /// Reads the engine's own word: `pg_stat_activity.state` on PostgreSQL
    /// (https://www.postgresql.org/docs/current/monitoring-stats.html#MONITORING-PG-STAT-ACTIVITY-VIEW),
    /// the thread command or state of the MySQL process list
    /// (https://dev.mysql.com/doc/refman/8.4/en/thread-commands.html), and
    /// `sys.dm_exec_requests.status` on SQL Server
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-dynamic-management-views/sys-dm-exec-requests-transact-sql).
    /// MySQL names a wait in a phrase, such as "Waiting for table metadata
    /// lock" (https://dev.mysql.com/doc/refman/8.4/en/general-thread-states.html).
    /// A word on none of these lists reads as `unknown`; MySQL has more
    /// thread states than a list can keep up with, so a caller shows the raw
    /// word beside this value.
    public init(rawState: String) {
        let word = rawState.trimmingCharacters(in: .whitespaces).lowercased()
        switch word {
        case "active", "running", "runnable", "query", "execute", "executing", "fastpath function call":
            self = .active
        case "idle", "sleep", "sleeping":
            self = .idle
        case "suspended", "waiting":
            self = .waiting
        case "background", "daemon":
            self = .background
        default:
            if word.hasPrefix("idle in transaction") {
                self = .idleInTransaction
            } else if word.hasPrefix("waiting") {
                self = .waiting
            } else {
                self = .unknown
            }
        }
    }
}

/// One session as the server listed it.
public struct SessionSnapshot: Sendable, Equatable, Identifiable {
    public let key: ServerSessionKey
    public let user: String
    public let database: String
    public let clientAddress: String?
    public let application: String?
    public let state: SessionActivityState
    public let rawState: String
    /// The statement the session runs, or ran last when it is idle.
    public let query: String
    public let statementAge: Duration?
    public let transactionAge: Duration?
    /// When the statement began, by the server's clock. Compared between
    /// two snapshots of one server and never with this machine's clock.
    public let statementStartedAt: Date?
    /// Set when the app itself opened the session.
    public let ownRole: OwnSessionRole?

    public init(
        key: ServerSessionKey, user: String, database: String, clientAddress: String? = nil,
        application: String? = nil, state: SessionActivityState, rawState: String, query: String,
        statementAge: Duration? = nil, transactionAge: Duration? = nil, statementStartedAt: Date? = nil,
        ownRole: OwnSessionRole? = nil
    ) {
        self.key = key
        self.user = user
        self.database = database
        self.clientAddress = clientAddress
        self.application = application
        self.state = state
        self.rawState = rawState
        self.query = query
        self.statementAge = statementAge
        self.transactionAge = transactionAge
        self.statementStartedAt = statementStartedAt
        self.ownRole = ownRole
    }

    public var id: ServerSessionID { key.id }

    public var isOwnSession: Bool { ownRole != nil }

    /// How far two readings of one statement's start may lie apart. MySQL
    /// and MariaDB report a statement's age in whole seconds
    /// (https://dev.mysql.com/doc/refman/8.4/en/information-schema-processlist-table.html),
    /// so the start computed from it moves by up to a second between two
    /// reads of the same statement.
    public static let statementStartTolerance: TimeInterval = 2

    /// True when `other`, read later, is still the session and the
    /// statement this snapshot showed: the same identifier and session
    /// start, the same user and database, the same statement text, and a
    /// statement start within `statementStartTolerance`.
    public func describesSameActivity(as other: SessionSnapshot) -> Bool {
        guard key == other.key, user == other.user, database == other.database, query == other.query else {
            return false
        }
        switch (statementStartedAt, other.statementStartedAt) {
        case (nil, nil): return true
        case (let shown?, let now?): return abs(shown.timeIntervalSince(now)) <= Self.statementStartTolerance
        default: return false
        }
    }
}

public struct ActivitySnapshot: Sendable, Equatable {
    public let sessions: [SessionSnapshot]

    public init(sessions: [SessionSnapshot]) {
        self.sessions = sessions
    }
}

/// The rows one activity statement returned.
public struct ActivityRows: Sendable, Equatable {
    public let columns: [String]
    public let rows: [[BerryValue]]

    public init(columns: [String], rows: [[BerryValue]]) {
        self.columns = columns
        self.rows = rows
    }
}

/// Runs an activity statement. Not tied to a connection type, so a provider
/// can read through a SQL connection, a document store or a key-value store.
public protocol ActivityQuerying: Sendable {
    func rows(_ statement: String) async throws -> ActivityRows
}

public struct ActivityContext: Sendable {
    public let querying: any ActivityQuerying
    /// The sessions connections of this process hold, by identifier.
    public let ownSessions: [ServerSessionID: OwnSessionRole]
    /// Application names the app's other processes give the server.
    public let ownApplications: [String: OwnSessionRole]

    public init(
        querying: any ActivityQuerying, ownSessions: [ServerSessionID: OwnSessionRole],
        ownApplications: [String: OwnSessionRole] = [:]
    ) {
        self.querying = querying
        self.ownSessions = ownSessions
        self.ownApplications = ownApplications
    }
}

/// How to end one session.
public struct TerminationPlan: Sendable, Equatable {
    /// The statement that ends it, for an engine that takes one.
    public let sql: String?

    public init(sql: String?) {
        self.sql = sql
    }
}

/// Lists a server's sessions and says how to end one.
public protocol ActivityProvider: Sendable {
    func snapshot(_ context: ActivityContext) async throws -> ActivitySnapshot
    /// Nil when the session cannot be ended from here.
    func terminationPlan(for session: SessionSnapshot) -> TerminationPlan?
}

/// The activity of an engine whose dialect has a list statement and a
/// statement that ends a session by identifier.
public struct DialectActivityProvider: ActivityProvider {
    private let dialect: any SQLDialect

    public init(dialect: any SQLDialect) {
        self.dialect = dialect
    }

    public func snapshot(_ context: ActivityContext) async throws -> ActivitySnapshot {
        guard let statement = dialect.processListSQL() else {
            throw DriverError.unsupported("This connection has no process list")
        }
        let result = try await context.querying.rows(statement)
        return ActivitySnapshot(sessions: Self.sessions(in: result, context: context))
    }

    public func terminationPlan(for session: SessionSnapshot) -> TerminationPlan? {
        dialect.killSessionSQL(id: session.key.id.text).map { TerminationPlan(sql: $0) }
    }

    /// Reads the columns `SQLDialect.processListSQL()` names. Only `pid` is
    /// needed for a row to count; a dialect's list leaves out the optional
    /// columns its engine has no source for.
    static func sessions(in result: ActivityRows, context: ActivityContext) -> [SessionSnapshot] {
        func index(_ name: String) -> Int? {
            result.columns.firstIndex { $0.caseInsensitiveCompare(name) == .orderedSame }
        }
        let pid = index("pid"), user = index("user"), database = index("db"), state = index("state")
        let query = index("query"), seconds = index("seconds"), application = index("application")
        let client = index("client"), sessionStart = index("session_start")
        let statementStart = index("statement_start"), transactionSeconds = index("transaction_seconds")

        return result.rows.compactMap { row -> SessionSnapshot? in
            func text(_ index: Int?) -> String? {
                guard let index, index < row.count else { return nil }
                return row[index].displayString
            }
            func number(_ index: Int?) -> Double? {
                guard let index, index < row.count else { return nil }
                switch row[index] {
                case .int(let value): return Double(value)
                case .double(let value): return value
                case .decimal(let value), .text(let value): return Double(value)
                default: return nil
                }
            }
            guard let identifier = text(pid), !identifier.isEmpty else { return nil }
            let id = ServerSessionID(text: identifier)
            let rawState = text(state) ?? ""
            let applicationName = text(application)
            return SessionSnapshot(
                key: ServerSessionKey(id: id, start: text(sessionStart)),
                user: text(user) ?? "",
                database: text(database) ?? "",
                clientAddress: text(client),
                application: applicationName,
                state: SessionActivityState(rawState: rawState),
                rawState: rawState,
                query: text(query) ?? "",
                statementAge: number(seconds).map { .seconds($0) },
                transactionAge: number(transactionSeconds).map { .seconds($0) },
                statementStartedAt: number(statementStart).map { Date(timeIntervalSince1970: $0) },
                // The registry knows which connection holds a session; the
                // application name is only what the client says about itself.
                ownRole: context.ownSessions[id] ?? applicationName.flatMap { context.ownApplications[$0] }
            )
        }
    }
}
