import Foundation

/// What a query plan is made from.
public enum PlanKind: Sendable, Equatable {
    /// The server plans the statement and does not run it.
    case estimated
    /// The server runs the statement and measures it.
    case actual
}

/// The kinds of plan an engine gives.
public struct PlanSupport: Sendable, Equatable {
    public var estimated: Bool
    /// The statement runs, so such a plan is asked for only on a connection
    /// the server keeps read-only.
    public var actualForReads: Bool

    public init(estimated: Bool, actualForReads: Bool) {
        self.estimated = estimated
        self.actualForReads = actualForReads
    }

    public static let none = PlanSupport(estimated: false, actualForReads: false)
}

/// How the rows of a plan are to be read.
public enum PlanFormat: Sendable, Equatable {
    case postgresText
    /// One row with one cell, an array with one plan for each statement that
    /// the rules of the server made of the text.
    case postgresJSON
    case mysqlTable
    case mysqlTree
    /// One row with one cell, a JSON document. For a statement that MySQL
    /// does not plan in that form, the rows of `mysqlTable`.
    case mysqlJSON
    case sqliteQueryPlan
    /// One row with one cell, the whole XML document.
    case sqlServerShowplanXML
    /// The answer of MongoDB to `explain`, as Extended JSON.
    case mongoJSON
}

/// How much of a plan is asked for.
public enum PlanDetail: Sendable, Equatable {
    /// The form people read, which the assistant and the background analyzer
    /// take apart as text.
    case text
    /// The form made for programs, with everything the server tells about
    /// each step. An engine without one answers as for `text`; `PlanSteps`
    /// names the format either way.
    case structured
}

public struct PlanRequest: Sendable, Equatable {
    public var statement: String
    public var kind: PlanKind
    public var detail: PlanDetail
    /// Whether the statement has placeholders, `$1` or the like, whose
    /// values are not known. Only PostgreSQL plans such a statement, from
    /// version 12 on.
    public var lacksValues: Bool

    public init(statement: String, kind: PlanKind, detail: PlanDetail = .text, lacksValues: Bool = false) {
        self.statement = statement
        self.kind = kind
        self.detail = detail
        self.lacksValues = lacksValues
    }
}

/// The batches that make a server answer with the plan of a statement. `run`
/// sends them and states what may follow a failure.
public struct PlanSteps: Sendable, Equatable {
    /// Switch the session to answering with plans. Empty on an engine whose
    /// `plan` asks for a plan by itself.
    public var setup: [String]
    public var plan: String
    /// Asked for instead when the server answers `plan` with a document that
    /// holds no plan. Nil on an engine that does not do that.
    public var fallback: String?
    /// Switch it back.
    public var cleanup: [String]
    public var format: PlanFormat
    /// `actual` when the server runs the statement to answer `plan`.
    public var kind: PlanKind
    /// The values of the parameters in `plan` and `fallback`.
    public var binding: [TypedParameter] = []
    /// Whether they go only to a connection that the server keeps from
    /// writing.
    public var needsReadOnlyConnection = false

    public init(
        setup: [String] = [], plan: String, fallback: String? = nil, cleanup: [String] = [], format: PlanFormat,
        kind: PlanKind = .estimated
    ) {
        self.setup = setup
        self.plan = plan
        self.fallback = fallback
        self.cleanup = cleanup
        self.format = format
        self.kind = kind
    }

    /// Whether `plan` is a plan request only between `setup` and `cleanup`.
    /// Sent on its own it would run the statement.
    public var switchesSession: Bool { !setup.isEmpty || !cleanup.isEmpty }

    /// Sends the batches one at a time through `command`, and `plan` through
    /// `query`, whose result it returns.
    ///
    /// `plan` is sent only when every batch of `setup` succeeded. SQL Server
    /// goes on running statements after a refused `SET SHOWPLAN_XML ON`, so
    /// the statement would then be run and not planned. A failed setup is
    /// thrown as `PlanSetupFailed`.
    ///
    /// `cleanup` runs whatever happened before it. When it fails,
    /// `PlanCleanupFailed` is thrown, also with a plan in hand: the session
    /// may still answer statements with plans, and its connection must not be
    /// used again.
    ///
    /// Not async on purpose. With no suspension between the batches no other
    /// statement of the connection comes between them, and cancelling the
    /// caller cannot leave out `cleanup`.
    public func run<Value>(
        command: (String) throws -> Void, query: (String) throws -> Value
    ) throws -> Value {
        var outcome: Result<Value, any Error>
        do {
            try setUp(with: command)
            outcome = .success(try query(plan))
        } catch {
            outcome = .failure(error)
        }
        var cleanupError: (any Error)?
        for batch in cleanup {
            do {
                try command(batch)
            } catch {
                cleanupError = cleanupError ?? error
            }
        }
        guard let cleanupError else { return try outcome.get() }
        // What went wrong first explains more, such as a connection that was
        // lost while the plan was made.
        if case .failure(let first) = outcome { throw PlanCleanupFailed(message: first.localizedDescription) }
        throw PlanCleanupFailed(message: cleanupError.localizedDescription)
    }

    private func setUp(with command: (String) throws -> Void) throws {
        for batch in setup {
            do {
                try command(batch)
            } catch {
                throw PlanSetupFailed(message: error.localizedDescription)
            }
        }
    }
}

/// A plan as the server sent it.
public struct RawPlan: Sendable, Equatable {
    public var format: PlanFormat
    public var columns: [ColumnMeta]
    public var rows: [[BerryValue]]
    /// How long the server took to answer.
    public var duration: Duration
    /// Whether the request had values for parameters and the server planned
    /// the statement without them.
    public var leavesOutValues = false

    public init(format: PlanFormat, columns: [ColumnMeta], rows: [[BerryValue]], duration: Duration = .zero) {
        self.format = format
        self.columns = columns
        self.rows = rows
        self.duration = duration
    }
}

/// A connection that runs `PlanSteps` itself, so that no other statement can
/// run while its session answers with plans.
public protocol PlanCapturing: DriverConnection {
    /// Runs `steps` as `PlanSteps.run` states, and only while `database` is
    /// the current database when one is given
    /// (`DatabaseSwitching.execute(_:in:)`). Nothing is sent for a caller
    /// that was cancelled before its turn came. After `PlanCleanupFailed`
    /// every later call fails with `DriverError.notConnected`.
    ///
    /// The plan of `steps.binding` can be asked for in another way first, as
    /// long as the server does not run the statement for it either. A plan
    /// without the values says so (`RawPlan.leavesOutValues`).
    func capturePlan(_ steps: PlanSteps, in database: String?) async throws -> RawPlan
}

/// Why no plan was asked for. Nothing was sent.
public enum PlanRequestRefused: Error, Sendable, Equatable {
    /// The engine gives no plan of this kind.
    case unsupported(PlanKind)
    case notOneStatement
    /// The text is no statement a server plans, such as `USE` or `COMMIT`.
    case hasNoPlan
    /// The statement hands a text to another server, which may act on it
    /// while the plan is made.
    case readsAnotherServer
    /// A plan that runs the statement, asked for on a connection that can
    /// write.
    case wouldRunTheStatement
    /// A write of MySQL or MariaDB on a read-only connection, and no query
    /// that is known to find its rows.
    case onlyWrites
    /// `PlanSteps.needsReadOnlyConnection`, and the session's own connection
    /// was opened before its read-only mode was turned on.
    case needsReconnect
}

/// Why no plan was asked for on this session now. A session that cannot be
/// switched back from showing plans is closed, and what it holds would be
/// lost. Nothing was sent.
public enum PlanRefusedOnSessionState: Error, Sendable, Equatable {
    case openTransaction
    /// SQL Server's `IMPLICIT_TRANSACTIONS` is on, so any statement can open
    /// a transaction.
    case implicitTransactions
    /// A temporary table, a cursor or a session setting.
    case sessionLocalState
}

/// The session was not switched to answering with plans, so the statement was
/// not sent.
public struct PlanSetupFailed: Error, Sendable, Equatable {
    public var message: String

    public init(message: String) { self.message = message }
}

/// The session may still answer statements with plans instead of running them,
/// so its connection is not used again.
public struct PlanCleanupFailed: Error, Sendable, Equatable {
    public var message: String

    public init(message: String) { self.message = message }
}

/// The server answered without a whole plan, so what it sent is not shown.
public struct PlanIncomplete: Error, Sendable, Equatable {
    public init() {}
}

/// The server gave up waiting for a lock that another session holds on an
/// object of the statement, such as a table whose change is not yet
/// committed. The plan can be asked for again.
public struct PlanBlockedByLock: Error, Sendable, Equatable {
    public init() {}
}

/// The login may not see plans in the current database.
public struct PlanPermissionMissing: Error, Sendable, Equatable {
    public init() {}
}
