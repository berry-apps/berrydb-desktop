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
    /// Reads rows of tables for a count or a check that a person started, and
    /// closed after it.
    case reading
    /// Opened to look at what a saved profile's user may do, and closed
    /// after that.
    case privilegeCheck
    /// Opened for one backup and closed after it.
    case backup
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
    /// Waits for a lock.
    case waiting
    /// A process of the server's own, not a client's session.
    case background
    /// Told to end, and still there.
    case ending
    /// The server is taking back what the session's transaction changed.
    case undoing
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
        case "killed":
            self = .ending
        case "rollback", "rolling back":
            self = .undoing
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

/// How far a long operation is, as the server reports it.
public struct ActivityProgress: Sendable, Equatable {
    /// From 0 to 1.
    public let fraction: Double
    /// The server's name for the step the operation is at.
    public let step: String?

    public init?(percent: Double?, step: String? = nil) {
        guard let percent, percent.isFinite, percent > 0 else { return nil }
        fraction = min(percent / 100, 1)
        self.step = step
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
    public internal(set) var query: String
    public internal(set) var statementAge: Duration?
    public internal(set) var transactionAge: Duration?
    /// When the statement began, by the server's clock. Compared between
    /// two snapshots of one server and never with this machine's clock.
    public internal(set) var statementStartedAt: Date?
    /// What the session waits for, in the server's words, such as
    /// "Lock: transactionid".
    public let wait: String?
    /// True when that is a lock another session holds. A server's own
    /// process keeps the state `background` while it waits for one.
    public let waitsForLock: Bool
    public internal(set) var progress: ActivityProgress?
    /// The privilege the app's login lacks to act on this session. Nil when
    /// it lacks none, or when the server did not say.
    public let missingPrivilege: String?
    /// Set when the app itself opened the session.
    public let ownRole: OwnSessionRole?
    /// Set on a server that lists operations in place of sessions.
    public let operation: OperationDetail?

    public init(
        key: ServerSessionKey, user: String, database: String, clientAddress: String? = nil,
        application: String? = nil, state: SessionActivityState, rawState: String, query: String,
        statementAge: Duration? = nil, transactionAge: Duration? = nil, statementStartedAt: Date? = nil,
        wait: String? = nil, waitsForLock: Bool = false, progress: ActivityProgress? = nil,
        missingPrivilege: String? = nil, ownRole: OwnSessionRole? = nil, operation: OperationDetail? = nil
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
        self.wait = wait
        self.waitsForLock = waitsForLock
        self.progress = progress
        self.missingPrivilege = missingPrivilege
        self.ownRole = ownRole
        self.operation = operation
    }

    public var id: ServerSessionID { key.id }

    public var isOwnSession: Bool { ownRole != nil }

    /// Whether there is a statement to cancel.
    public var runsStatement: Bool {
        switch state {
        case .active, .waiting, .unknown: true
        case .idle, .idleInTransaction, .background, .ending, .undoing: false
        }
    }

    /// How far two readings of one statement's start may lie apart. MySQL
    /// and MariaDB report a statement's age in whole seconds
    /// (https://dev.mysql.com/doc/refman/8.4/en/information-schema-processlist-table.html),
    /// so the start computed from it moves by up to a second between two
    /// reads of the same statement.
    public static let statementStartTolerance: TimeInterval = 2

    /// True when `other`, read later, is still the session and the
    /// statement this snapshot showed: the same identifier and session
    /// start, the same user and database, the same statement text, and a
    /// statement start within `statementStartTolerance`. Never true when
    /// the server told neither when the session began nor when its
    /// statement did: the rest a later session can have as well.
    public func describesSameActivity(as other: SessionSnapshot) -> Bool {
        guard key == other.key, user == other.user, database == other.database, query == other.query else {
            return false
        }
        switch (statementStartedAt, other.statementStartedAt) {
        case (nil, nil): return key.start != nil
        case (let shown?, let now?): return abs(shown.timeIntervalSince(now)) <= Self.statementStartTolerance
        default: return false
        }
    }

    /// The session as it is `time` later when it goes on doing the same.
    public func aged(by time: Duration) -> SessionSnapshot {
        var later = self
        later.statementAge = statementAge.map { $0 + time }
        later.transactionAge = transactionAge.map { $0 + time }
        return later
    }

    /// True when `other`, read `time` later, says nothing but that this
    /// much time went by, as far as the servers' clocks and whole seconds
    /// tell.
    public func hasOnlyAged(by time: Duration, until other: SessionSnapshot) -> Bool {
        func isNear(_ first: Double?, _ second: Double?) -> Bool {
            guard let first, let second else { return first == nil && second == nil }
            return abs(first - second) <= Self.statementStartTolerance
        }
        var later = aged(by: time)
        guard isNear(later.statementAge?.seconds, other.statementAge?.seconds),
              isNear(later.transactionAge?.seconds, other.transactionAge?.seconds),
              isNear(later.statementStartedAt?.timeIntervalSince1970, other.statementStartedAt?.timeIntervalSince1970)
        else { return false }
        later.statementAge = other.statementAge
        later.transactionAge = other.transactionAge
        later.statementStartedAt = other.statementStartedAt
        return later == other
    }

    /// The same with at most `limit` bytes of its statement.
    public func withStatement(cutTo limit: Int) -> SessionSnapshot {
        guard query.utf8.count > limit else { return self }
        var short = self
        short.query = String(decoding: query.utf8.prefix(limit), as: UTF8.self) + "…"
        return short
    }
}

extension Duration {
    package var seconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}

/// Who the app is signed in as, and what that login may not see.
public struct ActivityAccess: Sendable, Equatable {
    /// The account, spelled as the dialect's `ActivitySQL.grant` takes it.
    public var login: String?
    /// The privilege without which the server leaves out other sessions or
    /// what they run. Nil when nothing is left out, or when the server did
    /// not say.
    public var missingViewPrivilege: String?
    /// The server's error when it failed the full list for another reason
    /// and the list on show is the short one, which has no transactions and
    /// no waits for a row.
    public var listFailure: String?
    /// True when, for want of the privilege, sessions of others are not in
    /// the list at all. PostgreSQL lists them without what they do.
    public var leavesOutSessions: Bool
    /// The table the server lists its sessions in, where an engine has more
    /// than one and the dialect names them.
    public var source: String?

    public init(
        login: String? = nil, missingViewPrivilege: String? = nil, listFailure: String? = nil, leavesOutSessions: Bool = false,
        source: String? = nil
    ) {
        self.source = source
        self.login = login
        self.missingViewPrivilege = missingViewPrivilege
        self.listFailure = listFailure
        self.leavesOutSessions = leavesOutSessions
    }

    /// True when the server left out sessions, or what they do.
    public var isLimited: Bool { missingViewPrivilege != nil || listFailure != nil }
}

public struct ActivitySnapshot: Sendable, Equatable {
    public let sessions: [SessionSnapshot]
    public let access: ActivityAccess

    public init(sessions: [SessionSnapshot], access: ActivityAccess = ActivityAccess()) {
        self.sessions = sessions
        self.access = access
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

/// What a document database tells about an operation, for which
/// `SessionSnapshot` has no place.
public struct OperationDetail: Sendable, Equatable {
    /// Empty for an operation on no collection.
    public let collection: String
    /// Whether every document of the collection is read. Nil when the
    /// server does not say.
    public let readsWholeCollection: Bool?
    /// The server's own words for how it reads, such as an index and its
    /// fields.
    public let planSummary: String?
    public let isIndexBuild: Bool
    /// True for what is not known to be a read, sent through the router of a
    /// sharded cluster. The shards may go on with their part of a write when
    /// the router's is stopped.
    public let mayGoOnOnShards: Bool

    public init(
        collection: String, readsWholeCollection: Bool? = nil, planSummary: String? = nil, isIndexBuild: Bool = false,
        mayGoOnOnShards: Bool = false
    ) {
        self.collection = collection
        self.readsWholeCollection = readsWholeCollection
        self.planSummary = planSummary
        self.isIndexBuild = isIndexBuild
        self.mayGoOnOnShards = mayGoOnOnShards
    }
}

/// A connection to a server that lists the operations it runs, each under an
/// identifier of its own, and can stop one. Found with
/// `as? any OperationMonitoring`. Errors are those of `DriverError`, with
/// `queryFailed` for a command the server refused, which its message names.
public protocol OperationMonitoring: ServerSessionIdentifying {
    nonisolated var id: UUID { get }
    /// `ownConnections` are those of the app, by the identifier the server
    /// gave them (`serverSessionID`). `knownAccess` is what an earlier list
    /// on this connection found out about the login.
    func operations(ownConnections: [ServerSessionID: OwnSessionRole], knownAccess: ActivityAccess?) async throws -> ActivitySnapshot
    /// Returns once the server took the request, which says nothing about
    /// when the operation ends.
    func stopOperation(_ id: ServerSessionID) async throws
    /// The command `stopOperation` sends, for the confirmation.
    nonisolated func stopCommand(for id: ServerSessionID) -> String
    func ping() async -> Bool
    func close() async
}

/// Runs an activity statement. Not tied to a connection type, so a provider
/// can read through a SQL connection, a document store or a key-value store.
public protocol ActivityQuerying: Sendable {
    func rows(_ statement: String) async throws -> ActivityRows
    /// Nil when `limit` passes before the answer is there. The statement is
    /// then asked to end, and the next one waits until it has.
    func rows(_ statement: String, within limit: Duration) async throws -> ActivityRows?
}

extension ActivityQuerying {
    /// Waits as long as it takes, for one that cannot end a statement.
    public func rows(_ statement: String, within limit: Duration) async throws -> ActivityRows? { try await rows(statement) }
}

public struct ActivityContext: Sendable {
    public let querying: any ActivityQuerying
    /// The sessions connections of this process hold, by identifier.
    public let ownSessions: [ServerSessionID: OwnSessionRole]
    /// Application names the app's other processes give the server.
    public let ownApplications: [String: OwnSessionRole]
    /// What an earlier read over the same connection found out about the
    /// login, which is then not asked for again.
    public let knownAccess: ActivityAccess?

    public init(
        querying: any ActivityQuerying, ownSessions: [ServerSessionID: OwnSessionRole],
        ownApplications: [String: OwnSessionRole] = [:], knownAccess: ActivityAccess? = nil
    ) {
        self.querying = querying
        self.ownSessions = ownSessions
        self.ownApplications = ownApplications
        self.knownAccess = knownAccess
    }
}

/// What can be done to another session.
public enum SessionAction: Sendable, Hashable {
    /// Stops the statement that runs and keeps the session.
    case cancelStatement
    /// Closes the session, which undoes its open transaction.
    case endSession
}

/// How an engine tells the plan of a statement that another session runs.
/// `PlanReader.read` reads the answer.
public enum RunningPlanSource: Sendable {
    /// The server gives the plan the statement is carried out with.
    public struct InUse: Sendable {
        public let sql: @Sendable (_ id: String) -> String?
        public let format: PlanFormat
        /// The privilege it takes, and the errors that say so.
        public let privilege: String
        public let refusals: Set<Int32>

        public init(format: PlanFormat, privilege: String, refusals: Set<Int32>, sql: @escaping @Sendable (_ id: String) -> String?) {
            self.sql = sql
            self.format = format
            self.privilege = privilege
            self.refusals = refusals
        }
    }

    case inUse(InUse)
    /// The engine keeps that plan to the session, and plans the same text
    /// anew for others. The statement has one row for the session:
    /// `is_whole` is 1 when the listed text was not cut off, and
    /// `plans_placeholders` is 1 when the server plans a statement without
    /// the values of its placeholders. `searchPath` reads where a connection
    /// finds a table that is named without its schema. The server does not
    /// tell that of another session.
    case estimate(check: @Sendable (_ id: String) -> String?, searchPath: String)
}

/// What an engine is asked besides its list of sessions
/// (`SQLDialect.processListSQL()`). Its statements only read and name their
/// columns alike on every engine.
public struct ActivitySQL: Sendable {
    /// A list for a login that is refused the full one.
    public struct LimitedList: Sendable {
        public let sql: String
        /// The privilege the full list needs, and the errors that say so.
        public let privilege: String
        public let refusals: Set<Int32>

        public init(sql: String, privilege: String, refusals: Set<Int32>) {
            self.sql = sql
            self.privilege = privilege
            self.refusals = refusals
        }
    }

    /// The list of an engine that has a newer table for it than the one
    /// `SQLDialect.processListSQL()` reads. That one is read where this one
    /// does not serve or fails.
    public struct CurrentList: Sendable {
        public let name: String
        public let sql: String
        public let limited: LimitedList
        /// Whether a server of this version lists every session in it.
        public let serves: @Sendable (_ version: String) -> Bool

        public init(name: String, sql: String, limited: LimitedList, serves: @escaping @Sendable (_ version: String) -> Bool) {
            self.name = name
            self.sql = sql
            self.limited = limited
            self.serves = serves
        }
    }

    /// One row: `login` and `view_needs`, see `ActivityAccess`. For a dialect
    /// with a `current` list also the server's `version` and `has_current`, 1
    /// where the server is set up to fill that list.
    public let access: String
    /// Asked for `login` alone where the server refuses `access`, for example
    /// because it does not know a setting in it.
    public let login: String?
    public let current: CurrentList?
    /// The table of `SQLDialect.processListSQL()`, for a dialect with a
    /// `current` list.
    public let listName: String?
    public let limited: LimitedList?
    /// Statements with the columns `pid`, `progress` in percent and `step`.
    /// They are tried in order until the server knows one, since the
    /// sources differ between the releases of an engine.
    public let progress: [String]
    /// Where the engine says who waits for whom. Each is read.
    public let lockWaits: [LockWaitSource]
    /// The statement that stops what a session runs. Nil for an engine that
    /// can only end the session.
    public let cancel: (@Sendable (_ id: String) -> String?)?
    /// The statement that gives a login a privilege. Nil when there is none
    /// to recommend.
    public let grant: @Sendable (_ privilege: String, _ login: String) -> String?
    /// The least time between two reads of a list that refreshes by itself.
    public let refreshFloor: Duration
    public let plan: RunningPlanSource?

    public init(
        access: String, login: String? = nil, current: CurrentList? = nil, listName: String? = nil, limited: LimitedList? = nil,
        progress: [String] = [], lockWaits: [LockWaitSource] = [], cancel: (@Sendable (_ id: String) -> String?)? = nil,
        refreshFloor: Duration = .zero, plan: RunningPlanSource? = nil,
        grant: @escaping @Sendable (_ privilege: String, _ login: String) -> String?
    ) {
        self.refreshFloor = refreshFloor
        self.plan = plan
        self.access = access
        self.login = login
        self.current = current
        self.listName = listName
        self.limited = limited
        self.progress = progress
        self.lockWaits = lockWaits
        self.cancel = cancel
        self.grant = grant
    }
}

/// Lists a server's sessions and says how to act on one.
public protocol ActivityProvider: Sendable {
    func snapshot(_ context: ActivityContext) async throws -> ActivitySnapshot
    /// Nil when the engine has no such statement.
    func statement(for action: SessionAction, on session: SessionSnapshot) -> String?
}

/// The activity of an engine whose dialect has a list statement and a
/// statement that ends a session by identifier.
public struct DialectActivityProvider: ActivityProvider {
    /// A statement that has run this long is asked how far it is.
    static let longRunning: Duration = .seconds(5)

    let dialect: any SQLDialect

    public init(dialect: any SQLDialect) {
        self.dialect = dialect
    }

    public func snapshot(_ context: ActivityContext) async throws -> ActivitySnapshot {
        guard let statement = dialect.processListSQL() else {
            throw DriverError.unsupported("This connection has no process list")
        }
        let activity = dialect.activity
        var access = ActivityAccess(source: activity?.listName)
        if let known = context.knownAccess {
            access = known
            access.listFailure = nil
        } else if let activity, let answer = await Self.access(activity, from: context.querying) {
            // A server that does not answer this still has a list to show.
            access.login = answer.text("login")
            access.missingViewPrivilege = answer.text("view_needs")
            if let current = activity.current, answer.number("has_current") == 1, answer.text("version").map(current.serves) == true {
                access.source = current.name
            }
        }
        var newer: ActivityRows?
        if let current = activity?.current, access.source == current.name {
            newer = try await Self.rows(of: current, access: &access, from: context.querying)
            // The next read does not ask in vain again.
            if newer == nil { access.source = activity?.listName }
        }
        let result: ActivityRows
        if let newer {
            result = newer
        } else {
            result = try await Self.rows(of: statement, limited: activity?.limited, access: &access, from: context.querying)
        }
        var sessions = Self.sessions(in: result, context: context)
        // An idle session's age is that of its last statement.
        let isLongRunning = { (session: SessionSnapshot) -> Bool in
            guard session.state != .idle, session.state != .idleInTransaction else { return false }
            return session.progress == nil && session.ownRole == nil && (session.statementAge ?? .zero) >= Self.longRunning
        }
        guard let statements = activity?.progress, sessions.contains(where: isLongRunning) else {
            return ActivitySnapshot(sessions: sessions, access: access)
        }
        for statement in statements {
            guard let rows = try? await context.querying.rows(statement) else { continue }
            for row in rows.records {
                guard let id = row.text("pid"), let index = sessions.firstIndex(where: { $0.id.text == id }) else { continue }
                sessions[index].progress = ActivityProgress(percent: row.number("progress"), step: row.text("step"))
            }
            break
        }
        return ActivitySnapshot(sessions: sessions, access: access)
    }

    private static func access(_ activity: ActivitySQL, from querying: any ActivityQuerying) async -> ActivityRecord? {
        for question in [activity.access, activity.login].compactMap(\.self) {
            if let answer = try? await querying.rows(question).records.first { return answer }
        }
        return nil
    }

    /// Nil when the server refuses the table or does not have it.
    private static func rows(
        of current: ActivitySQL.CurrentList, access: inout ActivityAccess, from querying: any ActivityQuerying
    ) async throws -> ActivityRows? {
        var found = access
        do {
            let rows = try await Self.rows(of: current.sql, limited: current.limited, access: &found, from: querying)
            // The older table can still have the full list.
            guard found.listFailure == nil else { return nil }
            access = found
            return rows
        } catch let error as DriverError {
            guard case .queryFailed = error, !error.isStopByServer else { throw error }
            return nil
        }
    }

    private static func rows(
        of statement: String, limited: ActivitySQL.LimitedList?, access: inout ActivityAccess, from querying: any ActivityQuerying
    ) async throws -> ActivityRows {
        do {
            // A list that was refused would be refused again.
            let short = access.leavesOutSessions ? limited?.sql : nil
            return try await querying.rows(short ?? statement)
        } catch let error as DriverError {
            guard case .queryFailed(let message, let code, _) = error, !error.isStopByServer, let limited,
                  let rows = try? await querying.rows(limited.sql) else { throw error }
            if let code, limited.refusals.contains(code) {
                access.missingViewPrivilege = limited.privilege
                access.leavesOutSessions = true
            } else {
                access.listFailure = message
            }
            return rows
        }
    }

    public func statement(for action: SessionAction, on session: SessionSnapshot) -> String? {
        switch action {
        case .cancelStatement: dialect.activity?.cancel?(session.key.id.text)
        case .endSession: dialect.killSessionSQL(id: session.key.id.text)
        }
    }

    /// Reads the columns `SQLDialect.processListSQL()` names. Only `pid` is
    /// needed for a row to count; a dialect's list leaves out the optional
    /// columns its engine has no source for.
    static func sessions(in result: ActivityRows, context: ActivityContext) -> [SessionSnapshot] {
        result.records.compactMap { row -> SessionSnapshot? in
            guard let identifier = row.text("pid"), !identifier.isEmpty else { return nil }
            let id = ServerSessionID(text: identifier)
            let rawState = row.text("state") ?? ""
            let applicationName = row.text("application")
            let transactionAge = row.number("transaction_seconds").flatMap { Duration(serverSeconds: $0) }
            var state = SessionActivityState(rawState: row.text("phase") ?? rawState)
            // MySQL and SQL Server list such a session as sleeping.
            if state == .idle, transactionAge != nil { state = .idleInTransaction }
            return SessionSnapshot(
                key: ServerSessionKey(id: id, start: row.text("session_start")),
                user: row.text("user") ?? "",
                database: row.text("db") ?? "",
                clientAddress: row.text("client"),
                application: applicationName,
                state: state,
                rawState: rawState,
                query: row.text("query") ?? "",
                statementAge: row.number("seconds").flatMap { Duration(serverSeconds: $0) },
                transactionAge: transactionAge,
                statementStartedAt: row.number("statement_start").map { Date(timeIntervalSince1970: $0) },
                wait: row.text("wait"),
                waitsForLock: row.number("lock_wait") == 1,
                progress: ActivityProgress(percent: row.number("progress")),
                missingPrivilege: row.text("end_needs"),
                // The registry knows which connection holds a session; the
                // application name is only what the client says about itself.
                ownRole: context.ownSessions[id] ?? applicationName.flatMap { context.ownApplications[$0] }
            )
        }
    }
}

/// One row of an activity statement, read by column name.
package struct ActivityRecord {
    fileprivate let positions: [String: Int]
    fileprivate let values: [BerryValue]

    private func value(_ column: String) -> BerryValue? {
        positions[column].flatMap { $0 < values.count ? values[$0] : nil }
    }

    package func text(_ column: String) -> String? { value(column)?.displayString }

    /// Finite, which the text of a server need not be.
    package func number(_ column: String) -> Double? {
        let number: Double? = switch value(column) {
        case .bool(let value)?: value ? 1 : 0
        case .int(let value)?: Double(value)
        case .double(let value)?: value
        case .decimal(let value)?, .text(let value)?: Double(value)
        default: nil
        }
        return number.flatMap { $0.isFinite ? $0 : nil }
    }
}

extension ActivityRows {
    package var records: [ActivityRecord] {
        let positions = Dictionary(columns.enumerated().map { ($1.lowercased(), $0) }) { first, _ in first }
        return rows.map { ActivityRecord(positions: positions, values: $0) }
    }
}
